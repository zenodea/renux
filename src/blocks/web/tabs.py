#!/usr/bin/python3 -IB
"""Own a disposable Chromium window and connect its extension to the Renux UI."""
import asyncio
import ctypes
import hashlib
import json
import os
from pathlib import Path
import shutil
import signal
import socket
import struct
import sys
import tempfile

here = Path(__file__).resolve().parent
sys.path.insert(0, str(here))
if here.parts[-3:] == ('src', 'blocks', 'web'):
    sys.path.insert(1, str(here.parents[2] / 'scripts/rex_blocks'))
import downloads
from web import actions


def register(home):
    # Chromium derives an unpacked extension's ID from its absolute path.
    extension = here / 'extension'
    digest = hashlib.sha256(os.fsencode(extension)).hexdigest()[:32]
    ident = digest.translate(str.maketrans('0123456789abcdef', 'abcdefghijklmnop'))
    hosts = home / '.config/chromium/NativeMessagingHosts'
    hosts.mkdir(parents=True)
    (hosts / 'dev.renux.browser.json').write_text(json.dumps({
        'name': 'dev.renux.browser', 'description': 'Renux browser toolbar',
        'type': 'stdio', 'path': str(here / 'native.py'),
        'allowed_origins': [f'chrome-extension://{ident}/'],
    }))
    return extension


class Toolbar:
    def __init__(self, emit, home):
        self.emit = emit
        self.folder = home / 'Downloads'
        self.download = None
        self.active = None
        self.serial = 0
        self.pending = None
        self.actions = actions.Actions(self.forward)
        self.connected = asyncio.Event()

    async def send(self, command):
        data = json.dumps(command, separators=(',', ':')).encode()
        self.writer.write(struct.pack('=I', len(data)) + data)
        async with asyncio.timeout(3):
            await self.writer.drain()

    async def forward(self, method, args):
        if self.active is None:
            raise RuntimeError('Chromium is starting')
        self.serial += 1
        future = self.pending = asyncio.get_running_loop().create_future()
        try:
            await self.send(dict(op=method, request=self.serial, tabId=self.active, args=args))
            result = await future
            if method == 'page':
                result['mode'] = self.actions.mode
            return result
        finally:
            self.pending = None

    async def access(self, mode):
        self.actions.access(mode if self.actions.available else 'private')
        await self.send(dict(op='agentAccess', mode=self.actions.mode, tabId=self.active))
        await self.emit(dict(event='agent', mode=self.actions.mode, available=self.actions.available))

    async def receive(self, server):
        async with asyncio.timeout(10):
            connection, _ = await asyncio.get_running_loop().sock_accept(server)
        server.close()
        reader, self.writer = await asyncio.open_unix_connection(sock=connection)
        try:
            while True:
                size, = struct.unpack('=I', await reader.readexactly(4))
                if not 0 < size <= 1024 * 1024:
                    raise ValueError('Invalid Chromium message')
                msg = json.loads(await reader.readexactly(size))
                if 'request' in msg:
                    if msg['request'] == self.serial and self.pending and not self.pending.done():
                        if msg.get('error'):
                            self.pending.set_exception(RuntimeError('Chromium declined the action'))
                        else:
                            self.pending.set_result(msg['result'])
                    continue
                if msg['event'] == 'state':
                    if self.active != msg['active']:
                        self.active = msg['active']
                        await self.actions.ready.wait()
                        await self.access('private')
                    self.connected.set()
                if msg['event'] == 'download':
                    item = downloads.offer(self.folder, msg)
                    if not item or self.download:
                        await self.emit(dict(event='error', message='Cannot offer this download. Save or discard one file at a time (64 MiB limit).'))
                        continue
                    self.download = msg = item
                await self.emit(msg)
        finally:
            self.writer.close()

    async def commands(self, reader):
        while line := await reader.readline():
            command = json.loads(line)
            await self.connected.wait()
            op = command['op']
            if op == 'agentAccess':
                # A click on a disappearing tab must never grant its successor access.
                await self.access(command['mode'] if command.get('tabId') == self.active else 'private')
            elif op in ('save', 'discard'):
                item = self.download
                if not item or item['guid'] != command['guid']:
                    continue
                try:
                    if op == 'save':
                        await asyncio.to_thread(downloads.save, self.folder, item)
                    (self.folder / item['name']).unlink(missing_ok=True)
                except OSError:
                    await self.emit(dict(event='error', message='Cannot save or discard the download. Existing files are not overwritten.'))
                    continue
                self.download = None
                await self.emit(dict(event='download', state='saved' if op == 'save' else 'discarded'))
            else:
                if op in ('newTab', 'selectTab', 'closeTab') and self.actions.mode != 'private':
                    await self.access('private')
                await self.send(command)


