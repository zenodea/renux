#!/usr/bin/env python3
"""Run after npm ci --ignore-scripts --prefix scripts/rex_blocks. No Rex server required."""
import asyncio
import base64
import hashlib
import os
from pathlib import Path
import sys
import tempfile
from unittest.mock import patch
import xml.etree.ElementTree as ET

sys.path.insert(0, str(Path(__file__).resolve().parents[3] / 'scripts/rex_blocks'))
from markdown import assets


async def test(root):
    docs = root / 'docs'
    docs.mkdir()
    path = str(docs / 'guide.md')

    def request(kind, source, **args):
        return assets.asset(str(root), path, dict(kind=kind, source=source, **args))

    async def reject(call, error=ValueError):
        try:
            await call
        except error:
            return
        raise AssertionError('Expected asset request to fail')

    name = '../my%20image.png'
    image = root / 'my image.png'
    png = base64.b64decode('iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mNk+A8AAQUBAScY42YAAAAASUVORK5CYII=')
    image.write_bytes(png + bytes(96 * 1024))
    first = await request('image', name, generation='')
    generation = first['generation']
    last = await request('image', name, offset=96 * 1024, generation=generation)
    assert len(generation) == 64 and generation == last['generation']
    assert last == await request('image', name, offset=96 * 1024)  # Legacy client without a pin.
    assert first['mime'] == 'image/png' and first['total'] == last['total'] == image.stat().st_size
    assert len(base64.b64decode(first['data'])) == 96 * 1024
    assert base64.b64decode(first['data']) + base64.b64decode(last['data']) == image.read_bytes()
    # A second file of the same size, including one replacing the original path, must not splice in.
    other = docs / 'other.png'
    other.write_bytes(png + b'b' * (96 * 1024))
    await reject(request('image', other.name, offset=96 * 1024, generation=generation))
    other.replace(image)
    await reject(request('image', name, offset=96 * 1024, generation=generation))
    assert generation != (await request('image', name))['generation']
    with patch.object(assets, '_stamp', side_effect=[(image.stat().st_size, 1), (image.stat().st_size, 2)]):
        await reject(request('image', name))  # Changed between the initial and final fstat.
    for options in [dict(offset=-1), dict(offset=True), dict(offset=last['total']), dict(dark=1), dict(extra=None),
                    dict(generation=None), dict(generation='malformed'), dict(generation='', offset=1)]:
        await reject(request('image', name, **options))
    (docs / 'link.png').symlink_to(image)
    (docs / 'link').symlink_to(root)
    os.mkfifo(docs / 'pipe.png')
    (docs / 'fake.png').write_text('not an image')
    with (docs / 'big.png').open('wb') as file:
        file.write(png)
        file.truncate(6 * 1024 * 1024 + 1)
    for bad in ['link.png', 'link/my image.png', 'fake.png', 'pipe.png', 'big.png', 'https://example.org/a.png',
                str(image), '%2fetc/image.png', '%2e%2e/../outside.png', 'file:///image.png', 'x%00.png', '%ff.png']:
        await reject(request('image', bad))

    # Revisions that change only prose must not retransmit a large project image.
    image.write_bytes(png + bytes(1_600_000 - len(png)))
    first = await request('image', name)
    probe = dict(if_generation=first['generation'])
    assert await request('image', name, **probe) == dict(first, data='')
    other.write_bytes(png + b'b' * (1_600_000 - len(png)))
    other.replace(image)
    changed = await request('image', name, **probe)
    assert changed['generation'] != first['generation'] and changed == await request('image', name)
    await reject(request('image', name, **probe, offset=96 * 1024))
    await reject(request('image', name, **probe, generation=first['generation']))
    await reject(request('image', name, if_generation=None))
    await reject(request('math', 'x', **probe))
    image.unlink()
    await reject(request('image', name, **probe))

    icon = docs / 'icon.svg'
    icon.write_text('<svg viewBox="0 0 10 10"><circle cx="5" cy="5" r="5" fill="#222"/></svg>')
    local = await request('image', 'icon.svg')
    assert b'<circle ' in base64.b64decode(local['data'])
    icon.write_text(icon.read_text().replace('#222', '#333'))
    await reject(request('image', 'icon.svg', offset=1, generation=local['generation']))
    for unsafe in ['<script/>', '<g onload="fn()"/>', '<style>@import url(https://example.org);</style>',
                   '<image href="file:///a.png"/>', '<rect fill="&#117;rl(https://example.org)"/>',
                   '<use href="#other"/>', '<foreignObject/>', '<rect style="fill:url(//example.org)"/>']:
        icon.write_text(f'<svg>{unsafe}</svg>')
        await reject(request('image', 'icon.svg'))
    icon.write_text('<!DOCTYPE svg [<!ENTITY x "Y">]><svg><text>&x;</text></svg>')
    await reject(request('image', 'icon.svg'))

    formula = r'\int_0^1 \frac{x}{\sqrt{1-x^2}}\,dx \in \mathbb{R}'
    for kind, source, mark in [('math', formula, b'<path '), ('mermaid', 'graph LR; A-->B;', b'>B</text>')]:
        light, again = await asyncio.gather(request(kind, source), request(kind, source))
        assert light == again and light['mime'] == 'image/svg+xml'
        svg = base64.b64decode(light['data'])
        assert mark in svg and 'viewBox' in ET.fromstring(svg).attrib
        assert not any(token in svg for token in (b'<style', b'<script', b'@import', b'var(--', b'href='))
        assert light['generation'] == hashlib.sha256(svg).hexdigest()
        await reject(request(kind, source, dark=True, generation=light['generation'], offset=1))
        assert light != await request(kind, source, dark=True)
        with patch.dict(os.environ, PATH=str(root)):
            assert light == await request(kind, source)  # Cached, even without Node on PATH.
            await reject(request('math', 'x+1'), RuntimeError)
    await reject(request('math', r'\require{html}\href{https://example.org}{x}'))
    await reject(request('mermaid', 'not a diagram'))
    await reject(request('math', 'π' * 8193))
    with patch.object(assets, '_TIMEOUT', .01):
        await reject(request('math', 'x+1'), RuntimeError)
    assert (await request('math', 'x+1'))['total'] > 0  # Timeout released the renderer for a retry.


with tempfile.TemporaryDirectory() as tmp:
    asyncio.run(test(Path(tmp)))
