#!/usr/bin/python3 -IB
"""Drive one disposable Wayland Chromium over private pipes, never over TCP."""
import asyncio
import ctypes
import json
import os
from pathlib import Path
import shutil
import signal
import sys
import tempfile
from urllib.parse import urlsplit

here = Path(__file__).resolve().parent
sys.path.insert(0, str(here))
if here.parts[-3:] == ('src', 'blocks', 'web'):
    sys.path.insert(1, str(here.parents[2] / 'scripts/rex_blocks'))
from web import actions as web_actions, valid_url
import mirror
import downloads


# Let Chromium handle the link (including referrer policy) without opening a window.
LINKS = '''
if (window === top) addEventListener('click', event => {
    if (!event.isTrusted || event.defaultPrevented || event.button !== 0) return;
    const link = event.composedPath().find(node => node instanceof HTMLAnchorElement);
    if (link && link.target.toLowerCase() === '_blank' && !link.download &&
        ['http:', 'https:'].includes(link.protocol)) link.target = '_self';
}, true);
'''


class CommandError(Exception):
    pass


class Browser:
    def __init__(self, proc, emit):
        self.proc, self.emit = proc, emit
        self.serial = self.navigation = 0
        self.pending = {}
        self.page = self.target = self.main_frame = self.tools = None
        self.changed = asyncio.Event()
        self.previous = None
        self.loading = False
        self.actions = None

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
            method, p, session = msg['method'], msg['params'], msg.get('sessionId')
            if self.actions and session == self.page:
                self.actions.event(method, p)
            if method in ('Browser.downloadWillBegin', 'Browser.downloadProgress'):
                await self.downloads.event(method, p)
            elif method == 'Target.targetDestroyed':
                if p['targetId'] == self.tools:
                    self.tools = None
                    self.changed.set()
            elif method in ('Target.targetCreated', 'Target.targetInfoChanged'):
                info = p['targetInfo']
                if info['targetId'] == self.target:
                    self.changed.set()
                elif (method == 'Target.targetCreated' and info['type'] == 'page'
                      and info.get('openerId') == self.target):
                    self.send('Target.closeTarget', targetId=info['targetId'])
            elif session != self.page:
                continue
            elif method == 'Page.screencastFrame':
                mirror.frame(self, p)
            elif method == 'Page.javascriptDialogOpening':
                self.send('Page.handleJavaScriptDialog', session, accept=False)
            elif method == 'Page.frameNavigated' and 'parentId' not in p['frame']:
                self.main_frame = p['frame']['id']
                self.changed.set()
            elif p.get('frameId') == self.main_frame:
                if method in ('Page.frameStartedLoading', 'Page.frameStoppedLoading'):
                    self.loading = method == 'Page.frameStartedLoading'
                    self.changed.set()
                elif method == 'Page.navigatedWithinDocument':
                    self.changed.set()

    async def states(self):
        await self.changed.wait()
        while True:
            # A JS-only title change doesn't always produce targetInfoChanged.
            try:
                await asyncio.wait_for(self.changed.wait(), .75)
            except TimeoutError:
                pass
            self.changed.clear()
            try:
                history = await self.call('Page.getNavigationHistory', self.page)
            except CommandError:
                # A navigation can briefly detach the old renderer.
                continue
            index = history['currentIndex']
            if not 0 <= index < len(history['entries']):
                continue
            entry = history['entries'][index]
            url = entry['url']
            title = ''.join(c for c in entry['title'][:1024] if c.isprintable())
            blank = url in ('about:blank', 'data:text/html,')
            # The address-entry limit must never hide an already committed document.
            display = url if valid_url(url) else ''
            if not display and not blank and url.startswith(('https://', 'http://')):
                origin = urlsplit(url)
                display = f'{origin.scheme}://{origin.netloc.rsplit("@", 1)[-1][:512]}/…'
            state = dict(event='state', url=display, blank=blank, title='' if blank else title,
                         back=index > 0, forward=index + 1 < len(history['entries']),
                         loading=self.loading, inspector=self.tools is not None)
            if state != self.previous:
                self.previous = state
                await self.emit(state)

    async def start(self):
        targets = await self.call('Target.getTargets')
        self.target = next((t['targetId'] for t in targets['targetInfos'] if t['type'] == 'page'), None)
        if self.target is None:
            raise CommandError('Chromium did not create a page.')
        await self.downloads.start()
        result = await self.call('Target.attachToTarget', targetId=self.target, flatten=True)
        self.page = result['sessionId']
        await self.call('Page.enable', self.page)
        await self.call('Page.setInterceptFileChooserDialog', self.page, enabled=True, cancel=True)
        await self.call('Page.addScriptToEvaluateOnNewDocument', self.page,
                        worldName='renux-links', source=LINKS)
        tree = await self.call('Page.getFrameTree', self.page)
        self.main_frame = tree['frameTree']['frame']['id']
        await self.call('Target.setDiscoverTargets', discover=True)
        self.changed.set()

    async def command(self, cmd):
        op = cmd['op']
        if op == 'navigate' and valid_url(cmd['url']):
            # Don't block Stop or EOF on a server that hasn't sent its headers.
            self.navigation = self.send('Page.navigate', self.page, url=cmd['url'])
            async with asyncio.timeout(5):
                await self.proc.stdin.drain()
        elif op in ('back', 'forward'):
            history = await self.call('Page.getNavigationHistory', self.page)
            index = history['currentIndex'] + (1 if op == 'forward' else -1)
            if 0 <= index < len(history['entries']):
                await self.call('Page.navigateToHistoryEntry', self.page, entryId=history['entries'][index]['id'])
        elif op in ('reload', 'stop'):
            await self.call('Page.reload' if op == 'reload' else 'Page.stopLoading', self.page)
        elif op in ('saveDownload', 'cancelDownload'):
            await self.downloads.command(cmd)
        elif op == 'inspector':
            try:
                if self.tools is None:
                    result = await self.call('Target.openDevTools', targetId=self.target)
                    self.tools = result['targetId']
                else:
                    await self.call('Target.closeTarget', targetId=self.tools)
                    self.tools = None
            finally:
                # GTK grants a second toplevel before F12; revoke it even on failure.
                self.previous = None
                self.changed.set()
        elif op == 'find' and isinstance(cmd['text'], str) and len(cmd['text']) <= 4096:
            if not all(type(cmd.get(flag, False)) is bool for flag in ('next', 'backward')):
                raise ValueError
            script = '' if cmd.get('next') and cmd['text'] else 'getSelection().removeAllRanges();'
            if cmd['text']:
                backwards = 'true' if cmd.get('backward') else 'false'
                script += f'window.find({json.dumps(cmd["text"])},false,{backwards},true)'
            # Don't hand search terms to a page's replacement for window.find.
            world = await self.call('Page.createIsolatedWorld', self.page,
                                    frameId=self.main_frame, worldName='renux-find')
            result = await self.call('Runtime.evaluate', self.page, expression=script,
                                     contextId=world['executionContextId'], timeout=1000)
            await self.emit(dict(event='find', text=cmd['text'], matched=bool(result['result'].get('value'))))
        else:
            raise ValueError

    async def commands(self, reader):
        await self.start()
        async with mirror.serve(self) as available, web_actions.serve(self, available=available) as actions:
            self.actions = actions
            if not available and os.getenv('RENUX_BROWSER_BLOCK'):
                await self.emit(dict(event='unshared'))
            # Ordinary CDP calls can stall on a busy renderer. Never queue a
            # revocation behind them, or let an obsolete grant overtake it.
            queue = asyncio.Queue(64)
            worker = asyncio.create_task(self.toolbar(queue))
            try:
                while line := await reader.readline():
                    cmd = json.loads(line)
                    if cmd['op'] == 'agentAccess':
                        try:
                            # An older toolbar only offered a grant for the displayed site.
                            if cmd['mode'] != 'private' and cmd.get('scope') != 'pane':
                                raise ValueError('Restart Renux to enable pane access.')
                            await actions.access(cmd['mode'])
                        except (ValueError, CommandError) as error:
                            await self.emit(dict(event='error', message=str(error)))
                    elif cmd['op'] == 'agentDecision':
                        actions.decide(cmd['id'], cmd['allow'])
                    elif cmd['op'] == 'terminal':
                        if cmd['show'] and actions.mode != 'private':
                            await actions.access('private')
                        if available:
                            action = b'address' if cmd['blank'] else b'show'
                            if not mirror.switch(action if cmd['show'] else b'hide') and cmd['show']:
                                await self.emit(dict(event='error', message='Older terminal: press v then Enter to join this page.'))
                    elif not queue.full():
                        queue.put_nowait(cmd)
                    else:
                        await self.emit(dict(event='error', message='Chromium is busy. Try again.'))
            finally:
                worker.cancel()
                await asyncio.gather(worker, return_exceptions=True)

    async def toolbar(self, queue):
        while True:
            cmd = await queue.get()
            try:
                await self.command(cmd)
            except (ValueError, TypeError, KeyError, RecursionError, OverflowError):
                await self.emit(dict(event='error', message='Invalid browser command.'))
            except (CommandError, TimeoutError) as error:
                await self.emit(dict(event='error', message=str(error) or 'Chromium timed out.'))


