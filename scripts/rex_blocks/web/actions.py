"""One local controller per browser block. Only its owner UI can grant access."""
import asyncio
from contextlib import ExitStack
import json
from urllib.parse import urlsplit

from .runtime import bind, endpoint, same_user

_LIMIT = 60 * 1024
_TARGET = {'type': 'string', 'minLength': 1, 'maxLength': 256}
_POINT = dict(revision={'type': 'string', 'minLength': 24, 'maxLength': 24},
              x={'type': 'integer', 'minimum': 0, 'maximum': 959},
              y={'type': 'integer', 'minimum': 0, 'maximum': 719})
_DELTA = {'type': 'integer', 'minimum': -2000, 'maximum': 2000}


def _method(description, **fields):
    return {'description': description,
            'input_schema': {'type': 'object', 'properties': fields,
                             'required': list(fields), 'additionalProperties': False},
            'output_schema': {'type': 'object'}}


_OBSERVE = {
    'page': _method('Read the active page location without query or fragment, blank state and access mode.'),
    'read': _method('Read page text.'),
    'selection': _method('Read selected page text.'),
    'links': _method('List page links.'),
    'forms': _method('List form controls without their values.'),
    'snapshot': _method('List page elements with opaque action targets.'),
    'viewport': _method('Read viewport dimensions and scroll position.'),
    'console': _method('Recent console levels and counts, without message text.'),
    'network': _method('Recent request types, methods, status and timing. No URLs or bodies.'),
    'performance': _method('Read page timing and document metrics.'),
}
METHODS = {
    **_OBSERVE,
    'open': _method('Open an HTTP(S) URL.', url={'type': 'string', 'minLength': 1, 'maxLength': 4096}),
    'back': _method('Go back.'),
    'forward': _method('Go forward.'),
    'reload': _method('Reload the page.'),
    'stop': _method('Stop loading the page.'),
    'click': _method('Click a snapshot target.', target=_TARGET),
    'focus': _method('Focus a snapshot target.', target=_TARGET),
    'fill': _method('Fill a snapshot target.', target=_TARGET, text={'type': 'string', 'maxLength': 4096}),
    'scroll': _method('Scroll by a nonzero number of pixels, positive down.', dy=_DELTA),
    'screenshot': _method('Control: bounded JPEG of the visible web page, without desktop UI.'),
    'visual': _method('Control: capture a JPEG and get a single-use image revision for 45 seconds.'),
    'click_at': _method('Click a point in a fresh visual capture, in image pixels.', **_POINT),
    'scroll_at': _method('Scroll at an image point. Positive dy scrolls down.', **_POINT, dy=_DELTA),
}


def _validate(method, args):
    if not isinstance(method, str) or method not in METHODS or not isinstance(args, dict):
        raise ValueError('Invalid browser request')
    fields = METHODS[method]['input_schema']['properties']
    if args.keys() != fields.keys():
        raise ValueError('Unexpected browser arguments')
    for key, value in args.items():
        schema = fields[key]
        if schema['type'] == 'integer':
            if type(value) is not int or not schema['minimum'] <= value <= schema['maximum'] or (key == 'dy' and not value):
                raise ValueError('Invalid point or scroll distance')
        elif (not isinstance(value, str) or not schema.get('minLength', 0) <= len(value) <= schema['maxLength']
              or '\0' in value or (key != 'text' and not value.isprintable())
              or any(0xd800 <= ord(c) <= 0xdfff for c in value)):
            raise ValueError('Invalid browser argument')
    if method == 'open':
        url = args['url']
        try:
            parts = urlsplit(url)
            if (parts.scheme not in ('http', 'https') or not parts.hostname or parts.username is not None
                    or parts.port == 0 or parts.netloc.endswith(':') or '\\' in url or ' ' in url
                    or len(url.encode()) > 4096):
                raise ValueError
        except ValueError:
            raise ValueError('Expected an HTTP(S) URL without credentials') from None


