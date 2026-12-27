"""Only a local GTK Save may publish a completed Chromium download."""
import asyncio
from contextlib import ExitStack, suppress
import errno
import os
from pathlib import Path
import re
import secrets
import stat


LIMIT = 64 * 1024 * 1024
_WAITING = 4  # Unsaved files usually sit in memory, behind /tmp.
_DIRECTORY = os.O_DIRECTORY | os.O_NOFOLLOW


class Unusable(OSError):
    """The download folder cannot be opened or trusted. The text is for the user."""


def _valid_name(name):
    return (isinstance(name, str) and 0 < len(name) <= 240 and name.isprintable()
            and name == name.strip() and not name.startswith(('.', '-'))
            and '/' not in name and '\\' not in name and len(name.encode()) <= 240)


def _destination():
    # The file that xdg-user-dirs maintains. A folder set to $HOME itself is disabled.
    home = Path.home()
    config = Path(os.getenv('XDG_CONFIG_HOME') or home / '.config') / 'user-dirs.dirs'
    with suppress(OSError, ValueError):
        # xdg-user-dirs escapes shell metacharacters inside the quoted path.
        pattern = r'^XDG_DOWNLOAD_DIR="(\$HOME)?(/(?:[^"\\\n]|\\.)*)"'
        if match := re.search(pattern, config.read_text(), re.MULTILINE):
            path = re.sub(r'\\(["\\$`])', r'\1', match[2])
            folder = Path(home if match[1] else '/', path.lstrip('/'))
            if folder != home:
                return folder
    return home / 'Downloads'


def save(folder, item):
    """Copy the file under a free name. Return that name and its folder."""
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
        target = _destination()
        try:
            with suppress(FileExistsError):
                os.mkdir(target, 0o700)
            # The folder may be a link, for example to another disk. The folder it leads to is checked.
            dest = opened(target, os.O_DIRECTORY)
            info = os.fstat(dest)
            if info.st_uid != os.getuid() or info.st_mode & 0o022:
                raise PermissionError(errno.EPERM, 'it must be yours, and other users must not be able to write to it')
            # Linux: link the complete, private inode once. No partial name or overwrite race.
            out = opened('.', os.O_TMPFILE | os.O_WRONLY, 0o600, dir_fd=dest)
        except OSError as error:
            raise Unusable(f'Cannot use your download folder: {error.strerror}.') from None
        offset = 0
        while offset < item['received']:
            n = os.sendfile(out, src, offset, item['received'] - offset)
            if not n:
                raise OSError
            offset += n
        os.fsync(out)
        path = Path(item['name'])
        for n in range(100):
            name = f'{path.stem} ({n}){path.suffix}' if n else path.name
            with suppress(FileExistsError):
                os.link(f'/proc/self/fd/{out}', name, dst_dir_fd=dest)
                return name, target.name
        raise FileExistsError


class Downloads:
    """Offer one download at a time in the toolbar. The others wait their turn."""

    def __init__(self, folder, emit, send):
        self.folder = folder
        self.emit = emit
        self.send = send
        self.items = {}  # By Chromium's download ID, oldest first.

    async def report(self, message):
        ident, state = message['id'], message['state']
        path = Path(message['path'])  # Empty until Chromium has chosen a name.
        if state == 'started':
            self.items[ident] = dict(event='download', state='downloading', name='Download', received=0,
                                     guid=secrets.token_hex(16))
        item = self.items.get(ident)
        if not item or item['state'] != 'downloading':
            return  # Saved, discarded or refused before Chromium noticed.
        name = path.name if _valid_name(path.name) else 'The file'
        problem = None
        if state == 'blocked':
            problem = f'Chromium blocked this download as possibly unsafe: {name}'
        elif state == 'failed':
            problem = f'Download failed: {name}'
        elif max(message['received'], message['total']) > LIMIT:
            problem = f'Download cancelled. The limit is {LIMIT >> 20} MiB: {name}'
        elif len(self.items) > _WAITING:
            problem = 'Save or discard the waiting downloads before starting another.'
        elif (path.name or state == 'complete') and (path.parent != self.folder or not _valid_name(path.name)):
            problem = 'Download cancelled. Renux cannot save a file with this name.'
        if problem:
            return await self._finish(ident, state='failed', message=problem)
        item.update(name=path.name or item['name'], received=message['received'],
                    state='ready' if state == 'complete' else 'downloading')
        if next(iter(self.items)) == ident:
            await self.emit(item)

    async def command(self, op, guid):
        ident = next((key for key, item in self.items.items() if item['guid'] == guid), None)
        if ident is None:
            return
        item = self.items[ident]
        if op == 'discard':
            await self._finish(ident, state='discarded')
        elif item['state'] == 'ready':
            try:
                name, folder = await asyncio.to_thread(save, self.folder, item)
            except OSError as error:
                message = 'Cannot save the download. Your download folder needs enough free space.'
                await self.emit(dict(event='error', message=str(error) if isinstance(error, Unusable) else message))
                return
            await self._finish(ident, state='saved', message=f'Saved to {folder}: {name}')

    async def _finish(self, ident, **outcome):
        # Free the space now, not when the session ends.
        item = self.items.pop(ident)
        if item['state'] == 'ready':
            with suppress(OSError):
                (self.folder / item['name']).unlink()
        await self.send(dict(op='dropDownload', id=ident))
        await self.emit(dict(event='download', **outcome))
        if self.items:
            await self.emit(next(iter(self.items.values())))
