#!/usr/bin/env python3
"""Disposable terminal Chromium. JSON lines in, PNG frames out."""
import asyncio
import json
import os
from pathlib import Path
import shutil
import signal
import stat
import sys
import tempfile

if __name__ == '__main__':
    # -I excludes the package parent, and the working directory is untrusted.
    sys.path.insert(0, str(Path(__file__).resolve().parent.parent))
from web import actions as web_actions, valid_url, web_origin


_LIMIT = 32 * 1024 * 1024


def _approved_origin():
    # The PTY and Rex API are shared. Only the host user's config can grant access.
    block = os.getenv('REX_BLOCK')
    if not block:
        return
    try:
        root = Path(os.getenv('XDG_CONFIG_HOME') or Path.home() / '.config')
        if not root.is_absolute():
            return
        folder = root / 'renux'
        for directory in (root, folder):
            info = directory.lstat()
            if not stat.S_ISDIR(info.st_mode) or info.st_uid != os.getuid() or info.st_mode & 0o022:
                return
        fd = os.open(folder / 'browser-access.json', os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK | os.O_NOCTTY)
        try:
            info = os.fstat(fd)
            if info.st_uid != os.getuid() or info.st_mode != (stat.S_IFREG | 0o600) or info.st_size > 1024:
                return
            data = os.read(fd, 1025)
        finally:
            os.close(fd)
        if len(data) != info.st_size:
            return
        grant = json.loads(data)
        if not isinstance(grant, dict) or grant.keys() != {'block_id', 'origin'} or grant['block_id'] != block:
            return
        origin = grant['origin']
        if origin and origin == web_origin(origin):
            return origin
    except (OSError, RuntimeError, ValueError, RecursionError):
        return


class CommandError(Exception):
    pass


class Browser:
    def __init__(self, proc, emit):
        self.proc, self.emit = proc, emit
        self.serial = self.navigation = 0
        self.pending = {}
        self.page = self.actions = None

    def send(self, method, session=None, **params):
        self.serial += 1
        request = dict(id=self.serial, method=method, params=params)
        if session:
            request['sessionId'] = session
        self.proc.stdin.write(json.dumps(request, allow_nan=False).encode() + b'\0')
        return self.serial

    async def call(self, method, session=None, **params):
        seq = self.send(method, session, **params)
        future = self.pending[seq] = asyncio.get_running_loop().create_future()
        try:
            async with asyncio.timeout(8):
                await self.proc.stdin.drain()
                reply = await future
        finally:
            del self.pending[seq]
        if 'error' in reply:
            raise CommandError('Chromium could not complete this action.')
        return reply['result']

    async def receive(self):
        while True:
            raw = await self.proc.stdout.readuntil(b'\0')
            msg = json.loads(raw[:-1])
            if 'id' in msg:
                future = self.pending.get(msg['id'])
                if future and not future.done():
                    future.set_result(msg)
                elif msg['id'] == self.navigation:
                    reason = msg.get('result', {}).get('errorText')
                    if 'error' in msg or (reason and reason != 'net::ERR_ABORTED'):
                        await self.emit(dict(event='error', message='Page could not be loaded.'))
                continue
            method, p = msg['method'], msg['params']
            if self.actions is not None and self.page is not None and msg.get('sessionId') == self.page:
                self.actions.event(method, p)
            if method == 'Page.screencastFrame':
                await self.emit(dict(event='frame', data=p['data']))
                self.send('Page.screencastFrameAck', self.page, sessionId=p['sessionId'])
            elif method == 'Page.javascriptDialogOpening':
                self.send('Page.handleJavaScriptDialog', self.page, accept=False)
            elif method == 'Target.targetCreated' and p['targetInfo'].get('openerId') == self.target:
                self.send('Target.closeTarget', targetId=p['targetInfo']['targetId'])

    async def start(self):
        targets = await self.call('Target.getTargets')
        self.target = next((t['targetId'] for t in targets['targetInfos'] if t['type'] == 'page'), None)
        if self.target is None:
            raise CommandError('Chromium did not create a page.')
        await self.call('Browser.setDownloadBehavior', behavior='deny')
        result = await self.call('Target.attachToTarget', targetId=self.target, flatten=True)
        self.page = result['sessionId']
        await self.call('Page.enable', self.page)
        await self.call('Emulation.setFocusEmulationEnabled', self.page, enabled=True)
        await self.call('Page.setInterceptFileChooserDialog', self.page, enabled=True)
        await self.call('Target.setDiscoverTargets', discover=True, filter=[{'type': 'page'}])

    async def command(self, cmd):
        cmd = cmd.copy()
        op = cmd.pop('op')
        if op == 'resize':
            w, h = cmd['width'], cmd['height']
            if not all(type(n) is int and 1 <= n <= 4096 for n in (w, h)) or w * h > 5_000_000:
                raise ValueError
            await self.call('Page.stopScreencast', self.page)
            await self.call('Emulation.setDeviceMetricsOverride', self.page, mobile=False,
                            width=w, height=h, deviceScaleFactor=1)
            await self.call('Page.startScreencast', self.page, format='png', maxWidth=w, maxHeight=h)
        elif op == 'navigate' and valid_url(cmd['url']):
            # Don't block EOF on a server that hasn't sent its headers.
            self.navigation = self.send('Page.navigate', self.page, url=cmd['url'])
            async with asyncio.timeout(5):
                await self.proc.stdin.drain()
        elif op in ('back', 'forward'):
            history = await self.call('Page.getNavigationHistory', self.page)
            index = history['currentIndex'] + (1 if op == 'forward' else -1)
            if 0 <= index < len(history['entries']):
                await self.call('Page.navigateToHistoryEntry', self.page, entryId=history['entries'][index]['id'])
        elif op == 'reload':
            await self.call('Page.reload', self.page)
        elif op == 'text' and isinstance(cmd['text'], str):
            await self.call('Input.insertText', self.page, text=cmd['text'])
        elif op == 'mouse':
            await self.call('Input.dispatchMouseEvent', self.page, **cmd)
        elif op == 'key':
            await self.call('Input.dispatchKeyEvent', self.page, **cmd)
        else:
            raise ValueError

    async def commands(self, reader):
        await self.start()
        async with web_actions.serve(self) as actions:
            self.actions = actions
            if origin := _approved_origin():
                actions.configure_terminal(origin, _approved_origin)
            try:
                await self._commands(reader)
            finally:
                self.actions = None

    async def _commands(self, reader):
        while line := await reader.readline():
            try:
                cmd = json.loads(line)
                if not isinstance(cmd, dict):
                    raise ValueError
                await self.command(cmd)
            except (ValueError, TypeError, KeyError, RecursionError, OverflowError):
                await self.emit(dict(event='error', message='Invalid browser command.'))
            except CommandError as error:
                await self.emit(dict(event='error', message=str(error)))


