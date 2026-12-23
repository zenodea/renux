"""Read project images and render isolated Markdown figures for the native viewer."""
import asyncio
import base64
from collections import OrderedDict
import functools
import hashlib
import json
import os
from pathlib import Path
import re
from urllib.parse import unquote
import xml.etree.ElementTree as ET


_LIMIT = 6 * 1024 * 1024
_CHUNK = 96 * 1024
_TIMEOUT = 4
_SVG = 'image/svg+xml'
_MIME = {'.png': 'image/png', '.jpg': 'image/jpeg', '.jpeg': 'image/jpeg',
         '.gif': 'image/gif', '.webp': 'image/webp', '.svg': _SVG}
_TAGS = set('svg g defs marker path rect circle ellipse line polyline polygon text tspan title desc '
            'linearGradient radialGradient stop clipPath'.split())
_ATTRS = set('id width height viewBox preserveAspectRatio transform x y x1 x2 y1 y2 cx cy dx dy r rx ry '
             'd points opacity fill fill-rule fill-opacity stroke stroke-width stroke-opacity stroke-linecap '
             'stroke-linejoin stroke-dasharray stroke-dashoffset stroke-miterlimit color text-anchor '
             'dominant-baseline font-size font-weight font-family font-style text-decoration markerWidth markerHeight '
             'markerUnits orient refX refY marker-start marker-end clip-path clip-rule gradientUnits '
             'gradientTransform offset stop-color stop-opacity'.split())


def _svg(data, generated=False):
    # Re-serialize only static shapes and text. No DTDs, CSS, scripts, <use>, href or foreign content.
    invalid = ValueError('Unsupported or unsafe SVG')
    if (len(data) > _LIMIT or b'\0' in data or b'<!DOCTYPE' in data or b'<?xml-stylesheet' in data
            or data.count(b'<') > 50000):
        raise invalid
    try:
        root = ET.fromstring(data.decode('utf-8'))
        for node in root.iter():
            node.tag = node.tag.removeprefix('{http://www.w3.org/2000/svg}')
            if node.tag not in _TAGS:
                raise invalid
            for key, value in list(node.items()):
                if key.startswith(('data-', 'aria-')) or key in ('class', 'role', 'focusable') or (generated and key == 'style'):
                    del node.attrib[key]
                elif key not in _ATTRS:
                    raise invalid
                elif key in ('fill', 'stroke', 'color', 'stop-color', 'marker-start', 'marker-end', 'clip-path'):
                    if not re.fullmatch(r'#[0-9a-fA-F]+|[a-zA-Z]+|(?:rgb|hsl)a?\([0-9.,% +\-]+\)|url\(#[\w.-]+\)', value):
                        raise invalid
        if root.tag != 'svg':
            raise invalid
        root.set('xmlns', 'http://www.w3.org/2000/svg')
        output = ET.tostring(root, encoding='utf-8')
    except (UnicodeError, ET.ParseError, RecursionError):
        raise invalid from None
    if len(output) > _LIMIT:
        raise invalid
    return output


# Consecutive chunks of the same SVG should not parse the whole image again.
_local_svg = functools.lru_cache(maxsize=1)(_svg)


def _chunk(data, offset, mime, total, generation):
    if offset >= total or len(data) != min(_CHUNK, total - offset):
        raise ValueError('Invalid asset offset or image changed while reading')
    return dict(data=base64.b64encode(data).decode('ascii'), mime=mime, total=total, generation=generation)


def _svg_chunk(svg, offset):
    return _chunk(svg[offset:offset + _CHUNK], offset, _SVG, len(svg), hashlib.sha256(svg).hexdigest())


def _stamp(file):
    info = os.fstat(file.fileno())
    return info.st_size, info.st_dev, info.st_ino, info.st_mtime_ns, info.st_ctime_ns


