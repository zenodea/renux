#!/usr/bin/env python3
"""Experimental Rex revision 64 terminal creator. Run via rex.plugin, not directly."""
import asyncio
import base64
import errno
import fcntl
import json
import os
import shutil
import struct
import subprocess
import sys
import tempfile
import termios

import browser
import lazygit
import system
import yazi
from markdown import assets, document, threads
from nvim import editor
from web import actions

APPS = {
    'dev.renux.nvim': (editor, 'editor', 'Nvim', 'Edit files in Neovim.', ('nvim',)),
    'dev.renux.yazi': (yazi, 'browser', 'Yazi', 'Browse and select files in Yazi.', ('yazi', 'ya')),
    'dev.renux.lazygit': (lazygit, 'repository', 'Lazygit', 'Review a Git repository in Lazygit.', ('lazygit', 'git')),
    'dev.renux.markdown': (document, 'document', 'Markdown', 'Preview a live file or Markdown text.', ()),
    'dev.renux.system': (system, 'monitor', 'System', 'Monitor this host with Overtop, btop or top.', ()),
    'dev.renux.web': (browser, 'browser', 'Browser', 'Open an embedded Chromium window in local Renux.', ()),
}


def properties(module):
    props = {'cwd': {'type': 'string', 'description': 'Absolute project directory.'}}
    if module is document:
        props['path'] = {'type': 'string', 'description': 'Markdown file under cwd, default README.md.'}
        props['markdown'] = {'type': 'string', 'description': 'Inline Markdown instead of a file.'}
    return props


def creators():
    for name, (module, flavor, title, description, programs) in APPS.items():
        if not all(shutil.which(program) for program in programs) or (module is system and not system.available()):
            continue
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


def resize(fd, columns=80, rows=24, cell_width=0, cell_height=0):
    if not 0 < columns <= 65535 or not 0 < rows <= 65535:
        raise ValueError('Invalid terminal size')
    size = struct.pack('HHHH', rows, columns, min(columns * cell_width, 65535), min(rows * cell_height, 65535))
    fcntl.ioctl(fd, termios.TIOCSWINSZ, size)


async def ready(fd, writing=False):
    loop = asyncio.get_running_loop()
    future = loop.create_future()
    add, remove = (loop.add_writer, loop.remove_writer) if writing else (loop.add_reader, loop.remove_reader)
    add(fd, future.set_result, None)
    try:
        await future
    finally:
        remove(fd)


async def input_frames(reader, fd, browser_pty=False):
    # Rex -> plugin: type byte, big-endian payload length, then input or four dimensions.
    try:
        while True:
            kind, length = struct.unpack('>BI', await reader.readexactly(5))
            if length > 16 * 1024 * 1024:
                raise ValueError('Terminal input frame too large')
            payload = await reader.readexactly(length)
            if kind == 1:
                data = memoryview(payload)
                while data:
                    # Only the authenticated browser session puts its PTY in raw mode.
                    if browser_pty and termios.tcgetattr(fd)[3] & termios.ICANON:
                        break
                    try:
                        data = data[os.write(fd, data):]
                    except BlockingIOError:
                        await ready(fd, writing=True)
            elif kind == 2 and length == 16:
                resize(fd, *struct.unpack('>IIII', payload))
            else:
                raise ValueError('Unexpected terminal frame')
    except asyncio.IncompleteReadError:
        return


