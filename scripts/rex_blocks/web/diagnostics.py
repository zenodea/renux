"""Bounded diagnostics for an explicitly approved web page."""
import asyncio
import base64
from collections import deque
import secrets
import struct

from . import method as _method


METHODS = {
    'viewport': _method('Read the visual viewport in CSS pixels and its scale.'),
    'performance': _method('Read Chromium rendering counters and cumulative durations in seconds.'),
    'console': _method('Recent console levels, source line/column and counts, without messages.'),
    'network': _method('Recent HTTP method, status, type and ms to response or failure. No URLs or content.'),
    'screenshot': _method('Request a scaled JPEG of the visible viewport (base64); refuses forms and frames.'),
}

_METRICS = {'Nodes', 'Documents', 'Frames', 'LayoutCount', 'RecalcStyleCount',
            'LayoutDuration', 'RecalcStyleDuration', 'ScriptDuration', 'TaskDuration'}
_TYPES = {'Document', 'Stylesheet', 'Image', 'Media', 'Font', 'Script', 'XHR', 'Fetch',
          'EventSource', 'WebSocket', 'Manifest', 'Preflight', 'Ping'}
_VERBS = {'GET', 'POST', 'HEAD', 'OPTIONS', 'PUT', 'PATCH', 'DELETE'}
_LEVELS = {'log', 'info', 'warning', 'error', 'debug', 'assert', 'trace'}
_BLOCKED = ('form, input, select, textarea, [contenteditable], [role="textbox"], '
            'fencedframe, object, embed')


