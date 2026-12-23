#!/usr/bin/env python3
"""uv run --no-project --with msgpack --with python-xlib python tests/blocks/web/gui.py zig-out/bin/renux"""
import json
import os
from pathlib import Path
import threading
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
import subprocess as sp
import sys
import tempfile
import time

from Xlib import X, XK, display
from Xlib.ext.xtest import fake_input


def wait(label, check):
    deadline = time.monotonic() + 8
    while not (result := check()):
        if time.monotonic() > deadline:
            raise AssertionError('Timed out waiting for ' + label)
        time.sleep(.04)
    return result


def key(*names):
    codes = [x.keysym_to_keycode(XK.string_to_keysym(name)) for name in names]
    assert all(codes), names
    for code in codes:
        fake_input(x, X.KeyPress, code)
    for code in reversed(codes):
        fake_input(x, X.KeyRelease, code)
    x.sync()


# Never type into an existing desktop, even if invoked directly.
if sys.argv[1:2] != ['--xvfb']:
    raise SystemExit(sp.call(['xvfb-run', '-a', '-s', '-screen 0 1600x1000x24', sys.executable,
                              __file__, '--xvfb', *sys.argv[1:]]))

renux = str(Path(sys.argv[2]).absolute())
plugin = Path(__file__).resolve().parents[3] / 'scripts/rex_blocks/plugin.py'
x = display.Display()
with tempfile.TemporaryDirectory() as tmp:
    root = Path(tmp)
    os.chdir(root)
    env = {k: os.environ[k] for k in ('PATH', 'DISPLAY', 'XAUTHORITY')}
    bus = 'unix:path=' + tmp + '/bus'
    env.update(HOME=tmp, TMPDIR=tmp, XDG_RUNTIME_DIR=tmp, REX_RUNTIME_DIR=tmp,
               GDK_BACKEND='x11', GSK_RENDERER='cairo', GTK_A11Y='none', GSETTINGS_BACKEND='memory',
               DBUS_SESSION_BUS_ADDRESS=bus, DBUS_SYSTEM_BUS_ADDRESS='unix:path=' + tmp + '/unused')
    url = 'unix://' + tmp + '/server.sock'
    Path('init.lua').write_text('rex.plugin{ name="renux", command={' + ','.join(
        json.dumps(arg) for arg in (sys.executable, '-B', str(plugin))) + '} }\n'
        'rex.bind("ctrl+shift+p", "client.palette.toggle")\n'
        'rex.bind("ctrl+shift+space", "pane.copy_mode.enter")\n'
        'rex.bind("ctrl+a>z", "pane.zoom")\n')
    Path('.config/renux').mkdir(parents=True)
    Path('.config/renux/settings.ini').write_text(
        '[renux]\nwelcomed=true\npadding-x=10\npadding-y=1\ncursor-style=bar\ncursor-width=4\ncursor-blink=false\ncopy-on-select=false\n')
    Path('bus.conf').write_text('''<busconfig><type>session</type><listen>unix:tmpdir=.</listen>
        <policy context="default"><allow own="*"/><allow send_destination="*"/>
        <allow receive_sender="*"/></policy></busconfig>''')

    def rex(*args):
        return sp.check_output(['rex', '--autostart=false', '-S', url, *args], env=env,
                               text=True, timeout=6).strip()

    def window():
        for w in x.screen().root.query_tree().children:
            if w.get_attributes().map_state == X.IsViewable and w.get_geometry().width > 300:
                return w

    requests = []

    class Page(BaseHTTPRequestHandler):
        def do_GET(self):
            requests.append(self.path)
            self.send_response(200)
            self.send_header('Content-Type', 'text/html')
            self.end_headers()
            self.wfile.write(b'''<title>Test browser</title><body style="background:#275bab">
                <input autofocus oninput="document.body.style.background='#278b31'">
                <script>if (location.pathname === '/two') document.body.style.background='#e93d17'</script>''')

    def open_page(path):
        key('Control_L', 'l')
        for ch in f'localhost:{httpd.server_port}/{path}':
            if ch == ':':
                key('Shift_L', 'semicolon')
            else:
                key('slash' if ch == '/' else ch)
        key('Return')

    def color(rgb, at=920):
        return bytes.fromhex(rgb)[::-1] + b'\xff' in win.get_image(at, 325, 60, 40, X.ZPixmap, 0xffffffff).data

    server = app = None
    httpd = ThreadingHTTPServer(('127.0.0.1', 0), Page)
    threading.Thread(target=httpd.serve_forever, daemon=True).start()
    daemon = sp.Popen(['dbus-daemon', '--config-file=bus.conf', '--nofork', '--address=' + bus], env=env)
    try:
        wait('bus', Path('bus').exists)
        server = sp.Popen(['rex', 'server', 'run', '--listen', url, '--config', str(root / 'init.lua'),
                           '--restore=false', '--state-dir', tmp + '/state'], env=env, stderr=sp.DEVNULL)
        wait('socket', Path('server.sock').exists)
        flavor = 'dev.renux.web.browser'
        wait('web plugin', lambda: flavor in rex('block', 'types'))
        sid = rex('new', 'test')
        wid, = json.loads(rex('window', 'ls', '-s', sid, '--json'))['windows']
        shell = wid['focused_block_id']
        block = rex('block', 'new', '-s', sid, flavor)
        shared = f'http://127.0.0.1:{httpd.server_port}/shared'
        rex('block', 'call', '-b', block, 'navigate', json.dumps({'url': shared}))
        app = sp.Popen([renux], env=env)
        win = wait('GTK window', window)
        win.configure(x=0, y=0, width=1100, height=680)
        win.set_input_focus(X.RevertToParent, X.CurrentTime)
        x.sync()
        time.sleep(1)
        assert not requests
        open_page('one')
        wait('HTTP page', lambda: color('275bab'))
        time.sleep(.25)
        key('x')
        wait('keyboard and JS', lambda: color('278b31'))
        # A matched chord proves the configured prefix actually reaches Rex.
        key('Control_L', 'Shift_L', 'space')
        key('Control_L', 'a')
        key('z')
        wait('zoom via Rex binding', lambda: color('278b31', 450))
        key('Control_L', 'a')
        key('z')
        wait('restore via Rex binding', lambda: not color('278b31', 450))
        screen = rex('capture', '-b', block)
        key('Control_L', 'a')
        key('x')  # Unbound second key must not reach the hidden Rex terminal.
        time.sleep(.2)
        assert screen == rex('capture', '-b', block)
        key('Control_L', 'Shift_L', 'u')
        wait('terminal', lambda: not color('278b31'))
        key('Control_L', 'Shift_L', 'u')
        wait('preserved web content', lambda: color('278b31'))
        rex('zoom', shell, '--on')
        wait('hide other panes', lambda: not color('278b31'))
        time.sleep(.4)
        rex('zoom', shell, '--off')
        rex('block', 'focus', block)
        wait('live form after restoring layout', lambda: color('278b31'))
        time.sleep(.8)  # Let the restored pane finish its focus transfer.
        open_page('two')
        wait('second page', lambda: color('e93d17'))
        key('Alt_L', 'Left')
        wait('back', lambda: color('275bab') or color('278b31'))
        key('Alt_L', 'Right')
        wait('forward', lambda: color('e93d17'))
        assert '/shared' not in requests and requests.count('/two') >= 1
        assert shared in rex('block', 'call', '-b', block, 'state', '{}')
        key('Control_L', 'Shift_L', 'l')
        time.sleep(.4)
        assert '/shared' not in requests
        key('Return')
        wait('explicit Rex address handoff', lambda: '/shared' in requests)
        wait('shared page', lambda: color('275bab'))
        key('Control_L', 'r')
        wait('reload', lambda: requests.count('/shared') == 2)
        key('Control_L', 'f')
        key('x')
        key('Escape')
        key('F12')
        wait('Web Inspector', lambda: any(w.id != win.id and w.get_attributes().map_state == X.IsViewable
                                         and w.get_geometry().width > 300 for w in x.screen().root.query_tree().children))
        rex('block', 'close', block)
        time.sleep(.4)
        assert app.poll() is None
        rex('kill', sid)
        # Normal Renux stays open on the session picker after the last close.
        assert app.poll() is None
        print('WebKitGTK: local navigation, JS, terminal toggle, history and URL isolation passed')
    finally:
        httpd.shutdown()
        httpd.server_close()
        for process in (app, server, daemon):
            if process and process.poll() is None:
                process.terminate()
                process.wait(timeout=5)
        x.close()