class Block:
    def __init__(self, msg):
        self.bid, self.sid = msg['block_id'], msg['session_id']
        options = msg.get('options')
        if options is None:
            options = {}
        module, flavor, _, _, programs = APPS[msg['creator']]
        if not isinstance(options, dict) or options.keys() - properties(module).keys():
            raise ValueError('Invalid block options')
        self.cwd = options.get('cwd', os.path.expanduser('~'))
        if not isinstance(self.cwd, str) or not os.path.isabs(self.cwd) or not os.path.isdir(self.cwd):
            raise ValueError('Expected an absolute directory on the Rex host')
        if msg['flavor'] != flavor or not all(shutil.which(name) for name in programs):
            raise ValueError('Block unavailable on this Rex host')
        self.tmp = tempfile.TemporaryDirectory(prefix='rex-block-', dir='/tmp')
        try:
            self.app = module.Integration(self.tmp.name, self.cwd)
            if module is document:
                self.app.configure(options)
                self.threads = threads.Threads(self.tmp.name, self.app.cwd)
            self.following = None
        except Exception:
            self.tmp.cleanup()
            raise
        self.proc = self.stream = self.output = None
        self.calls = asyncio.Lock()
        self.pending = bytearray()
        self.attached = asyncio.Event()
        self.count = 0

    def start(self, size):
        if self.proc is not None:
            return
        env = dict(os.environ, REX_BLOCK=self.bid, REX_SESSION=self.sid, PWD=self.cwd,
                   TERM='xterm-256color', COLORTERM='truecolor')
        for name in ('REX_PLUGIN_PIPES', 'NVIM', 'NVIM_LISTEN_ADDRESS'):
            env.pop(name, None)
        env.update(self.app.env)
        self.master, slave = os.openpty()
        try:
            resize(slave, **size)
            if isinstance(self.app, browser.Integration):
                attrs = termios.tcgetattr(slave)
                attrs[3] = termios.ICANON  # Private, without echo, even before exec.
                termios.tcsetattr(slave, termios.TCSANOW, attrs)
            os.set_blocking(self.master, False)
            # Acquire the controlling terminal after setsid and before exec.
            launch = 'import os,fcntl,termios,sys; fcntl.ioctl(0,termios.TIOCSCTTY,0); os.execvp(sys.argv[1],sys.argv[1:])'
            self.proc = subprocess.Popen([sys.executable, '-I', '-c', launch, *self.app.argv],
                                         cwd=self.cwd, env=env, stdin=slave, stdout=slave, stderr=slave,
                                         start_new_session=True)
            self.output = asyncio.create_task(self.pump())
        except Exception:
            os.close(self.master)
            raise
        finally:
            os.close(slave)

    async def stop_following(self):
        if self.following:
            self.following.cancel()
            await asyncio.gather(self.following, return_exceptions=True)
            self.following = None

    async def follow(self, source, blocks):
        # Pausing on a non-Markdown buffer keeps the last preview without
        # publishing arbitrary editor contents to the document.
        while blocks.get(source.bid) is source and source.proc.poll() is None:
            await asyncio.sleep(.6)
            try:
                snapshot = await source.app.preview(self.cwd)
                self.app.preview(snapshot)
            except (RuntimeError, ValueError):
                continue

    async def call(self, msg, blocks):
        if isinstance(self.app, browser.Integration):
            # Never start a browser or queue actions across a change of tab or access.
            return await actions.request(self.bid, msg['method'], msg.get('args', {}))
        async with self.calls:
            method = msg['method']
            self.start({})
            if self.proc.poll() is not None:
                raise RuntimeError('Application exited')
            args = msg.get('args') or {}
            if not isinstance(self.app, document.Integration):
                return await self.app.call(method, args)
            if method == 'asset' or method in threads.METHODS:
                self.app._refresh()
                doc = self.app.doc
                if method == 'asset':
                    if not isinstance(args, dict) or args.pop('revision', doc['revision']) != doc['revision']:
                        raise ValueError('Document changed while loading this asset')
                    return await assets.asset(doc['cwd'], doc['path'], args)
                return self.threads.call(method, args, doc)
            if method == 'follow':
                if not isinstance(args, dict) or set(args) != {'block_id'} or not isinstance(args['block_id'], str):
                    raise ValueError('Expected an Nvim block ID')
                source = blocks.get(args['block_id'])
                if not source or source.sid != self.sid or not isinstance(source.app, editor.Integration):
                    raise ValueError('Choose an Nvim block in this session')
                source.start({})
                snapshot = await source.app.preview(self.cwd)
                self.app.preview(snapshot)
                result = await self.app.call('state', {})
                await self.stop_following()
                self.following = asyncio.create_task(self.follow(source, blocks))
                return result
            result = await self.app.call(method, args)
            if method in ('open', 'render'):
                await self.stop_following()
            return result

    async def pump(self):
        # Rex keeps a single stream across client reconnects. An agent can start
        # the app before its first client: drain the PTY while waiting for it.
        # Don't discard the start of a Kitty transfer before Rex attaches.
        images = isinstance(self.app, (editor.Integration, browser.Integration))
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
        size = msg.get('size') or {}
        self.start(size)
        if size:
            resize(self.master, **size)
        reader, writer = await asyncio.open_unix_connection(endpoint)
        self.detach()
        writer.write(b'\x01' + base64.urlsafe_b64decode(msg['token'] + '=='))
        writer.write(self.pending)
        self.count = len(self.pending)
        self.pending.clear()
        task = asyncio.create_task(input_frames(reader, self.master, isinstance(self.app, browser.Integration)))
        self.stream = msg['stream_id'], writer, task, send
        self.attached.set()
        if self.output.done():
            self.detach(done=True)

    def detach(self, stream=None, done=False):
        if self.stream and (stream is None or self.stream[0] == stream):
            stream, writer, task, send = self.stream
            self.stream = None
            self.attached.clear()
            task.cancel()
            writer.close()
            send(type='data.closed', block_id=self.bid, stream_id=stream, count=self.count,
                 terminal_result='done' if done else 'failed')

    async def close(self):
        self.detach()
        if isinstance(self.app, (document.Integration, editor.Integration)):
            await self.stop_following()
            await self.app.close()
        if self.proc is not None:
            self.output.cancel()
            await asyncio.gather(self.output, return_exceptions=True)
            # Hang up the controlling terminal before waiting for its program.
            os.close(self.master)
            for _ in range(50):
                if self.proc.poll() is not None:
                    break
                await asyncio.sleep(.01)
            else:
                self.proc.kill()
                self.proc.wait()
        self.tmp.cleanup()