def _line(obj):
    data = json.dumps(obj, allow_nan=False, ensure_ascii=False, separators=(',', ':')).encode() + b'\n'
    if len(data) > _LIMIT:
        raise ValueError('Browser message too large')
    return data


async def request(block_id, method, args):
    _validate(method, args)
    data = _line([method, args])
    try:
        path = endpoint(block_id, '.actions.sock')
        if not path:
            raise RuntimeError('Browser actions require a local pane and private runtime directory')
        async with asyncio.timeout(5):
            reader, writer = await asyncio.open_unix_connection(path, limit=_LIMIT)
            try:
                if not same_user(writer):
                    raise RuntimeError('Untrusted browser controller')
                writer.write(data)
                await writer.drain()
                reply = json.loads(await reader.readuntil())
            finally:
                writer.close()
    except (OSError, ValueError, RecursionError, asyncio.IncompleteReadError, asyncio.LimitOverrunError):
        raise RuntimeError('Browser unavailable or page changed. Check before retrying.') from None
    if isinstance(reply, dict):
        if isinstance(reply.get('result'), dict):
            return reply['result']
        if reply.get('error') == 'private':
            raise RuntimeError('Agent access is Private')
        if reply.get('error') == 'observe':
            raise RuntimeError('This action requires Control access')
    if method in ('screenshot', 'visual'):
        raise RuntimeError('Visual capture needs a loaded page without forms, editable fields, cross-origin frames or popups.')
    if method in ('click_at', 'scroll_at'):
        raise RuntimeError('Check the page and take a fresh visual before retrying this point.')
    raise RuntimeError('Browser action failed. Check the page before retrying.')


class Actions:
    def __init__(self, forward):
        self.forward = forward
        self.ready = asyncio.Event()
        self.available = False
        self.mode = 'private'
        self.current = self.action = None

    def access(self, mode):
        if mode not in ('private', 'observe', 'control'):
            raise ValueError('Invalid browser permission')
        if self.mode != mode:
            self.mode = mode
            self.invalidate()

    def invalidate(self):
        if self.action:
            self.action.cancel()
        if self.current:
            self.current.cancel()

    def _accept(self, reader, writer):
        # Never queue actions: their target or permission could change while waiting.
        if not self.available or (self.current and not self.current.done()) or not same_user(writer):
            writer.close()
            return
        self.current = asyncio.create_task(self._client(reader, writer))
        self.current.add_done_callback(lambda _: writer.close())

    async def _client(self, reader, writer):
        try:
            async with asyncio.timeout(4):
                method, args = json.loads(await reader.readuntil())
                _validate(method, args)
                if self.mode == 'private' or (self.mode == 'observe' and method not in _OBSERVE):
                    writer.write(_line({'error': self.mode}))
                    return
                # Cancel extension work if Rex cancels the call or closes the block.
                self.action = action = asyncio.create_task(self.forward(method, args))
                closed = asyncio.create_task(reader.read(1))
                try:
                    done, _ = await asyncio.wait((action, closed), return_when=asyncio.FIRST_COMPLETED)
                    if closed in done:
                        return
                    result = action.result()
                    if not isinstance(result, dict):
                        raise ValueError
                    writer.write(_line({'result': result}))
                finally:
                    self.action = None
                    action.cancel()
                    closed.cancel()
                    await asyncio.gather(action, closed, return_exceptions=True)
        except Exception:
            # Neither extension errors nor invalid inputs are safe to echo.
            writer.write(b'{"error":"failed"}\n')

    async def serve(self, block_id):
        with ExitStack() as stack:
            try:
                path = endpoint(block_id, '.actions.sock')
                if not path:
                    return
                server = await asyncio.start_unix_server(self._accept, sock=bind(path, stack), limit=_LIMIT)
                self.available = True
            except OSError:
                return
            finally:
                self.ready.set()
            try:
                await server.serve_forever()
            finally:
                self.available = False
                self.mode = 'private'
                server.close()
                self.invalidate()
                if self.current:
                    await asyncio.gather(self.current, return_exceptions=True)
