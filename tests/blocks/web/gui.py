#!/usr/bin/env python3
"""Exercise the installed Chromium pane in a private X server and loopback-only network."""
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
import json
import os
from pathlib import Path
import socket
import subprocess as sp
import sys
import tempfile
import threading
import time

from Xlib import X, XK, display
from Xlib.ext.xtest import fake_input


if sys.argv[1:2] != ['--isolated']:
    raise SystemExit(sp.call([
        'unshare', '--map-current-user', '--keep-caps', '-n', 'sh', '-ec',
        'ip link set lo up; exec "$@"', 'sh', 'xvfb-run', '-a', '-s', '-screen 0 1600x1000x24',
        sys.executable, '-B', __file__, '--isolated', *sys.argv[1:],
    ]))
if {name for _, name in socket.if_nameindex()} != {'lo'}:
    raise SystemExit('Expected a private network namespace')

renux = str(Path(sys.argv[2]).absolute())
plugin = Path(__file__).resolve().parents[3] / 'scripts/rex_blocks/plugin.py'
x = display.Display()
requests = []


class Site(BaseHTTPRequestHandler):
    def log_message(self, *args):
        pass

    def do_GET(self):
        requests.append(self.path)
        self.send_response(200)
        self.send_header('Content-Type', 'text/html; charset=utf-8')
        self.end_headers()
        self.wfile.write(b'''<!doctype html><title>Browser fixture</title>
            <style>body {background:#275bab; color:white; height:250vh; font:18px sans-serif}</style>
            <input autofocus aria-label="Message"><button onclick="fetch('/pressed')">Send test</button>
            <p>Inline fixture</p><input type="password" value="never-read">
            <a href="/other?discard=secret#test">Other</a>
            <script>
            if (location.pathname === '/two') document.body.style.background = '#e93d17';
            const field = document.querySelector('input');
            field.oncut = () => fetch('/unexpected-cut');
            field.oninput = () => {
                if (field.value === 'x') document.body.style.background = '#278b31';
                if (field.value === 'xy') document.body.style.background = '#8045bc';
                if (field.value === 'xyxy') fetch('/pasted');
                if (field.value === 'Synthetic') fetch('/filled');
            };
            document.body.onclick = () => fetch('/clicked');
            onscroll = () => { if (scrollY > 0) fetch('/scrolled') };
            </script>''')


def wait(label, check):
    deadline = time.monotonic() + 10
    while not (result := check()):
        if time.monotonic() > deadline:
            if path := os.environ.get('RENUX_TEST_SCREENSHOT'):
                sp.run(['import', '-window', 'root', path + '-failure.png'], timeout=4)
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


def click(button=1, px=930, py=380):
    fake_input(x, X.MotionNotify, x=px, y=py)
    fake_input(x, X.ButtonPress, button)
    fake_input(x, X.ButtonRelease, button)
    x.sync()


def navigate(path):
    key('Control_L', 'l')
    time.sleep(.1)
    for c in f'127.0.0.1:{httpd.server_port}/{path}':
        if c == ':':
            key('Shift_L', 'semicolon')
        else:
            key({'/': 'slash', '.': 'period'}.get(c, c))
        time.sleep(.015)
    key('Return')


def children(pid):
    for task in Path('/proc', str(pid), 'task').glob('*/children'):
        try:
            yield from task.read_text().split()
        except FileNotFoundError:
            continue


def helper():
    for pid in children(app.pid):
        try:
            args = Path('/proc', pid, 'cmdline').read_bytes().split(b'\0')
            if any(arg.endswith(b'/browser-ui/tabs.py') for arg in args):
                return pid
        except FileNotFoundError:
            continue


def profile():
    pid = wait('automatic Chromium startup', helper)
    chrome = wait('Chromium process', lambda: next(children(pid), None))
    proc = Path('/proc', chrome)
    home = proc.joinpath('cwd').resolve()
    assert home.parent == Path('/tmp') and home.name.startswith('renux-tabs-')
    wait('temporary default profile', lambda: (home / '.config/chromium').is_dir())
    args = (proc / 'cmdline').read_bytes().split(b'\0')
    assert b'--ozone-platform=wayland' in args
    assert not any(arg.startswith((b'--user-data-dir', b'--remote-debugging', b'--no-sandbox',
                                   b'--app=', b'--headless')) for arg in args)
    assert b'--kiosk' in args and any(arg.startswith(b'--load-extension=') for arg in args)
    wait('local permission gate', lambda: (root / 'renux-browser' / (block + '.actions.sock')).is_socket())
    return pid, home


