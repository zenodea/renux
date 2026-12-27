#!/usr/bin/env python3
"""Exercise the installed Chromium pane in a private X server and loopback-only network."""
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
import base64
import json
import os
import re
import shlex
import shutil
from pathlib import Path
import socket
import subprocess as sp
import sys
import tempfile
import threading
import time

from Xlib import X, XK, display
from Xlib.protocol import event
from Xlib.ext.xtest import fake_input


setup = sys.argv[-1:] == ['--setup']
scales = sys.argv[-1:] == ['--scale']
soaking = '--soak' in sys.argv
if sys.argv[1:2] != ['--isolated']:
    if soaking and (len(sys.argv) != 4 or sys.argv[2] != '--soak'
                    or not sys.argv[3].isdecimal() or not int(sys.argv[3])):
        raise SystemExit('Usage: gui.py /path/to/renux --soak SECONDS')
    screen = '4400x1440x24' if scales else '3300x1000x24' if soaking else '1600x1000x24'
    raise SystemExit(sp.call([
        'unshare', '--map-current-user', '--keep-caps', '-n', 'sh', '-ec',
        'ip link set lo up; exec "$@"', 'sh', 'xvfb-run', '-a', '-s', '-screen 0 ' + screen,
        sys.executable, '-B', __file__, '--isolated', *sys.argv[1:],
    ]))
if {name for _, name in socket.if_nameindex()} != {'lo'}:
    raise SystemExit('Expected a private network namespace')
if soaking:
    import soak

renux = str(Path(sys.argv[2]).absolute())
plugin = Path(__file__).resolve().parents[3] / 'scripts/rex_blocks/plugin.py'
# build.zig names the folder the helper is installed in.
helper_path = re.search(r'^const browser_dir = "lib/renux(/browser-v\d+)";$',
                        (plugin.parents[2] / 'build.zig').read_text(), re.MULTILINE)[1].encode() + b'/tabs.py'
x = display.Display()
requests = []
download = b'test' * 16384
interrupt = threading.Event()


