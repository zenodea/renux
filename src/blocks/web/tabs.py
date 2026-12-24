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
import mirror
from surface import Surface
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
    def __init__(self, emit, home, block, surface):
        self.emit = emit
        self.block = block
        self.surface = surface
        self.mirroring = None
        self.session = 0
        self.inspecting = False
        self.inspector_change = asyncio.Event()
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
        if method in ('screenshot', 'visual', 'click_at', 'scroll_at'):
            if self.actions.mode != 'control':
                raise RuntimeError('Control required')
            return await self.surface.visual(method, args, self.extension)
        return await self.extension(method, args)

    async def extension(self, method, args):
        if self.active is None or self.mirroring or self.inspecting:
            raise RuntimeError('Page is unavailable')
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
        self.surface.invalidate()
        allowed = self.actions.available and not self.mirroring and not self.inspecting
        self.actions.access(mode if allowed else 'private')
        await self.send(dict(op='agentAccess', mode=self.actions.mode, tabId=self.active))
        await self.emit(dict(event='agent', mode=self.actions.mode, available=self.actions.available))

    async def share(self, tab, blank):
        self.session += 1
        session = self.session

        async def started():
            await self.send(dict(op='sharing', stream=session, tabId=tab))
            await self.emit(dict(event='mirror', active=True))

        async def navigate(command):
            await self.send(dict(command, stream=session, tabId=tab))

        try:
            if tab != self.active or not self.actions.available or self.inspecting:
                raise RuntimeError
            await mirror.run(self.block, self.surface, navigate, started, blank)
        except (OSError, RuntimeError, ValueError, asyncio.IncompleteReadError):
            await self.emit(dict(event='error', message='Kitty view unavailable. Check the local Rex plugin.'))
        finally:
            self.mirroring = None
            await self.send(dict(op='sharing', stream=None))
            await self.emit(dict(event='mirror', active=False))

    async def stop_sharing(self):
        if self.mirroring:
            task = self.mirroring
            task.cancel()
            await asyncio.gather(task, return_exceptions=True)
            self.mirroring = None

    async def inspect(self):
        self.inspecting = True  # Remain private until the extension confirms closure.
        self.inspector_change.clear()
        await self.access('private')
        try:
            await self.surface.inspector()
            # The extension page's port, not the keypress, confirms DevTools.
            async with asyncio.timeout(3):
                await self.inspector_change.wait()
        except (OSError, RuntimeError):
            if self.inspecting:
                await self.emit(dict(event='inspector', active=True))
                await self.emit(dict(event='error', message='Cannot confirm DevTools state. Sharing is paused until DevTools closes.'))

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
                if msg['event'] == 'invalidate':
                    if msg.get('tabId') == self.active:
                        self.surface.invalidate()
                    continue
                if msg['event'] == 'stopSharing':
                    if msg['stream'] == self.session:
                        await self.stop_sharing()
                    continue
                if msg['event'] == 'inspector':
                    self.inspecting = msg['active']
                    self.inspector_change.set()
                    await self.stop_sharing()
                    await self.access('private')
                if msg['event'] == 'state':
                    if self.active != msg['active']:
                        self.active = msg['active']
                        await self.stop_sharing()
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
            elif op == 'terminal':
                await self.access('private')
                if command.get('show'):
                    if not self.mirroring:
                        self.mirroring = asyncio.create_task(self.share(command.get('tabId'), command.get('blank', False)))
                else:
                    await self.stop_sharing()
                    await self.emit(dict(event='mirror', active=False))
            elif self.mirroring:
                continue
            elif op == 'inspector':
                await self.inspect()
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
    # Dock native DevTools in this one embedded window. Nothing is written to
    # the user's desktop profile, and no debugging port or pipe is opened.
    prefs = home / '.config/chromium/Default/Preferences'
    prefs.parent.mkdir()
    prefs.write_text(json.dumps({
        'devtools': {'preferences': {'currentDockState': '"bottom"'}},
        # Saving a password in this short-lived profile would be misleading.
        'credentials_enable_service': False,
        'profile': {'password_manager_enabled': False},
    }))
    with socket.socket(fileno=int(os.environ['RENUX_SURFACE_FD'])) as channel, socket.socket(socket.AF_UNIX) as server:
        toolbar = Toolbar(emit, home, block, Surface(channel))
        server.bind(str(home / 'toolbar.sock'))
        server.listen(1)
        server.setblocking(False)
        # Fullscreen only covers the private Wayland surface. Unlike kiosk mode,
        # it keeps Chromium's built-in F12 inspector available.
        proc = await asyncio.create_subprocess_exec(
            chrome, '--ozone-platform=wayland', '--no-first-run', '--no-default-browser-check',
            '--start-fullscreen', f'--load-extension={extension}', 'about:blank', cwd=home, env=env,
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
            if toolbar.mirroring:
                jobs.append(toolbar.mirroring)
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
        with tempfile.TemporaryDirectory(prefix='renux-tabs-') as home:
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
