"""Share one URL with Renux. Only an explicit terminal action launches Lynx."""
import asyncio
import json
import os
import shutil
import sys
from urllib.parse import urlsplit


_LIMIT = 4096
_ERROR = 'Expected an HTTP(S) URL without credentials, spaces or controls (max 4096 bytes)'


def _method(description, **properties):
    return {
        'description': description,
        'input_schema': {'type': 'object', 'properties': properties,
                         'required': list(properties), 'additionalProperties': False},
        'output_schema': {'type': 'object'},
    }


METHODS = {
    'state': _method('Read the last shared URL and revision, not private browsing activity.'),
    'navigate': _method('Share an HTTP(S) URL with the Browser view.',
                        url={'type': 'string', 'minLength': 1, 'maxLength': _LIMIT}),
}


def _valid(url):
    if (not isinstance(url, str) or len(url) > _LIMIT or not url.isprintable()
            or ' ' in url or '\\' in url or len(url.encode()) > _LIMIT):
        return False
    try:
        parts = urlsplit(url)
        _ = parts.port  # Reject malformed and out-of-range ports.
        return (parts.scheme in ('http', 'https') and bool(parts.hostname)
                and parts.username is None and not parts.netloc.endswith(':'))
    except ValueError:
        return False


class Integration:
    def __init__(self, directory, cwd):
        self.socket = os.path.join(directory, 'browser.sock')
        self.argv = [sys.executable, '-IB', os.path.abspath(__file__), self.socket]
        self.env = {}

    async def call(self, method, args):
        if (not isinstance(method, str) or method not in METHODS or not isinstance(args, dict)
                or args.keys() != METHODS[method]['input_schema']['properties'].keys()):
            raise ValueError('Invalid Browser request')
        if method == 'navigate' and not _valid(args['url']):
            raise ValueError(_ERROR)
        try:
            async with asyncio.timeout(2):
                while True:
                    try:
                        reader, writer = await asyncio.open_unix_connection(self.socket)
                        break
                    except (FileNotFoundError, ConnectionRefusedError):
                        # The first call may arrive before the PTY has started.
                        await asyncio.sleep(.02)
                try:
                    writer.write(args.get('url', '').encode() + b'\n')
                    await writer.drain()
                    return json.loads(await reader.readline())
                finally:
                    writer.close()
        except (OSError, json.JSONDecodeError):
            raise RuntimeError('Browser unavailable. Check state before retrying.') from None


async def _terminal(path):
    state = {'url': '', 'revision': 0}
    lynx = shutil.which('lynx')
    browsing = False

    def show(message):
        if not browsing:
            print('\r\x1b[2K' + message + '\nURL > ', end='', flush=True)

    def navigate(url):
        if not _valid(url):
            show(_ERROR)
            return
        state.update(url=url, revision=state['revision'] + 1)
        show('Shared with Renux: ' + url)

    async def request(reader, writer):
        try:
            async with asyncio.timeout(2):
                line = await reader.readline()
                if line != b'\n':
                    navigate(line.removesuffix(b'\n').decode())
                writer.write(json.dumps(state).encode() + b'\n')
                await writer.drain()
        except (ValueError, OSError):
            pass
        finally:
            writer.close()

    async with await asyncio.start_unix_server(request, path):
        controls = 'Enter: reshare current URL   q: quit'
        if lynx:
            controls += '   o: open on this host in Lynx'
        show('Browser | Enter an HTTP(S) URL to share it with Renux.\n' + controls
             + '\nRenux: Ctrl+Shift+U switches views when WebKitGTK 6.0 is installed.')
        while line := await asyncio.to_thread(sys.stdin.buffer.readline):
            # Linux canonical input truncates lines at 4096 bytes including the newline.
            if len(line) >= 4096:
                show('Terminal URL too long. Use at most 4094 bytes.')
                continue
            url = line.removesuffix(b'\n').decode(errors='surrogateescape')
            if url == 'q':
                return
            if url == 'o' and lynx and state['url']:
                browsing = True
                try:
                    proc = await asyncio.create_subprocess_exec(
                        lynx, '-anonymous', state['url'], cwd=os.path.dirname(path),
                        env={'HOME': os.path.dirname(path), 'TERM': 'xterm-256color'})
                    status = await proc.wait()
                except OSError:
                    status = 1
                browsing = False
                show(('Lynx unavailable. ' if status else '') + 'Shared URL: ' + state['url'])
            else:
                navigate(url or state['url'])


if __name__ == '__main__':
    asyncio.run(_terminal(sys.argv[1]))