async def main():
    read, write = map(int, os.environ['REX_PLUGIN_PIPES'].split(','))
    src = asyncio.StreamReader(limit=4 * 1024 * 1024)
    await asyncio.get_running_loop().connect_read_pipe(lambda: asyncio.StreamReaderProtocol(src), os.fdopen(read, 'rb'))
    dest = os.fdopen(write, 'w')

    def send(**msg):
        print(json.dumps(msg, separators=(',', ':')), file=dest, flush=True)

    hello = json.loads(await src.readline())
    if hello['type'] != 'hello' or hello['api_revision'] < 64:
        raise RuntimeError('Rex revision 64 required')
    send(type='welcome', api_revision=64, version='0.5', creators=list(creators()))
    blocks, calls = {}, {}

    async def request(msg):
        kind, bid = msg['type'], msg.get('block_id')
        try:
            result = {}
            if kind == 'block.create':
                blocks[bid] = Block(msg)
            elif kind == 'terminal.open':
                await blocks[bid].attach(msg, hello['data_endpoint'], send)
            elif kind == 'block.call':
                result = await blocks[bid].call(msg, blocks)
            elif kind == 'block.close':
                for owner, task in calls.values():
                    if owner == bid:
                        task.cancel()
                await blocks.pop(bid).close()
            else:
                raise ValueError('Unsupported request: ' + kind)
            send(type='reply', id=msg['id'], result=result)
        except (KeyError, OSError, RuntimeError, ValueError) as exc:
            code = 'invalid_input' if isinstance(exc, ValueError) else 'internal'
            send(type='reply', id=msg['id'], error={'code': code, 'message': str(exc)})
        except Exception as exc:
            # A bad request for one block must not tear down the other live programs.
            send(type='reply', id=msg['id'], error={'code': 'internal', 'message': f'Block request failed: {type(exc).__name__}'})

    try:
        while line := await src.readline():
            msg = json.loads(line)
            kind, bid = msg['type'], msg.get('block_id')
            if kind == 'shutdown':
                break
            if kind == 'block.event':
                send(type='ack', block_id=bid, seq=msg['seq'])
            elif kind == 'data.cancel' and bid in blocks:
                blocks[bid].detach(msg['stream_id'])
            elif kind == 'cancel':
                if msg['id'] in calls:
                    calls[msg['id']][1].cancel()
            elif kind == 'block.call':
                task = asyncio.create_task(request(msg))
                calls[msg['id']] = bid, task
                task.add_done_callback(lambda _, key=msg['id']: calls.pop(key, None))
            elif 'id' in msg:
                await request(msg)
    finally:
        for _, task in calls.values():
            task.cancel()
        await asyncio.gather(*(block.close() for block in blocks.values()))
    send(type='bye')


if __name__ == '__main__':
    asyncio.run(main())
