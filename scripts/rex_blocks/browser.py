"""Serve the local Chromium page to attached Rex clients."""
import asyncio
import os
from pathlib import Path
import signal
import sys


class Integration:
    def __init__(self, directory, cwd):
        self.argv = [sys.executable, '-IB', __file__]
        self.env = {}

    async def close(self):
        pass


if __name__ == '__main__':
    sys.path.insert(0, str(Path(__file__).resolve().parent))
    from web import terminal

    print('Waiting for the local Renux browser.', flush=True)

    def initial_url():
        if len(sys.argv) == 2:
            with os.fdopen(int(sys.argv[1]), 'rb') as pipe:
                return pipe.read(4097).decode()

    async def run():
        asyncio.get_running_loop().add_signal_handler(signal.SIGHUP, asyncio.current_task().cancel)
        try:
            await terminal.serve(initial_url())
        except OSError:
            pass
        # Without a private runtime directory, keep the notice and no input.
        await asyncio.Future()

    try:
        asyncio.run(run())
    except asyncio.CancelledError:
        pass
