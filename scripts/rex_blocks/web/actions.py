"""Rex methods for one disposable browser. Only the owner UI grants access."""
import asyncio
from contextlib import asynccontextmanager, ExitStack, suppress
import json
import os
import secrets
import socket
import struct

from . import diagnostics, dom, method as _method, web_origin as _origin
from .runtime import bind, endpoint


_POINT = dict(revision={'type': 'string', 'minLength': 24, 'maxLength': 24},
              x={'type': 'integer', 'minimum': 0}, y={'type': 'integer', 'minimum': 0})
METHODS = {
    'visual': _method('Control: capture visible pixels for a single point action. Returns JPEG, width, height and revision.'),
    'click_at': _method('Click a point in a fresh visual capture, in image pixels from the top left.', **_POINT),
    'scroll_at': _method('Scroll at a visual point; positive dy scrolls down.', **_POINT,
                         dy={'type': 'integer', 'minimum': -2000, 'maximum': 2000}),
    'page': _method('Read pane mode, blank state and location without query or fragment.'),
    'open': _method('Open an HTTP(S) URL in the controlled pane, including from its start screen.', url={'type': 'string', 'maxLength': 4096}),
    'back': _method('Request the previous web page.'),
    'forward': _method('Request the next web page.'),
    'reload': _method('Request a page reload.'),
    'stop': _method('Stop loading the approved page.'),
    'set_viewport': _method('Request a test viewport in CSS pixels. Use two zeros to restore native size.',
                            width={'type': 'integer', 'minimum': 0, 'maximum': 2560},
                            height={'type': 'integer', 'minimum': 0, 'maximum': 2560}),
    **dom.METHODS,
    **diagnostics.METHODS,
}
_READ = {'page', 'snapshot', 'read', 'selection', 'links', 'forms', 'inspect', 'wait',
         'viewport', 'performance', 'console', 'network', 'screenshot'}
_LIMIT = 60 * 1024


def _validate(method, args):
    if not isinstance(method, str) or method not in METHODS or not isinstance(args, dict):
        raise ValueError('Unknown browser action')
    if method in dom.METHODS:
        return dom.validate(method, args)
    if method in ('click_at', 'scroll_at'):
        if (args.keys() != METHODS[method]['input_schema']['properties'].keys()
                or not isinstance(args['revision'], str) or len(args['revision']) != 24
                or any(type(args[k]) is not int or args[k] < 0 for k in ('x', 'y'))
                or (method == 'scroll_at' and (type(args['dy']) is not int or not 0 < abs(args['dy']) <= 2000))):
            raise ValueError('Expected a visual revision and integer image coordinates')
    elif method == 'set_viewport':
        if (args.keys() != {'width', 'height'} or not all(type(v) is int for v in args.values())
                or any(args.values()) and not all(240 <= v <= 2560 for v in args.values())):
            raise ValueError('Expected width and height of 240–2560, or two zeros')
    elif method == 'open':
        if args.keys() != {'url'} or not isinstance(args['url'], str) or len(args['url']) > 4096:
            raise ValueError('Expected an HTTP or HTTPS URL')
    elif args:
        raise ValueError('Unexpected browser action arguments')


async def request(block_id, method, args):
    _validate(method, args)
    data = json.dumps([method, args], allow_nan=False).encode() + b'\n'
    if len(data) > _LIMIT:
        raise ValueError('Browser action too large')
    try:
        path = endpoint(block_id, '.actions.sock')
        if not path:
            raise RuntimeError('Browser actions require a private runtime directory')
        async with asyncio.timeout(14):
            reader, writer = await asyncio.open_unix_connection(path, limit=_LIMIT)
            try:
                writer.write(data)
                await writer.drain()
                result = json.loads(await reader.readline())
            finally:
                writer.close()
    except TimeoutError:
        raise RuntimeError('Browser action timed out. Check the page before retrying.') from None
    except (OSError, ValueError):
        raise RuntimeError('No live browser controller for this block') from None
    if 'error' in result:
        raise RuntimeError(result['error'])
    return result['result']


