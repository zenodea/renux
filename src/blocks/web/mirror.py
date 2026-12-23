"""Optional, single-terminal view of the disposable local browser page."""
import asyncio
from contextlib import asynccontextmanager, ExitStack, suppress
import json
import os
import socket
import struct

from web import valid_url
from web.runtime import bind, endpoint


_KEYS = dict(Backspace=8, Tab=9, Enter=13, Escape=27, PageUp=33, PageDown=34,
             End=35, Home=36, ArrowLeft=37, ArrowUp=38, ArrowRight=39, ArrowDown=40, Delete=46)


def _key(cmd):
    key = cmd['key']
    if key in _KEYS:
        vk, code, text = _KEYS[key], key, '\r' if key == 'Enter' else ''
    elif len(key) == 1 and key.isascii() and key.isprintable():
        vk, text = ord(key.upper()) if key.isalnum() or key == ' ' else 0, key
        code = ('Key' + key.upper() if key.isalpha() else 'Digit' + key if key.isdigit()
                else 'Space' if key == ' ' else '')
    else:
        raise ValueError
    mods = cmd['modifiers']
    if type(mods) is not int or mods not in (0, 8) or type(cmd['windowsVirtualKeyCode']) is not int:
        raise ValueError
    fields = dict(key=key, code=code, windowsVirtualKeyCode=vk, modifiers=mods)
    if cmd not in (dict(fields, type='keyDown', text=text), dict(fields, type='keyUp')):
        raise ValueError


def _mouse(cmd, width, height):
    for name, limit in [('x', width), ('y', height)]:
        if type(cmd[name]) not in (int, float) or not 0 <= cmd[name] < limit:
            raise ValueError
    if cmd['type'] == 'mouseWheel':
        if cmd.keys() != {'type', 'x', 'y', 'deltaX', 'deltaY'} or not all(
                type(cmd[k]) is int and -1000 <= cmd[k] <= 1000 for k in ('deltaX', 'deltaY')):
            raise ValueError
    elif cmd['type'] in ('mousePressed', 'mouseReleased', 'mouseMoved'):
        mask = {'left': 1, 'middle': 4, 'right': 2, 'none': 0}[cmd['button']]
        if (cmd.keys() != {'type', 'x', 'y', 'button', 'buttons', 'clickCount'}
                or type(cmd['clickCount']) is not int or cmd['clickCount'] != 1
                or type(cmd['buttons']) is not int
                or cmd['buttons'] != (0 if cmd['type'] == 'mouseReleased' else mask)):
            raise ValueError
    else:
        raise ValueError


async def _commands(browser, reader, writer, queue):
    size = None
    while True:
        async with asyncio.timeout(None if size else 5):
            line = await reader.readline()
        if not line:
            return
        cmd = json.loads(line)
        if not isinstance(cmd, dict):
            raise ValueError
        op = cmd.pop('op')
        if op == 'resize' and cmd.keys() == {'width', 'height'}:
            w, h = cmd['width'], cmd['height']
            if type(w) is not int or type(h) is not int or not (1 <= w <= 1920 and 1 <= h <= 1080):
                raise ValueError
            if size == (w, h):
                continue
            if size:
                await browser.call('Page.stopScreencast', browser.page)
            size = w, h
            browser.mirror_frames = queue
            await browser.call('Page.startScreencast', browser.page, format='png', maxWidth=w, maxHeight=h)
        elif not size:
            raise ValueError
        elif op in ('back', 'forward', 'reload') and not cmd:
            await browser.command(dict(op=op))
        elif op == 'navigate' and cmd.keys() == {'url'} and isinstance(cmd['url'], str):
            if valid_url(cmd['url']):
                await browser.command(dict(op=op, url=cmd['url']))
            else:
                writer.write(b'{"event":"error","message":"Enter an HTTP or HTTPS URL."}\n')
                async with asyncio.timeout(3):
                    await writer.drain()
        elif op == 'text' and cmd.keys() == {'text'} and isinstance(cmd['text'], str):
            if not 0 < len(cmd['text'].encode()) <= 16384 or '\0' in cmd['text']:
                raise ValueError
            await browser.call('Input.insertText', browser.page, **cmd)
        elif op == 'key':
            _key(cmd)
            await browser.call('Input.dispatchKeyEvent', browser.page, **cmd)
        elif op == 'mouse':
            _mouse(cmd, *size)
            metrics = await browser.call('Page.getLayoutMetrics', browser.page)
            view = metrics['cssVisualViewport']
            cmd['x'] *= view['clientWidth'] / size[0]
            cmd['y'] *= view['clientHeight'] / size[1]
            await browser.call('Input.dispatchMouseEvent', browser.page, **cmd)
        else:
            raise ValueError


def frame(browser, params):
    # Never wait on a terminal in the shared Chromium receive loop.
    queue = getattr(browser, 'mirror_frames', None)
    if queue is not None and not queue.full():
        queue.put_nowait(params)
    else:
        browser.send('Page.screencastFrameAck', browser.page, sessionId=params['sessionId'])


async def _frames(browser, writer, queue):
    while True:
        params = await queue.get()
        writer.write(json.dumps(dict(event='frame', data=params['data'])).encode() + b'\n')
        async with asyncio.timeout(3):
            await writer.drain()
        browser.send('Page.screencastFrameAck', browser.page, sessionId=params['sessionId'])


async def _session(browser, reader, writer):
    tasks = []
    queue = asyncio.Queue(maxsize=1)
    browser.mirror_frames = None
    try:
        browser.mirrored = True
        actions = getattr(browser, 'actions', None)
        if actions:
            await actions.access('private')
        await browser.emit(dict(event='mirror', active=True))
        tasks = [asyncio.create_task(coro) for coro in
                 (_commands(browser, reader, writer, queue), _frames(browser, writer, queue))]
        await asyncio.wait(tasks, return_when=asyncio.FIRST_COMPLETED)
    finally:
        writer.transport.abort()
        for task in tasks:
            task.cancel()
        await asyncio.gather(*tasks, return_exceptions=True)
        if browser.mirror_frames is not None:
            browser.mirror_frames = None
            with suppress(OSError):
                browser.send('Page.stopScreencast', browser.page)
        browser.mirrored = False
        with suppress(OSError):
            await browser.emit(dict(event='mirror', active=False))


def _path():
    return endpoint(os.getenv('RENUX_BROWSER_BLOCK', ''), '.sock')


def switch(action):
    path = _path()
    if not path:
        return False
    with socket.socket(socket.AF_UNIX, socket.SOCK_DGRAM) as sock:
        sock.setblocking(False)
        try:
            sock.sendto(action, str(path.with_suffix('.tty')))
            return True
        except OSError:
            return False


@asynccontextmanager
async def serve(browser):
    client = None
    server = None

    def accept(reader, writer):
        nonlocal client
        sock = writer.get_extra_info('socket')
        _, uid, _ = struct.unpack('iII', sock.getsockopt(socket.SOL_SOCKET, socket.SO_PEERCRED, 12))
        if not server or uid != os.getuid() or (client and not client.done()):
            writer.transport.abort()
            return
        client = asyncio.create_task(_session(browser, reader, writer))

    # Passing a path to start_unix_server would unlink even an active socket.
    with ExitStack() as stack:
        try:
            if path := _path():
                sock = bind(path, stack)
                server = await asyncio.start_unix_server(accept, sock=sock, limit=65536)
        except OSError:
            stack.close()  # An unavailable mirror must not prevent local browsing.
        try:
            yield server is not None
        finally:
            if server:
                server.close()
                server = None
            if client:
                client.cancel()
                await asyncio.gather(client, return_exceptions=True)
