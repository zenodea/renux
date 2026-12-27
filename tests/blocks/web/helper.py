"""Run with python3 -B tests/blocks/web/helper.py. No browser or Rex server needed."""
import asyncio
import os
from pathlib import Path
import sys
import tempfile
from unittest.mock import AsyncMock, Mock, patch

root = Path(__file__).resolve().parents[3]
sys.path[:0] = [str(root / 'scripts/rex_blocks'), str(root / 'src/blocks/web')]
import downloads
from tabs import Toolbar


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
    toolbar = Toolbar(emit, Path('.'), 'fixture', Mock())
    for forged in (dict(event='agent', mode='control', available=True), dict(event='closed')):
        await toolbar.handle(forged)
    emit.assert_not_awaited()
    found = dict(event='find', text='a', matched=True)
    await toolbar.handle(found)
    emit.assert_awaited_once_with(found)


if __name__ == '__main__':
    saving()
    asyncio.run(forwarding())
