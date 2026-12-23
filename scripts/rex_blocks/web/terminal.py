"""Render a local view or a disposable host Chromium in the Browser block's PTY."""
import asyncio
import codecs
import contextlib
import fcntl
import json
import os
from pathlib import Path
import re
import signal
import socket
import stat
import struct
import sys
import termios
import tty

from . import valid_url


_ENTER = b'\033[?1049h\033[?25l\033[?1002h\033[?1006h\033[?2004h'
_LEAVE = (b'\033\\\033_Ga=d,d=I,i=1,q=2;\033\\\033_Ga=d,d=I,i=2,q=2;\033\\'
          b'\033[?2026l\033[?2004l\033[?1006l\033[?1002l\033[?25h\033[?1049l')
_HINT = 'Ctrl+L URL   Ctrl+Q exit   Alt+Left/Right history   Ctrl+R reload'
_LIMIT = 32 * 1024 * 1024
_KEYS = {
    '\x08': ('Backspace', 8), '\x7f': ('Backspace', 8), '\t': ('Tab', 9),
    '\r': ('Enter', 13), '\n': ('Enter', 13), '\x1b': ('Escape', 27),
    '\x1b[A': ('ArrowUp', 38), '\x1b[B': ('ArrowDown', 40),
    '\x1b[C': ('ArrowRight', 39), '\x1b[D': ('ArrowLeft', 37),
    '\x1b[H': ('Home', 36), '\x1b[F': ('End', 35), '\x1b[3~': ('Delete', 46),
    '\x1b[5~': ('PageUp', 33), '\x1b[6~': ('PageDown', 34), '\x1b[Z': ('Tab', 9),
}
_COMMANDS = {'\x12': 'reload', '\x1b[1;3D': 'back', '\x1b[1;3C': 'forward'}
_CSI = re.compile(r'\x1b\[[0-?]*[ -/]*[@-~]')
_TEXT = re.compile(r'[^\x00-\x1f\x7f]+|.', re.S)


def _size():
    rows, cols, width, height = struct.unpack('HHHH', fcntl.ioctl(0, termios.TIOCGWINSZ, bytes(8)))
    cols, rows = cols or 80, rows or 24
    width = width or cols * 8
    height = (height or rows * 16) * max(1, rows - 1) // rows
    scale = max(1, width / 1920, height / 1080)
    return cols, max(1, rows - 1), max(1, int(width / scale)), max(1, int(height / scale))


def _mouse(match, size):
    code, col, row = map(int, match.groups()[:3])
    cols, rows, width, height = size
    if not (1 <= col <= cols and 1 <= row <= rows):
        return
    event = dict(op='mouse', x=(col - .5) * width / cols, y=(row - .5) * height / rows)
    if code & 64:
        delta = 100 if code & 1 else -100
        return dict(event, type='mouseWheel', deltaX=delta if code & 2 else 0,
                    deltaY=0 if code & 2 else delta)
    button = code & 3
    release = match[4] == 'm'
    kind = 'mouseMoved' if code & 32 else 'mouseReleased' if release else 'mousePressed'
    return dict(event, type=kind, button=('left', 'middle', 'right', 'none')[button],
                buttons=0 if release else (1, 4, 2, 0)[button], clickCount=1)


def _input(token, size):
    if token in _COMMANDS:
        yield dict(op=_COMMANDS[token])
    elif token in _KEYS or len(token) == 1 and token.isascii() and token.isprintable():
        if token in _KEYS:
            key, vk = _KEYS[token]
            code, text = key, '\r' if vk == 13 else ''
        else:
            key, text = token, token
            vk = ord(token.upper()) if token.isalnum() or token == ' ' else 0
            code = ('Key' + token.upper() if token.isalpha() else 'Digit' + token if token.isdigit()
                    else 'Space' if token == ' ' else '')
        fields = dict(op='key', key=key, code=code, windowsVirtualKeyCode=vk,
                      modifiers=8 if token == '\x1b[Z' or len(token) == 1 and token.isupper() else 0)
        yield dict(fields, type='keyDown', text=text)
        yield dict(fields, type='keyUp')
    elif match := re.fullmatch(r'\x1b\[<(\d{1,3});(\d{1,5});(\d{1,5})([Mm])', token):
        if event := _mouse(match, size):
            yield event
    elif token.isprintable():
        yield dict(op='text', text=token)


def _status(label, size):
    cols, rows = size[:2]
    return f'\033[{rows + 1};1H\033[K{label[:cols - 1]}\033[H'.encode('ascii', 'replace')