async def run(display, reader, emit):
    chrome = shutil.which('chromium') or shutil.which('chromium-browser')
    shell = shutil.which('sh')
    if not chrome or not shell:
        raise CommandError('Install Chromium and sh to use this view.')
    with tempfile.TemporaryDirectory(prefix='renux-', dir='/tmp') as home:
        env = dict(HOME=home, PATH=os.defpath, TMPDIR=home, XDG_RUNTIME_DIR=home,
                   WAYLAND_DISPLAY=str(display), XDG_SESSION_TYPE='wayland', LANG='C.UTF-8')
        # App-mode DevTools gets its own Wayland surface, displayed inside the same pane.
        # Chromium uses fds 3/4 for DevTools; leave its normal stdin/stdout disconnected.
        proc = await asyncio.create_subprocess_exec(
            shell, '-c', 'exec "$@" 3<&0 4>&1 </dev/null >/dev/null', 'sh', chrome,
            # Chromium 159 ignores --app=about:blank and opens the full New Tab UI.
            '--ozone-platform=wayland', '--remote-debugging-pipe', '--app=data:text/html,',
            '--no-first-run', '--no-default-browser-check', f'--user-data-dir={home}/profile',
            '--disable-background-networking', '--disable-extensions', '--disable-sync',
            cwd=home, env=env, stdin=asyncio.subprocess.PIPE, stdout=asyncio.subprocess.PIPE,
            stderr=asyncio.subprocess.DEVNULL, limit=32 * 1024 * 1024, start_new_session=True)
        browser = Browser(proc, emit)
        browser.downloads = downloads.Downloads(browser, home)
        tasks = [asyncio.create_task(coro) for coro in
                 (browser.receive(), browser.states(), browser.commands(reader), proc.wait())]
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
                await asyncio.wait_for(proc.wait(), 1)
            except TimeoutError:
                if proc.returncode is None:
                    proc.kill()
                await proc.wait()
            # Reap detached helpers (including crashpad) even outside the process group.
            children = Path('/proc/thread-self/children')
            while pids := children.read_text().split():
                for pid in map(int, pids):
                    os.kill(pid, signal.SIGKILL)
                    os.waitpid(pid, 0)


async def main():
    if len(sys.argv) != 2:
        sys.exit('usage: child.py /path/to/wayland-socket')
    display = Path(sys.argv[1])
    if not display.is_absolute() or not display.is_socket():
        sys.exit('expected an absolute Wayland socket path')
    if ctypes.CDLL(None).prctl(36, 1, 0, 0, 0):  # PR_SET_CHILD_SUBREAPER
        sys.exit('cannot supervise Chromium descendants')
    loop = asyncio.get_running_loop()
    reader = asyncio.StreamReader(limit=64 * 1024)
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
        await run(display, reader, emit)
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