class Site(BaseHTTPRequestHandler):
    def log_message(self, *args):
        pass

    def do_POST(self):
        data = b'Synthetic upload'
        if self.path == '/selected' and self.rfile.read(len(data)) == data:
            requests.append(self.path)
        self.send_response(204)
        self.end_headers()

    def do_GET(self):
        requests.append(self.path)
        if self.path == '/auth' and self.headers.get('Authorization') != 'Basic ' + base64.b64encode(b'guest:demo').decode():
            self.send_response(401)
            self.send_header('WWW-Authenticate', 'Basic realm="Renux test"')
            self.end_headers()
            return
        if self.path in ('/download', '/slow'):
            self.send_response(200)
            self.send_header('Content-Type', 'text/plain')
            self.send_header('Content-Disposition', 'attachment; filename="fixture.txt"')
            if self.path == '/slow':
                self.send_header('Content-Length', str(2 * len(download)))
            self.end_headers()
            self.wfile.write(download)
            if self.path == '/slow':
                interrupt.wait(20)  # Close before sending the advertised length.
            return
        self.send_response(200)
        self.send_header('Content-Type', 'text/html; charset=utf-8')
        self.end_headers()
        if soaking and self.path == '/soak':
            self.wfile.write(soak.PAGE)
            return
        if self.path == '/responsive':
            self.wfile.write(b'''<!doctype html><meta name="viewport" content="width=device-width, initial-scale=1">
                <style>body {background:#178167} @media(max-width: 400px){body{background:#e93d17}}</style>
                <body><script>
                onresize = () => fetch(`/size/${innerWidth}/${innerHeight}/${screen.width}/${screen.height}`);
                onclick = e => fetch(`/point/${e.clientX}/${e.clientY}`);
                onresize();
                </script>''')
            return
        if self.path == '/auth':
            self.wfile.write(b'<!doctype html><body style="background:#e93d17">Signed in</body>')
            return
        if self.path == '/popup':
            self.wfile.write(b'''<!doctype html><body style="background:#275bab"><script>
                onclick = () => window.open('/child', 'child', 'width=400,height=400');
                onmessage = e => { if (e.origin === location.origin && e.data === 'done')
                    document.body.style.background = '#178167'; };
                </script>''')
            return
        if self.path == '/child':
            self.wfile.write(b'''<!doctype html><body style="background:#e93d17"><script>
                onclick = () => { opener.postMessage('done', location.origin); window.close(); };
                </script>''')
            return
        if self.path == '/upload':
            self.wfile.write(b'''<!doctype html><body style="background:#275bab">
                <input type="file" hidden oncancel="fetch('/cancelled')" id="picker">
                <script>
                onclick = e => { if (e.target !== picker) picker.click(); };
                onkeydown = e => {
                    if (e.key === 'k' || e.key === 'Enter') picker.click();
                    if (e.key === 'j') fetch('/resumed');
                };
                picker.onchange = () => fetch('/selected', {method: 'POST', body: picker.files[0]});
                </script>''')
            return
        if self.path == '/visual':
            self.wfile.write(b'''<!doctype html><title>Canvas</title>
                <style>body{background:#178167;height:300vh} canvas{position:fixed;inset:0;width:100%;height:100vh}</style>
                <canvas></canvas><script>
                onclick = () => { console.warn('never-export-message'); fetch('/hit?never-export-url') };
                onkeydown = e => {
                    if (e.key === 'k') fetch('/typed');
                    if (e.key === 'g') document.body.style.background = '#178167';
                    if (e.key === 'b') document.body.style.background = '#275bab';
                };
                onscroll = () => fetch('/moved');
                </script>''')
            return
        self.wfile.write(b'''<!doctype html><title>Browser fixture</title>
            <style>body {background:#275bab; color:white; height:250vh; font:18px sans-serif}</style>
            <input autofocus aria-label="Message"><button onclick="fetch('/pressed')">Send test</button>
            <p>Inline fixture</p><input type="password" value="never-read">
            <a href="/other?discard=secret#test">Other</a>
            <script>
            if (location.pathname === '/two') document.body.style.background = '#e93d17';
            const field = document.querySelector('input');
            field.oncontextmenu = () => fetch('/menu');
            field.oncut = () => fetch('/unexpected-cut');
            field.onkeydown = e => { if (e.ctrlKey && e.code === 'KeyX') fetch('/unexpected-cut') };
            field.oninput = () => {
                if (field.value === '\\u0447\\u043d') fetch('/russian');
                if (field.value === '\\u0447\\u043dy') fetch('/kitty-us');
                if (field.value === '\\u0447\\u043dy\\u0447') fetch('/russian-again');
                if (field.value === 'x') document.body.style.background = '#278b31';
                if (field.value === 'xy') document.body.style.background = '#8045bc';
                if (field.value === 'xyxy') fetch('/pasted');
                if (field.value === 'Synthetic') fetch('/filled');
            };
            document.body.onclick = () => fetch('/clicked');
            onscroll = () => { if (scrollY > 0) fetch('/scrolled') };
            </script>''')


def wait(label, check, interval=.04):
    deadline = time.monotonic() + 10
    while not (result := check()):
        if time.monotonic() > deadline:
            if path := os.environ.get('RENUX_TEST_SCREENSHOT'):
                sp.run(['import', '-window', 'root', path + '-failure.png'], timeout=4)
            raise AssertionError('Timed out waiting for ' + label)
        time.sleep(interval)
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
            if any(arg.endswith(helper_path) for arg in args):
                return pid
        except FileNotFoundError:
            continue


def profile():
    pid = wait('automatic Chromium startup', helper)
    # The distro launcher may still be a shell script after profile setup.
    def browser_process():
        for child in children(pid):
            proc = Path('/proc', child)
            try:
                args = (proc / 'cmdline').read_bytes().split(b'\0')
                if b'--start-fullscreen' in args:
                    return proc.joinpath('cwd').resolve(), args
            except FileNotFoundError:
                continue

    home, args = wait('Chromium process', browser_process)
    assert home.parent == root and home.name.startswith('renux-tabs-')
    wait('temporary default profile', lambda: (home / '.config/chromium').is_dir())
    assert b'--ozone-platform=wayland' in args
    assert not any(arg.startswith((b'--user-data-dir', b'--remote-debugging', b'--no-sandbox',
                                   b'--app=', b'--headless')) for arg in args)
    assert b'--start-fullscreen' in args and any(arg.startswith(b'--load-extension=') for arg in args)
    wait('local permission gate', lambda: (root / 'renux-browser' / (block + '.actions.sock')).is_socket())
    return pid, home


