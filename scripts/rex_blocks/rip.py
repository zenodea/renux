"""Read rip's optional live view. All input still goes to the original PTY."""
import asyncio
import base64
from collections import OrderedDict
import contextlib
from dataclasses import dataclass
import json
import os
import re
import socket
import stat
import struct
import sys
from urllib.parse import unquote

import common
from markdown import assets, document


_LIMIT = 8 * 1024 * 1024
_CHUNK = 144 * 1024  # 192 KiB base64, as for graphical Nvim replies.
_CLIENTS = 8
_PREVIEW = 16 * 1024 * 1024
METHODS = {
    'preview': common.method('Preview a linked project file from the visible rip transcript.', ('path',),
                             path={'type': 'string', 'maxLength': 4096},
                             offset={'type': 'integer', 'minimum': 0, 'maximum': _PREVIEW}),
    'state': common.method('Read the rip launch directory.'),
    'gui': common.method('Poll the live rip view, starting at sequence zero. Continue large frames by byte offset.',
                         ('client', 'seq'), client={'type': 'string', 'pattern': '^[0-9a-f]{16}$'},
                         seq={'type': 'integer', 'minimum': 0, 'maximum': 2**63 - 1},
                         offset={'type': 'integer', 'minimum': 0, 'maximum': _LIMIT + 1024}),
    'asset': common.method('Render a math or Mermaid figure in bounded base64 chunks.', ('kind', 'source'),
                           kind={'type': 'string', 'pattern': '^(math|mermaid)$'},
                           source={'type': 'string', 'maxLength': 16384}, dark={'type': 'boolean'},
                           offset={'type': 'integer', 'minimum': 0}, revision={'type': 'string', 'maxLength': 128},
                           generation={'type': 'string', 'maxLength': 64}),
}


@dataclass
class _Client:
    seq: int
    skip: int  # Items unchanged since this sequence, including across missed polls.
    base: int
    sent_skip: int  # A retried first poll must not rebase an in-flight transfer.
    drop: int = 0  # Oldest rows that fell outside the history window.
    sent_drop: int = 0
    data: bytes = b''  # One pinned transfer so a busy stream can't starve a slow client.

    def chunk(self, offset):
        return dict(seq=self.seq, total=len(self.data),
                    data=base64.b64encode(self.data[offset:offset + _CHUNK]).decode('ascii'))


def _decode(line):
    frame = json.loads(line.decode())
    if (not isinstance(frame, dict) or type(frame.get('v')) is not int or frame['v'] != 1
            or frame.get('terminal') is not False or type(frame.get('more')) is not bool
            or not isinstance(frame.get('items'), list)
            or not all(isinstance(item, dict) and isinstance(item.get('kind'), str)
                       and isinstance(item.get('text'), str) for item in frame['items'])):
        return None
    return frame


def _references(items):
    for item in items:
        if item.get('kind') == 'tool' and item.get('name') in ('read', 'edit', 'write', 'ast'):
            yield item.get('detail', '')
        # rip's Markdown parser distinguishes actual destinations from code,
        # images, incomplete output and similar-looking literal text.
        if isinstance(item.get('links'), list):
            yield from item['links']


def _preview(cwd, items, path, offset=0):
    # A plugin block can't use terminal.download_begin. Never turn a link into
    # a general host file reader: require a reference and stay inside the project.
    filename = os.path.abspath(os.path.join(cwd, path))
    if (not path or not path.isprintable() or '..' in path.split('/') or os.path.commonpath([cwd, filename]) != cwd
            or any(part.startswith('.') for part in os.path.relpath(filename, cwd).split('/'))):
        raise ValueError('Expected a non-hidden project file')
    for ref in _references(items):
        if not isinstance(ref, str) or len(ref) > 4096:
            continue
        ref = re.sub(r'^file://[^/]*', '', ref, flags=re.I)
        if re.sub(r':\d+$', '', unquote(ref.split('#', 1)[0])) == path:
            break
    else:
        raise ValueError('File is not linked in this conversation')
    try:
        with document.open_regular(filename) as file:
            stamp = os.fstat(file.fileno())
            size = stamp.st_size
            if offset % _CHUNK or not offset <= size <= _PREVIEW:
                raise ValueError('Expected a file up to 16 MiB and a valid offset')
            file.seek(offset)
            data = file.read(_CHUNK)
            current = os.fstat(file.fileno())
            if len(data) != min(size - offset, _CHUNK) or current.st_ctime_ns != stamp.st_ctime_ns:
                raise ValueError('File changed while reading')
            generation = f'{stamp.st_dev}:{stamp.st_ino}:{stamp.st_ctime_ns}'
            return dict(path=filename, total=size, generation=generation, data=base64.b64encode(data).decode('ascii'))
    except OSError:
        raise ValueError('Cannot preview project file') from None


