#!/usr/bin/env python3
"""python3 tests/blocks/web/engine.py — local fixture, no Rex server or desktop."""
import asyncio
import base64
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
import json
import os
from pathlib import Path
import queue
import struct
import sys
import tempfile
import threading


HELPER = Path(__file__).resolve().parents[3] / 'scripts/rex_blocks/web/chromium.py'
events = queue.Queue()


class Page(BaseHTTPRequestHandler):
    def log_message(self, *args):
        pass

    def do_GET(self):
        if self.path == '/slow':
            events.put(self.path)
            self.connection.settimeout(8)
            self.connection.recv(1)  # Wait for EOF without sending headers.
            return
        if self.path.startswith('/event/'):
            events.put(self.path[7:])
            self.send_response(204)
            self.end_headers()
            return
        self.send_response(200)
        self.send_header('Content-Type', 'text/html; charset=utf-8')
        self.end_headers()
        self.wfile.write(b'''<style>body { margin:0; background:#234; color:white }</style>
            <input oninput="report(this.value)" onkeydown="report(event.key)">
            <script>
            // A history traversal can reuse a previous GET response. Each
            // pageshow must reach the fixture even on a cached page.
            function report(value) { fetch('/event/' + value, {cache: 'no-store'}) }
            onpageshow = () => report(location.pathname + innerWidth);
            </script>''')


async def exercise(home, url):
    proc = await asyncio.create_subprocess_exec(
        sys.executable, '-IB', str(HELPER), env=dict(HOME=home, TMPDIR=home, PATH=os.environ['PATH']),
        stdin=asyncio.subprocess.PIPE, stdout=asyncio.subprocess.PIPE, limit=32 * 1024 * 1024)

    def send(op, **params):
        proc.stdin.write(json.dumps(dict(op=op, **params)).encode() + b'\n')

    async def wait(event, **expected):
        async with asyncio.timeout(6):
            while True:
                line = await proc.stdout.readline()
                assert line, 'Unexpected browser shutdown'
                msg = json.loads(line)
                if msg['event'] == 'frame':
                    png = base64.b64decode(msg.pop('data'), validate=True)
                    assert png.startswith(b'\x89PNG\r\n\x1a\n')
                    msg['size'] = struct.unpack('>II', png[16:24])
                if msg['event'] == event and expected.items() <= msg.items():
                    return msg
                assert msg['event'] != 'error', msg

    async def expect(value):
        assert await asyncio.to_thread(events.get, timeout=5) == value

    try:
        send('resize', width=800, height=600)
        await wait('frame', size=(800, 600))
        [profile] = Path(home).glob('renux-chromium-*/profile')
        assert not (profile / 'DevToolsActivePort').exists()
        for bad in ['file:///etc/passwd', 'javascript:alert(1)', 'https://user:pass@example.com']:
            send('navigate', url=bad)
            error = await wait('error')
            assert bad not in error['message']
        send('Runtime.evaluate', expression='alert(1)')
        await wait('error')
        send('resize', width=10**12, height=500)
        await wait('error')
        send('resize', width=600, height=400)
        await wait('frame', size=(600, 400))
        send('navigate', url=url + '/one')
        await expect('/one600')
        for action, buttons in [('mousePressed', 1), ('mouseReleased', 0)]:
            send('mouse', type=action, button='left', buttons=buttons, x=20, y=8, clickCount=1)
        send('text', text='example')
        await expect('example')
        send('key', type='rawKeyDown', key='ArrowLeft', code='ArrowLeft', windowsVirtualKeyCode=37)
        send('key', type='keyUp', key='ArrowLeft', code='ArrowLeft', windowsVirtualKeyCode=37)
        await expect('ArrowLeft')
        send('navigate', url=url + '/two')
        await expect('/two600')
        send('back')
        await expect('/one600')
        send('forward')
        await expect('/two600')
        send('reload')
        await expect('/two600')
        send('navigate', url=url + '/slow')
        await expect('/slow')
    finally:
        proc.stdin.close()
        async with asyncio.timeout(5):
            await proc.stdout.read()
            assert await proc.wait() == 0
        assert not list(Path(home).glob('renux-chromium-*'))


if __name__ == '__main__':
    with ThreadingHTTPServer(('127.0.0.1', 0), Page) as server, tempfile.TemporaryDirectory() as home:
        threading.Thread(target=server.serve_forever, daemon=True).start()
        try:
            asyncio.run(exercise(home, f'http://127.0.0.1:{server.server_port}'))
        finally:
            server.shutdown()
    print('Chromium: private pipe, frames, input, navigation and cleanup passed')
