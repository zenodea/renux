#!/usr/bin/env python3
"""uv run --no-project --with msgpack --with python-xlib python tests/blocks/web/gui.py zig-out/bin/renux"""
import json
import os
from pathlib import Path
import shlex
import shutil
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
            if path := os.environ.get('RENUX_TEST_SCREENSHOT'):
                sp.run(['import', '-window', 'root', path], timeout=4)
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
    # The embedded engine is real. Intercept only desktop launches, so a
    # shortcut regression cannot send a fixture to the user's Chromium.
    chromium = shutil.which('chromium') or shutil.which('chromium-browser')
    assert chromium
    shim = root / 'chromium'
    shim.write_text(f'''#!/bin/sh
if [ "$1" = --ozone-platform=wayland ]; then exec {shlex.quote(chromium)} "$@"; fi
printf '%s\\n' "$@" >> {shlex.quote(str(root / 'desktop-urls'))}
''')
    shim.chmod(0o700)
    env['PATH'] = tmp + os.pathsep + env['PATH']
    url = 'unix://' + tmp + '/server.sock'
    Path('init.lua').write_text('rex.plugin{ name="renux", command={' + ','.join(
        json.dumps(arg) for arg in (sys.executable, '-B', str(plugin))) + '} }\n'
        'rex.bind("ctrl+shift+p", "client.palette.toggle")\n'
        'rex.bind("ctrl+shift+space", "pane.copy_mode.enter")\n'
        'rex.bind("ctrl+b>z", "pane.zoom")\n')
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
            if self.path == '/public':
                self.wfile.write(b'''<title>Public</title><body style="background:#275bab">Public page
                    <canvas style="position:fixed;inset:38% 0 0 38%;width:24%;height:24%"
                            onclick="fetch('/canvas-click')"></canvas>''')
                return
            self.wfile.write(b'''<title>Test browser</title><body style="background:#275bab">
                <input autofocus oninput="
                    if (this.value === 'x') document.body.style.background='#278b31';
                    if (this.value === 'xy') {
                        document.body.style.background='#8045bc';
                        fetch('/typed-xy');
                    }">
                <script>
                if (location.pathname === '/two') document.body.style.background='#e93d17';
                if (location.pathname === '/controls') {
                    let field=document.querySelector('input');
                    field.value=location.origin+'/copied';
                    field.oncut=()=>fetch('/unexpected-cut');
                    field.oninput=()=>{
                        if(field.value===location.href)fetch('/pasted');
                        if(field.value==='approved')fetch('/approved');
                        if(field.value==='blocked')fetch('/blocked');
                    };
                    let ratio=devicePixelRatio;
                    addEventListener('resize',()=>fetch(devicePixelRatio>ratio?'/enlarged':'/reset'));
                    document.body.style.height='300vh';
                    addEventListener('scroll',()=>{if(scrollY>0)fetch('/scrolled')},{once:true});
                    document.body.onclick=()=>fetch('/clicked');
                }
                </script>''')

    def open_page(path):
        key('Control_L', 'l')
        # Chromium maps *.localhost to loopback. Exercise a hostname outside
        # the former allowlist without touching a real site.
        host = 'http://w.localhost' if path == 'controls' else 'localhost'
        for ch in f'{host}:{httpd.server_port}/{path}':
            if ch == ':':
                key('Shift_L', 'semicolon')
            else:
                key({'/': 'slash', '.': 'period'}.get(ch, ch))
        key('Return')

    def helper():
        children = Path(f'/proc/{app.pid}/task/{app.pid}/children')
        for pid in children.read_text().split():
            try:
                if any(a.endswith(b'/chromium-pane/child.py') for a in Path(f'/proc/{pid}/cmdline').read_bytes().split(b'\0')):
                    return int(pid)
            except FileNotFoundError:
                continue

    def click(px, py):
        fake_input(x, X.MotionNotify, x=px, y=py)
        fake_input(x, X.ButtonPress, 1)
        fake_input(x, X.ButtonRelease, 1)
        x.sync()

    def check_agent_tab():
        # The solid blue /public fixture makes the tab edges and revealed panel
        # observable without depending on the GTK theme or a compositor.
        def pixel(px, py):
            return win.get_image(px, py, 1, 1, X.ZPixmap, 0xffffffff).data

        blue = pixel(1000, 325)

        def full_width(y):
            # Allow room for the shadow beyond the 276px tab.
            return pixel(711, y) != blue and pixel(968, y) != blue and pixel(1025, y) == blue

        fake_input(x, X.MotionNotify, x=1000, y=325)
        x.sync()
        time.sleep(.3)
        wait('full-width closed agent tab', lambda: full_width(644) and pixel(920, 573) == blue)
        idle = pixel(711, 644), pixel(968, 644)
        fake_input(x, X.MotionNotify, x=968, y=644)
        x.sync()
        wait('right-edge hover lights the entire tab',
             lambda: pixel(711, 644) != idle[0] and pixel(968, 644) != idle[1])
        time.sleep(.2)  # Let the hover transition finish before pressing.
        if path := os.environ.get('RENUX_TEST_SCREENSHOT'):
            sp.run(['import', '-window', 'root', path + '-hover.png'], timeout=4, check=True)
        def tab_pixels():
            return win.get_image(710, 621, 264, 40, X.ZPixmap, 0xffffffff).data
        hovered = tab_pixels()
        fake_input(x, X.ButtonPress, 1)
        x.sync()
        time.sleep(.12)
        assert hovered == tab_pixels(), 'Press must not change the hovered tab'
        fake_input(x, X.ButtonRelease, 1)
        x.sync()
        wait('agent panel aligned with tab', lambda: full_width(530) and full_width(644))
        click(1010, 510)
        wait('outside click closes agent panel', lambda: pixel(920, 573) == blue)
        click(968, 644)
        wait('agent panel reopens', lambda: full_width(530))
        time.sleep(.2)
        key('Down')
        key('Escape')
        wait('Escape closes agent panel', lambda: pixel(920, 573) == blue)
        assert reply(action('page'))['mode'] == 'control'

    def access(mode, capture=False):
        click(838, 644)  # Corner agent tab, even when Private.
        time.sleep(.25)
        if capture and (path := os.environ.get('RENUX_TEST_SCREENSHOT')):
            sp.run(['import', '-window', 'root', path + '-access.png'], timeout=4, check=True)
        for _ in range(('private', 'observe', 'control').index(mode)):
            key('Down')
        key('Return')
        time.sleep(.4)

    def action(name, **args):
        return sp.Popen(['rex', '--autostart=false', '-S', url, 'block', 'call', '-b', block,
                         name, json.dumps(args)], env=env, stdout=sp.PIPE, stderr=sp.PIPE, text=True)

    def reply(proc, denied=False):
        out, err = proc.communicate(timeout=5)
        assert (proc.returncode != 0) == denied, (out, err)
        return err if denied else json.loads(out)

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
        wait('initial blank pane is Private', lambda: 'Private' in reply(action('page'), denied=True))
        assert '/shared' not in requests
        key('Control_L', 'Shift_L', 'l')
        time.sleep(.3)
        desktop = root / 'desktop-urls'
        assert not desktop.exists()
        key('Control_L', 'Shift_L', 'Return')
        wait('desktop Chromium receives only the reviewed URL',
             lambda: desktop.exists() and desktop.read_text().splitlines() == [shared])
        assert '/shared' not in requests
        key('Return')
        wait('shared host page in GUI', lambda: color('275bab'))
        key('Control_L', 'Shift_L', 'Return')
        wait('desktop Chromium receives the current page', lambda: desktop.read_text().splitlines() == [shared, shared])
        key('x')
        wait('GUI form input', lambda: color('278b31'))
        # A matched chord proves the configured prefix actually reaches Rex.
        key('Control_L', 'Shift_L', 'space')
        key('Control_L', 'b')
        key('z')
        wait('zoom via Rex binding', lambda: color('278b31', 450))
        key('Control_L', 'b')
        key('z')
        wait('restore via Rex binding', lambda: not color('278b31', 450))
        key('Control_L', 'Shift_L', 'u')
        wait('automatic Kitty controls', lambda: 'Ctrl+L URL' in rex('capture', '-b', block))
        wait('Kitty frame of same form', lambda: color('278b31'))
        key('y')
        wait('terminal input in the same form', lambda: '/typed-xy' in requests)
        wait('updated Kitty frame', lambda: color('8045bc'))
        key('Control_L', 'Shift_L', 'u')
        wait('automatic Kitty detach', lambda: 'URL >' in rex('capture', '-b', block))
        wait('preserved terminal edit in GUI', lambda: color('8045bc'))
        assert requests.count('/shared') == 1
        rex('zoom', shell, '--on')
        wait('hide other panes', lambda: not color('8045bc'))
        time.sleep(.4)
        rex('zoom', shell, '--off')
        rex('block', 'focus', block)
        wait('live form after restoring layout', lambda: color('8045bc'))
        time.sleep(.8)  # Let the restored pane finish its focus transfer.
        open_page('two')
        wait('second page', lambda: color('e93d17'))
        key('Alt_L', 'Left')
        wait('back', lambda: color('275bab') or color('8045bc'))
        key('Alt_L', 'Right')
        wait('forward', lambda: color('e93d17'))
        assert '/two' in requests
        loads = requests.count('/two')
        key('Control_L', 'r')
        wait('reload', lambda: requests.count('/two') > loads)
        key('Control_L', 'f')
        key('x')
        key('Escape')

        wait('ready before DevTools', lambda: color('e93d17'))
        key('F12')
        wait('inline Chromium DevTools', lambda: not color('e93d17'))
        time.sleep(.5)
        key('F12')
        wait('return from inline DevTools', lambda: color('e93d17'))
        open_page('controls')
        wait('controls fixture', lambda: color('275bab'))
        time.sleep(.3)
        key('Control_L', 'a')
        # A cancelled clipboard transfer must never delete the original text.
        key('Control_L', 'x')
        key('Shift_L', 'Delete')
        key('Control_L', 'c')
        time.sleep(.3)
        assert '/unexpected-cut' not in requests
        # A single click on the address must select all, not insert mid-URL.
        fake_input(x, X.MotionNotify, x=903, y=75)
        fake_input(x, X.ButtonPress, 1)
        fake_input(x, X.ButtonRelease, 1)
        x.sync()
        key('Control_L', 'v')
        time.sleep(.2)
        key('Return')
        wait('copy from Chromium into GTK', lambda: '/copied' in requests)
        open_page('controls')
        wait('controls fixture again', lambda: requests.count('/controls') == 2)
        time.sleep(.4)
        key('Control_L', 'l')
        key('Control_L', 'c')
        key('Escape')
        key('Control_L', 'a')
        key('Control_L', 'v')
        wait('paste GTK text into Chromium', lambda: '/pasted' in requests)
        key('Control_L', 'equal')
        wait('native page zoom', lambda: '/enlarged' in requests)
        key('Control_L', '0')
        wait('reset zoom', lambda: '/reset' in requests)
        fake_input(x, X.MotionNotify, x=930, y=310)
        for button in (1, 5):
            fake_input(x, X.ButtonPress, button)
            fake_input(x, X.ButtonRelease, button)
        x.sync()
        wait('pointer and scroll', lambda: '/clicked' in requests and '/scrolled' in requests)
        wait('controls before recovery', lambda: color('275bab'))
        assert 'Private' in reply(action('page'), denied=True)
        access('observe')
        assert reply(action('page'))['mode'] == 'observe'
        assert reply(action('viewport'))['width'] > 100
        assert reply(action('snapshot'))['elements']
        assert 'Control' in reply(action('scroll', dy=-600), denied=True)
        access('control')
        assert reply(action('page'))['mode'] == 'control'
        reply(action('scroll', dy=-600))
        snap = reply(action('snapshot'))
        target = dict(ref=snap['elements'][0]['ref'], revision=snap['revision'])
        assert reply(action('fill', **target, text='approved'))['ok']
        wait('unprompted Control edit reached page', lambda: '/approved' in requests)
        access('private', capture=True)
        assert 'Private' in reply(action('page'), denied=True)
        reply(action('fill', **target, text='blocked'), denied=True)
        assert '/blocked' not in requests
        access('control')
        # Switch origins from w.localhost without leaving the approved pane.
        public = f'http://127.0.0.1:{httpd.server_port}/public'
        assert reply(action('open', url=public))['requested']
        wait('cross-origin Control navigation', lambda: '/public' in requests)
        time.sleep(.4)
        page = reply(action('page'))
        assert page['mode'] == 'control' and page['url'] == public
        assert reply(action('screenshot'))['format'] == 'jpeg'
        image = reply(action('visual'))
        point = dict(revision=image['revision'], x=image['width'] // 2, y=image['height'] // 2)
        pointer = win.query_pointer()
        assert reply(action('click_at', **point))['ok']
        wait('canvas click in the native page', lambda: '/canvas-click' in requests)
        after = win.query_pointer()
        assert (pointer.root_x, pointer.root_y) == (after.root_x, after.root_y)
        reply(action('click_at', **point), denied=True)
        check_agent_tab()
        access('observe')  # Reopen after Escape and commit with Down, Return.
        assert reply(action('page'))['mode'] == 'observe'
        shot = action('screenshot')
        time.sleep(.5)
        assert shot.poll() is None
        if path := os.environ.get('RENUX_TEST_SCREENSHOT'):
            sp.run(['import', '-window', 'root', path + '-decision.png'], timeout=4, check=True)
        click(1000, 203)  # Approve this screenshot only.
        assert reply(shot)['format'] == 'jpeg'
        pending = action('screenshot')
        time.sleep(.4)
        assert pending.poll() is None
        access('private')  # Revoke including a pending screenshot.
        reply(pending, denied=True)
        assert 'Private' in reply(action('page'), denied=True)
        access('observe')
        assert reply(action('page'))['mode'] == 'observe'
        key('Control_L', 'Shift_L', 'u')
        wait('switch clears agent access', lambda: 'Ctrl+L URL' in rex('capture', '-b', block))
        assert 'Private' in reply(action('page'), denied=True)
        key('Control_L', 'Shift_L', 'u')
        wait('return to private page', lambda: 'URL >' in rex('capture', '-b', block))
        assert 'Private' in reply(action('page'), denied=True)
        access('observe')
        assert reply(action('page'))['mode'] == 'observe'
        rex('zoom', shell, '--on')
        wait('hide approved pane', lambda: not color('275bab'))
        time.sleep(.3)
        assert reply(action('page'))['mode'] == 'observe'
        rex('zoom', shell, '--off')
        rex('block', 'focus', block)
        wait('restore approved pane', lambda: color('275bab'))
        time.sleep(.5)
        assert reply(action('page'))['mode'] == 'observe'
        if path := os.environ.get('RENUX_TEST_SCREENSHOT'):
            sp.run(['import', '-window', 'root', path], timeout=4, check=True)
        live = wait('approved helper', helper)
        os.kill(live, 15)
        wait('helper shut down', lambda: not Path(f'/proc/{live}').exists())
        wait('failure page', lambda: not color('275bab'))
        key('Control_L', 'r')
        wait('new helper', helper)
        wait('replacement helper starts Private', lambda: 'Private' in reply(action('page'), denied=True))
        first = f'http://localhost:{httpd.server_port}/two'
        loads = requests.count('/two')
        access('observe')
        page = reply(action('page'))
        assert page['mode'] == 'observe' and page['blank'] is True and page['url'] == ''
        assert 'Control' in reply(action('open', url=first), denied=True)
        access('control')
        page = reply(action('page'))
        assert page['mode'] == 'control' and page['blank'] is True and page['url'] == ''
        assert requests.count('/two') == loads
        assert reply(action('open', url=first))['requested']
        wait('agent opens first page from blank', lambda: color('e93d17'))
        page = reply(action('page'))
        assert page['mode'] == 'control' and page['url'] == first
        open_page('controls')
        wait('manual cross-origin navigation', lambda: color('275bab'))
        page = reply(action('page'))
        assert page['mode'] == 'control' and page['url'] == f'http://w.localhost:{httpd.server_port}/controls'
        rex('block', 'close', block)
        wait('release closed pane', lambda: not helper())
        time.sleep(.4)
        assert app.poll() is None
        rex('kill', sid)
        # Normal Renux stays open on the session picker after the last close.
        assert app.poll() is None
        print('Chromium: GTK/Kitty continuity, history, DevTools, clipboard, zoom, mouse, Rex grants, approval and recovery passed')
    finally:
        httpd.shutdown()
        httpd.server_close()
        for process in (app, server, daemon):
            if process and process.poll() is None:
                process.terminate()
                process.wait(timeout=5)
        x.close()