class Actions:
    def __init__(self, browser):
        self.browser = browser
        self.dom = dom.DOM(browser)
        self.diagnostics = diagnostics.Diagnostics(browser)
        self.mode = 'private'
        self.enabled = False
        self.resized = False
        self.terminal_origin = None
        self.pending = self.current = self.transition = None
        self.epoch = 0
        self.main = getattr(browser, 'main_frame', None)
        self.clients = set()
        self.grants = asyncio.Lock()

    async def status(self, activity='', ident='', summary=''):
        await self.browser.emit(dict(event='agent', mode=self.mode, activity=activity, id=ident, summary=summary))

    def configure_terminal(self, origin, check):
        if self.enabled and origin and _origin(origin) == origin:
            self.terminal_origin = origin
            self.check_terminal = check

    def invalidate(self):
        self.epoch += 1
        if self.resized:
            self.browser.send('Emulation.clearDeviceMetricsOverride', self.browser.page)
            self.resized = False
        self.dom.reset()
        self.diagnostics.reset()
        if self.pending:
            self.decide(self.pending[0], False)
        if self.current and self.current != asyncio.current_task():
            self.current.cancel()

    def event(self, method, params):
        if method == 'Page.frameNavigated' and 'parentId' not in params['frame']:
            frame = params['frame']
            self.main = frame['id']
            self.invalidate()
            origin = _origin(frame['url']) if not frame.get('unreachableUrl') else None
            # Only standalone grants are tied to a specific origin.
            if self.terminal_origin and self.mode != 'private' and self.terminal_origin != origin:
                self.mode = 'private'
                self.schedule('private')
            elif self.terminal_origin and self.terminal_origin == origin and self.mode == 'private':
                self.schedule('observe')
        elif method == 'Page.navigatedWithinDocument' and params['frameId'] == self.main:
            self.invalidate()
        elif self.mode != 'private':
            self.diagnostics.event(method, params)

    def schedule(self, mode):
        # Never await a protocol reply inside the protocol receive loop.
        async def apply():
            with suppress(Exception):
                await self.access(mode)
        if self.transition:
            self.transition.cancel()
        self.transition = asyncio.create_task(apply())

    async def frame(self):
        tree = await self.browser.call('Page.getFrameTree', self.browser.page)
        return tree['frameTree']['frame']

    async def access(self, mode):
        if mode not in ('private', 'observe', 'control'):
            raise ValueError('Invalid access mode')
        async with self.grants:
            self.invalidate()
            self.mode = 'private'
            self.dom.origin = None
            epoch = self.epoch
            try:
                if mode == 'private':
                    if self.diagnostics.enabled:
                        await self.diagnostics.disable()
                    return
                if not self.enabled:
                    raise ValueError('Another view owns this block, or its action socket is unavailable')
                if self.terminal_origin:
                    frame = await self.frame()
                    if (mode != 'observe' or frame.get('unreachableUrl')
                            or _origin(frame['url']) != self.terminal_origin
                            or self.check_terminal() != self.terminal_origin):
                        raise ValueError('This origin is not approved')
                await self.diagnostics.enable()
                if self.terminal_origin and epoch != self.epoch:
                    raise ValueError('Page changed while granting access')
                if getattr(self.browser, 'mirrored', False):
                    raise ValueError('Leave the Kitty view before granting access')
                self.mode = mode
            except Exception:
                if self.diagnostics.enabled:
                    await self.diagnostics.disable()
                raise
            finally:
                await self.status('Ready' if self.mode != 'private' else 'Access revoked')

    def decide(self, ident, allow):
        if self.pending and ident == self.pending[0] and not self.pending[1].done():
            self.pending[1].set_result(allow is True)

    async def confirm_screenshot(self, origin):
        if self.terminal_origin:
            raise ValueError('Approval requires a local graphical browser')
        token = secrets.token_hex(12)
        answer = asyncio.get_running_loop().create_future()
        self.pending = token, answer
        try:
            summary = f'{origin} · screenshot'
            # Escape invisible controls rather than silently changing an approval.
            await self.status('screenshot', token, ''.join(c if c.isprintable() else ascii(c)[1:-1] for c in summary))
            if not await asyncio.wait_for(answer, 9):
                raise ValueError('Browser action denied')
        finally:
            self.pending = None

    async def run(self, method, args):
        if self.terminal_origin and self.check_terminal() != self.terminal_origin:
            await self.access('private')
            raise ValueError('The standalone grant was removed')
        await self.status(method)
        if self.mode == 'private':
            raise ValueError('Agent access is Private. The user can change it at the bottom left of the browser.')
        if self.mode != 'control' and method not in _READ:
            raise ValueError('This action requires Control access')
        if method == 'open':
            if not _origin(args['url']):
                raise ValueError('Expected an HTTP or HTTPS address')
            self.browser.send('Page.navigate', self.browser.page, url=args['url'])
            return {'requested': True}
        if method == 'stop':
            self.browser.send('Page.stopLoading', self.browser.page)
            return {'requested': True}
        frame = await self.frame()
        failed = bool(frame.get('unreachableUrl'))
        address = frame.get('unreachableUrl') or frame['url']
        origin = _origin(address)
        if self.terminal_origin and (failed or self.terminal_origin != origin):
            raise ValueError('This origin is not approved')
        if not origin:
            if method == 'page' and address in ('about:blank', 'data:text/html,'):
                return dict(url='', title='', blank=True, back=False, forward=False,
                            mode=self.mode, loading=getattr(self.browser, 'loading', False))
            raise ValueError('Open an HTTP or HTTPS page first')
        if failed and method not in ('page', 'back', 'forward', 'reload'):
            raise ValueError('Page could not be loaded')
        if method in ('visual', 'click_at', 'scroll_at'):
            return await self.diagnostics.visual(method, args)
        if self.mode == 'observe' and method == 'screenshot':
            await self.confirm_screenshot(origin)
        if method == 'set_viewport':
            self.diagnostics.invalidate_visual()
            self.dom.reset()
            if args['width']:
                self.resized = True
                await self.browser.call('Emulation.setDeviceMetricsOverride', self.browser.page,
                                        mobile=False, deviceScaleFactor=0, **args)
            else:
                await self.browser.call('Emulation.clearDeviceMetricsOverride', self.browser.page)
                self.resized = False
            return await self.diagnostics.run('viewport', {})
        if method in dom.METHODS:
            self.dom.origin = origin
            return await self.dom.run(method, args)
        if method in diagnostics.METHODS:
            return await self.diagnostics.run(method, args)
        if method in ('page', 'back', 'forward'):
            h = await self.browser.call('Page.getNavigationHistory', self.browser.page)
            entries, i = h['entries'], h['currentIndex']
            def allowed(index):
                site = _origin(entries[index]['url']) if 0 <= index < len(entries) else None
                return site is not None and (not self.terminal_origin or site == self.terminal_origin)
            if not allowed(i) or _origin(entries[i]['url']) != origin:
                raise ValueError('Page changed')
            if method == 'page':
                return dict(url=address.split('?', 1)[0].split('#', 1)[0], failed=failed,
                            title=''.join(c for c in entries[i]['title'][:512] if c.isprintable()),
                            back=allowed(i-1), forward=allowed(i+1), mode=self.mode, blank=False,
                            loading=getattr(self.browser, 'loading', False))
            target = i + (1 if method == 'forward' else -1)
            if not allowed(target):
                raise ValueError('No web page in that direction')
            self.browser.send('Page.navigateToHistoryEntry', self.browser.page, entryId=entries[target]['id'])
        elif method == 'reload':
            self.browser.send('Page.reload', self.browser.page)
        else:
            raise ValueError('Unknown browser action')
        return {'requested': True}

    async def client(self, reader, writer):
        task = asyncio.current_task()
        try:
            async with asyncio.timeout(13):
                method, args = json.loads(await reader.readline())
                _validate(method, args)
                if self.current:
                    raise ValueError('Another browser action is pending')
                if self.mode == 'private':
                    raise ValueError('Agent access is Private')
                epoch = self.epoch
                self.current = asyncio.create_task(self.run(method, args))
                closed = asyncio.create_task(reader.read(1))
                try:
                    done, _ = await asyncio.wait((closed, self.current), return_when=asyncio.FIRST_COMPLETED)
                    if closed in done:
                        return
                    if self.current.cancelled():
                        raise ValueError('Page or permission changed. Check the page before retrying.')
                    result = self.current.result()
                    if self.mode == 'private' or self.epoch != epoch:
                        raise ValueError('Page or permission changed. Check the page before retrying.')
                    payload = json.dumps({'result': result}, allow_nan=False).encode()
                    if len(payload) > _LIMIT - 2:
                        raise ValueError('Result exceeds the browser action limit')
                    writer.write(payload + b'\n')
                finally:
                    closed.cancel()
                    self.current.cancel()
                    await asyncio.gather(closed, self.current, return_exceptions=True)
                    self.current = None
                    await self.status(method if self.mode != 'private' else '')
        except (ValueError, TimeoutError) as exc:
            message = 'Browser action timed out' if isinstance(exc, TimeoutError) else str(exc)[:200]
            writer.write(json.dumps({'error': message}).encode() + b'\n')
        except Exception:
            writer.write(b'{"error":"Browser action unavailable. Check the page and retry."}\n')
        finally:
            self.clients.discard(task)
            writer.close()


@asynccontextmanager
async def serve(browser, *, available=True):
    actions = Actions(browser)
    block = os.getenv('RENUX_BROWSER_BLOCK') or os.getenv('REX_BLOCK', '')
    def accept(reader, writer):
        peer = writer.get_extra_info('socket')
        _, uid, _ = struct.unpack('iII', peer.getsockopt(socket.SOL_SOCKET, socket.SO_PEERCRED, 12))
        if not actions.enabled or uid != os.getuid() or len(actions.clients) >= 4:
            writer.close()
            return
        task = asyncio.create_task(actions.client(reader, writer))
        actions.clients.add(task)
    with ExitStack() as stack:
        server = None
        if available:
            with suppress(OSError):
                if path := endpoint(block, '.actions.sock'):
                    server = await asyncio.start_unix_server(accept, sock=bind(path, stack), limit=_LIMIT)
                    actions.enabled = True
        try:
            yield actions
        finally:
            actions.enabled = False
            if server:
                server.close()
            pending = list(actions.clients)
            if actions.transition:
                pending.append(actions.transition)
            for task in pending:
                task.cancel()
            await asyncio.gather(*pending, return_exceptions=True)
