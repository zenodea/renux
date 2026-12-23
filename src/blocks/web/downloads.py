"""One disposable Chromium download. Only a local Save can publish it."""
import asyncio
from contextlib import ExitStack, suppress
import os
from pathlib import Path
import re
import stat
import tempfile
import time


LIMIT = 64 * 1024 * 1024
_DIRECTORY = os.O_DIRECTORY | os.O_NOFOLLOW
_GUID = re.compile(r'[0-9a-f]{8}(?:-[0-9a-f]{4}){3}-[0-9a-f]{12}', re.IGNORECASE | re.ASCII)


def _valid_name(name):
    return (isinstance(name, str) and 0 < len(name) <= 240 and name.isprintable()
            and name == name.strip() and not name.startswith(('.', '-'))
            and '/' not in name and '\\' not in name and len(name.encode()) <= 240)


def _save(folder, item):
    with ExitStack() as stack:
        def opened(*args, **kwargs):
            fd = os.open(*args, **kwargs)
            stack.callback(os.close, fd)
            return fd

        scratch = opened(folder, _DIRECTORY)
        src = opened(item['guid'], os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK, dir_fd=scratch)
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


class Downloads:
    def __init__(self, browser, home):
        self.browser = browser
        self.folder = tempfile.mkdtemp(dir=home, prefix='downloads-')
        self.item = None

    async def start(self):
        await self.browser.call('Browser.setDownloadBehavior', behavior='allowAndName',
                                downloadPath=self.folder, eventsEnabled=True)

    def _discard(self, guid):
        with suppress(OSError):
            folder = os.open(self.folder, _DIRECTORY)
            try:
                for name in (guid, guid + '.crdownload'):
                    with suppress(FileNotFoundError):
                        os.unlink(name, dir_fd=folder)
            finally:
                os.close(folder)

    async def _finish(self, state, cancel=False):
        item, self.item = self.item, None
        if cancel:
            self.browser.send('Browser.cancelDownload', guid=item['guid'])
        self._discard(item['guid'])
        await self.browser.emit(dict(item, state=state))

    async def event(self, method, p):
        guid = p.get('guid')
        if not isinstance(guid, str) or not _GUID.fullmatch(guid):
            return
        item = self.item
        mirrored = getattr(self.browser, 'mirrored', False)
        if method == 'Browser.downloadWillBegin':
            if item and guid == item['guid']:
                return
            name = p.get('suggestedFilename')
            if item or mirrored or not _valid_name(name):
                self.browser.send('Browser.cancelDownload', guid=guid)
                return
            self.item = dict(event='download', guid=guid, name=name, state='downloading', received=0, total=0)
            self.last = time.monotonic()
            await self.browser.emit(self.item.copy())
            return
        if method != 'Browser.downloadProgress':
            return
        state = p.get('state')
        if not item or guid != item['guid']:
            # A rejected transfer can finish before Chromium receives cancelDownload.
            if state == 'inProgress':
                self.browser.send('Browser.cancelDownload', guid=guid)
            elif state in ('completed', 'canceled'):
                self._discard(guid)
            return
        if item['state'] != 'downloading':
            return
        if state == 'canceled':
            return await self._finish('canceled')
        received, total = p.get('receivedBytes'), p.get('totalBytes')
        if (mirrored or state not in ('inProgress', 'completed') or not all(
                type(n) in (int, float) and 0 <= n <= LIMIT and n == int(n) for n in (received, total))):
            return await self._finish('failed', cancel=True)
        item.update(received=int(received), total=int(total))
        if state == 'completed':
            item['state'] = 'ready'
        elif time.monotonic() - self.last < .2:
            return
        self.last = time.monotonic()
        await self.browser.emit(item.copy())

    async def command(self, cmd):
        item = self.item
        if (not isinstance(cmd, dict) or cmd.keys() != {'op', 'guid'}
                or cmd['op'] not in ('saveDownload', 'cancelDownload')
                or not item or cmd['guid'] != item['guid'] or item['state'] == 'saving'
                or getattr(self.browser, 'mirrored', False)):
            raise ValueError
        if cmd['op'] == 'cancelDownload':
            return await self._finish('canceled', cancel=item['state'] == 'downloading')
        if item['state'] != 'ready':
            raise ValueError
        item['state'] = 'saving'
        try:
            await asyncio.to_thread(_save, self.folder, item)
        except OSError:
            await self._finish('failed')
            await self.browser.emit(dict(event='error', message='Could not save to ~/Downloads. '
                                                               'Existing files are never replaced.'))
        else:
            await self._finish('saved')
