#!/usr/bin/python3 -IB
"""Own a disposable Chromium window and connect its extension to the Renux UI."""
import asyncio
from contextlib import suppress
import ctypes
import fcntl
import hashlib
import json
import os
from pathlib import Path
import shutil
import signal
import socket
import stat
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
from web import actions, runtime

libc = ctypes.CDLL(None)


class Stopped(Exception):
    """The session ended for a reason the user can act on."""


def claim(home):
    # Give the lock its final name only once it is held, so a sweep cannot take a new profile.
    fd = os.open(home / '.lock', os.O_CREAT | os.O_RDONLY, 0o600)  # Held until this process exits.
    fcntl.flock(fd, fcntl.LOCK_EX)
    (home / '.lock').rename(home / 'renux.lock')


def sweep(folder):
    # A killed helper cannot remove its profile and cookies, nor a killed Renux its pane's display.
    # A live one still holds its lock. The last name exists only once that lock is held:
    # a display binds its socket after locking, so one that is still starting is left alone.
    for pattern, lock, locked in (('renux-tabs-*', 'renux.lock', 'renux.lock'),
                                  ('renux-pane-*', 'wayland.lock', 'wayland')):
        for home in folder.glob(pattern):
            with suppress(OSError):
                info = home.lstat()
                if info.st_uid != os.getuid() or not stat.S_ISDIR(info.st_mode):
                    continue
                (home / locked).lstat()
                fd = os.open(home / lock, os.O_RDONLY | os.O_NOFOLLOW)
                try:
                    fcntl.flock(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
                    shutil.rmtree(home, ignore_errors=True)
                finally:
                    os.close(fd)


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


def environment(home, display):
    env = dict(HOME=str(home), PATH=os.defpath, TMPDIR=str(home), XDG_RUNTIME_DIR=str(home),
               WAYLAND_DISPLAY=str(display), XDG_SESSION_TYPE='wayland', LANG='C.UTF-8')
    # Pages need the user's language and proxy. Nothing else of the desktop reaches Chromium.
    env.update((name, value) for name, value in os.environ.items()
               if name in ('LANG', 'LANGUAGE') or name.startswith('LC_') or name.endswith(('_proxy', '_PROXY')))
    return env


class Toolbar:
    def __init__(self, emit, home, block, surface, *, retry=False):
        self.emit = emit
        self.block = block
        self.surface = surface
        self.mirroring = None
        self.session = 0
        self.starting = not retry
        self.inspecting = False
        self.dialog = False
        self.inspector_change = asyncio.Event()
        self.inspector_lock = asyncio.Lock()
        self.downloads = downloads.Downloads(home / 'Downloads', emit, self.send)
        self.writer = None
        self.reconnecting = False
        self.active = None
        self.serial = 0
        self.pending = None
        self.actions = actions.Actions(self.forward)
        self.connected = asyncio.Event()

    async def send(self, command):
        writer = self.writer
        if writer is None or writer.is_closing():
            return  # receive() is waiting for the extension to connect again.
        data = json.dumps(command, separators=(',', ':')).encode()
        writer.write(struct.pack('=I', len(data)) + data)
        try:
            async with asyncio.timeout(3):
                await writer.drain()
        except OSError:  # Includes a timeout. This also ends the read in receive().
            writer.transport.abort()

    async def forward(self, method, args):
        if method in ('screenshot', 'visual', 'click_at', 'scroll_at'):
            if self.actions.mode != 'control':
                raise RuntimeError('Control required')
            return await self.surface.visual(method, args, self.extension)
        return await self.extension(method, args)

    async def extension(self, method, args):
        if self.active is None or self.inspecting or self.dialog:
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
        allowed = self.actions.available and not self.inspecting and not self.dialog
        self.actions.access(mode if allowed else 'private')
        await self.send(dict(op='agentAccess', mode=self.actions.mode, tabId=self.active))
        await self.emit(dict(event='agent', mode=self.actions.mode, available=self.actions.available,
                             elsewhere=self.actions.elsewhere))

    async def context_changed(self):
        """End the grant. Every change of tab, DevTools, file chooser or extension connection comes here."""
        await self.access('private')

    def start_sharing(self):
        if self.actions.available and not self.dialog and self.mirroring is None:
            self.mirroring = asyncio.create_task(self.share())

    async def share(self):
        # The PTY may start later than Chromium or reconnect after a slow transfer.
        async def started(initial_url):
            launch, self.starting = self.starting, False
            if launch and initial_url and self.actions.mode == 'private':
                await self.send(dict(op='navigate', url=initial_url, tabId=self.active))
            await self.send(dict(op='sharing', stream=self.session))

        async def terminal_command(command):
            if command['op'] == 'inspector':
                await self.inspect()
                return
            await self.surface.kitty_navigate()
            await self.send(dict(command, stream=self.session, tabId=self.active))

        while not self.dialog:
            self.session += 1
            try:
                await mirror.run(self.block, self.surface, terminal_command, started, initial=self.starting)
            except (OSError, RuntimeError, ValueError, asyncio.IncompleteReadError):
                pass
            finally:
                if not self.writer.is_closing():
                    await self.send(dict(op='sharing', stream=None))
            await asyncio.sleep(1)

    async def stop_sharing(self):
        if self.mirroring:
            task = self.mirroring
            task.cancel()
            await asyncio.gather(task, return_exceptions=True)
            self.mirroring = None

    async def inspect(self):
        # The toolbar and terminal share one Chromium confirmation event.
        async with self.inspector_lock:
            if not self.dialog:
                await self.toggle_inspector()

    async def toggle_inspector(self):
        self.inspecting = True  # Remain private until the extension confirms closure.
        self.inspector_change.clear()
        await self.context_changed()
        try:
            await self.surface.inspector()
            # The extension page's port, not the keypress, confirms DevTools.
            async with asyncio.timeout(3):
                await self.inspector_change.wait()
        except (OSError, RuntimeError):
            if self.inspecting:
                await self.emit(dict(event='inspector', active=True))
                await self.emit(dict(event='error', message='Cannot confirm DevTools state. Agent access stays private until DevTools closes.'))

    async def accept(self, server):
        while True:
            connection, _ = await asyncio.get_running_loop().sock_accept(server)
            reader, writer = await asyncio.open_unix_connection(sock=connection)
            if runtime.same_user(writer):
                return reader, writer
            writer.close()

    async def receive(self, server):
        try:
            # The first start after an update or on a busy machine can be slow.
            # If Chromium exits instead, waiting for its process ends the session.
            async with asyncio.timeout(60):
                reader, self.writer = await self.accept(server)
        except TimeoutError:
            raise Stopped('Chromium did not finish starting within 60 seconds.') from None
        while True:
            try:
                await self.listen(reader)
            except (ConnectionError, ValueError, asyncio.IncompleteReadError):
                pass  # The tabs outlive the extension's worker, which connects again.
            finally:
                self.writer.close()
            self.starting = False
            self.reconnecting = True
            self.connected.clear()
            self.active = None
            await self.stop_sharing()
            await self.context_changed()
            reader, self.writer = await self.accept(server)

    async def listen(self, reader):
        while True:
            size, = struct.unpack('=I', await reader.readexactly(4))
            if not 0 < size <= 1024 * 1024:
                raise ValueError('Invalid Chromium message')
            frame = await reader.readexactly(size)
            try:
                await self.handle(json.loads(frame))
            except (AttributeError, KeyError, TypeError, ValueError, RecursionError):
                continue  # One malformed message must not end the session.

    async def handle(self, msg):
        if 'request' in msg:
            if msg['request'] == self.serial and self.pending and not self.pending.done():
                if msg.get('error') == 'timeout':
                    self.pending.set_exception(TimeoutError('Page is not responding'))
                elif msg.get('error'):
                    self.pending.set_exception(RuntimeError('Chromium declined the action'))
                else:
                    self.pending.set_result(msg['result'])
            return
        if msg['event'] == 'invalidate':
            if msg.get('tabId') == self.active:
                self.surface.invalidate()
            return
        if msg['event'] == 'download':
            await self.downloads.report(msg)
            return
        if msg['event'] == 'inspector':
            self.starting = False
            self.inspecting = msg['active']
            self.inspector_change.set()
            await self.context_changed()
        if msg['event'] == 'state':
            if not msg.get('blank') or self.active not in (None, msg['active']):
                self.starting = False
            if self.active != msg['active']:
                self.active = msg['active']
                await self.actions.ready.wait()
                await self.context_changed()
                self.start_sharing()
            self.reconnecting = False
            self.connected.set()
        # The Agent mode, downloads and the end of the session are this helper's to report.
        if msg['event'] in ('state', 'find', 'error', 'inspector'):
            await self.emit(msg)

    async def commands(self, reader):
        while line := await reader.readline():
            command = json.loads(line)
            op = command['op']
            # A late terminal handshake must not override a local choice or permission change.
            self.starting = False
            if op == 'dialog':
                self.dialog = command['active']
                await self.context_changed()
                if self.dialog:
                    await self.stop_sharing()
                else:
                    await self.surface.dialog_done()
                    if self.connected.is_set():
                        self.start_sharing()
                continue
            if self.dialog:
                continue
            if op in ('save', 'discard'):
                await self.downloads.command(op, command['guid'])
                continue
            if self.reconnecting:
                # Don't replay a click or an address long after the user gave up on it.
                if op == 'inspector':
                    await self.emit(dict(event='inspector', active=self.inspecting))
                await self.emit(dict(event='error', message='Chromium is reconnecting. Try again in a moment.'))
                continue
            await self.connected.wait()
            if op == 'agentAccess':
                # A click on a disappearing tab must never grant its successor access.
                await self.access(command['mode'] if command.get('tabId') == self.active else 'private')
            elif op == 'inspector':
                await self.inspect()
            else:
                if op in ('newTab', 'selectTab', 'closeTab') and self.actions.mode != 'private':
                    await self.context_changed()
                await self.send(command)


async def last_words(stream, kept):
    # Chromium waits when nobody reads what it says. Keep only the end of it.
    while data := await stream.read(4096):
        kept[:] = (kept + data)[-4096:]


async def run(home, chrome, display, block, reader, emit, stop, *, retry):
    extension = register(home)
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
        toolbar = Toolbar(emit, home, block, Surface(channel), retry=retry)
        server.bind(str(home / 'toolbar.sock'))
        server.listen(1)
        server.setblocking(False)
        # Fullscreen only covers the private Wayland surface. Unlike kiosk mode,
        # it keeps Chromium's built-in F12 inspector available.
        proc = await asyncio.create_subprocess_exec(
            chrome, '--ozone-platform=wayland', '--gtk-version=4', '--no-first-run', '--no-default-browser-check',
            '--start-fullscreen', f'--load-extension={extension}', 'about:blank', cwd=home,
            env=environment(home, display), start_new_session=True, stdin=asyncio.subprocess.DEVNULL,
            stdout=asyncio.subprocess.DEVNULL, stderr=asyncio.subprocess.PIPE,
            preexec_fn=lambda: libc.prctl(1, signal.SIGKILL))  # PR_SET_PDEATHSIG, if this helper is killed.
        jobs = [asyncio.create_task(coro) for coro in (
            toolbar.commands(reader), toolbar.receive(server), proc.wait(), stop.wait())]
        gate = asyncio.create_task(toolbar.actions.serve(block))
        errors = bytearray()
        listening = asyncio.create_task(last_words(proc.stderr, errors))
        try:
            done, _ = await asyncio.wait(jobs, return_when=asyncio.FIRST_COMPLETED)
            for task in done:
                task.result()
            if proc.returncode:
                raise Stopped(f'Chromium stopped unexpectedly (exit status {proc.returncode}).')
        except Stopped as error:
            # Explain only a start that failed. Later, Chromium's errors can name the sites that are open.
            if toolbar.writer is None and sys.stderr:
                await asyncio.wait([listening], timeout=.5)
                with suppress(OSError):
                    print(f'{error} Its last messages:\n{errors.decode(errors="replace").rstrip()}', file=sys.stderr, flush=True)
            raise
        finally:
            jobs += [gate, listening]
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
            with suppress(OSError):  # Some kernels leave this file out.
                while pids := children.read_text().split():
                    for pid in map(int, pids):
                        os.kill(pid, signal.SIGKILL)
                        os.waitpid(pid, 0)


async def main():
    if len(sys.argv) < 3 or sys.argv[3:] not in ([], ['--retry']):
        sys.exit('usage: tabs.py /path/to/wayland-socket block-id [--retry]')
    display = Path(sys.argv[1])
    chrome = shutil.which('chromium') or shutil.which('chromium-browser')
    if not chrome or not display.is_absolute() or not display.is_socket():
        sys.exit('Chromium and a private Wayland display are required')
    if libc.prctl(36, 1, 0, 0, 0):  # PR_SET_CHILD_SUBREAPER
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
        # Page text can hold half a surrogate pair, which UTF-8 cannot encode.
        writer.write(json.dumps(message, separators=(',', ':'), ensure_ascii=False).encode('utf-8', 'replace') + b'\n')
        async with asyncio.timeout(4):
            await writer.drain()

    try:
        sweep(Path(tempfile.gettempdir()))
        with tempfile.TemporaryDirectory(prefix='renux-tabs-') as home:
            claim(Path(home))
            await run(Path(home), chrome, display, sys.argv[2], reader, emit, stop, retry=len(sys.argv) == 4)
        await emit(dict(event='closed'))
    except Stopped as error:
        await emit(dict(event='error', message=str(error)))
    except (OSError, ValueError, RuntimeError) as error:
        reason = getattr(error, 'strerror', None) or type(error).__name__
        await emit(dict(event='error', message=f'The browser session failed: {reason}.'))
    finally:
        writer.close()


if __name__ == '__main__':
    try:
        asyncio.run(main())
    except (BrokenPipeError, ConnectionResetError):
        pass
