#!/usr/bin/env python3
"""python3 tests/blocks/web/kitty.py — disposable PTY and fake driver, no Rex or network."""
import fcntl
import json
import os
from pathlib import Path
import select
import shutil
import socket
import struct
import subprocess
import sys
import tempfile
import termios
import time


scripts = Path(__file__).resolve().parents[3] / 'scripts/rex_blocks'
with tempfile.TemporaryDirectory() as tmp:
    root = Path(tmp)
    web = root / 'web'
    shutil.copytree(scripts / 'web', web)
    events = root / 'events'
    (web / 'chromium.py').write_text('''
import json, sys
with open('events', 'a', buffering=1) as log:
    for line in sys.stdin:
        log.write(line)
        msg = json.loads(line)
        if msg['op'] == 'navigate':
            print(json.dumps(dict(event='state', title='PRIVATE', url='http://private.invalid/')))
            for _ in range(3):
                print(json.dumps(dict(event='frame', data='A' * 4096 + 'abcd')), flush=True)
    log.write('null\\n')
''')
    master, slave = os.openpty()
    before = termios.tcgetattr(slave)

    def resize(cols, rows):
        dims = struct.pack('HHHH', rows, cols, cols * 9, rows * 18)
        fcntl.ioctl(slave, termios.TIOCSWINSZ, dims)

    def read_until(needle, count=1):
        data = bytearray()
        deadline = time.monotonic() + 4
        while data.count(needle) < count:
            assert time.monotonic() < deadline, (needle, data[-200:])
            if select.select([master], [], [], .05)[0]:
                data.extend(os.read(master, 16384))
        assert b'PRIVATE' not in data and b'\x1b]52;' not in data
        return data

    def wait_event(name):
        deadline = time.monotonic() + 3
        while name not in events.read_text():
            assert time.monotonic() < deadline
            time.sleep(.02)

    resize(80, 24)
    block = 'block:00000000-0000-4000-8000-000000000000'
    directory = root / 'renux-browser'
    directory.mkdir()
    directory.chmod(0o755)
    mirror = socket.socket(socket.AF_UNIX)
    mirror.bind(str(directory / (block + '.sock')))
    mirror.listen()
    mirror.settimeout(3)
    env = dict(HOME=tmp, PATH=tmp, XDG_RUNTIME_DIR=tmp, REX_BLOCK=block)
    proc = subprocess.Popen([sys.executable, '-IB', 'web', 'browser.sock'], stdin=slave,
                            stdout=slave, stderr=slave, cwd=tmp, env=env)
    try:
        assert b'Kitty graphics' in read_until(b'URL > ')
        os.write(master, b'v\r')
        assert b'No local Chromium' in read_until(b'URL > ')
        assert not events.exists()
        os.write(master, b'k\r')
        assert b'\x1b[?1006h' in read_until(b'URL (HTTP/S)')
        os.write(master, b'file:///bad\r')
        read_until(b'Invalid URL')
        url = 'http://first.invalid/'
        os.write(master, b'\x0c' + url.encode() + b'\r')
        frames = read_until(b'\x1b[?2026l', 3)
        for frame, image in zip(frames.split(b'\x1b[?2026l'), (1, 2, 1)):
            assert (f'\x1b_Ga=t,t=d,f=100,i={image},q=2,m=1;'.encode() + b'A' * 4096 +
                    b'\x1b\\\x1b_Gq=2,m=0;abcd\x1b\\\x1b[?2026h\x1b[H' +
                    f'\x1b_Ga=p,i={image},p=1,C=1,c=80,r=23,q=2;\x1b\\'.encode() +
                    f'\x1b_Ga=d,d=I,i={3 - image},q=2;\x1b\\'.encode()) in frame
        os.write(master, b'\x1b[1;3Chi\x1b[<0;2;')
        time.sleep(.03)
        os.write(master, b'3M\x1b[<0;2;3m\x1b[<65;2;3M\x1b[D\r\x12')
        wait_event('reload')
        resize(90, 30)
        wait_event('810')
        os.write(master, b'\x11')
        result = read_until(b'URL > ')
        assert b'\x1b[?1006l' in result and b'\x1b[?1049l' in result
        assert b'\x1b[?2026l' in result
        for image in (1, 2):
            assert f'\x1b_Ga=d,d=I,i={image},q=2;\x1b\\'.encode() in result
        assert termios.tcgetattr(slave) == before
        sent = [json.loads(line) for line in events.read_text().splitlines()]
        assert sent[:4] == [dict(op='resize', width=720, height=414), dict(op='navigate', url=url),
                            dict(op='forward'), dict(op='text', text='hi')]
        assert [event['type'] for event in sent[4:11]] == [
            'mousePressed', 'mouseReleased', 'mouseWheel', 'keyDown', 'keyUp', 'keyDown', 'keyUp']
        assert sent[4]['x'] == 13.5 and sent[4]['y'] == 45 and sent[6]['deltaY'] > 0
        assert sent[7]['key'] == 'ArrowLeft' and sent[9]['key'] == 'Enter'
        assert sent[11:] == [dict(op='reload'), dict(op='resize', width=810, height=522), None]

        directory.chmod(0o700)
        os.write(master, b's ' + url.encode() + b'\r')
        read_until(b'URL > ')
        for key in (b'v', b'k'):
            os.write(master, key + b'\r')
            with mirror.accept()[0] as peer:
                peer.settimeout(3)
                read_until(b'Ctrl+L')
                os.write(master, b'\x12')
                with peer.makefile('rb') as stream:
                    assert json.loads(stream.readline()) == dict(op='resize', width=810, height=522)
                    assert json.loads(stream.readline()) == dict(op='reload')  # No initial navigation.
                if key == b'v':
                    peer.sendall(json.dumps(dict(event='frame', data='bad\x1b]52;c;AAAA\a')).encode() + b'\n')
            assert b'\x1b[?1049l' in read_until(b'URL > ')
            assert termios.tcgetattr(slave) == before
        os.write(master, b'q\r')
        assert proc.wait(timeout=3) == 0
    finally:
        mirror.close()
        if proc.poll() is None:
            proc.kill()
            proc.wait()
        os.close(master)
        os.close(slave)
print('Kitty: address entry, PNG chunks, input, resize, local mirror and cleanup passed')