async def _controls(send, url, status):
    decoder = codecs.getincrementaldecoder('utf8')('replace')
    pending = ''
    paste = False
    size = None
    loop = asyncio.get_running_loop()
    ready = asyncio.Event()
    address = '' if url == '' else None

    async def hint():
        label = _HINT
        if address == '':
            label = 'URL (HTTP/S) > _   Enter to open   Ctrl+Q exit'
        elif address:
            label = ('URL too long; Ctrl+L to retry' if len(address.encode()) > 4096 else
                     'URL (HTTP/S) > ' + address[-max(1, size[0] - 17):] + '_')
        await status(label)

    while True:
        current = _size()
        if current != size:
            size = current
            await send(dict(op='resize', width=size[2], height=size[3]))
            if url:
                await send(dict(op='navigate', url=url))
                url = None
            await hint()
        # Keep fragmented CSI and UTF-8 input across reads. A lone Esc is a key.
        ready.clear()
        loop.add_reader(0, ready.set)
        try:
            await asyncio.wait_for(ready.wait(), .08 if pending else .2)
        except TimeoutError:
            if pending != '\x1b':
                pending = ''
                continue
        else:
            data = os.read(0, 4096)
            if not data:
                return
            pending += decoder.decode(data)
            if pending == '\x1b':
                continue
        finally:
            loop.remove_reader(0)
        while pending:
            if pending.startswith('\x1b['):
                match = _CSI.match(pending)
                if not match and len(pending) <= 40 and '\x11' not in pending:
                    break
                token = match[0] if match else pending[:2]
            else:
                token = _TEXT.match(pending)[0]
            pending = pending[len(token):]
            if token in ('\x1b[200~', '\x1b[201~'):
                paste = token == '\x1b[200~'
            elif not paste and token == '\x11':
                return
            elif not paste and token == '\x0c':
                address = ''
                await hint()
            elif address is not None:
                if not paste and token in ('\r', '\n'):
                    if address and not valid_url(address):
                        await status('Invalid URL; Ctrl+L to retry')
                        continue
                    if address:
                        await send(dict(op='navigate', url=address))
                    address = None
                elif not paste and token == '\x1b':
                    address = None
                elif len(address.encode()) <= 4096:
                    if not paste and token in ('\x08', '\x7f'):
                        address = address[:-1]
                    elif token.isprintable():
                        address += token
                await hint()
            elif paste:
                if '\0' not in token:
                    await send(dict(op='text', text=token))
            else:
                for event in _input(token, size):
                    await send(event)


def _frame(data, size, image):
    # No page-controlled string other than a base64 payload reaches the terminal.
    if not isinstance(data, str) or not re.fullmatch('[A-Za-z0-9+/]+=*', data):
        raise ValueError('Invalid frame')
    cols, rows, _, _ = size
    # Ghostty drops an ID's placements on its first chunk. Upload off-screen
    # and synchronize only the short swap, not the full PNG transfer.
    out = bytearray()
    fields = f'a=t,t=d,f=100,i={image},'
    for start in range(0, len(data), 4096):
        more = int(start + 4096 < len(data))
        out.extend(f'\033_G{fields}q=2,m={more};{data[start:start + 4096]}\033\\'.encode())
        fields = ''
    out.extend(b'\033[?2026h\033[H')
    out.extend(f'\033_Ga=p,i={image},p=1,C=1,c={cols},r={rows},q=2;\033\\'.encode())
    out.extend(f'\033_Ga=d,d=I,i={3 - image},q=2;\033\\\033[?2026l'.encode())
    return out


async def _write(data):
    loop = asyncio.get_running_loop()
    remaining = memoryview(data)
    while remaining:
        try:
            remaining = remaining[os.write(1, remaining):]
        except BlockingIOError:
            ready = asyncio.Event()
            loop.add_writer(1, ready.set)
            try:
                await asyncio.wait_for(ready.wait(), 3)
            finally:
                loop.remove_writer(1)


async def _frames(reader, write, status):
    image = 1
    while line := await reader.readline():
        message = json.loads(line)
        if not isinstance(message, dict):
            break
        if message.get('event') == 'frame':
            await write(_frame(message.get('data'), _size(), image))
            image = 3 - image
        elif message.get('event') == 'agent':
            mode, activity = message.get('mode'), message.get('activity')
            if mode in ('private', 'observe', 'control'):
                if not isinstance(activity, str) or not re.fullmatch('[A-Za-z0-9_. -]{0,32}', activity):
                    activity = ''
                await status(agent=f'Agent: {mode} {activity}'.rstrip() + ' | ')
        elif message.get('event') == 'error':
            await status('Action failed; Ctrl+L URL   Ctrl+Q exit')
    raise RuntimeError('Browser disconnected')


