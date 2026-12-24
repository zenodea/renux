"""Only a local GTK Save may publish a completed Chromium download."""
from contextlib import ExitStack, suppress
import os
from pathlib import Path
import secrets
import stat


LIMIT = 64 * 1024 * 1024
_DIRECTORY = os.O_DIRECTORY | os.O_NOFOLLOW


def _valid_name(name):
    return (isinstance(name, str) and 0 < len(name) <= 240 and name.isprintable()
            and name == name.strip() and not name.startswith(('.', '-'))
            and '/' not in name and '\\' not in name and len(name.encode()) <= 240)


def offer(folder, message):
    path = Path(message['path'])
    size = message['received']
    if (path.parent != folder or not _valid_name(path.name)
            or type(size) is not int or not 0 <= size <= LIMIT):
        return None
    return dict(event='download', state='ready', name=path.name, received=size, guid=secrets.token_hex(16))


def save(folder, item):
    with ExitStack() as stack:
        def opened(*args, **kwargs):
            fd = os.open(*args, **kwargs)
            stack.callback(os.close, fd)
            return fd

        scratch = opened(folder, _DIRECTORY)
        src = opened(item['name'], os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK, dir_fd=scratch)
        info = os.fstat(src)
        if (not stat.S_ISREG(info.st_mode) or info.st_nlink != 1 or info.st_uid != os.getuid()
                or info.st_size != item['received'] or info.st_size > LIMIT):
            raise OSError
        home = opened(Path.home(), _DIRECTORY)
        with suppress(FileExistsError):
            os.mkdir('Downloads', 0o700, dir_fd=home)
        dest = opened('Downloads', _DIRECTORY, dir_fd=home)
        info = os.fstat(dest)
        if info.st_uid != os.getuid() or info.st_mode & 0o022:
            raise OSError
        # Linux: link the complete, private inode once. No partial name or overwrite race.
        out = opened('.', os.O_TMPFILE | os.O_WRONLY, 0o600, dir_fd=dest)
        offset = 0
        while offset < item['received']:
            n = os.sendfile(out, src, offset, item['received'] - offset)
            if not n:
                raise OSError
            offset += n
        os.fsync(out)
        os.link(f'/proc/self/fd/{out}', item['name'], dst_dir_fd=dest)
