"""Display the owner's Chromium surface in this block's PTY only while connected."""
import asyncio
import base64
from contextlib import ExitStack
import fcntl
import json
import os
import re
import socket
import struct
import termios
import tty

from . import actions, runtime

_ENTER = b'\033[?1049h\033[?25l\033[?1000h\033[?1006h\033[?2004h'
_LEAVE = (b'\033\\\033_Ga=d,d=I,i=1,q=2;\033\\\033_Ga=d,d=I,i=2,q=2;\033\\'
          b'\033[?2026l\033[?2004l\033[?1006l\033[?1000l\033[?25h\033[?1049l')
_HINT = 'Ctrl+L URL   Alt+Left/Right history   Ctrl+R reload   F12 DevTools'
_COMMANDS = {'\x1b[24~': 'inspector', '\x12': 'reload', '\x1b[1;3D': 'back', '\x1b[1;3C': 'forward'}
_CSI = re.compile(r'\x1b\[[0-?]*[ -/]*[@-~]')
_MOUSE = re.compile(r'\x1b\[<(0|64|65);([0-9]{1,5});([0-9]{1,5})M')


def _size():
    rows, cols, width, height = struct.unpack('HHHH', fcntl.ioctl(0, termios.TIOCGWINSZ, bytes(8)))
    cols, rows = cols or 80, rows or 24
    width = width or cols * 8
    height = (height or rows * 16) * max(1, rows - 1) // rows
    scale = max(1, width / runtime.FRAME_WIDTH, height / runtime.FRAME_HEIGHT)
    return cols, max(1, rows - 1), max(1, int(width / scale)), max(1, int(height / scale))


def _frame(png, size, image):
    # Upload off-screen: Ghostty drops the old placement on an ID's first chunk.
    data = base64.b64encode(png)
    cols, rows = size[:2]
    out = bytearray()
    fields = f'a=t,t=d,f=100,i={image},'
    for start in range(0, len(data), 4096):
        more = int(start + 4096 < len(data))
        out.extend(f'\033_G{fields}q=2,m={more};'.encode() + data[start:start + 4096] + b'\033\\')
        fields = ''
    out.extend(b'\033[?2026h\033[H')
    out.extend(f'\033_Ga=p,i={image},p=1,C=1,c={cols},r={rows},q=2;\033\\'.encode())
    out.extend(f'\033_Ga=d,d=I,i={3 - image},q=2;\033\\\033[?2026l'.encode())
    return out


async def _write(data):
    loop = asyncio.get_running_loop()
    remaining = memoryview(data)
    async with asyncio.timeout(4):
        while remaining:
            try:
                remaining = remaining[os.write(1, remaining):]
            except BlockingIOError:
                ready = asyncio.Event()
                loop.add_writer(1, ready.set)
                try:
                    await ready.wait()
                finally:
                    loop.remove_writer(1)


async def _controls(send, write):
    address = None
    pending = ''
    paste = False
    size = None
    loop = asyncio.get_running_loop()
    ready = asyncio.Event()

    async def hint(label=_HINT):
        cols, rows = size[:2]
        if address is not None and label == _HINT:
            label = 'URL (HTTP/S) > ' + address[-max(1, cols - 17):] + '_'
        await write(f'\033[{rows + 1};1H\033[K{label[:cols - 1]}\033[H'.encode('ascii', 'replace'))

    while True:
        current = _size()
        if current != size:
            size = current
            await hint()
        ready.clear()
        loop.add_reader(0, ready.set)
        try:
            await asyncio.wait_for(ready.wait(), .08 if pending else .25)
        except TimeoutError:
            if pending != '\x1b':
                pending = ''
                continue
        else:
            data = os.read(0, 1024)
            if not data:
                return
            pending += data.decode('ascii', 'replace')
            if pending == '\x1b':
                continue
        finally:
            loop.remove_reader(0)
        while pending:
            token = pending[0]
            if pending.startswith('\x1b['):
                match = _CSI.match(pending)
                if not match and len(pending) <= 40 and '\x11' not in pending:
                    break
                token = match[0] if match else pending[:2]
            elif pending == '\x1b' and ready.is_set():
                break
            elif address is not None and token.isprintable():
                token = re.match(r'[^\x00-\x1f\x7f]+', pending)[0]
            pending = pending[len(token):]
            if token in ('\x1b[200~', '\x1b[201~'):
                paste = token == '\x1b[200~'
            elif not paste and token == '\x0c':
                address = ''
                await hint()
            elif address is not None:
                if not paste and token in ('\r', '\n'):
                    if address:
                        try:
                            actions._validate('open', {'url': address})
                        except ValueError:
                            await hint('Invalid HTTP(S) URL; Ctrl+L to retry')
                            continue
                        await send('navigate', address)
                    address = None
                elif not paste and token == '\x1b':
                    address = None
                elif not paste and token in ('\x08', '\x7f'):
                    address = address[:-1]
                elif token.isprintable() and len(address) <= 4096:
                    address += token
                await hint()
            elif paste and not (len(token) == 1 and token.isprintable()):
                continue
            elif token in _COMMANDS:
                await send(_COMMANDS[token])
            elif match := _MOUSE.fullmatch(token):
                code, col, row = map(int, match.groups())
                cols, rows, width, height = size
                if 1 <= col <= cols and 1 <= row <= rows:
                    await send('point', int((col - .5) * width / cols), int((row - .5) * height / rows),
                               width, height, {0: 0, 64: -100, 65: 100}[code])
            elif token.isascii() and len(token) <= 8:
                await send('key', token)