def _runtime():
    block = os.environ.get('REX_BLOCK', '')
    if not re.fullmatch(r'block:[0-9a-f]{8}(?:-[0-9a-f]{4}){3}-[0-9a-f]{12}', block):
        return
    root = Path(os.environ.get('XDG_RUNTIME_DIR') or f'/run/user/{os.getuid()}')
    if not root.is_absolute():
        return
    try:
        folder = root / 'renux-browser'
        for directory in (root, folder):
            if directory == folder:
                folder.mkdir(mode=0o700, exist_ok=True)
            info = directory.lstat()
            if info.st_uid != os.getuid() or info.st_mode != (stat.S_IFDIR | 0o700):
                return
        return folder / (block + '.sock')
    except OSError:
        return


@contextlib.contextmanager
def switches(callback):
    # GUI toggles are control messages, never keystrokes in an arbitrary PTY.
    path = _runtime()
    if not path:
        yield
        return
    path = path.with_suffix('.tty')
    loop = asyncio.get_running_loop()
    with socket.socket(socket.AF_UNIX, socket.SOCK_DGRAM) as sock:
        sock.setblocking(False)
        try:
            sock.bind(str(path))
        except OSError:
            yield
            return
        try:
            loop.add_reader(sock, lambda: callback(sock.recv(32)))
            yield
        finally:
            loop.remove_reader(sock)
            path.unlink(missing_ok=True)


async def _local_view():
    path = _runtime()
    try:
        if path and stat.S_ISSOCK(path.lstat().st_mode):
            async with asyncio.timeout(1):
                return await asyncio.open_unix_connection(path, limit=_LIMIT)
    except OSError:
        return


async def browse(url, *, local_only=False, address=False, typed=False):
    saved = termios.tcgetattr(0)
    blocking = os.get_blocking(1)
    local = await _local_view()
    proc = None
    if local:
        reader, writer = local
        # Only an address the terminal user just typed can navigate a live page.
        if not typed:
            url = '' if address else None
    elif local_only:
        print('No local Chromium view available.')
        return
    else:
        driver = Path(__file__).with_name('chromium.py')
        proc = await asyncio.create_subprocess_exec(
            sys.executable, '-IB', driver, stdin=asyncio.subprocess.PIPE, stdout=asyncio.subprocess.PIPE,
            stderr=asyncio.subprocess.DEVNULL, start_new_session=True, limit=_LIMIT)
        reader, writer = proc.stdout, proc.stdin
    tasks = []
    lock = asyncio.Lock()
    loop = asyncio.get_running_loop()
    loop.add_signal_handler(signal.SIGHUP, asyncio.current_task().cancel)

    async def send(event):
        writer.write(json.dumps(event).encode() + b'\n')
        async with asyncio.timeout(3):
            await writer.drain()

    async def write(data):
        async with lock:
            await _write(data)

    hint, access = _HINT, ''

    async def status(label=None, *, agent=None):
        nonlocal hint, access
        if label is not None:
            hint = label
        if agent is not None:
            access = agent
        await write(_status(access + hint, _size()))

    try:
        tty.setraw(0)
        os.set_blocking(1, False)
        await _write(_ENTER)
        tasks = [asyncio.create_task(_controls(send, url, status)),
                 asyncio.create_task(_frames(reader, write, status))]
        done, _ = await asyncio.wait(tasks, return_when=asyncio.FIRST_COMPLETED)
        for task in done:
            task.result()
    finally:
        for task in tasks:
            task.cancel()
        writer.close()
        try:
            await asyncio.gather(*tasks, return_exceptions=True)
            with contextlib.suppress(OSError, TimeoutError):
                await _write(_LEAVE)
        finally:
            with contextlib.suppress(OSError, termios.error):
                os.set_blocking(1, blocking)
                termios.tcsetattr(0, termios.TCSAFLUSH, saved)
            loop.remove_signal_handler(signal.SIGHUP)
            if proc:
                await _stop(proc)


async def _stop(proc):
    try:
        await asyncio.wait_for(proc.communicate(), 3)
    except TimeoutError:
        # The helper handles SIGTERM and reaps Chromium even mid-navigation.
        if proc.returncode is None:
            proc.terminate()
        try:
            await asyncio.wait_for(proc.communicate(), 3)
        except TimeoutError:
            if proc.returncode is None:
                proc.kill()
            await proc.wait()
