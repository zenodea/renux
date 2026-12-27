#!/usr/bin/env python3
"""Experimental Rex revision 64 terminal creator. Run via rex.plugin, not directly."""
import sys

# Older versions fail on the imports below, or later on asyncio.timeout. Python 3.9 must still parse this file.
if sys.version_info < (3, 11):
    sys.exit('renux rex_blocks: Python 3.11 or newer required, found {}.{} at {}'.format(
        *sys.version_info[:2], sys.executable))

import asyncio
import base64
import contextlib
import errno
import fcntl
import json
import os
import shutil
import signal
import struct
import subprocess
import tempfile
import termios
import time
import typing

import common
from setup_native import selected

blocks = selected()
browser = document = editor = lazygit = rip = system = yazi = None
if 'Browser' in blocks:
    import browser
    from web import actions
if 'Markdown' in blocks:
    from markdown import assets, document, threads
if 'Nvim' in blocks:
    from nvim import editor
if 'Lazygit' in blocks:
    import lazygit
if 'Rip' in blocks:
    import rip
if 'System' in blocks:
    import system
if 'Yazi' in blocks:
    import yazi


class App(typing.NamedTuple):
    module: typing.Any
    flavor: str
    title: str
    description: str
    programs: tuple = ()
    concurrent: tuple = ()  # Methods that may overlap any other call. The rest run one at a time.
    keep_output: bool = False  # Hold all output for the first client, not only the end of it.
    private_input: bool = False  # Drop input until the program puts its terminal in raw mode.


# Kitty images can start before Rex attaches, so their blocks keep all output.
APPS = {
    'dev.renux.nvim': App(editor, 'editor', 'Nvim', 'Edit files in Neovim.', ('nvim',),
                          concurrent=('gui',), keep_output=True),
    'dev.renux.rip': App(rip, 'agent', 'rip', 'Work with the rip coding agent.', ('rip',),
                        concurrent=('gui', 'asset'), keep_output=True),
    'dev.renux.yazi': App(yazi, 'browser', 'Yazi', 'Browse and select files in Yazi.', ('yazi', 'ya')),
    'dev.renux.lazygit': App(lazygit, 'repository', 'Lazygit', 'Review a Git repository in Lazygit.', ('lazygit', 'git')),
    'dev.renux.markdown': App(document, 'document', 'Markdown', 'Preview a live file or Markdown text.',
                              concurrent=('asset',)),
    'dev.renux.system': App(system, 'monitor', 'System', 'Monitor this host with Overtop, btop or top.'),
    'dev.renux.web': App(browser, 'browser', 'Browser', 'Open an embedded Chromium window in local Renux.',
                         keep_output=True, private_input=True),
}
APPS = {name: app for name, app in APPS.items() if app.module is not None}


def log(message):
    # Only say what failed. Control messages can hold tokens, document text and unsaved buffers.
    with contextlib.suppress(OSError):
        print('renux rex_blocks:', message, file=sys.stderr, flush=True)


def missing(app):
    """Say what this host lacks to run a block, or return None."""
    lost = [name for name in app.programs if not shutil.which(name)]
    if lost:
        return ' and '.join(lost) + ' not found'
    return system.missing() if app.module is system else None


def properties(module):
    props = {'cwd': {'type': 'string', 'description': 'Absolute project directory.'}}
    if module is browser:
        props['url'] = dict(actions.METHODS['open']['input_schema']['properties']['url'],
                            description='Initial HTTP(S) address. Agent access stays Private.')
    if module is document:
        props['path'] = {'type': 'string', 'description': 'Markdown file under cwd, default README.md.'}
        props['markdown'] = {'type': 'string', 'description': 'Inline Markdown instead of a file.'}
    return props


