#!/usr/bin/env python3
"""Exercise the Save boundary with disposable browser and user homes."""
import asyncio
import os
from pathlib import Path
import sys
import tempfile
from unittest.mock import patch

sys.path.insert(0, str(Path(__file__).resolve().parents[3] / 'src/blocks/web'))
import downloads


GUID = '12345678-1234-4321-abcd-123456789abc'
OTHER = GUID[:-1] + 'd'
SAVE = dict(op='saveDownload', guid=GUID)
CANCEL = dict(op='cancelDownload', guid=GUID)


class Browser:
    mirrored = False

    def __init__(self):
        self.requests = []
        self.events = []

    async def call(self, method, **params):
        assert method == 'Browser.setDownloadBehavior'
        self.behavior = params

    def send(self, method, **params):
        assert method == 'Browser.cancelDownload'
        self.requests.append(params)

    async def emit(self, event):
        self.events.append(event)


async def exercise(root):
    browser = Browser()
    manager = downloads.Downloads(browser, root)
    await manager.start()
    assert browser.behavior == dict(behavior='allowAndName', downloadPath=manager.folder, eventsEnabled=True)
    folder = Path(manager.folder)
    assert folder.parent == root and folder.stat().st_mode & 0o777 == 0o700
    src = folder / GUID
    dest = root / 'user' / 'Downloads'
    dest.parent.mkdir()

    async def begin(name='file.txt', guid=GUID):
        await manager.event('Browser.downloadWillBegin', dict(guid=guid, suggestedFilename=name))

    async def progress(state='completed', received=3, total=3, guid=GUID):
        await manager.event('Browser.downloadProgress', dict(guid=guid, state=state, receivedBytes=received,
                                                              totalBytes=total, filePath=str(root / 'ignored')))

    async def rejected(cmd):
        try:
            await manager.command(cmd)
        except ValueError:
            return
        raise AssertionError('Unexpected download command accepted')

    async def save_failure():
        await progress()
        await manager.command(SAVE)
        assert browser.events[-2]['state'] == 'failed' and browser.events[-1]['event'] == 'error'
        assert not src.exists() and not src.is_symlink()

    await begin(guid='../unsafe')
    for name in ('', '.', '..', '.hidden', '/tmp/file', '../file', 'a/b', 'a\\b', 'a\0', 'a\n',
                 'x\u202eexe', ' x', 'x ', 'é' * 121, None):
        await begin(name)
        assert browser.requests.pop() == dict(guid=GUID)
    browser.mirrored = True
    await begin()
    assert browser.requests.pop() == dict(guid=GUID) and not browser.events
    browser.mirrored = False
    with patch('downloads.time.monotonic', return_value=10) as clock:
        await begin()
        for n in range(10):
            await progress('inProgress', n, 10)
        assert len(browser.events) == 1
        clock.return_value += .21
        await progress('inProgress', 10, 10)
        assert len(browser.events) == 2 and browser.events[-1]['received'] == 10
    await rejected(SAVE)
    await begin(guid=OTHER)
    assert browser.requests.pop() == dict(guid=OTHER)
    (folder / OTHER).touch()
    await progress(guid=OTHER)
    assert not (folder / OTHER).exists()
    await manager.command(CANCEL)
    assert browser.requests.pop() == dict(guid=GUID) and browser.events[-1]['state'] == 'canceled'
    await begin()
    src.touch()
    browser.mirrored = True
    await progress('inProgress')
    assert browser.requests.pop() == dict(guid=GUID) and not src.exists()
    browser.mirrored = False
    await progress()
    await rejected(SAVE)
    for value in (downloads.LIMIT + 1, -1, float('nan'), True, '3'):
        await begin()
        await progress('inProgress', total=value)
        assert browser.requests.pop() == dict(guid=GUID) and browser.events[-1]['state'] == 'failed'
    await begin()
    await progress(received=downloads.LIMIT + 1, total=0)
    assert browser.events[-1]['state'] == 'failed'
    await begin()
    src.write_bytes(b'abc')
    await progress()
    assert browser.events[-1] == dict(event='download', guid=GUID, name='file.txt', state='ready', received=3, total=3)
    await rejected(dict(SAVE, guid=OTHER))
    await rejected(dict(SAVE, path='override'))
    await rejected(dict(SAVE, op='Browser.setDownloadBehavior'))
    browser.mirrored = True
    await rejected(SAVE)
    browser.mirrored = False
    await manager.command(CANCEL)
    await rejected(SAVE)
    assert not src.exists() and not dest.exists()

    untouched = root / 'untouched'
    untouched.write_bytes(b'xyz')
    for make in (lambda: src.symlink_to(untouched), lambda: src.hardlink_to(untouched),
                 lambda: os.mkfifo(src), lambda: src.write_bytes(b'longer'), lambda: None):
        await begin()
        make()
        await save_failure()
        assert not dest.exists() and untouched.read_bytes() == b'xyz'
    dest.symlink_to(root)
    await begin()
    src.write_bytes(b'abc')
    await save_failure()
    assert not (root / 'file.txt').exists()
    dest.unlink()
    await begin()
    src.write_bytes(b'abc')
    with patch('os.sendfile', side_effect=OSError):
        await save_failure()
    assert not list(dest.iterdir())
    out = dest / 'file.txt'
    out.symlink_to(untouched)
    await begin()
    src.write_bytes(b'abc')
    await save_failure()
    assert out.is_symlink() and untouched.read_bytes() == b'xyz'
    out.unlink()
    await begin()
    src.write_bytes(b'abc')
    await progress()
    await asyncio.gather(manager.command(SAVE), rejected(SAVE))
    assert browser.events[-1]['state'] == 'saved' and not src.exists()
    assert out.read_bytes() == b'abc' and out.stat().st_mode & 0o777 == 0o600
    await rejected(SAVE)
    await begin()
    src.write_bytes(b'def')
    await save_failure()
    assert out.read_bytes() == b'abc' and list(dest.iterdir()) == [out]


if __name__ == '__main__':
    with tempfile.TemporaryDirectory(dir='/tmp') as tmp, patch.dict(os.environ, HOME=tmp + '/user'):
        asyncio.run(exercise(Path(tmp)))