async def run(home, chrome, display, block, reader, emit, stop):
    extension = register(home)
    env = dict(HOME=str(home), PATH=os.defpath, TMPDIR=str(home), XDG_RUNTIME_DIR=str(home),
               WAYLAND_DISPLAY=str(display), XDG_SESSION_TYPE='wayland', LANG='C.UTF-8')
    toolbar = Toolbar(emit, home)
    with socket.socket(socket.AF_UNIX) as server:
        server.bind(str(home / 'toolbar.sock'))
        server.listen(1)
        server.setblocking(False)
        # Kiosk hides Chromium's own controls in our *private* Wayland display.
        # The normal browser still owns tabs, navigation, sandbox and rendering.
        proc = await asyncio.create_subprocess_exec(
            chrome, '--ozone-platform=wayland', '--no-first-run', '--no-default-browser-check',
            '--kiosk', f'--load-extension={extension}', 'about:blank', cwd=home, env=env,
            start_new_session=True, stdin=asyncio.subprocess.DEVNULL,
            stdout=asyncio.subprocess.DEVNULL, stderr=asyncio.subprocess.DEVNULL)
        jobs = [asyncio.create_task(coro) for coro in (
            toolbar.commands(reader), toolbar.receive(server), proc.wait(), stop.wait())]
        gate = asyncio.create_task(toolbar.actions.serve(block))
        try:
            done, _ = await asyncio.wait(jobs, return_when=asyncio.FIRST_COMPLETED)
            for task in done:
                task.result()
        finally:
            jobs.append(gate)
            for task in jobs:
                task.cancel()
            await asyncio.gather(*jobs, return_exceptions=True)
            if proc.returncode is None:
                try:
                    proc.terminate()
                except ProcessLookupError:
                    pass
            try:
                await asyncio.wait_for(proc.wait(), 4)
            except TimeoutError:
                proc.kill()
                await proc.wait()
            # Reap detached helpers, including crashpad and the native host.
            children = Path('/proc/thread-self/children')
            while pids := children.read_text().split():
                for pid in map(int, pids):
                    os.kill(pid, signal.SIGKILL)
                    os.waitpid(pid, 0)


async def main():
    if len(sys.argv) != 3:
        sys.exit('usage: tabs.py /path/to/wayland-socket block-id')
    display = Path(sys.argv[1])
    chrome = shutil.which('chromium') or shutil.which('chromium-browser')
    if not chrome or not display.is_absolute() or not display.is_socket():
        sys.exit('Chromium and a private Wayland display are required')
    if ctypes.CDLL(None).prctl(36, 1, 0, 0, 0):  # PR_SET_CHILD_SUBREAPER
        sys.exit('cannot supervise Chromium descendants')
    loop = asyncio.get_running_loop()
    stop = asyncio.Event()
    for sig in (signal.SIGTERM, signal.SIGHUP):
        loop.add_signal_handler(sig, stop.set)
    reader = asyncio.StreamReader()
    await loop.connect_read_pipe(lambda: asyncio.StreamReaderProtocol(reader), sys.stdin.buffer)
    transport, protocol = await loop.connect_write_pipe(asyncio.streams.FlowControlMixin, sys.stdout.buffer)
    writer = asyncio.StreamWriter(transport, protocol, None, loop)

    async def emit(message):
        writer.write(json.dumps(message, separators=(',', ':'), ensure_ascii=False).encode() + b'\n')
        async with asyncio.timeout(4):
            await writer.drain()

    try:
        with tempfile.TemporaryDirectory(prefix='renux-tabs-', dir='/tmp') as home:
            await run(Path(home), chrome, display, sys.argv[2], reader, emit, stop)
        await emit(dict(event='closed'))
    except asyncio.IncompleteReadError:
        await emit(dict(event='closed'))
    except (OSError, ValueError, RuntimeError):
        await emit(dict(event='error', message='Chromium could not connect to the Renux toolbar.'))
    finally:
        writer.close()


if __name__ == '__main__':
    try:
        asyncio.run(main())
    except (BrokenPipeError, ConnectionResetError):
        pass
