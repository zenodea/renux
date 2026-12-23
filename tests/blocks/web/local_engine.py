#!/usr/bin/env python3
"""Real Chromium on a private virtual output. Requires kwin_wayland and dbus-run-session."""
import asyncio
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
import json
import os
from pathlib import Path
import runpy
import signal
import subprocess
import sys
import tempfile
import threading


HELPER = Path(__file__).resolve().parents[3] / 'src/blocks/web/child.py'


class Page(BaseHTTPRequestHandler):
    def log_message(self, *args):
        pass

    def do_GET(self):
        if self.path.startswith('/slow'):
            self.connection.settimeout(8)
            self.connection.recv(1)  # Stop must work while waiting for response headers.
            return
        self.send_response(200)
        if self.path == '/download':
            self.send_header('Content-Disposition', 'attachment; filename=fixture.txt')
            self.end_headers()
            self.wfile.write(b'fixture')
            return
        self.send_header('Content-Type', 'text/html; charset=utf-8')
        self.end_headers()
        self.wfile.write(b'''<p>Find me</p>
            <script>
            window.find = () => { throw Error('must be isolated') };
            alert('dismiss me');
            document.title = matchMedia('(display-mode: standalone)').matches ? 'app' : 'tab';
            document.onselectionchange = () => { if (getSelection().toString())
                document.title = 'selected ' + getSelection().toString() };
            </script>''')


async def inspector_failure():
    ns = runpy.run_path(str(HELPER))
    browser = ns['Browser'](None, None)

    async def unsupported(*args, **kwargs):
        raise ns['CommandError']

    browser.call = unsupported
    browser.previous = {'inspector': False}
    try:
        await browser.command({'op': 'inspector'})
    except ns['CommandError']:
        assert browser.changed.is_set() and browser.previous is None and browser.tools is None
    else:
        raise AssertionError('Expected an unsupported inspector error')


async def exercise(display, url, env):
    proc = await asyncio.create_subprocess_exec(
        sys.executable, '-IB', str(HELPER), str(display), env=env,
        stdin=asyncio.subprocess.PIPE, stdout=asyncio.subprocess.PIPE)

    def send(op, **params):
        proc.stdin.write(json.dumps(dict(op=op, **params)).encode() + b'\n')

    async def wait(event='state', **expected):
        async with asyncio.timeout(7):
            while True:
                line = await proc.stdout.readline()
                assert line, 'Unexpected browser shutdown'
                msg = json.loads(line)
                assert msg['event'] in ('state', 'error', 'find', 'download'), msg['event']
                if msg['event'] == event and expected.items() <= msg.items():
                    return msg
                assert msg['event'] != 'error', msg

    home = None
    try:
        await wait(url='', back=False, forward=False, loading=False, inspector=False)
        children = Path(f'/proc/{proc.pid}/task/{proc.pid}/children')
        for pid in children.read_text().split():
            args = Path(f'/proc/{pid}/cmdline').read_bytes().split(b'\0')
            if b'--remote-debugging-pipe' in args:
                assert b'--no-sandbox' not in args
                assert not any(a.startswith(b'--remote-debugging-port') for a in args)
                profile = Path(next(a for a in args if a.startswith(b'--user-data-dir=')).split(b'=', 1)[1].decode())
                home = profile.parent
                assert home.stat().st_mode & 0o777 == 0o700
                assert not (profile / 'DevToolsActivePort').exists()
                break
        assert home
        for bad in ['file:///etc/passwd', 'javascript:alert(1)', 'https://user:pass@example.com']:
            send('navigate', url=bad)
            assert bad not in (await wait('error'))['message']
        send('Runtime.evaluate', expression='alert(1)')
        await wait('error')
        send('navigate', url=url + '/slow-first')
        await wait(blank=True, loading=True)
        send('stop')
        await wait(loading=False)
        send('navigate', url=url + '/one')
        await wait(url=url + '/one', title='app', loading=False)
        send('find', text='Find me', backward=False, next=False)
        await wait(title='selected Find me')
        send('find', text='')
        send('reload')
        await wait(title='app', loading=False)
        send('navigate', url=url + '/two')
        await wait(url=url + '/two', title='app', back=True, loading=False)
        send('back')
        await wait(url=url + '/one', forward=True, loading=False)
        send('forward')
        await wait(url=url + '/two', forward=False, loading=False)
        send('inspector')
        await wait(inspector=True)
        send('inspector')
        await wait(inspector=False)
        send('navigate', url=url + '/slow')
        await wait(loading=True)
        send('stop')
        await wait(loading=False)
        send('navigate', url=url + '/download')
        message = await wait('download', state='ready', name='fixture.txt')
        dest = Path(env['HOME']) / 'Downloads/fixture.txt'
        assert not dest.exists()
        send('saveDownload', guid=message['guid'])
        await wait('download', state='saved')
        assert dest.read_bytes() == b'fixture'
        send('navigate', url=url + '/slow-again')
        await wait(loading=True)
    finally:
        proc.stdin.close()
        async with asyncio.timeout(5):
            await proc.stdout.read()
            assert await proc.wait() == 0
        assert not home or not home.exists()


async def run(home, url):
    await inspector_failure()
    env = dict(HOME=home, XDG_RUNTIME_DIR=home, PATH=os.environ['PATH'], LIBGL_ALWAYS_SOFTWARE='1')
    display = Path(home) / 'private'
    with subprocess.Popen(['dbus-run-session', '--', 'kwin_wayland', '--virtual', '--no-lockscreen',
                           '--no-global-shortcuts', '--no-kactivities', '-s', display.name],
                          env=env, start_new_session=True) as compositor:
        try:
            async with asyncio.timeout(5):
                while not display.is_socket():
                    assert compositor.poll() is None, 'KWin failed to start'
                    await asyncio.sleep(.05)
            await exercise(display, url, env)
        finally:
            if compositor.poll() is None:
                os.killpg(compositor.pid, signal.SIGTERM)


if __name__ == '__main__':
    with ThreadingHTTPServer(('127.0.0.1', 0), Page) as server, tempfile.TemporaryDirectory() as home:
        threading.Thread(target=server.serve_forever, daemon=True).start()
        try:
            asyncio.run(run(home, f'http://127.0.0.1:{server.server_port}'))
        finally:
            server.shutdown()
    print('Wayland Chromium: app mode, navigation, isolated find, inspector and cleanup passed')
