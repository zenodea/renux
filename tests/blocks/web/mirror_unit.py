#!/usr/bin/env python3
"""Exercise the local mirror socket with a fake browser and a private runtime."""
import asyncio
import json
import os
from pathlib import Path
import socket
import sys
import tempfile
from unittest.mock import patch

sys.path.insert(0, str(Path(__file__).resolve().parents[3] / 'src/blocks/web'))
sys.path.insert(0, str(Path(__file__).resolve().parents[3] / 'scripts/rex_blocks'))
import mirror


BLOCK = 'block:12345678-1234-4321-abcd-123456789abc'
SIZE = dict(op='resize', width=640, height=300)


class Browser:
    page = 'disposable'

    def __init__(self):
        self.events = asyncio.Queue()

    async def emit(self, event):
        self.events.put_nowait(event)

    def send(self, method, page, **params):
        assert page == self.page
        self.events.put_nowait((method, params))

    async def call(self, method, page, **params):
        self.send(method, page, **params)
        return dict(cssVisualViewport=dict(clientWidth=1280, clientHeight=900))

    async def command(self, cmd):
        self.events.put_nowait(cmd)


async def exercise(root):
    browser = Browser()
    event = browser.events.get
    valid = 'https://example.org/'
    path = root / 'renux-browser' / (BLOCK + '.sock')

    def send(**cmd):
        writer.write(json.dumps(cmd).encode() + b'\n')

    with patch.dict(os.environ, RENUX_BROWSER_BLOCK='../../tmp/x'):
        assert mirror._path() is None
    path.parent.mkdir(mode=0o755)
    assert mirror._path() is None
    path.parent.chmod(0o700)
    with socket.socket(socket.AF_UNIX) as orphan:
        orphan.bind(str(path))
    async with mirror.serve(browser):
        assert path.is_socket() and path.stat().st_mode & 0o777 == 0o600
        ino = path.stat().st_ino
        async with mirror.serve(Browser()):
            assert path.stat().st_ino == ino
        reader, writer = await asyncio.open_unix_connection(path)
        assert await event() == dict(event='mirror', active=True)
        other, rejected = await asyncio.open_unix_connection(path)
        assert await other.read() == b''
        rejected.close()
        assert browser.events.empty()
        send(**SIZE)
        assert await event() == ('Page.startScreencast', dict(format='png', maxWidth=640, maxHeight=300))
        mirror.frame(browser, dict(data='iVBORw0KGgo=', sessionId=4))
        assert json.loads(await reader.readline()) == dict(event='frame', data='iVBORw0KGgo=')
        assert await event() == ('Page.screencastFrameAck', dict(sessionId=4))
        send(**SIZE)
        send(op='mouse', x=12, y=23, type='mouseWheel', deltaX=0, deltaY=100)
        assert await event() == ('Page.getLayoutMetrics', {})
        assert await event() == ('Input.dispatchMouseEvent', dict(x=24, y=69, type='mouseWheel', deltaX=0, deltaY=100))
        key = dict(type='keyDown', key='A', code='KeyA', windowsVirtualKeyCode=65, modifiers=8, text='A')
        send(op='key', **key)
        assert await event() == ('Input.dispatchKeyEvent', key)
        send(op='text', text='text')
        assert await event() == ('Input.insertText', dict(text='text'))
        send(op='navigate', url='file:///tmp/no')
        assert json.loads(await reader.readline())['event'] == 'error'
        send(op='navigate', url=valid)
        assert await event() == dict(op='navigate', url=valid)
        send(op='resize', width=800, height=600)
        assert await event() == ('Page.stopScreencast', {})
        assert await event() == ('Page.startScreencast', dict(format='png', maxWidth=800, maxHeight=600))
        # A blocked terminal drains at most one additional queued frame.
        mirror.frame(browser, dict(data='A' * 1048576, sessionId=5))
        await asyncio.sleep(0)
        mirror.frame(browser, dict(data='B', sessionId=6))
        mirror.frame(browser, dict(data='C', sessionId=7))
        assert await event() == ('Page.screencastFrameAck', dict(sessionId=7))
        send(op='reload')
        assert await event() == dict(op='reload')
        writer.close()
        assert await event() == ('Page.stopScreencast', {})
        assert await event() == dict(event='mirror', active=False)

        for invalid in [dict(op='back', method='Runtime.evaluate'),
                        dict(op='inspector'), dict(op='resize', width=True, height=1),
                        dict(op='key', **key, commands=['paste']), dict(op='text', text='a' * 65536),
                        dict(op='mouse', x=float('nan'), y=1, type='mouseWheel', deltaX=0, deltaY=1)]:
            reader, writer = await asyncio.open_unix_connection(path)
            assert await event() == dict(event='mirror', active=True)
            send(**SIZE)
            assert (await event())[0] == 'Page.startScreencast'
            send(**invalid)
            assert await event() == ('Page.stopScreencast', {})
            assert await event() == dict(event='mirror', active=False)
            writer.close()
    assert not path.exists()
    async with mirror.serve(browser):
        path.unlink()
        path.touch()
    assert path.is_file()


async def main():
    with tempfile.TemporaryDirectory(dir='/tmp') as tmp, patch.dict(
            os.environ, RENUX_BROWSER_BLOCK=BLOCK, XDG_RUNTIME_DIR=tmp):
        async with asyncio.timeout(5):
            await exercise(Path(tmp))


if __name__ == '__main__':
    asyncio.run(main())