def window():
    for w in x.screen().root.query_tree().children:
        if w.get_attributes().map_state == X.IsViewable and w.get_geometry().width > 300:
            return w


def color(rgb, at=920):
    return bytes.fromhex(rgb)[::-1] + b'\xff' in win.get_image(at, 325, 60, 40, X.ZPixmap, 0xffffffff).data


with tempfile.TemporaryDirectory(dir='/tmp') as tmp, ThreadingHTTPServer(('127.0.0.1', 0), Site) as httpd:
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
        'rex.bind("ctrl+b>z", "pane.zoom")\n')
    Path('.config/renux').mkdir(parents=True)
    Path('.config/renux/settings.ini').write_text('[renux]\nwelcomed=true\n')
    Path('bus.conf').write_text('''<busconfig><type>session</type><listen>unix:tmpdir=.</listen>
        <policy context="default"><allow own="*"/><allow send_destination="*"/>
        <allow receive_sender="*"/></policy></busconfig>''')

    def rex(*args):
        return sp.check_output(['rex', '--autostart=false', '-S', url, *args], env=env,
                               text=True, timeout=6).strip()

    server = app = None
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
        app = sp.Popen([renux], env=env)
        win = wait('GTK window', window)
        win.configure(x=0, y=0, width=1100, height=680)
        win.set_input_focus(X.RevertToParent, X.CurrentTime)
        x.sync()
        pid, home = profile()
        time.sleep(1)
        if path := os.environ.get('RENUX_TEST_SCREENSHOT'):
            sp.run(['import', '-window', str(win.id), path + '-new.png'], timeout=4, check=True)
        navigate('one')
        wait('first tab', lambda: color('275bab'))
        key('x')
        wait('input', lambda: color('278b31'))
        key('Control_L', 'a')
        key('Control_L', 'x')
        key('Shift_L', 'Delete')
        key('Right')
        key('y')
        wait('selection intact after blocked cuts', lambda: color('8045bc'))
        assert '/unexpected-cut' not in requests
        key('Control_L', 'a')
        key('Control_L', 'c')
        time.sleep(.25)
        key('Right')
        key('Control_L', 'v')
        wait('plain-text clipboard', lambda: '/pasted' in requests)
        key('Control_L', 't')
        wait('new tab', lambda: not color('8045bc'))
        navigate('two')
        wait('second tab', lambda: color('e93d17'))
        if path := os.environ.get('RENUX_TEST_SCREENSHOT'):
            sp.run(['import', '-window', str(win.id), path + '-tabs.png'], timeout=4, check=True)
        key('Control_L', '1')
        wait('original tab with its edit', lambda: color('8045bc'))
        key('Control_L', 'Tab')
        wait('next Chromium tab', lambda: color('e93d17'))
        key('Control_L', 'w')
        wait('close just the second tab', lambda: color('8045bc'))
        key('Control_L', 'b')
        key('z')
        wait('Rex chord still zooms the pane', lambda: color('8045bc', 450))
        rex('zoom', shell, '--on')
        wait('hidden browser', lambda: not color('8045bc'))
        rex('zoom', shell, '--off')
        rex('block', 'focus', block)
        wait('restored browser', lambda: color('8045bc'))
        assert helper() == pid and requests.count('/one') == 1
        click()
        wait('mouse input', lambda: '/clicked' in requests)
        click(5)
        wait('scroll', lambda: '/scrolled' in requests)
        key('Control_L', 'Shift_L', 'w')
        wait('normal close and profile cleanup', lambda: not helper() and not home.exists())
        time.sleep(.3)
        key('Control_L', 'r')
        next_pid, second = profile()
        assert second != home
        os.kill(int(next_pid), 15)
        wait('signal cleanup', lambda: not helper() and not second.exists())
        time.sleep(.3)
        key('Control_L', 'r')
        _, third = profile()
        rex('block', 'close', block)
        wait('block close and profile cleanup', lambda: not helper() and not third.exists())
        assert app.poll() is None
        print('Browser: direct launch, native tabs, input, Rex layout, restart and cleanup passed')
    finally:
        httpd.shutdown()
        for proc in (app, server, daemon):
            if proc and proc.poll() is None:
                proc.terminate()
                proc.wait(timeout=6)
        x.close()