def creators():
    for name, app in APPS.items():
        module, flavor, title, description, *_ = app
        if reason := missing(app):
            # Not listed, so Renux opens the program in a plain terminal. That shell can have another PATH.
            log(f"{title} block unavailable: {reason}. PATH={os.environ.get('PATH', '')}")
            continue
        if module is editor and 'gui' not in editor.METHODS:
            log(f'Graphical Nvim unavailable: install msgpack for {sys.executable}')
        methods = actions.METHODS if module is browser else module.METHODS
        if module is document:
            methods = dict(methods, **threads.METHODS, asset=document._method(
                'Render math, Mermaid, or a project image; read in bounded base64 chunks.',
                ('kind', 'source'), kind={'type': 'string', 'enum': ['image', 'math', 'mermaid']},
                source={'type': 'string', 'maxLength': 16384}, dark={'type': 'boolean'},
                offset={'type': 'integer', 'minimum': 0}, revision={'type': 'string', 'maxLength': 128},
                generation={'type': 'string', 'maxLength': 64},
                if_generation={'type': 'string', 'maxLength': 64}), follow=document._method(
                'Preview the active Markdown buffer of a same-session Nvim block, including unsaved changes. Open/render stops following.',
                ('block_id',), block_id={'type': 'string', 'minLength': 1}))
        yield {
            'name': name, 'title': title, 'description': description,
            'flavors': [{'name': flavor, 'title': title, 'description': description,
                         'ui': ['terminal'], 'options_schema': {'type': 'object', 'additionalProperties': False,
                         'properties': properties(module)}}],
            'api': {'methods': methods},
        }


def resize(fd, /, columns=80, rows=24, cell_width=0, cell_height=0, **_):
    # A newer Rex may add fields. Keep the last size if this one is unusable, such as zero columns.
    if (any(type(n) is not int or n < 0 for n in (columns, rows, cell_width, cell_height))
            or not 0 < columns <= 65535 or not 0 < rows <= 65535):
        return
    size = struct.pack('HHHH', rows, columns, min(columns * cell_width, 65535), min(rows * cell_height, 65535))
    fcntl.ioctl(fd, termios.TIOCSWINSZ, size)


async def ready(fd, writing=False):
    loop = asyncio.get_running_loop()
    future = loop.create_future()
    add, remove = (loop.add_writer, loop.remove_writer) if writing else (loop.add_reader, loop.remove_reader)
    # The descriptor can be ready again before this coroutine resumes.
    add(fd, lambda: future.done() or future.set_result(None))
    try:
        await future
    finally:
        remove(fd)


async def input_frames(reader, fd, private=False):
    # Rex -> plugin: type byte, big-endian payload length, then input or four dimensions.
    try:
        while True:
            kind, length = struct.unpack('>BI', await reader.readexactly(5))
            if length > 16 * 1024 * 1024:
                raise ValueError('Terminal input frame too large')
            payload = await reader.readexactly(length)
            try:
                if kind == 1:
                    data = memoryview(payload)
                    while data:
                        # Only the authenticated browser session puts its PTY in raw mode.
                        if private and termios.tcgetattr(fd)[3] & termios.ICANON:
                            break
                        try:
                            data = data[os.write(fd, data):]
                        except BlockingIOError:
                            await ready(fd, writing=True)
                elif kind == 2 and length == 16:
                    resize(fd, *struct.unpack('>IIII', payload))
                # Skip kinds that a newer Rex may add.
            except (OSError, termios.error):
                return  # The program closed its terminal: pump() reports that.
    except asyncio.IncompleteReadError:
        return