def _image(cwd, path, source, offset):
    from .document import open_regular  # Also used by the document watcher; rejects symlinks at every level.

    try:
        source = unquote(source, errors='strict')
    except UnicodeError:
        raise ValueError('Invalid image URL encoding') from None
    if not source.isprintable() or source.startswith('/') or ':' in source or '\\' in source:
        raise ValueError('Expected a relative project image path')
    filename = os.path.abspath(os.path.join(cwd, os.path.dirname(path or ''), source))
    mime = _MIME.get(os.path.splitext(filename)[1].lower())
    if not mime or os.path.commonpath([cwd, filename]) != cwd:
        raise ValueError('Choose a supported image under the project directory')
    try:
        with open_regular(filename) as file:
            stamp = _stamp(file)
            size = stamp[0]
            if not 0 < size <= _LIMIT:
                raise ValueError('Expected an image up to 6 MiB')
            if mime == _SVG:
                return _svg_chunk(_local_svg(file.read(_LIMIT + 1)), offset)
            header = file.read(16)
            if not ((mime == 'image/png' and header.startswith(b'\x89PNG\r\n\x1a\n') and header[12:] == b'IHDR')
                    or (mime == 'image/jpeg' and header.startswith(b'\xff\xd8\xff'))
                    or (mime == 'image/gif' and header.startswith((b'GIF87a', b'GIF89a')))
                    or (mime == 'image/webp' and header.startswith(b'RIFF') and header[8:15] == b'WEBPVP8')):
                raise ValueError('Image type does not match its extension')
            file.seek(offset)
            data = file.read(_CHUNK)
            # Pin the opened file, including same-size edits, without rereading it for every chunk.
            if _stamp(file) != stamp:
                raise ValueError('Image changed while reading')
            generation = hashlib.sha256(json.dumps([filename, stamp]).encode()).hexdigest()
            return _chunk(data, offset, mime, size, generation)
    except OSError:
        raise ValueError('Cannot read project image') from None


_render_lock = asyncio.Lock()
_cache = OrderedDict()


async def _render(kind, source, dark):
    key = kind, source, dark
    # Share finished figures and bound Node memory across all live previews on this host.
    async with _render_lock:
        if key in _cache:
            _cache.move_to_end(key)
            return _cache[key]
        request = json.dumps(dict(kind=kind, source=source, dark=dark)).encode()
        try:
            proc = await asyncio.create_subprocess_exec(
                'node', '--permission', '--allow-fs-read=.', '--disallow-code-generation-from-strings',
                '--max-old-space-size=128', 'markdown/render.mjs',
                cwd=Path(__file__).resolve().parents[1],
                env={'PATH': os.environ.get('PATH', os.defpath)}, stdin=asyncio.subprocess.PIPE,
                stdout=asyncio.subprocess.PIPE, stderr=asyncio.subprocess.DEVNULL)
        except OSError:
            raise RuntimeError('Markdown figures require Node.js and the plugin npm dependencies') from None
        try:
            data, _ = await proc.communicate(request)
        finally:
            if proc.returncode is None:
                proc.kill()
                await proc.communicate()  # Drain any buffered output before reaping a cancelled render.
        if proc.returncode or not data:
            raise ValueError('Cannot render figure. Check syntax, Node.js and plugin dependencies.')
        svg = await asyncio.to_thread(_svg, data, True)
        _cache[key] = svg
        while len(_cache) > 64 or sum(map(len, _cache.values())) > 2 * _LIMIT:
            _cache.popitem(last=False)
        return svg


async def asset(cwd: str, path: str | None, args: dict) -> dict:
    if not isinstance(args, dict) or args.keys() - {'kind', 'source', 'dark', 'offset', 'generation', 'if_generation'}:
        raise ValueError('Invalid asset arguments')
    kind, source = args.get('kind'), args.get('source')
    dark, offset = args.get('dark', False), args.get('offset', 0)
    if (kind not in ('image', 'math', 'mermaid') or not isinstance(source, str) or not source.strip()
            or '\0' in source or len(source.encode()) > (4096 if kind == 'image' else 16384)
            or type(dark) is not bool or type(offset) is not int or not 0 <= offset < _LIMIT):
        raise ValueError('Invalid asset kind, source, theme or offset')
    generation = args.get('generation', '')
    if 'generation' in args and (offset or generation != ''):
        if not isinstance(generation, str) or not re.fullmatch('[0-9a-f]{64}', generation):
            raise ValueError('Invalid asset generation')
    previous = args.get('if_generation')
    if 'if_generation' in args and (kind != 'image' or offset or generation or not isinstance(previous, str)
                                    or not re.fullmatch('[0-9a-f]{64}', previous)):
        raise ValueError('Invalid conditional image request')
    if kind == 'image':
        result = await asyncio.to_thread(_image, cwd, path, source, offset)
        if previous == result['generation']:
            result['data'] = ''  # The reader still owns this texture; don't resend the first 96 KiB.
    else:
        try:
            async with asyncio.timeout(_TIMEOUT):
                svg = await _render(kind, source, dark)
        except TimeoutError:
            raise RuntimeError('Markdown figure timed out') from None
        result = _svg_chunk(svg, offset)
    if generation and generation != result['generation']:
        raise ValueError('Asset changed while reading')
    return result
