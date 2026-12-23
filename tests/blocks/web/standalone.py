#!/usr/bin/env python3
"""python3 tests/blocks/web/standalone.py — real PTY and headless Chromium, loopback only."""
import base64
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
import os
from pathlib import Path
import re
import select
import struct
import subprocess
import sys
import tempfile
import termios
import threading
import time
import zlib


class Page(BaseHTTPRequestHandler):
    def do_GET(self):
        self.send_response(200)
        self.send_header('Content-Type', 'text/html')
        self.end_headers()
        self.wfile.write(b'''<!doctype html>
<body style="height:300vh"><input style="width:200px;height:60px">
<script>
const paint = color => document.body.style.background = color;
paint(location.pathname === '/first' ? '#112233' : '#334455');
document.querySelector('input').oninput = e => {
    if (e.target.value === 'hello') paint('#556677');
};
addEventListener('scroll', () => { if (scrollY > 0) paint('#778899'); });
addEventListener('resize', () => { if (innerWidth === 720) paint('#99aabb'); });
</script>''')

    def log_message(self, *args):
        pass


def first_pixel(png):
    assert png.startswith(b'\x89PNG\r\n\x1a\n') and png[24:26] in (b'\x08\x02', b'\x08\x06')
    # At the top left every PNG filter has a zero predictor, so RGB is literal.
    offset = 8
    decoder = zlib.decompressobj()
    row = bytearray()
    while offset < len(png):
        length, kind = struct.unpack_from('>I4s', png, offset)
        if kind == b'IDAT':
            row.extend(decoder.decompress(png[offset + 8:offset + 8 + length], 4))
            if len(row) >= 4:
                return struct.unpack_from('>II', png, 16), row[1:4].hex()
        offset += 12 + length
    raise AssertionError('Missing PNG image data')


web = Path(__file__).resolve().parents[3] / 'scripts/rex_blocks/web'
with tempfile.TemporaryDirectory() as tmp, ThreadingHTTPServer(('127.0.0.1', 0), Page) as server:
    url = f'http://127.0.0.1:{server.server_port}'.encode()
    master, slave = os.openpty()
    before = termios.tcgetattr(slave)
    termios.tcsetwinsize(slave, (24, 80))
    pending = bytearray()

    def until(marker, deadline=None):
        if deadline is None:
            deadline = time.monotonic() + 10
        while marker not in pending:
            assert time.monotonic() < deadline, (marker, pending[-200:])
            if select.select([master], [], [], .1)[0]:
                pending.extend(os.read(master, 65536))
        end = pending.index(marker) + len(marker)
        result = pending[:end]
        del pending[:end]
        return result

    def expect(color, size=(640, 368)):
        deadline = time.monotonic() + 10
        seen = []
        try:
            while time.monotonic() < deadline:
                image = bytearray()
                while True:
                    until(b'\x1b_G', deadline)
                    header, payload = until(b'\x1b\\', deadline)[:-2].split(b';', 1)
                    if not image:
                        assert b'a=t,t=d,f=100,' in header, header
                    image.extend(payload)
                    if header.endswith(b'm=0'):
                        swap = until(b'\x1b[?2026l', deadline)
                        assert swap.index(b'a=p,') < swap.index(b'a=d,')
                        break
                    assert header.endswith(b'm=1'), header
                frame = first_pixel(base64.b64decode(image, validate=True))
                if frame == (size, color):
                    return
                seen.append(frame)
        except AssertionError as error:
            raise AssertionError((size, color, seen[-5:])) from error
        raise AssertionError((size, color, seen[-5:]))

    env = dict(HOME=tmp, TMPDIR=tmp, XDG_RUNTIME_DIR=tmp, PATH=os.environ['PATH'])
    proc = subprocess.Popen([sys.executable, '-IB', web, 'browser.sock'], cwd=tmp, env=env,
                            stdin=slave, stdout=slave, stderr=slave)
    worker = threading.Thread(target=server.serve_forever)
    worker.start()
    try:
        until(b'URL > ')
        os.write(master, url + b'/first\r')
        expect('112233')
        os.write(master, b'\x0c')
        until(b'URL (HTTP/S) > ')
        os.write(master, url + b'/second\r')
        expect('334455')
        os.write(master, b'\x1b[<0;5;2M\x1b[<0;5;2mhello')
        expect('556677')
        os.write(master, b'\x1b[<65;20;10M')
        expect('778899')
        termios.tcsetwinsize(slave, (30, 90))
        expect('99aabb', (720, 464))
        os.write(master, b'\x11')
        assert b'\x1b[?1049l' in until(b'URL > ')
        assert termios.tcgetattr(slave) == before
        assert not list(Path(tmp).glob('renux-chromium-*'))
        os.write(master, b'q\r')
        assert proc.wait(timeout=5) == 0
    finally:
        if proc.poll() is None:
            os.write(master, b'\x11')
            try:
                until(b'URL > ', time.monotonic() + 5)
            except AssertionError:
                pass
            os.write(master, b'q\r')
            try:
                proc.wait(timeout=4)
            except subprocess.TimeoutExpired:
                proc.kill()
                proc.wait()
        os.close(master)
        os.close(slave)
        server.shutdown()
        worker.join()
print('Standalone Chromium: PTY navigation, PNGs, JS input, wheel, resize and shutdown passed')