class Block:
    def __init__(self, msg):
        self.bid, self.sid = msg['block_id'], msg['session_id']
        options = msg.get('options')
        if options is None:
            options = {}
        self.kind = APPS[msg['creator']]
        module = self.kind.module
        if not isinstance(options, dict) or options.keys() - properties(module).keys():
            raise ValueError('Invalid block options')
        self.initial_url = None
        if module is browser and 'url' in options:
            actions._validate('open', {'url': options['url']})
            self.initial_url = options['url']
        self.cwd = options.get('cwd', os.path.expanduser('~'))
        if not isinstance(self.cwd, str) or not os.path.isabs(self.cwd) or not os.path.isdir(self.cwd):
            raise ValueError('Expected an absolute directory on the Rex host')
        if msg['flavor'] != self.kind.flavor:
            raise ValueError('Unknown block flavor')
        if reason := missing(self.kind):
            raise common.BlockError('unavailable', f'Block unavailable on this Rex host: {reason}')
        # Not Rex's scratch_dir: macOS limits the path of a Unix socket in here to 103 bytes.
        self.tmp = tempfile.TemporaryDirectory(prefix='rex-block-', dir='/tmp')
        try:
            self.app = module.Integration(self.tmp.name, self.cwd)
            if module is rip:
                self.cwd = self.app.cwd
            if module is document:
                self.app.configure(options)
                self.threads = threads.Threads(self.tmp.name, self.app.cwd)
            self.following = None
        except Exception:
            self.tmp.cleanup()
            raise
        self.proc = self.stream = self.output = None
        self.calls = asyncio.Lock()
        self.opening = asyncio.Lock()
        self.pending = bytearray()
        self.attached = asyncio.Event()
        self.count = 0

    def start(self, size):
        if self.proc is not None:
            return
        env = dict(os.environ, REX_BLOCK=self.bid, REX_SESSION=self.sid, PWD=self.cwd,
                   TERM='xterm-256color', COLORTERM='truecolor')
        for name in ('REX_PLUGIN_PIPES', 'NVIM', 'NVIM_LISTEN_ADDRESS', 'RIP_VIEW_SOCKET'):
            env.pop(name, None)
        env.update(self.app.env)
        inherited = ()
        self.master, slave = os.openpty()
        try:
            resize(slave)
            resize(slave, **size)
            if self.kind.private_input:
                attrs = termios.tcgetattr(slave)
                attrs[3] = termios.ICANON  # Private, without echo, even before exec.
                termios.tcsetattr(slave, termios.TCSANOW, attrs)
            os.set_blocking(self.master, False)
            if self.initial_url:
                # One pipe buffer at most. Keep the URL out of argv, the environment and the PTY.
                read, write = os.pipe()
                inherited = (read,)
                with os.fdopen(write, 'wb') as pipe:
                    pipe.write(self.initial_url.encode())
            # Acquire the controlling terminal after setsid and before exec.
            launch = 'import os,fcntl,termios,sys; fcntl.ioctl(0,termios.TIOCSCTTY,0); os.execvp(sys.argv[1],sys.argv[1:])'
            self.proc = subprocess.Popen([sys.executable, '-I', '-c', launch, *self.app.argv, *map(str, inherited)],
                                         cwd=self.cwd, env=env, stdin=slave, stdout=slave, stderr=slave,
                                         pass_fds=inherited, start_new_session=True)
            if self.kind.module is rip:
                self.app.pid = self.proc.pid
            self.initial_url = None
            self.output = asyncio.create_task(self.pump())
        except Exception:
            os.close(self.master)
            raise
        finally:
            os.close(slave)
            for fd in inherited:
                os.close(fd)

    async def stop_following(self):
        if self.following:
            self.following.cancel()
            await asyncio.gather(self.following, return_exceptions=True)
            self.following = None

    async def call(self, msg, blocks):
        if self.kind.module is browser:
            # Never start a browser or queue actions across a change of tab or access.
            return await actions.request(self.bid, msg.get('method'), msg.get('args') or {})
        method = msg.get('method')
        async with contextlib.nullcontext() if method in self.kind.concurrent else self.calls:
            self.start({})
            if self.proc.poll() is not None:
                raise RuntimeError('Application exited')
            args = msg.get('args') or {}
            if self.kind.module is not document:
                return await self.app.call(method, args)
            if method == 'asset' or method in threads.METHODS:
                # An asset overlaps other calls, so there must be no await between here and reading doc.
                self.app._refresh()
                doc = self.app.doc
                if method == 'asset':
                    if isinstance(args, dict) and args.pop('revision', doc['revision']) != doc['revision']:
                        # One of the few codes Rex passes on. It reports the others as internal.
                        raise common.BlockError('conflict', 'Document changed while loading this asset')
                    return await assets.asset(doc['cwd'], doc['path'], args)
                # Comments wait for a file lock that another plugin process can hold.
                return await asyncio.to_thread(self.threads.call, method, args, doc)
            if method == 'follow':
                if not isinstance(args, dict) or set(args) != {'block_id'} or not isinstance(args['block_id'], str):
                    raise ValueError('Expected an Nvim block ID')
                source = blocks.get(args['block_id'])
                if not source or source.sid != self.sid or source.kind.module is not editor:
                    raise ValueError('Choose an Nvim block in this session')
                source.start({})
                snapshot = await source.app.preview(self.cwd)
                self.app.preview(snapshot)
                result = await self.app.call('state', {})
                await self.stop_following()
                self.following = asyncio.create_task(self.app.follow(
                    source.app, lambda: blocks.get(source.bid) is source and source.proc.poll() is None, snapshot))
                return result
            result = await self.app.call(method, args)
            if method in ('open', 'render'):
                await self.stop_following()
            return result

    async def pump(self):
        # Rex keeps a single stream across client reconnects. An agent can start
        # the app before its first client: drain the PTY while waiting for it.
        # Don't discard the start of a Kitty transfer before Rex attaches.
        images = self.kind.keep_output
        while True:
            if images and len(self.pending) >= 1024 * 1024:
                await self.attached.wait()
            await ready(self.master)
            try:
                data = os.read(self.master, 32768)
            except OSError as error:
                if error.errno != errno.EIO:
                    raise
                break
            if not data:
                break
            if self.stream is None:
                self.pending.extend(data)
                if len(self.pending) > 1024 * 1024 and not images:
                    del self.pending[:-1024 * 1024]
                continue
            stream, writer, _, _ = self.stream
            try:
                writer.write(data)
                await writer.drain()
                if self.stream and self.stream[0] == stream:
                    self.count += len(data)
            except OSError:
                self.detach(stream)
        self.detach(done=True)

    async def attach(self, msg, endpoint, send):
        try:
            token = base64.urlsafe_b64decode(msg['token'] + '==')
        except (KeyError, TypeError, ValueError):
            token = b''
        if not token:
            raise ValueError('Invalid terminal stream token')
        stream, size = msg['stream_id'], msg.get('size')
        if not isinstance(size, dict):
            size = {}
        async with self.opening:
            self.start(size)
            if size:
                resize(self.master, **size)
            # While connecting, keep output for the new stream instead of sending it to the old one.
            self.detach()
            reader, writer = await asyncio.open_unix_connection(endpoint)
            # A copy: the transport keeps what the socket can't take yet, and pending is cleared below.
            writer.write(b'\x01' + token + bytes(self.pending))
            self.count = len(self.pending)
            self.pending.clear()
            task = asyncio.create_task(input_frames(reader, self.master, self.kind.private_input))
            task.add_done_callback(lambda task: self.input_ended(task, stream))
            self.stream = stream, writer, task, send
            self.attached.set()
            if self.output.done():
                self.detach(done=True)

    def input_ended(self, task, stream):
        if not task.cancelled() and (error := task.exception()):
            # Without input the pane would still draw but ignore every key. Let Rex connect again.
            log(f'Terminal input failed: {type(error).__name__}')
            self.detach(stream)

    async def cancel_stream(self, stream):
        async with self.opening:  # Rex can cancel a stream that is still connecting.
            self.detach(stream)

    def detach(self, stream=None, done=False):
        if self.stream and (stream is None or self.stream[0] == stream):
            stream, writer, task, send = self.stream
            self.stream = None
            self.attached.clear()
            task.cancel()
            writer.close()
            send(type='data.closed', block_id=self.bid, stream_id=stream, count=self.count,
                 terminal_result='done' if done else 'failed')

    async def exited(self, seconds):
        deadline = time.monotonic() + seconds
        while self.proc.poll() is None:
            if time.monotonic() >= deadline:
                return False
            await asyncio.sleep(.01)
        return True

    async def close(self):
        # Nothing can reach this block again, so finish every step even if one fails.
        self.detach()
        try:
            await self.stop_following()
            await self.app.close()
        except Exception as error:
            log(f'{self.kind.title} cleanup failed: {type(error).__name__}')
        try:
            if self.proc is not None:
                self.output.cancel()
                await asyncio.gather(self.output, return_exceptions=True)
                # Hang up the controlling terminal before waiting for its program.
                os.close(self.master)
                if not await self.exited(.5):
                    with contextlib.suppress(OSError):
                        os.killpg(self.proc.pid, signal.SIGKILL)
                    if not await self.exited(2):
                        log(f'{self.kind.title} did not exit')
        finally:
            self.tmp.cleanup()


