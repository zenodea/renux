"""One inherited packet socket to the private Wayland seat. No desktop capture or input."""
import asyncio
import base64
import os
import secrets
import socket
import struct
import time


_PACKET = struct.Struct('=8I')


class Surface:
    def __init__(self, sock):
        self.sock = sock
        sock.setblocking(False)
        self.lock = asyncio.Lock()
        self.serial = 0
        self.invalidate()

    def invalidate(self):
        self.revision = None
        self.document = object()
        self.png = None

    async def _reply(self, op):
        loop = asyncio.get_running_loop()
        while True:
            ready = loop.create_future()
            fd = self.sock.fileno()
            loop.add_reader(fd, lambda: None if ready.done() else ready.set_result(None))
            try:
                await ready
            finally:
                loop.remove_reader(fd)
            data, fds, flags, _ = socket.recv_fds(self.sock, _PACKET.size, 1, socket.MSG_CMSG_CLOEXEC)
            try:
                if not data or flags & (socket.MSG_TRUNC | socket.MSG_CTRUNC) or len(data) != _PACKET.size:
                    raise RuntimeError('Invalid surface packet')
                serial, ok, width, height, token, _, _, _ = _PACKET.unpack(data)
                if serial != self.serial:
                    continue  # Response to a cancelled frame, including its descriptor.
                if op == 1 and ok == 2 and not fds:
                    return None  # Unchanged since the requested PNG serial.
                if ok != 1:
                    raise RuntimeError('Surface changed or unavailable')
                if op not in (1, 2):
                    return
                limit = 6 * 1024 * 1024 if op == 1 else 42500
                if len(fds) != 1 or not (0 < width <= 1280 and 0 < height <= 900):
                    raise RuntimeError('Invalid frame')
                size = os.fstat(fds[0]).st_size
                if not 0 < size <= limit:
                    raise RuntimeError('Oversized frame')
                image = os.pread(fds[0], size, 0)
                if len(image) != size:
                    raise RuntimeError('Incomplete frame')
                return image, width, height, token
            finally:
                for fd in fds:
                    os.close(fd)

    async def _request(self, op, x=0, y=0, width=0, height=0, delta=0, token=0, timeout=2):
        async with self.lock, asyncio.timeout(timeout):
            self.serial = (self.serial + 1) & 0xffffffff
            packet = _PACKET.pack(self.serial, op, x, y, width, height, delta & 0xffffffff, token)
            await asyncio.get_running_loop().sock_sendall(self.sock, packet)
            return await self._reply(op)

    async def capture(self, width, height):
        while True:
            # Drop the reference before awaiting so cancellation forces a fresh PNG.
            previous, self.png = self.png, None
            document = self.document
            token = previous[0] if previous else 0
            frame = await self._request(1, width=min(width, 1280), height=min(height, 900), token=token)
            if document is not self.document:
                continue
            if frame is None and not token:
                raise RuntimeError('Missing cached frame')
            image = frame[0] if frame else previous[1]
            self.png = self.serial, image
            return image

    async def point(self, x, y, w, h, dy=0):
        await self._request(6 if dy else 5, x, y, w, h, dy)

    async def key(self, evdev_code, shift=False):
        await self._request(7, evdev_code, int(shift))

    async def inspector(self):
        await self._request(8)

    async def kitty_navigate(self):
        await self._request(9)

    async def dialog_done(self):
        # This ordered acknowledgement can't be retried or abandoned like a frame.
        await self._request(10, timeout=None)

    async def visual(self, method, args, check):
        # A revision represents both the displayed pixels and the web document.
        # The compositor also checks the pixels atomically before seat input.
        previous, self.revision = self.revision, None
        document = self.document
        context = await check('surface', {})
        if document is not self.document or not context.get('documentId'):
            raise RuntimeError('Page changed')
        if method in ('visual', 'screenshot'):
            image, w, h, token = await self._request(2, width=960, height=720)
            if context != await check('surface', {}) or document is not self.document:
                raise RuntimeError('Page changed during capture')
            result = dict(format='jpeg', data=base64.b64encode(image).decode('ascii'), width=w, height=h)
            if method == 'visual':
                result['revision'] = secrets.token_hex(12)
                self.revision = (result['revision'], time.monotonic() + 45, context, w, h, token)
            return result
        if not previous or args['revision'] != previous[0] or previous[1] < time.monotonic() or context != previous[2]:
            raise RuntimeError('Take a fresh visual capture first')
        w, h, token = previous[3:]
        x, y = args['x'], args['y']
        if not (0 <= x < w and 0 <= y < h):
            raise ValueError('Point outside image')
        await self._request(3 if method == 'click_at' else 4, x, y, w, h, args.get('dy', 0), token)
        return {'ok': True}
