"""Stream the active Wayland surface to the browser block's Rex terminal."""
import asyncio
import json
import struct

from web import actions, runtime

# Map terminal tokens here, never accept evdev codes or modifiers from the PTY.
_KEYS = {
    '\x1b': 1, '\x08': 14, '\x7f': 14, '\t': 15, '\x1b[Z': 15, '\r': 28, '\n': 28, ' ': 57,
    '\x1b[H': 102, '\x1b[A': 103, '\x1b[5~': 104, '\x1b[D': 105, '\x1b[C': 106,
    '\x1b[F': 107, '\x1b[B': 108, '\x1b[6~': 109, '\x1b[3~': 111,
}
_SHIFT = {'\x1b[Z'}
for first, plain, shifted in (
    (2, '1234567890-=', '!@#$%^&*()_+'), (16, 'qwertyuiop[]', 'QWERTYUIOP{}'),
    (30, "asdfghjkl;'`", 'ASDFGHJKL:"~'), (43, '\\zxcvbnm,./', '|ZXCVBNM<>?'),
):
    for code, (lower, upper) in enumerate(zip(plain, shifted, strict=True), first):
        _KEYS[lower] = _KEYS[upper] = code
        _SHIFT.add(upper)


def _dimensions(w, h):
    return type(w) is int and type(h) is int and 0 < w <= runtime.FRAME_WIDTH and 0 < h <= runtime.FRAME_HEIGHT


async def _dispatch(event, surface, send):
    match event:
        case ['key', str(token)] if token in _KEYS:
            await surface.key(_KEYS[token], token in _SHIFT)
        case ['point', x, y, w, h, dy] if (_dimensions(w, h) and type(x) is int and type(y) is int
                and 0 <= x < w and 0 <= y < h and type(dy) is int and dy in (-100, 0, 100)):
            await surface.point(x, y, w, h, dy)
        case ['navigate', url]:
            actions._validate('open', {'url': url})
            await send(dict(op='navigate', url=url))
        case ['back' | 'forward' | 'reload' | 'inspector' as op]:
            await send(dict(op=op))


async def _frames(writer, surface, requests):
    loop = asyncio.get_running_loop()
    previous = None
    last = 0
    while True:
        # The PTY requests another frame only after writing the entire transfer.
        async with asyncio.timeout(10):
            width, height = await requests.get()
        while True:
            async with asyncio.timeout(4):
                png = await surface.capture(width, height)
            if not 0 < len(png) <= 6 * 1024 * 1024 or not png.startswith(b'\x89PNG\r\n\x1a\n'):
                raise ValueError('Invalid browser frame')
            if png != previous or loop.time() - last >= 2:
                break
            await asyncio.sleep(.15)
        writer.write(struct.pack('>I', len(png)))
        writer.write(png)
        async with asyncio.timeout(4):
            await writer.drain()
        previous, last = png, loop.time()
        await asyncio.sleep(.15)


async def run(block, surface, send, started, *, initial=True):
    path = runtime.endpoint(block, '.kitty.sock')
    if not path:
        raise RuntimeError('Kitty view requires a local browser block')
    writer = None
    jobs = []
    requests = asyncio.Queue(maxsize=1)

    async def receive():
        while line := await reader.readline():
            event = json.loads(line)
            match event:
                case ['frame', w, h] if _dimensions(w, h) and not requests.full():
                    requests.put_nowait((w, h))
                case _:
                    try:
                        async with asyncio.timeout(4):
                            await _dispatch(event, surface, send)
                    except RuntimeError:
                        # The local keyboard may be held or a popup may own the seat.
                        continue

    try:
        async with asyncio.timeout(3):
            # Older terminals close on an unknown greeting. Retry their frame-only protocol.
            for hello in ((b'U', b'P') if initial else (b'P',)):
                reader, writer = await asyncio.open_unix_connection(path, limit=16384)
                if not runtime.same_user(writer):
                    raise RuntimeError('Untrusted browser terminal')
                writer.write(hello)
                if line := await reader.readline():
                    break
                writer.close()
            else:
                raise RuntimeError('Kitty view is unavailable or already active')
            initial_url = None
            event = json.loads(line)
            match event:
                case ['initial', url] if hello == b'U':
                    actions._validate('open', {'url': url})
                    initial_url = url
                    event = json.loads(await reader.readline())
            match event:
                case ['frame', w, h] if _dimensions(w, h):
                    requests.put_nowait((w, h))
                case _:
                    raise ValueError('Invalid terminal handshake')
            await started(initial_url)
        jobs = [asyncio.create_task(receive()), asyncio.create_task(_frames(writer, surface, requests))]
        done, _ = await asyncio.wait(jobs, return_when=asyncio.FIRST_COMPLETED)
        for job in done:
            job.result()
    finally:
        if writer:
            writer.transport.abort()
        for job in jobs:
            job.cancel()
        await asyncio.gather(*jobs, return_exceptions=True)