async def read_line(src):
    """Read one control line: b'' at the end, None for a line over the reader's limit."""
    skipped = False
    while True:
        try:
            line = await src.readuntil()
            return None if skipped else line
        except asyncio.IncompleteReadError as end:
            return b'' if skipped else end.partial
        except asyncio.LimitOverrunError as error:
            skipped = True
            await src.readexactly(error.consumed)


async def main():
    read, write = map(int, os.environ['REX_PLUGIN_PIPES'].split(','))
    loop = asyncio.get_running_loop()
    src = asyncio.StreamReader(limit=4 * 1024 * 1024)
    await loop.connect_read_pipe(lambda: asyncio.StreamReaderProtocol(src), os.fdopen(read, 'rb'))
    dest = os.fdopen(write, 'w')

    def send(**msg):
        line = json.dumps(msg, separators=(',', ':'))
        with contextlib.suppress(OSError):  # Rex is gone. Its closed pipe ends receive().
            print(line, file=dest, flush=True)

    hello = json.loads(await src.readline())
    if hello['type'] != 'hello' or hello['api_revision'] < 64:
        raise RuntimeError('Rex revision 64 required')
    send(type='welcome', api_revision=64, version='0.5', creators=list(creators()))
    blocks, calls, tasks = {}, {}, set()

    def spawn(work):
        task = asyncio.create_task(work)
        tasks.add(task)
        task.add_done_callback(tasks.discard)
        return task

    def fail(key, code, message):
        send(type='reply', id=key, error={'code': code, 'message': message})

    async def request(msg):
        kind, bid, key = msg.get('type'), msg.get('block_id'), msg['id']
        try:
            result = {}
            if kind == 'block.create':
                blocks[bid] = Block(msg)
            elif kind not in ('terminal.open', 'block.call', 'block.close'):
                raise ValueError(f'Unsupported request: {kind}')
            elif bid not in blocks:
                raise common.BlockError('not_found', 'Unknown block')
            elif kind == 'terminal.open':
                await blocks[bid].attach(msg, hello['data_endpoint'], send)
            elif kind == 'block.call':
                result = await blocks[bid].call(msg, blocks)
            else:
                block = blocks.pop(bid)
                for other, (owner, task) in list(calls.items()):
                    # Rex still waits for these, unless it cancelled them itself.
                    if owner == bid and not task.cancelling() and task.cancel():
                        fail(other, 'unavailable', 'Block closed')
                await block.close()
            send(type='reply', id=key, result=result)
        except (RuntimeError, ValueError) as exc:
            code = getattr(exc, 'code', None) or ('invalid_input' if isinstance(exc, ValueError) else 'unavailable')
            fail(key, code, str(exc))
        except Exception as exc:
            # A bad request for one block must not tear down the other live programs.
            # Don't send str(exc): it can name files on the host.
            reason = getattr(exc, 'strerror', None) or type(exc).__name__
            fail(key, 'internal', f'Block request failed: {reason}')

    def handle(msg):
        # Requests run as tasks, so a slow one can't delay other blocks, acks or cancellations.
        kind, bid = msg.get('type'), msg.get('block_id')
        if kind == 'block.event':
            send(type='ack', block_id=bid, seq=msg['seq'])
        elif kind == 'data.cancel':
            if bid in blocks:
                spawn(blocks[bid].cancel_stream(msg['stream_id']))
        elif kind == 'cancel':
            if msg['id'] in calls:
                calls[msg['id']][1].cancel()
        elif 'id' in msg:
            task = spawn(request(msg))
            if kind != 'block.close':  # Even if Rex stops waiting for a close, finish it.
                calls[msg['id']] = bid, task
                task.add_done_callback(lambda _, key=msg['id']: calls.pop(key, None))

    async def receive():
        while (line := await read_line(src)) != b'':
            if line is None:
                log('Ignored a control message over 4 MiB')
                continue
            try:
                msg = json.loads(line)
                if msg.get('type') == 'shutdown':
                    return
                handle(msg)
            except Exception as exc:
                log(f'Ignored an invalid control message: {type(exc).__name__}')

    receiving = asyncio.create_task(receive())
    for name in (signal.SIGTERM, signal.SIGHUP):
        loop.add_signal_handler(name, receiving.cancel)
    try:
        await receiving
    except asyncio.CancelledError:
        pass  # Stopped by a signal: clean up as for a shutdown message.
    finally:
        cancelled = {task for _, task in calls.values() if task.cancel()}
        await asyncio.gather(*(block.close() for block in blocks.values()), *(tasks - cancelled),
                             return_exceptions=True)
        send(type='bye')


if __name__ == '__main__':
    asyncio.run(main())
