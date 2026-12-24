"""Run with python3 -B tests/blocks/web/kitty.py. No browser or Rex server needed."""
import asyncio
import base64
import os
from pathlib import Path
import struct
import sys
import tempfile
import termios
from unittest.mock import AsyncMock, Mock, patch
import uuid

root = Path(__file__).resolve().parents[3]
sys.path[:0] = [str(root / 'scripts/rex_blocks'), str(root / 'src/blocks/web')]
import mirror
import plugin
from tabs import Toolbar
from web import actions, runtime, terminal


async def permissions():
    surface = Mock(inspector=AsyncMock(side_effect=TimeoutError), kitty_navigate=AsyncMock(), dialog_done=AsyncMock())
    toolbar = Toolbar(AsyncMock(), Path('.'), 'fixture', surface)
    toolbar.active = 7
    toolbar.send = AsyncMock()
    toolbar.actions.available = True
    toolbar.writer = Mock()
    toolbar.writer.is_closing.return_value = False
    live = asyncio.Event()

    async def stream(block, surface, send, started):
        await started()
        await send(dict(op='reload'))
        live.set()
        await asyncio.Future()

    with patch.object(mirror, 'run', side_effect=stream) as run:
        toolbar.start_sharing()
        toolbar.start_sharing()
        await asyncio.wait_for(live.wait(), 1)
        toolbar.send.assert_awaited_with(dict(op='reload', stream=1, tabId=7))
        assert toolbar.actions.mode == 'private'
        await toolbar.access('control')
        assert toolbar.actions.mode == 'control'
        surface.kitty_navigate.assert_awaited_once()
        toolbar.connected.set()
        commands = asyncio.StreamReader()
        commands.feed_data(b'{"op":"dialog","active":true}\n{"op":"agentAccess","mode":"control","tabId":7}\n')
        commands.feed_eof()
        await toolbar.commands(commands)
        toolbar.start_sharing()
        assert toolbar.actions.mode == 'private' and toolbar.mirroring is None
        surface.dialog_done.assert_not_awaited()
        live.clear()
        commands = asyncio.StreamReader()
        commands.feed_data(b'{"op":"dialog","active":false}\n')
        commands.feed_eof()
        await toolbar.commands(commands)
        await asyncio.wait_for(live.wait(), 1)
        surface.dialog_done.assert_awaited_once()
        assert toolbar.actions.mode == 'private'
        # A missed inspector confirmation is not evidence DevTools closed.
        await toolbar.inspect()
        await toolbar.access('control')
        toolbar.start_sharing()
        assert toolbar.actions.mode == 'private' and toolbar.mirroring is None
        assert run.await_count == 2


async def exercise():
    await permissions()
    bid = 'block:' + str(uuid.uuid4())
    block = plugin.Block(dict(block_id=bid, session_id='test', creator='dev.renux.web', flavor='browser'))
    pane = actions.Actions(AsyncMock())
    owner = asyncio.create_task(pane.serve(bid))
    await pane.ready.wait()
    assert pane.available
    block.start({})
    png = b'\x89PNG\r\n\x1a\n' + bytes(range(256)) * 16
    surface = AsyncMock()
    surface.capture.return_value = png
    send, started = AsyncMock(), AsyncMock()

    async def input_bytes(data):
        reader = asyncio.StreamReader()
        reader.feed_data(struct.pack('>BI', 1, len(data)) + data)
        reader.feed_eof()
        await plugin.input_frames(reader, block.master, True)

    async def until(condition):
        async with asyncio.timeout(3):
            while not condition():
                await asyncio.sleep(.01)

    try:
        await input_bytes(b'private\r\x03')
        path = runtime.endpoint(bid, '.kitty.sock')
        await until(lambda: path.is_socket() and block.pending)
        assert bytes(block.pending) == b'Waiting for the local Renux browser.\r\n'
        assert not termios.tcgetattr(block.master)[3] & termios.ECHO
        # A second process with the correct UID but no ownership cannot activate the PTY.
        probe = await asyncio.create_subprocess_exec(sys.executable, '-IB', '-c',
            'import socket,sys; s=socket.socket(socket.AF_UNIX); s.settimeout(2); '
            's.connect(sys.argv[1]); s.sendall(b"P"); assert not s.recv(1)', path)
        assert await probe.wait() == 0
        assert terminal._ENTER not in block.pending
        task = asyncio.create_task(mirror.run(bid, surface, send, started))
        await until(lambda: b'a=p,i=1' in block.pending)
        started.assert_awaited_once()
        assert base64.b64encode(png)[:4096] in block.pending
        assert b'c=80,r=23' in block.pending
        try:
            await mirror.run(bid, surface, send, started)
        except (RuntimeError, ConnectionError):
            pass
        else:
            raise AssertionError('A second viewer was accepted')
        started.assert_awaited_once()
        await input_bytes(b'A!\x1b[<0;1;1M\x1b[<65;80;23M\x0chttps://example.org/\r\x12')
        await until(lambda: send.await_count == 2)
        assert [call.args for call in surface.key.await_args_list] == [(30, True), (2, True)]
        assert [call.args for call in surface.point.await_args_list] == [(4, 8, 640, 368, 0), (636, 360, 640, 368, 100)]
        assert [call.args[0] for call in send.await_args_list] == [dict(op='navigate', url='https://example.org/'), dict(op='reload')]
        task.cancel()
        await asyncio.gather(task, return_exceptions=True)
        await until(lambda: block.pending.endswith(terminal._LEAVE))
        await input_bytes(b'still private\r')
        assert termios.tcgetattr(block.master)[3] & termios.ICANON
        assert b'still private' not in block.pending
        for event in (['agentAccess', 'control'], ['key', 116], ['point', -1, 1, 80, 24, 0]):
            await mirror._dispatch(event, surface, send)
        assert send.await_count == surface.key.await_count == surface.point.await_count == 2
        task = asyncio.create_task(mirror.run(bid, surface, send, started))
        await until(lambda: started.await_count == 2)
        task.cancel()
        await asyncio.gather(task, return_exceptions=True)
        await until(lambda: block.pending.count(terminal._LEAVE) == 2)
    finally:
        await block.close()
        owner.cancel()
        await asyncio.gather(owner, return_exceptions=True)
    assert not path.exists()


if __name__ == '__main__':
    with tempfile.TemporaryDirectory(prefix='k') as folder, patch.dict(os.environ, XDG_RUNTIME_DIR=folder):
        asyncio.run(exercise())