class Integration(common.Integration):
    def __init__(self, directory, cwd):
        super().__init__('rip')
        # Resolve symlinks before '..' just as chdir does, before either the
        # child or previews start using this directory.
        self.cwd = os.path.realpath(cwd, strict=True)
        self.seq = 1
        self.frame = self.pid = None
        self.history = []
        self.clients = OrderedDict()
        # A Rex client can be remote even if the Rex host has a desktop clipboard.
        self.env['RIP_CLIPBOARD_OSC52'] = '1'
        info = os.lstat(directory)
        if not stat.S_ISDIR(info.st_mode) or info.st_uid != os.geteuid() or info.st_mode & 0o077:
            raise ValueError('Expected a private block directory')
        path = os.path.abspath(os.path.join(directory, 'view.sock'))
        self.listener = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
        try:
            self.listener.setblocking(False)
            self.listener.bind(path)
            os.chmod(path, 0o600)
            self.listener.listen(1)  # Must be ready before the plugin launches rip.
            self.env['RIP_VIEW_SOCKET'] = path
            self.task = asyncio.create_task(self._listen())
        except Exception:
            self.listener.close()
            raise

    async def close(self):
        self.task.cancel()
        self.listener.close()
        await asyncio.gather(self.task, return_exceptions=True)
        with contextlib.suppress(FileNotFoundError):
            os.unlink(self.env['RIP_VIEW_SOCKET'])

    async def _listen(self):
        loop = asyncio.get_running_loop()
        # Even another process of this user mustn't put a fake prompt over the PTY.
        # start() records the pid synchronously, before yielding back to the loop.
        while True:
            peer, _ = await loop.sock_accept(self.listener)
            try:
                if sys.platform == 'darwin':
                    pid = peer.getsockopt(0, 2)  # SOL_LOCAL, LOCAL_PEERPID
                else:
                    pid, _, _ = struct.unpack('iII', peer.getsockopt(socket.SOL_SOCKET, socket.SO_PEERCRED, 12))
                if pid == self.pid:
                    break
            except (OSError, AttributeError):
                pass
            peer.close()
        self.listener.close()  # Never accept a replacement writer, even after EOF.
        try:
            reader, writer = await asyncio.open_unix_connection(sock=peer, limit=_LIMIT - 1)
            try:
                while first := await reader.read(1):
                    async with asyncio.timeout(10):
                        line = first if first == b'\n' else first + await reader.readuntil()
                    try:
                        self._publish(_decode(line))
                    except (ValueError, RecursionError):
                        self._publish(None)
                    await asyncio.sleep(0)
            finally:
                writer.close()
                await writer.wait_closed()
        except (OSError, asyncio.IncompleteReadError, asyncio.LimitOverrunError):
            pass
        finally:
            self._publish(None)
            self.history = []
            self.clients.clear()

    def _publish(self, frame):
        if frame is not None and frame.pop('unchanged', False):
            if self.frame is None or frame['items']:
                raise ValueError('No previous frame')
            frame['items'] = self.history
        if frame == self.frame:
            return
        if frame is None:
            for client in self.clients.values():
                client.data = b''  # Never finish an in-flight frame over a terminal prompt.
        else:
            old, new = self.history, frame['items']
            if self.clients and old is not new:
                first = new[0].get('id') if new else None
                drop = next((i for i, item in enumerate(old) if item.get('id') == first), 0) if first else 0
                pairs = zip(old[drop:], new)
                shared = next((i for i, (a, b) in enumerate(pairs) if a != b), min(len(old) - drop, len(new)))
                for client in self.clients.values():
                    client.skip = min(max(0, client.skip - drop), shared)
                    client.drop = client.drop + drop if client.skip else 0
            self.history = new
        self.seq += 1
        self.frame = frame

    def _gui(self, client, seq, offset=0):
        last = self.clients.get(client)
        if self.frame is None:
            if last and not offset and last.seq == seq:
                last.seq = self.seq  # Retain the acknowledged prefix through a temporary switch.
            elif last:
                del self.clients[client]
            return dict(seq=self.seq) if seq == self.seq else dict(seq=self.seq, frame={'terminal': True})
        if last:
            self.clients.move_to_end(client)
        if offset:
            if not last or last.seq != seq or offset % _CHUNK or offset >= len(last.data):
                raise ValueError('Invalid or expired rip frame offset')
            return last.chunk(offset)
        if seq == self.seq:
            if last:
                last.data = b''
            return dict(seq=self.seq)
        if last and last.seq == self.seq and last.base == seq:
            if last.data:
                return last.chunk(0)
            skip, drop = last.sent_skip, last.sent_drop
        elif last and last.seq == seq:
            skip, drop = last.skip, last.drop
        else:
            skip = drop = 0
        items = self.frame['items']
        frame = dict(self.frame, skip=skip, items=items[skip:])
        if drop:
            frame['drop'] = drop
        try:
            data = json.dumps(frame, separators=(',', ':'), ensure_ascii=False, allow_nan=False).encode()
            if len(data) > _LIMIT + 1024:
                raise ValueError
        except (ValueError, RecursionError):
            self._publish(None)
            return dict(seq=self.seq, frame={'terminal': True})
        view = self.clients[client] = _Client(self.seq, len(items), seq, skip, sent_drop=drop)
        if len(self.clients) > _CLIENTS:
            self.clients.popitem(last=False)
        # plugin.py escapes non-ASCII, expanding UTF-8 up to threefold on the control pipe.
        if len(data) <= 64 * 1024 or (len(data) <= _CHUNK and data.isascii()):
            return dict(seq=self.seq, frame=frame)
        view.data = data
        return view.chunk(0)

    async def call(self, method, args):
        common.check('rip', METHODS, method, args)
        if method == 'state':
            return dict(cwd=self.cwd)
        if method == 'gui':
            return self._gui(**args)
        if method == 'preview':
            if self.frame is None:
                raise ValueError('No active rip view')
            return await asyncio.to_thread(_preview, self.cwd, self.history, **args)
        # Figures depend on their source, theme and generation, not the document revision.
        return await assets.asset(self.cwd, None, {k: v for k, v in args.items() if k != 'revision'})
