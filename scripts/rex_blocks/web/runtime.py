"""Private, same-user endpoints shared by the block renderer and Rex plugin."""
from contextlib import suppress
import errno
import fcntl
import os
from pathlib import Path
import re
import socket
import stat
import struct

# The largest frame a terminal is sent. pane.h has the same size for the renderer.
FRAME_WIDTH, FRAME_HEIGHT = 1280, 900


def same_user(writer):
    sock = writer.get_extra_info('socket')
    _, uid, _ = struct.unpack('iII', sock.getsockopt(socket.SOL_SOCKET, socket.SO_PEERCRED, 12))
    return uid == os.getuid()


def endpoint(block, suffix):
    if not isinstance(block, str) or not re.fullmatch(r'block:[0-9a-f]{8}(?:-[0-9a-f]{4}){3}-[0-9a-f]{12}', block):
        return
    root = Path(os.getenv('XDG_RUNTIME_DIR') or f'/run/user/{os.getuid()}')
    if not root.is_absolute():
        return
    folder = root / 'renux-browser'
    for path in (root, folder):
        if path == folder:
            path.mkdir(mode=0o700, exist_ok=True)
        info = path.lstat()
        if info.st_uid != os.getuid() or info.st_mode != stat.S_IFDIR | 0o700:
            return
    return folder / (block + suffix)


def _unlink(path, inode):
    with suppress(OSError):
        if path.lstat().st_ino == inode:
            path.unlink()


def bind(path, stack):
    # A lock distinguishes a dead helper from one between bind() and listen().
    lock = path.with_suffix('.lock')
    fd = os.open(lock, os.O_CREAT | os.O_RDWR | os.O_NOFOLLOW | os.O_NONBLOCK, 0o600)
    stack.callback(os.close, fd)
    info = os.fstat(fd)
    if not stat.S_ISREG(info.st_mode) or info.st_uid != os.getuid():
        raise OSError
    fcntl.flock(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
    stack.callback(_unlink, lock, info.st_ino)
    with suppress(FileNotFoundError):
        old = path.lstat()
        if stat.S_ISSOCK(old.st_mode) and old.st_uid == os.getuid():
            with socket.socket(socket.AF_UNIX) as probe:
                probe.setblocking(False)
                if probe.connect_ex(str(path)) == errno.ECONNREFUSED:
                    _unlink(path, old.st_ino)
    sock = stack.enter_context(socket.socket(socket.AF_UNIX))
    sock.bind(str(path))
    stack.callback(_unlink, path, path.lstat().st_ino)
    path.chmod(0o600)
    return sock
