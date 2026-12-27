"""Run with python3 -B tests/blocks/web/helper.py. No browser or Rex server needed."""
import asyncio
import fcntl
import os
from pathlib import Path
import re
import socket
import subprocess
import sys
import tempfile
from unittest.mock import AsyncMock, Mock, patch
import uuid

root = Path(__file__).resolve().parents[3]
sys.path[:0] = [str(root / 'scripts/rex_blocks'), str(root / 'src/blocks/web')]
import downloads
import surface
import tabs
from web import actions, runtime


def saving():
    item = dict(name='report.pdf', received=4)
    for kind in ('folder', 'link', 'dangling link'):
        with tempfile.TemporaryDirectory() as tmp, patch.dict(os.environ, HOME=tmp):
            os.environ.pop('XDG_CONFIG_HOME', None)
            home = Path(tmp)
            scratch = home / 'scratch'
            scratch.mkdir()
            (scratch / 'report.pdf').write_bytes(b'data')
            if kind != 'folder':
                (home / 'Downloads').symlink_to(home / 'disk')
            if kind == 'link':
                (home / 'disk').mkdir(mode=0o700)
            try:
                saved = [downloads.save(scratch, item) for _ in range(2)]
            except downloads.Unusable as error:
                saved = str(error)
            if kind == 'dangling link':
                assert 'No such file' in saved, saved
            else:
                assert saved == [('report.pdf', 'Downloads'), ('report (1).pdf', 'Downloads')], (kind, saved)
                assert (home / 'Downloads/report (1).pdf').read_bytes() == b'data'


async def forwarding():
    emit = AsyncMock()
    toolbar = tabs.Toolbar(emit, Path('.'), 'fixture', Mock())
    for forged in (dict(event='agent', mode='control', available=True), dict(event='closed')):
        await toolbar.handle(forged)
    emit.assert_not_awaited()
    found = dict(event='find', text='a', matched=True)
    await toolbar.handle(found)
    emit.assert_awaited_once_with(found)


async def strangers():
    with tempfile.TemporaryDirectory() as tmp, socket.socket(socket.AF_UNIX) as server:
        server.bind(tmp + '/toolbar.sock')
        server.listen(2)
        server.setblocking(False)
        toolbar = tabs.Toolbar(AsyncMock(), Path(tmp), 'fixture', Mock())
        with patch.object(runtime, 'same_user', side_effect=[False, True]):
            accepted = asyncio.create_task(toolbar.accept(server))
            reader, refused = await asyncio.open_unix_connection(tmp + '/toolbar.sock')
            assert not await asyncio.wait_for(reader.read(), 2)
            _, ours = await asyncio.open_unix_connection(tmp + '/toolbar.sock')
            _, writer = await asyncio.wait_for(accepted, 2)
        for end in (refused, ours, writer):
            end.close()


def sweeping():
    with tempfile.TemporaryDirectory() as tmp:
        folder = Path(tmp)
        for name, *files in (('renux-tabs-dead', 'renux.lock', 'Cookies'), ('renux-tabs-live', 'renux.lock'),
                             ('renux-pane-dead', 'wayland', 'wayland.lock'),
                             ('renux-pane-live', 'wayland', 'wayland.lock'),
                             ('renux-pane-starting', 'wayland.lock'), ('other', 'renux.lock')):
            (folder / name).mkdir()
            for file in files:
                (folder / name / file).touch()
        held = [os.open(folder / lock, os.O_RDONLY) for lock in ('renux-tabs-live/renux.lock',
                                                                 'renux-pane-live/wayland.lock')]
        for fd in held:
            fcntl.flock(fd, fcntl.LOCK_EX)
        tabs.sweep(folder)
        assert sorted(path.name for path in folder.iterdir()) == [
            'other', 'renux-pane-live', 'renux-pane-starting', 'renux-tabs-live']
        for fd in held:
            os.close(fd)


def chromium_environment():
    desktop = dict(HOME='/home/user', DISPLAY=':0', DBUS_SESSION_BUS_ADDRESS='unix:path=/run/bus', LANG='it_IT.UTF-8',
                   LC_TIME='en_GB.UTF-8', LANGUAGE='it:en', https_proxy='http://proxy:3128', NO_PROXY='localhost')
    with patch.dict(os.environ, desktop, clear=True):
        env = tabs.environment(Path('/tmp/home'), Path('/tmp/pane/wayland'))
    private = dict(HOME='/tmp/home', PATH=os.defpath, TMPDIR='/tmp/home', XDG_RUNTIME_DIR='/tmp/home',
                   WAYLAND_DISPLAY='/tmp/pane/wayland', XDG_SESSION_TYPE='wayland')
    assert env == private | {name: desktop[name] for name in ('LANG', 'LC_TIME', 'LANGUAGE', 'https_proxy', 'NO_PROXY')}
    with patch.dict(os.environ, clear=True):
        assert tabs.environment(Path('/tmp/home'), Path('/tmp/pane/wayland')) == private | dict(LANG='C.UTF-8')


def failed_start():
    with tempfile.TemporaryDirectory() as tmp, socket.socket(socket.AF_UNIX) as display:
        chromium = Path(tmp, 'chromium')
        chromium.write_text('#!/bin/sh\necho "No usable sandbox" >&2\nexit 1\n')
        chromium.chmod(0o700)
        display.bind(tmp + '/wayland')
        ours, theirs = socket.socketpair(socket.AF_UNIX, socket.SOCK_SEQPACKET)
        env = dict(PATH=tmp + os.pathsep + os.defpath, TMPDIR=tmp, XDG_RUNTIME_DIR=tmp,
                   RENUX_SURFACE_FD=str(theirs.fileno()))
        helper = subprocess.Popen(
            [sys.executable, '-IB', root / 'src/blocks/web/tabs.py', tmp + '/wayland', 'block:' + str(uuid.uuid4())],
            env=env, pass_fds=[theirs.fileno()], stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.PIPE)
        try:
            assert helper.wait(10) == 0
            assert b'exit status 1' in helper.stdout.read() and b'No usable sandbox' in helper.stderr.read()
        finally:
            helper.kill()
            for end in (ours, theirs, helper.stdin, helper.stdout, helper.stderr):
                end.close()


def copies():
    """What the C pane, the extension and the Python helpers each spell out must stay the same."""
    header = (root / 'src/blocks/web/pane.h').read_text()
    first, *later = re.search(r'enum surface_op \{([^}]+)\};', header)[1].split(',')
    assert first.strip() == 'KITTY_FRAME = 1'
    assert [op.name for op in surface.Op] == ['KITTY_FRAME', *(name.strip() for name in later)]
    sizes = re.search(r'enum \{ FRAME_WIDTH = (\d+), FRAME_HEIGHT = (\d+), VISUAL_BYTES = (\d+) \};', header)
    assert [*map(int, sizes.groups())] == [runtime.FRAME_WIDTH, runtime.FRAME_HEIGHT, surface.VISUAL_BYTES]
    worker = (root / 'src/blocks/web/extension/worker.js').read_text()
    observe = re.search(r'const observe = new Set\(\[([^\]]+)\]\);', worker)[1]
    assert sorted(re.findall(r"'(\w+)'", observe)) == sorted(actions._OBSERVE)


if __name__ == '__main__':
    saving()
    sweeping()
    chromium_environment()
    failed_start()
    copies()
    asyncio.run(forwarding())
    asyncio.run(strangers())
