"""Terminal browser prompt and suggestion socket."""
import asyncio
from contextlib import AsyncExitStack
import json
import os
from pathlib import Path
import shutil
import sys

# -I excludes the package parent, and the working directory is untrusted.
sys.path.insert(0, str(Path(__file__).resolve().parent.parent))
from web import URL_ERROR, terminal, valid_url


async def _terminal(path):
    state = {'url': '', 'revision': 0}
    lynx = shutil.which('lynx')
    browsing = False
    controls = ('Browser | Kitty graphics · Enter an HTTP(S) URL to browse.\n'
                'Enter: join local page or open suggestion   Ctrl+Q: back to prompt\n'
                's URL: suggest only   v: local view only   q: quit')
    if lynx:
        controls += '   o: open suggestion in Lynx'

    def show(message):
        if not browsing:
            print('\r\x1b[2K' + message + '\nSuggested URL: ' + (state['url'] or '(none)')
                  + '\nURL > ', end='', flush=True)

    def navigate(url):
        if not valid_url(url):
            show(URL_ERROR)
            return
        state.update(url=url, revision=state['revision'] + 1)
        show(controls)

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

    loop = asyncio.get_running_loop()
    actions = asyncio.Queue()
    automatic = pending = None

    def switch(action):
        nonlocal pending
        if action == b'hide':
            pending = None
            if automatic and not automatic.done():
                automatic.cancel()
        elif action in (b'show', b'address') and not browsing:
            if pending is None:
                actions.put_nowait(None)
            pending = action

    def readable():
        loop.remove_reader(0)
        actions.put_nowait(os.read(0, 4096))

    async with await asyncio.start_unix_server(request, path, limit=4096), AsyncExitStack() as stack:
        stack.enter_context(terminal.switches(switch))
        show(controls)
        while True:
            # Read a canonical line only when ready. A background readline would
            # steal the first keys from the raw-mode Kitty view after a switch.
            loop.add_reader(0, readable)
            try:
                line = await actions.get()
            finally:
                loop.remove_reader(0)
            auto = line is None
            address = auto and pending == b'address'
            if auto:
                if pending is None:
                    continue
                pending = None
                line = b'v\n'
            elif not line:
                return
            # Linux canonical input truncates lines at 4096 bytes including the newline.
            if len(line) >= 4096:
                show('Terminal URL too long. Use at most 4094 bytes.')
                continue
            url = line.removesuffix(b'\n').decode(errors='surrogateescape')
            if url == 'q':
                return
            typed = valid_url(url)
            if url in ('k', 'v', '') or typed:
                if typed:
                    state.update(url=url, revision=state['revision'] + 1)
                browsing = True
                task = asyncio.create_task(terminal.browse(
                    state['url'], local_only=url == 'v', address=address, typed=typed))
                automatic = task if auto else None
                try:
                    await task
                except asyncio.CancelledError:
                    if asyncio.current_task().cancelling():
                        raise
                except (OSError, RuntimeError, ValueError):
                    print('Chromium unavailable or disconnected. Check the host installation.')
                automatic = None
                browsing = False
                show(controls)
            elif url == 'o' and lynx and state['url']:
                browsing = True
                try:
                    proc = await asyncio.create_subprocess_exec(
                        lynx, '-anonymous', state['url'], cwd=os.path.dirname(path),
                        env={'HOME': os.path.dirname(path), 'TERM': 'xterm-256color'})
                    status = await proc.wait()
                except OSError:
                    status = 1
                browsing = False
                show(('Lynx unavailable.\n' if status else '') + controls)
            else:
                navigate(url.removeprefix('s '))


if __name__ == '__main__':
    asyncio.run(_terminal(sys.argv[1]))