async def _frames(reader, send, write):
    image = 1
    while True:
        await send('frame', *_size()[2:])
        async with asyncio.timeout(10):
            length, = struct.unpack('>I', await reader.readexactly(4))
            if not 0 < length <= 6 * 1024 * 1024:
                raise ValueError
            png = await reader.readexactly(length)
        await write(_frame(png, _size(), image))
        image = 3 - image


async def _session(reader, writer):
    lock = asyncio.Lock()

    async def write(data):
        async with lock:
            await _write(data)

    async def send(*event):
        writer.write(json.dumps(event).encode() + b'\n')
        async with asyncio.timeout(3):
            await writer.drain()

    saved = termios.tcgetattr(0)
    jobs = []
    try:
        tty.setraw(0, termios.TCSAFLUSH)
        await write(_ENTER)
        jobs = [asyncio.create_task(_frames(reader, send, write)),
                asyncio.create_task(_controls(send, write))]
        await asyncio.wait(jobs, return_when=asyncio.FIRST_COMPLETED)
    finally:
        for job in jobs:
            job.cancel()
        writer.close()
        termios.tcsetattr(0, termios.TCSAFLUSH, saved)
        await asyncio.gather(*jobs, return_exceptions=True)
        await _write(_LEAVE)


def _pid(writer):
    sock = writer.get_extra_info('socket')
    return struct.unpack('iII', sock.getsockopt(socket.SOL_SOCKET, socket.SO_PEERCRED, 12))[0]


async def _owner(block, writer):
    # Only the window that owns this block can supply its frames.
    path = runtime.endpoint(block, '.actions.sock')
    if not path:
        return False
    _, owner = await asyncio.open_unix_connection(path)
    try:
        return runtime.same_user(owner) and _pid(owner) == _pid(writer)
    finally:
        owner.close()


async def serve(initial_url=None):
    block = os.getenv('REX_BLOCK')
    path = runtime.endpoint(block, '.kitty.sock')
    if not path:
        return
    current = None

    async def accept(reader, writer):
        nonlocal current, initial_url
        try:
            if current or not runtime.same_user(writer):
                return
            current = asyncio.current_task()
            async with asyncio.timeout(2):
                hello = await reader.readexactly(1)
                if hello not in (b'P', b'U') or not await _owner(block, writer):
                    return
            # An owner that restarted or was already used asks for frames only. Never keep the URL for a later owner.
            if initial_url and hello == b'U':
                writer.write(actions._line(['initial', initial_url]))
            initial_url = None
            await _session(reader, writer)
        except (OSError, ValueError, asyncio.IncompleteReadError, termios.error):
            pass
        finally:
            writer.close()
            if current is asyncio.current_task():
                current = None

    os.set_blocking(1, False)
    with ExitStack() as stack:
        server = await asyncio.start_unix_server(accept, sock=runtime.bind(path, stack), limit=65536)
        async with server:
            await server.serve_forever()