def window(*ignore):
    for w in x.screen().root.query_tree().children:
        if w not in ignore and w.get_attributes().map_state == X.IsViewable and w.get_geometry().width > 300:
            return w


def color(rgb, at=920, y=325, target=None):
    image = (target or win).get_image(at, y, 60, 40, X.ZPixmap, 0xffffffff)
    return bytes.fromhex(rgb)[::-1] + b'\xff' in image.data


with tempfile.TemporaryDirectory(prefix='rx') as tmp, ThreadingHTTPServer(('127.0.0.1', 0), Site) as httpd:
    root = Path(tmp)
    os.chdir(root)
    env = {k: os.environ[k] for k in ('PATH', 'DISPLAY', 'XAUTHORITY')}
    bus = 'unix:path=' + tmp + '/bus'
    env.update(HOME=tmp, TMPDIR=tmp, XDG_RUNTIME_DIR=tmp, REX_RUNTIME_DIR=tmp,
               GDK_BACKEND='x11', GSK_RENDERER='cairo', GTK_A11Y='none', GSETTINGS_BACKEND='memory',
               DBUS_SESSION_BUS_ADDRESS=bus, DBUS_SYSTEM_BUS_ADDRESS='unix:path=' + tmp + '/unused')
    # Never ask the user's actual desktop browser to open the fixture.
    chrome = shutil.which('chromium') or shutil.which('chromium-browser')
    assert chrome
    shim = root / 'chromium'
    shim.write_text(f'''#!/bin/sh
if [ "$1" = --ozone-platform=wayland ]; then exec {shlex.quote(chrome)} "$@"; fi
printf '%s\\n' "$@" >> {shlex.quote(str(root / 'desktop-urls'))}
''')
    shim.chmod(0o700)
    env['PATH'] = tmp + os.pathsep + env['PATH']
    default = root / 'open-default'
    default.write_text(f'''#!/bin/sh
printf '%s\\n' "$@" >> {shlex.quote(str(root / 'default-urls'))}
''')
    default.chmod(0o700)
    apps = root / '.local/share/applications'
    apps.mkdir(parents=True)
    (apps / 'fixture.desktop').write_text(
        '[Desktop Entry]\nName=Fixture\nType=Application\nMimeType=x-scheme-handler/http;\n'
        f'Exec="{default}" %u\n')
    url = 'unix://' + tmp + '/server.sock'
    Path('init.lua').write_text('rex.plugin{ name="renux", command={' + ','.join(
        json.dumps(arg) for arg in (sys.executable, '-B', str(plugin))) + '} }\n'
        'rex.bind("ctrl+b>z", "pane.zoom")\n'
        'rex.bind("ctrl+k", "pane.zoom")\n'
        'rex.bind("ctrl+b>p", "pane.close")\n')
    Path('.config/renux').mkdir(parents=True)
    Path('.config/renux/settings.ini').write_text('[renux]\nwelcomed=true\n')
    Path('.config/mimeapps.list').write_text('[Default Applications]\nx-scheme-handler/http=fixture.desktop;\n')
    Path('bus.conf').write_text('''<busconfig><type>session</type><listen>unix:tmpdir=.</listen>
        <policy context="default"><allow own="*"/><allow send_destination="*"/>
        <allow receive_sender="*"/></policy></busconfig>''')

    def rex(*args):
        return sp.check_output(['rex', '--autostart=false', '-S', url, *args], env=env,
                               text=True, timeout=6).strip()

    def action(method, denied=False, **args):
        proc = sp.run(['rex', '--autostart=false', '-S', url, 'block', 'call', '-b', block, method,
                       json.dumps(args)], env=env, capture_output=True, text=True, timeout=7)
        if denied:
            assert proc.returncode, method
            return
        assert proc.returncode == 0, (method, proc.stderr)
        return json.loads(proc.stdout)

    def access(mode):
        click(px=838, py=644)
        time.sleep(.3)
        for _ in range(('private', 'observe', 'control').index(mode)):
            key('Down')
        key('Return')
        time.sleep(.4)

    config = root / 'init.lua'
    if setup:
        config = root / '.config/rex/init.lua'
        config.parent.mkdir()
        config.write_text('rex.bind("ctrl+b>n", "session.new_window")\n')
        Path('.config/renux/settings.ini').write_text('[renux]\nwindow-picker=true\n')
    server = app = launcher = None
    a11y = os.environ.get('RENUX_TEST_A11Y') if not soaking and not scales and not setup else None
    threading.Thread(target=httpd.serve_forever, daemon=True).start()
    daemon = sp.Popen(['dbus-daemon', '--config-file=bus.conf', '--nofork', '--address=' + bus], env=env)
    try:
        wait('bus', Path('bus').exists)
        if a11y:
            env.pop('GTK_A11Y')
            Path('.config/gtk-4.0').mkdir()
            Path('.config/gtk-4.0/settings.ini').write_text('[Settings]\ngtk-enable-animations=false\n')
            launcher = sp.Popen([a11y, '--launch-immediately'], env=env)
            wait('private accessibility bus', lambda: sp.run([
                'gdbus', 'call', '--session', '--dest', 'org.a11y.Bus', '--object-path', '/org/a11y/bus',
                '--method', 'org.a11y.Bus.GetAddress'], env=env, capture_output=True, timeout=2).returncode == 0)
        listeners = ['--extra-listen', soak.URL, '--allow-anonymous'] if soaking else []
        server = sp.Popen(['rex', 'server', 'run', '--listen', url, *listeners, '--config', str(config),
                           '--restore=false', '--state-dir', tmp + '/state'], env=env, stderr=sp.DEVNULL)
        wait('socket', Path('server.sock').exists)
        flavor = 'dev.renux.web.browser'
        if not setup:
            wait('web plugin', lambda: flavor in rex('block', 'types'))
        sid = rex('new', 'test')
        wid, = json.loads(rex('window', 'ls', '-s', sid, '--json'))['windows']
        shell = wid['focused_block_id']
        if setup:
            import first_run
            app = first_run.launch(sys.modules[__name__])
        else:
            options = {} if scales or soaking else {'url': f'http://127.0.0.1:{httpd.server_port}/one'}
            block = rex('block', 'new', '-s', sid, flavor, json.dumps(options))
        if scales:
            from scale import check
            check(renux, env, x, wait, lambda: 'Ctrl+L URL' in rex('capture', '-b', block))
            raise SystemExit
        if not setup:
            app = sp.Popen([renux], env=env)
        win = wait('GTK window', window)
        win.configure(x=0, y=0, width=1100, height=680)
        win.set_input_focus(X.RevertToParent, X.CurrentTime)
        x.sync()
        if setup:
            block = first_run.enable(sys.modules[__name__])
        pid, home = profile()
        time.sleep(1)
        if path := os.environ.get('RENUX_TEST_SCREENSHOT'):
            sp.run(['import', '-window', str(win.id), path + '-new.png'], timeout=4, check=True)
        if soaking:
            soak.run(sys.modules[__name__], int(sys.argv[4]))
            raise SystemExit(0)
        if setup:
            navigate('one')
        wait('first tab', lambda: color('275bab'))
        wait('automatic Kitty stream under native UI', lambda: 'Ctrl+L URL' in rex('capture', '-b', block))

        if setup:
            print('Browser: missing Chromium, first-use setup, existing session and live page passed')
            raise SystemExit(0)
        assert requests.count('/one') == 1
        action('page', denied=True)
        action('open', denied=True, url=f'http://127.0.0.1:{httpd.server_port}/unrequested')
        assert '/unrequested' not in requests
        scratch = home / 'Downloads'
        saved = root / 'My "downloads"'
        dirs = Path('.config/user-dirs.dirs')
        dirs.write_text(r'XDG_DOWNLOAD_DIR="$HOME/My \"downloads\""')

        def start_download(path):
            navigate(path)
            wait('download bar', lambda: not color('275bab', at=990, y=100))
            pattern = 'fixture.txt' if path == 'download' else '*.crdownload'
            wait('private Chromium download', lambda: any(scratch.glob(pattern)))
            time.sleep(.2)

        def cleared():
            return not any(scratch.iterdir()) and color('275bab', at=990, y=100)

        start_download('download')
        assert not saved.exists()
        click(px=1000, py=121)
        wait('save and remove private copy', cleared)
        original = saved / 'fixture.txt'
        assert original.read_bytes() == download
        original.write_bytes(b'keep this')
        start_download('download')
        click(px=1000, py=121)
        wait('save under free name', cleared)
        assert (saved / 'fixture (1).txt').read_bytes() == download
        start_download('download')
        click(px=1063, py=121)
        wait('discard completed download', cleared)
        start_download('slow')
        click(px=1063, py=121)
        wait('cancel active download', cleared)
        start_download('slow')
        interrupt.set()
        wait('remove interrupted download', cleared)
        assert original.read_bytes() == b'keep this'
        assert sorted(p.name for p in saved.iterdir()) == ['fixture (1).txt', 'fixture.txt']
        assert not (root / 'Downloads').exists()
        dirs.unlink()

        click(px=765, py=117)
        key('x')
        wait('input', lambda: color('278b31'))
        key('Control_L', 'a')
        key('Control_L', 'x')
        key('Shift_L', 'Delete')
        clipboard = x.intern_atom('CLIPBOARD')
        owner = x.get_selection_owner(clipboard)
        for menus, open_menu in enumerate((lambda: click(3, 742, 117), lambda: key('Shift_L', 'F10')), 1):
            open_menu()
            wait('page context menu', lambda: requests.count('/menu') == menus)
            wait('Chromium menu open', lambda: not color('278b31'))
            key('t')  # Cu&t in Chromium's English menu.
            wait('Chromium menu closed', lambda: color('278b31'))
        key('Right')
        key('y')
        wait('selection intact after blocked cuts', lambda: color('8045bc'))
        if os.environ.get('RENUX_TEST_X11_KEYMAP'):
            key('Control_L', 'a')
            sp.run(['setxkbmap', 'ru'], check=True)
            key('x')
            key('Control_L', 'a')
            key('Control_L', 'x')
            key('Right')
            key('y')
            wait('Russian layout and selection intact', lambda: '/russian' in requests)
            rex('block', 'send', '-b', block, 'y')
            wait('Kitty uses US keys', lambda: '/kitty-us' in requests)
            key('x')
            wait('local layout restored', lambda: '/russian-again' in requests)
            sp.run(['setxkbmap', 'us'], check=True)
            key('Control_L', 'a')
            key('x')
            key('y')
        assert '/unexpected-cut' not in requests and x.get_selection_owner(clipboard) == owner
        key('Control_L', 'a')
        key('Control_L', 'c')
        key('Right')
        key('Control_L', 'v')  # Don't wait for the asynchronous copy.
        wait('immediate paste', lambda: '/pasted' in requests)
        wait('copy still reaches desktop', lambda: x.get_selection_owner(clipboard) != owner)
        key('Control_L', 'a')
        key('x')
        wait('reset after paste', lambda: color('278b31'))
        key('Control_L', 'a')
        key('Control_L', 'v')
        wait('plain-text desktop clipboard', lambda: color('8045bc'))
        # Return from the page to Agent without sending a Tab to the document.
        key('Shift_L', 'F6')
        key('space')
        time.sleep(.25)
        if a11y:
            sp.run(['/usr/bin/python3', '-IB', Path(__file__).with_name('a11y.py')], env=env, check=True, timeout=10)
        key('Escape')
        key('space')
        time.sleep(.25)
        key('Down')
        key('Return')
        time.sleep(.35)
        assert action('page')['mode'] == 'observe'
        key('F6')
        access('control')
        assert action('page')['mode'] == 'control'
        action('visual', denied=True)  # The page contains a password field.
        key('Control_L', 't')
        wait('new tab', lambda: not color('8045bc'))
        navigate('two')
        wait('second tab', lambda: color('e93d17'))
        action('page', denied=True)
        if path := os.environ.get('RENUX_TEST_SCREENSHOT'):
            sp.run(['import', '-window', str(win.id), path + '-tabs.png'], timeout=4, check=True)
        key('Control_L', '1')
        wait('original tab with its edit', lambda: color('8045bc'))
        key('Control_L', 'Tab')
        wait('next Chromium tab', lambda: color('e93d17'))
        shortcuts = [('w', 'us'), ('F4', 'us')]
        if os.environ.get('RENUX_TEST_X11_KEYMAP'):
            shortcuts.append(('w', 'ru'))
        for index, (shortcut, layout) in enumerate(shortcuts):
            if index:
                key('Control_L', 't')
                wait('new temporary tab', lambda: not color('8045bc'))
                navigate('two')
                wait('temporary tab', lambda: color('e93d17'))
            click(px=765, py=117)
            key('x')
            wait('edited second tab', lambda: color('278b31'))
            if layout == 'ru':
                sp.run(['setxkbmap', 'ru'], check=True)
            key('Control_L', shortcut)
            wait(f'Ctrl+{shortcut} ({layout}) closes edited tab', lambda: color('8045bc'))
            if layout == 'ru':
                sp.run(['setxkbmap', 'us'], check=True)
        key('Control_L', 'b')
        key('z')
        wait('Rex chord still zooms the pane', lambda: color('8045bc', 450))
        rex('zoom', shell, '--on')
        wait('hidden browser', lambda: not color('8045bc'))
        rex('zoom', shell, '--off')
        rex('block', 'focus', block)
        wait('restored browser', lambda: color('8045bc'))
        assert helper() == pid and requests.count('/one') == 1
        before = requests.count('/clicked')
        click()
        wait('mouse input', lambda: requests.count('/clicked') > before)
        click(5)
        wait('scroll', lambda: '/scrolled' in requests)
        navigate('responsive')
        wait('initial size', lambda: any(r.startswith('/size/') for r in requests))
        initial = next(r for r in requests if r.startswith('/size/'))

        def size_menu():
            click(px=1021, py=75)
            time.sleep(.25)

        def choose_size(index, width, height):
            for _ in range(index):
                key('Down')
            key('Return')
            wait(f'{width} × {height}', lambda: f'/size/{width}/{height}/{width}/{height}' in requests)
            wait('media query', lambda: color('e93d17' if width < 400 else '178167', at=875, y=337))

        key('F6')
        key('F6')
        key('space')
        time.sleep(.25)
        choose_size(1, 1440, 900)
        size_menu()
        choose_size(2, 768, 1024)
        size_menu()
        choose_size(3, 393, 852)
        assert not color('e93d17', at=706, y=338)
        click(px=730, py=359)  # Margin, then center of the fitted page.
        click(px=893, py=359)
        point, = wait('mapped phone click', lambda: [r for r in requests if r.startswith('/point/')])
        _, _, px, py = point.split('/')
        assert abs(int(px) - 196) <= 3 and abs(int(py) - 426) <= 3, point
        size_menu()
        choose_size(4, 360, 800)
        size_menu()
        for _ in range(5):
            key('Tab')
        for index, value in enumerate(('590', '702')):
            if index:
                key('Tab')
            key('Control_L', 'a')
            for digit in value:
                key(digit)
        choose_size(0, 590, 702)
        size_menu()
        key('Return')  # Fit to pane
        wait('original viewport restored', lambda: requests.count(initial) >= 2)
        assert helper() == pid and requests.count('/responsive') == 1
        action('page', denied=True)
        navigate('visual')
        wait('visual fixture', lambda: color('178167'))
        if viewer_path := os.environ.get('RENUX_TEST_TERMINAL_CLIENT'):
            # A build without Chromium can only display images sent over Rex.
            native = win
            viewer = sp.Popen([viewer_path], env=env)
            try:
                win = wait('late client', lambda: window(native))
                win.configure(x=480, y=300, width=1100, height=680, stack_mode=X.Above)
                win.set_input_focus(X.RevertToParent, X.CurrentTime)
                x.sync()
                wait('Kitty frame on attach', lambda: color('178167', y=55))
                rex('block', 'send', '-b', block, 'b')
                wait('live second client repaint', lambda: color('275bab'))
                rex('block', 'send', '-b', block, 'g')
                wait('second client restore', lambda: color('178167'))
                assert helper() == pid and requests.count('/visual') == 1
            finally:
                viewer.terminate()
                viewer.wait(timeout=5)
                win = native
                win.set_input_focus(X.RevertToParent, X.CurrentTime)
                x.sync()
        key('Control_L', 'Shift_L', 'Return')
        wait('desktop Chromium handoff', Path('desktop-urls').exists)
        expected = f'http://127.0.0.1:{httpd.server_port}/visual'
        assert Path('desktop-urls').read_text().strip() == expected
        click(px=982, py=75)
        wait('default browser handoff', Path('default-urls').exists)
        assert Path('default-urls').read_text().strip() == expected
        action('page', denied=True)
        access('observe')
        assert action('page')['mode'] == 'observe'
        action('screenshot', denied=True)
        action('visual', denied=True)
        click()
        wait('fixture request', lambda: '/hit?never-export-url' in requests)
        wait('console counts', lambda: action('console')['entries'])
        wait('request metadata', lambda: action('network')['entries'])
        assert 'never-export' not in str([action('console'), action('network')])
        assert action('performance')['metrics']
        access('control')
        assert action('page')['mode'] == 'control'
        key('Control_L', 'l')
        key('Escape')  # Move focus from the Agent panel to the page.
        assert base64.b64decode(action('screenshot')['data']).startswith(b'\xff\xd8')
        image = action('visual')
        point = dict(revision=image['revision'], x=image['width'] // 2, y=image['height'] // 2)
        # A change of compositor pixels alone invalidates a point, even on the same document.
        key('b')
        wait('changed pixels', lambda: color('275bab'))
        action('click_at', denied=True, **point)
        key('g')
        wait('restored pixels', lambda: color('178167'))
        point['revision'] = action('visual')['revision']
        assert action('click_at', **point)['ok']
        wait('canvas click', lambda: requests.count('/hit?never-export-url') == 2)
        action('click_at', denied=True, **point)
        point['revision'] = action('visual')['revision']
        assert action('scroll_at', **point, dy=250)['ok']
        wait('visual wheel', lambda: '/moved' in requests)
        click(px=1063, py=75)  # DevTools, beside the viewport picker.
        wait('docked DevTools', lambda: not color('178167', y=535))
        action('page', denied=True)
        key('Control_L', 'Shift_L', 'u')
        wait('Kitty with DevTools', lambda: color('178167', y=55) and not color('178167', y=535))
        time.sleep(1)  # Chromium paints the dock before the extension confirms it.
        key('F12')
        wait('Kitty without DevTools', lambda: color('178167', y=535))
        rex('block', 'send', '-b', block, '\x1b[24~')
        wait('terminal F12', lambda: not color('178167', y=535))
        key('Control_L', 'Shift_L', 'u')
        wait('native with DevTools', lambda: not color('178167', y=55))
        time.sleep(1)
        action('page', denied=True)
        click(px=1063, py=75)
        wait('return from DevTools', lambda: color('178167', y=535))
        time.sleep(.5)
        access('control')
        assert action('page')['mode'] == 'control'
        wait('stream available after DevTools', lambda: 'Ctrl+L URL' in rex('capture', '-b', block))
        # A second Rex client can use the same running tab before any local toggle.
        rex('block', 'send', '-b', block, 'k')
        wait('Rex terminal input under GTK', lambda: '/typed' in requests)
        assert not color('178167', y=55)
        key('Control_L', 'Shift_L', 'u')
        wait('Kitty pixels without a dialog', lambda: color('178167', y=55))
        assert action('page')['mode'] == 'control'
        click()
        wait('Kitty click', lambda: requests.count('/hit?never-export-url') == 3)
        key('b')
        wait('live Kitty repaint', lambda: color('275bab', y=55))
        key('Control_L', 'Shift_L', 'u')
        wait('back to GTK', lambda: not color('275bab', y=55) and color('275bab'))
        assert helper() == pid and requests.count('/visual') == 1
        assert action('page')['mode'] == 'control'
        rex('block', 'send', '-b', block, 'g')
        wait('terminal still live in GTK', lambda: color('178167'))
        navigate('popup')
        wait('popup opener', lambda: color('275bab'))
        click()
        wait('popup in a tab', lambda: color('e93d17'))
        action('page', denied=True)
        click()
        wait('postMessage to opener and self-close', lambda: color('178167'))
        # A single Rex binding also wins over Browser's Ctrl+K. Chromium
        # suppresses its chooser in windows smaller than 400 x 300.
        key('Control_L', 'k')
        wait('Rex zoom overrides address shortcut', lambda: color('178167', 450))
        navigate('auth')
        wait('native HTTP challenge', lambda: '/auth' in requests and not color('178167'))
        time.sleep(.3)
        for name in (*'guest', 'Tab', *'demo', 'Return'):
            key(name)
        wait('local HTTP sign-in', lambda: color('e93d17'))
        navigate('upload')
        wait('file input', lambda: color('275bab'))
        rex('block', 'send', '-b', block, 'k')
        wait('reject non-local chooser', lambda: '/cancelled' in requests)
        enter = x.keysym_to_keycode(XK.string_to_keysym('Return'))
        fake_input(x, X.KeyPress, enter)
        x.sync()
        time.sleep(.1)  # Release during the toplevel switch.
        fake_input(x, X.KeyRelease, enter)
        x.sync()
        wait('native picker', lambda: not color('275bab'))
        wait('stream paused for picker', lambda: 'Ctrl+L URL' not in rex('capture', '-b', block))
        action('page', denied=True)
        rex('block', 'send', '-b', block, '\x1b')
        time.sleep(.4)
        assert requests.count('/cancelled') == 1
        key('Escape')
        wait('local cancel', lambda: requests.count('/cancelled') == 2 and color('275bab'))
        wait('stream after cancel', lambda: 'Ctrl+L URL' in rex('capture', '-b', block))
        rex('block', 'send', '-b', block, 'j')
        wait('no stuck Enter after cancel', lambda: '/resumed' in requests)
        upload = root / 'fixture.txt'
        upload.write_text('Synthetic upload')
        click()
        wait('reopen picker', lambda: not color('275bab'))
        time.sleep(.4)
        for c in str(upload):
            if c == '_':
                key('Shift_L', 'minus')
            elif c.isupper():
                key('Shift_L', c.lower())
            else:
                key({'/': 'slash', '.': 'period', '-': 'minus'}.get(c, c))
            time.sleep(.03)
        time.sleep(.3)
        key('Return')
        wait('local file selection', lambda: '/selected' in requests and color('275bab'))
        wait('stream after picker', lambda: 'Ctrl+L URL' in rex('capture', '-b', block))
        action('page', denied=True)
        key('Control_L', 'Shift_L', 'w')
        wait('session closes after file selection without a prompt', lambda: not helper() and not home.exists())
        time.sleep(.3)
        key('Control_L', 'r')
        next_pid, second = profile()
        assert second != home
        os.kill(int(next_pid), 15)
        wait('signal cleanup', lambda: not helper() and not second.exists())
        time.sleep(.3)
        key('Control_L', 'r')
        _, third = profile()
        navigate('recover')
        wait('page before crash', lambda: color('275bab'))
        # Kill the disposable Chromium process, not its helper or the Rex server.
        chrome_pid, = [pid for pid in children(int(helper()))
                       if b'--start-fullscreen' in Path('/proc', pid, 'cmdline').read_bytes().split(b'\0')]
        os.kill(int(chrome_pid), 9)
        wait('crash cleanup', lambda: not helper() and not third.exists())
        time.sleep(.3)
        key('Control_L', 'r')
        _, fourth = profile()
        time.sleep(.4)
        assert requests.count('/recover') == 1
        key('Return')
        wait('open previous address on request', lambda: requests.count('/recover') == 2 and color('275bab'))
        click(px=380, py=117)  # The recovered page is in the zoomed pane.
        key('x')
        wait('edit before pane close', lambda: color('278b31'))
        key('Control_L', 'b')
        key('p')
        wait('pane closes without a prompt and removes its profile', lambda: not helper() and not fourth.exists())
        assert app.poll() is None
        block = rex('block', 'new', '-s', sid, flavor)
        _, last = profile()
        time.sleep(1)
        navigate('one')
        wait('page before quit', lambda: color('275bab'))
        click(px=765, py=117)
        key('x')
        wait('edit before quit', lambda: color('278b31'))
        key('Control_L', 't')
        wait('edited tab in background', lambda: not color('278b31'))
        win.send_event(event.ClientMessage(window=win, client_type=x.intern_atom('WM_PROTOCOLS'),
                                           data=(32, [x.intern_atom('WM_DELETE_WINDOW'), X.CurrentTime, 0, 0, 0])))
        x.sync()
        wait('quit with background edit and clean profile', lambda: app.poll() is not None and not last.exists())
        assert app.returncode == 0
        assert block in {b['block_id'] for b in json.loads(rex('block', 'ls', '-s', sid, '--json'))['blocks']}
        print('Browser: tabs, handoff, clipboard, Agent visual/diagnostics, F12, Kitty, layout, immediate closes and cleanup passed')
    finally:
        httpd.shutdown()
        for proc in (app, server, launcher, daemon):
            if proc and proc.poll() is None:
                proc.terminate()
                proc.wait(timeout=6)
        x.close()