async def run(reader, emit):
    chrome = shutil.which('chromium') or shutil.which('chromium-browser')
    if not chrome:
        raise CommandError('Install Chromium to use this view.')
    with tempfile.TemporaryDirectory(prefix='renux-chromium-') as home:
        # Chromium expects its private debugging pipe on fds 3/4. Keep the asyncio
        # subprocess transports, without a preexec_fn or any listening socket.
        proc = await asyncio.create_subprocess_exec(
            '/bin/sh', '-c', 'exec "$@" 3<&0 4>&1 </dev/null >/dev/null', 'sh', chrome,
            '--remote-debugging-pipe', '--headless', '--user-data-dir=' + home + '/profile',
            '--no-first-run', '--no-default-browser-check', '--disable-background-networking',
            '--disable-extensions', '--disable-sync', 'about:blank', cwd=home,
            env=dict(HOME=home, TMPDIR=home, LANG='C.UTF-8', PATH=os.defpath),
            stdin=asyncio.subprocess.PIPE, stdout=asyncio.subprocess.PIPE,
            stderr=asyncio.subprocess.DEVNULL, limit=_LIMIT, start_new_session=True)
        browser = Browser(proc, emit)
        tasks = [asyncio.create_task(browser.receive()), asyncio.create_task(browser.commands(reader))]
        try:
            done, _ = await asyncio.wait(tasks, return_when=asyncio.FIRST_COMPLETED)
            for task in done:
                task.result()
        finally:
            for task in tasks:
                task.cancel()
            await asyncio.gather(*tasks, return_exceptions=True)
            proc.stdin.close()
            try:
                await asyncio.wait_for(proc.wait(), 2)
            except TimeoutError:
                if proc.returncode is None:
                    os.killpg(proc.pid, signal.SIGKILL)
                await proc.wait()


async def main():
    # Only the GTK helper uses this override. Standalone grants belong to REX_BLOCK.
    os.environ.pop('RENUX_BROWSER_BLOCK', None)
    loop = asyncio.get_running_loop()
    reader = asyncio.StreamReader(limit=1024 * 1024)
    await loop.connect_read_pipe(lambda: asyncio.StreamReaderProtocol(reader), sys.stdin.buffer)
    transport, protocol = await loop.connect_write_pipe(asyncio.streams.FlowControlMixin, sys.stdout.buffer)
    writer = asyncio.StreamWriter(transport, protocol, None, loop)

    async def emit(message):
        writer.write(json.dumps(message, separators=(',', ':')).encode() + b'\n')
        async with asyncio.timeout(5):
            await writer.drain()

    for sig in (signal.SIGTERM, signal.SIGHUP):
        loop.add_signal_handler(sig, asyncio.current_task().cancel)
    try:
        await run(reader, emit)
    except (OSError, EOFError, ValueError, asyncio.LimitOverrunError, RuntimeError, CommandError) as error:
        message = str(error) if isinstance(error, CommandError) else 'Chromium unavailable or stopped responding.'
        await emit(dict(event='error', message=message))
    finally:
        writer.close()


if __name__ == '__main__':
    try:
        asyncio.run(main())
    except (BrokenPipeError, ConnectionResetError, asyncio.CancelledError):
        pass