class Diagnostics:
    def __init__(self, browser):
        self.browser = browser
        self.enabled = False
        self.reset()

    def reset(self):
        self.console = deque(maxlen=64)
        self.network = deque(maxlen=64)
        self.pending = {}
        self.invalidate_visual()

    def invalidate_visual(self):
        self.frames = object()
        self.capture = None

    async def _call(self, method, **params):
        return await self.browser.call(method, self.browser.page, **params)

    async def enable(self):
        if not self.enabled:
            try:
                # Runtime replays old logs during enable. Ignore them until the reply.
                await self._call('Runtime.enable')
                await self._call('Network.enable', maxPostDataSize=0, maxTotalBufferSize=0,
                                 maxResourceBufferSize=0)
                await self._call('Performance.enable')
            except BaseException:
                await self.disable()
                raise
            self.enabled = True

    async def disable(self):
        self.enabled = False
        self.reset()
        # Send all three even if an individual domain rejects the request.
        await asyncio.gather(*(self._call(domain + '.disable')
                               for domain in ('Runtime', 'Network', 'Performance')))

    def event(self, method, params):
        if not self.enabled:
            return
        if method in ('Page.frameNavigated', 'Page.navigatedWithinDocument', 'Page.frameAttached', 'Page.frameDetached'):
            # Child frames can swap documents without changing a single pixel.
            self.invalidate_visual()
        elif method == 'Runtime.consoleAPICalled':
            level = params['type']
            frames = params.get('stackTrace', {}).get('callFrames', [])
            frame = frames[0] if frames else {}
            entry = dict(level=level if level in _LEVELS else 'other',
                         line=frame.get('lineNumber', -1) + 1,
                         column=frame.get('columnNumber', -1) + 1)
            if self.console and entry.items() <= self.console[-1].items():
                self.console[-1]['count'] += 1
            else:
                self.console.append(dict(entry, count=1))
        elif method == 'Network.requestWillBeSent':
            if len(self.pending) >= 128:
                self.pending.pop(next(iter(self.pending)))
            verb = params['request']['method']
            self.pending[params['requestId']] = (params['timestamp'], verb if verb in _VERBS else 'OTHER')
        elif method in ('Network.responseReceived', 'Network.loadingFailed'):
            request = self.pending.pop(params['requestId'], None)
            if request:
                start, verb = request
                kind = params['type']
                self.network.append(dict(method=verb, type=kind if kind in _TYPES else 'Other',
                                         status=params.get('response', {}).get('status'),
                                         duration_ms=round((params['timestamp'] - start) * 1000)))

    async def _viewport(self):
        v = (await self._call('Page.getLayoutMetrics'))['cssVisualViewport']
        return dict(width=v['clientWidth'], height=v['clientHeight'], x=v['pageX'],
                    y=v['pageY'], scale=v['scale'])

    async def _count(self, query):
        # Only request counts, never field values or document markup.
        search = await self._call('DOM.performSearch', query=query)
        await self._call('DOM.discardSearchResults', searchId=search['searchId'])
        return search['resultCount']

    async def _check_controls(self, visual):
        if await self._count(_BLOCKED if visual else _BLOCKED + ', iframe, frame'):
            error = ValueError if visual else RuntimeError
            raise error('Cannot capture a page with forms, editable controls or restricted frames.')
        if visual:
            # Out-of-process frames are not covered by this target's DOM search.
            tree = (await self._call('Page.getFrameTree'))['frameTree']
            frames = [tree]
            for node in frames:
                frames.extend(node.get('childFrames', []))
            if await self._count('iframe, frame') != len(frames) - 1:
                raise ValueError('Cannot verify all embedded frames')

    async def _screenshot(self, visual=False):
        clip = await self._viewport()
        size = max(clip['width'], clip['height'])
        await self._call('DOM.enable')
        try:
            for bound in (800, 400, 200):
                clip['scale'] = min(1, bound / max(1, size))
                await self._check_controls(visual)
                image = await self._call('Page.captureScreenshot', format='jpeg', quality=65,
                                         clip=clip, captureBeyondViewport=False)
                if len(image['data']) <= 42 * 1024:
                    await self._check_controls(visual)
                    return dict(format='jpeg', data=image['data'])
        finally:
            await self._call('DOM.disable')
        raise RuntimeError('Screenshot exceeds the size limit.')

    async def visual(self, method, args):
        frames = self.frames
        previous, self.capture = self.capture, None
        loop = asyncio.get_running_loop()
        if method != 'visual':
            if not previous or previous[0] != args['revision'] or loop.time() > previous[1]:
                raise ValueError('Take a fresh visual capture first')
        view = await self._viewport()
        image = await self._screenshot(visual=True)
        if view != await self._viewport() or frames is not self.frames:
            raise ValueError('Page or viewport changed during capture')
        if method == 'visual':
            # Chromium emits baseline JPEG. Read its real dimensions: the
            # device pixel ratio and downscaling need not be integers.
            jpeg = base64.b64decode(image['data'], validate=True)
            height, width = struct.unpack_from('>HH', jpeg, jpeg.index(b'\xff\xc0') + 5)
            revision = secrets.token_hex(12)
            self.capture = revision, loop.time() + 45, view, image['data'], width, height
            return dict(**image, revision=revision, width=width, height=height)
        _, _, old_view, data, width, height = previous
        if view != old_view or image['data'] != data:
            raise ValueError('Page changed. Take a new visual capture before interacting.')
        if not (0 <= args['x'] < width and 0 <= args['y'] < height):
            raise ValueError('Point lies outside the image')
        point = dict(x=(args['x'] + .5) * view['width'] / width,
                     y=(args['y'] + .5) * view['height'] / height)
        if method == 'scroll_at':
            await self._call('Input.dispatchMouseEvent', type='mouseWheel', **point, deltaX=0, deltaY=args['dy'])
        else:
            # Queue the pair together: cancellation must never strand the button down.
            for event, buttons in (('mousePressed', 1), ('mouseReleased', 0)):
                self.browser.send('Input.dispatchMouseEvent', self.browser.page, type=event,
                                  button='left', buttons=buttons, clickCount=1, **point)
        return {'ok': True}

    async def run(self, method, args):
        if not isinstance(method, str) or method not in METHODS or args != {}:
            raise ValueError('Invalid diagnostic request.')
        if not self.enabled:
            raise RuntimeError('Diagnostics are disabled.')
        # A reset replaces both buffers, invalidating an in-flight result.
        records = self.console
        if method == 'viewport':
            result = await self._viewport()
        elif method == 'performance':
            metrics = (await self._call('Performance.getMetrics'))['metrics']
            result = {'metrics': {m['name']: m['value'] for m in metrics if m['name'] in _METRICS}}
        elif method == 'screenshot':
            result = await self._screenshot()
        else:
            result = {'entries': list(self.console if method == 'console' else self.network)}
        if records is not self.console:
            raise RuntimeError('The page changed during this request.')
        return result
