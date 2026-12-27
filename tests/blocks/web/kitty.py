"""Run with python3 -B tests/blocks/web/kitty.py. No browser or Rex server needed."""
import asyncio
import base64
import json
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


URL = 'https://example.org/é?q=first&next=last#fragment'


async def permissions():
    surface = Mock(inspector=AsyncMock(side_effect=TimeoutError), kitty_navigate=AsyncMock(), dialog_done=AsyncMock())
    toolbar = Toolbar(AsyncMock(), Path('.'), 'fixture', surface)
    toolbar.actions.ready.set()
    toolbar.send = AsyncMock()
    toolbar.actions.available = True
    toolbar.writer = Mock()
    toolbar.writer.is_closing.return_value = False
    live = asyncio.Event()

    async def stream(block, surface, send, started, *, initial):
        await started(URL)
        await send(dict(op='reload'))
        live.set()
        await asyncio.Future()

    with patch.object(mirror, 'run', side_effect=stream) as run:
        await toolbar.handle(dict(event='state', active=7, blank=True))
        toolbar.start_sharing()
        await asyncio.wait_for(live.wait(), 1)
        toolbar.send.assert_any_await(dict(op='navigate', url=URL, tabId=7))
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
        # A missing DevTools confirmation locks out the Agent, not the terminal.
        await toolbar.access('control')
        session = toolbar.mirroring
        await run.call_args.args[2](dict(op='inspector'))
        surface.inspector.assert_awaited_once()
        await toolbar.access('control')
        assert toolbar.actions.mode == 'private' and toolbar.mirroring is session
        for active in (True, False):
            await toolbar.handle(dict(event='inspector', active=active))
            assert toolbar.actions.mode == 'private' and toolbar.mirroring is session
        assert run.await_count == 2
        await toolbar.stop_sharing()
        assert sum(c.args[0]['op'] == 'navigate' for c in toolbar.send.await_args_list) == 1

        # The PTY can appear after the user has navigated or restarted a crashed browser.
        for retry in (False, True):
            toolbar = Toolbar(AsyncMock(), Path('.'), 'fixture', surface, retry=retry)
            toolbar.actions.available = True
            toolbar.active = 8
            toolbar.send = AsyncMock()
            toolbar.writer = Mock()
            toolbar.connected.set()
            if not retry:
                commands = asyncio.StreamReader()
                commands.feed_data(b'{"op":"navigate","url":"https://example.org/other"}\n')
                commands.feed_eof()
                await toolbar.commands(commands)
                toolbar.send.assert_awaited_once_with(dict(op='navigate', url='https://example.org/other'))
                toolbar.send.reset_mock()
            live.clear()
            toolbar.start_sharing()
            await asyncio.wait_for(live.wait(), 1)
            await toolbar.stop_sharing()
            assert not run.await_args.kwargs['initial']
            assert not any(c.args[0]['op'] == 'navigate' for c in toolbar.send.await_args_list)


async def legacy_terminal():
    bid = 'block:' + str(uuid.uuid4())
    greetings = []

    async def accept(reader, writer):
        try:
            greetings.append(await reader.readexactly(1))
            if greetings[-1] == b'P':
                writer.write(b'["frame",640,480]\n')
                await reader.readexactly(12)
        finally:
            writer.close()

    surface = AsyncMock()
    surface.capture.return_value = b'\x89PNG\r\n\x1a\n'
    started = AsyncMock()
    async with await asyncio.start_unix_server(accept, runtime.endpoint(bid, '.kitty.sock')):
        await asyncio.wait_for(mirror.run(bid, surface, AsyncMock(), started), 3)
    assert greetings == [b'U', b'P']
    started.assert_awaited_once_with(None)


async def exercise(legacy):
    bid = 'block:' + str(uuid.uuid4())
    msg = dict(block_id=bid, session_id='test', creator='dev.renux.web', flavor='browser')
    assert plugin.properties(plugin.browser)['url']['maxLength'] == 4096
    for url in (None, 123, '', 'file:///tmp', 'javascript:alert(1)', 'https://private@host/',
                'example.org', 'http://host:99999/', 'http://a/\n', 'https://host/' + 'é' * 2048):
        try:
            plugin.Block(dict(msg, options={'url': url}))
        except ValueError as exc:
            assert 'private' not in str(exc)
        else:
            raise AssertionError('Invalid initial URL accepted')
    block = plugin.Block(dict(msg, options={'url': URL}))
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
        assert block.initial_url is None
        for field in ('cmdline', 'environ'):
            assert URL.encode() not in Path('/proc', str(block.proc.pid), field).read_bytes()
        # A second process with the correct UID but no ownership cannot activate the PTY.
        probe = await asyncio.create_subprocess_exec(sys.executable, '-IB', '-c',
            'import socket,sys; s=socket.socket(socket.AF_UNIX); s.settimeout(2); '
            's.connect(sys.argv[1]); s.sendall(b"P"); assert not s.recv(1)', path)
        assert await probe.wait() == 0
        assert terminal._ENTER not in block.pending
        if legacy:
            # An old owner gets a frame immediately. Later owners must not get its URL.
            reader, writer = await asyncio.open_unix_connection(path)
            writer.write(b'P')
            assert json.loads(await asyncio.wait_for(reader.readline(), 2))[0] == 'frame'
            writer.close()
            await until(lambda: block.pending.endswith(terminal._LEAVE))
            block.pending.clear()
        task = asyncio.create_task(mirror.run(bid, surface, send, started))
        await until(lambda: b'a=p,i=1' in block.pending)
        started.assert_awaited_once_with(None if legacy else URL)
        assert pane.mode == 'private'
        for mode in ('private', 'observe'):
            pane.access(mode)
            try:
                await block.call(dict(method='open', args={'url': URL}), {})
            except RuntimeError as exc:
                assert ('Private' if mode == 'private' else 'Control') in str(exc)
            else:
                raise AssertionError('Opened without Control')
        pane.forward.assert_not_awaited()
        pane.access('private')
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
        await input_bytes(b'\x1b[24~')
        await until(lambda: send.await_count == 3)
        send.assert_awaited_with(dict(op='inspector'))
        task.cancel()
        await asyncio.gather(task, return_exceptions=True)
        await until(lambda: block.pending.endswith(terminal._LEAVE))
        await input_bytes(b'still private\r')
        assert termios.tcgetattr(block.master)[3] & termios.ICANON
        assert b'still private' not in block.pending
        for event in (['agentAccess', 'control'], ['key', 116], ['point', -1, 1, 80, 24, 0]):
            await mirror._dispatch(event, surface, send)
        assert send.await_count == 3 and surface.key.await_count == surface.point.await_count == 2
        task = asyncio.create_task(mirror.run(bid, surface, send, started))
        await until(lambda: started.await_count == 2)
        started.assert_awaited_with(None)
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
        asyncio.run(permissions())
        asyncio.run(legacy_terminal())
        asyncio.run(exercise(legacy=False))
        asyncio.run(exercise(legacy=True))
