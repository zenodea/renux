"""Suggest URLs or reach an existing browser. Only terminal users launch a host browser."""
import asyncio
import json
import os
import sys

from . import URL_ERROR, actions, method as _method, valid_url


METHODS = {
    'state': _method('Read the suggested URL and revision, not the current page.'),
    'navigate': _method('Suggest an HTTP(S) URL without loading it.',
                        url={'type': 'string', 'minLength': 1, 'maxLength': 4096}),
}


class Integration:
    def __init__(self, directory, cwd):
        self.block_id = None
        self.socket = os.path.join(directory, 'browser.sock')
        self.argv = [sys.executable, '-IB', os.path.dirname(__file__), self.socket]
        self.env = {}

    async def call(self, method, args):
        if not isinstance(method, str) or not isinstance(args, dict):
            raise ValueError('Invalid Browser request')
        if method not in METHODS:
            if not self.block_id or method not in actions.METHODS:
                raise ValueError('Invalid Browser request')
            return await actions.request(self.block_id, method, args)
        if args.keys() != METHODS[method]['input_schema']['properties'].keys():
            raise ValueError('Invalid Browser request')
        if method == 'navigate' and not valid_url(args['url']):
            raise ValueError(URL_ERROR)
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
