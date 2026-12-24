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
import shutil
import time
from urllib.parse import unquote
import xml.etree.ElementTree as ET

from .document import open_regular


_LIMIT = 6 * 1024 * 1024
_CHUNK = 96 * 1024
_TIMEOUT = 4
_SVG = 'image/svg+xml'
_MIME = {'.png': 'image/png', '.jpg': 'image/jpeg', '.jpeg': 'image/jpeg',
         '.gif': 'image/gif', '.webp': 'image/webp', '.svg': _SVG}
# SVG policy: keep static shapes, text and references inside the same file. Drop attributes, style
# properties and editor data we don't know. Refuse the image if it has scripts, foreign content,
# embedded images, entities, or anything that points outside the file.
_TAGS = set('svg g defs marker path rect circle ellipse line polyline polygon text tspan title desc '
            'linearGradient radialGradient stop clipPath mask pattern symbol use style'.split())
_ATTRS = set('id class width height viewBox preserveAspectRatio transform x y x1 x2 y1 y2 cx cy dx dy r rx ry '
             'd points opacity fill fill-rule fill-opacity stroke stroke-width stroke-opacity stroke-linecap '
             'stroke-linejoin stroke-dasharray stroke-dashoffset stroke-miterlimit color text-anchor '
             'dominant-baseline font-size font-weight font-family font-style text-decoration markerWidth markerHeight '
             'markerUnits orient refX refY marker marker-start marker-mid marker-end clip-path clip-rule '
             'clipPathUnits gradientUnits gradientTransform spreadMethod fx fy fr offset stop-color stop-opacity '
             'mask mask-type maskUnits maskContentUnits patternUnits patternContentUnits patternTransform '
             'display visibility overflow paint-order vector-effect mix-blend-mode isolation '
             'letter-spacing word-spacing baseline-shift rotate textLength lengthAdjust'.split())
_PAINTS = set('fill stroke color stop-color marker marker-start marker-mid marker-end clip-path mask'.split())
_COLOR = r'(?:#[0-9a-fA-F]+|[a-zA-Z-]+|(?:rgb|hsl)a?\([0-9.,% +/\-]+\))'
_PAINT = re.compile(_COLOR + r'|url\((["\']?)#[\w.:-]+\1\)(?: +' + _COLOR + ')?')
_EXTERNAL = re.compile(r'\\|url\s*\((?!\s*["\']?#)', re.I)
_SVG_NS = '{http://www.w3.org/2000/svg}'
_HREFS = 'href', '{http://www.w3.org/1999/xlink}href'


def _keep(key, value):
    if key not in _ATTRS:
        return False
    if _EXTERNAL.search(value):
        raise ValueError('Unsupported or unsafe SVG')
    return key not in _PAINTS or bool(_PAINT.fullmatch(value.strip()))


def _style(text):
    kept = []
    for part in text.split(';'):
        key, _, value = part.partition(':')
        key, value = key.strip().lower(), value.strip()
        if _keep(key, value):
            kept.append(f'{key}:{value}')
    return ';'.join(kept)


def _sheet(text):
    # Only plain rules such as .st0{fill:#fff}, as Illustrator writes them. No @import or @font-face.
    text = re.sub(r'/\*.*?(?:\*/|\Z)', '', text, flags=re.S)
    *rules, rest = text.split('}')
    if len(text) > 16384 or '@' in text or '\\' in text or rest.strip():
        raise ValueError('Unsupported or unsafe SVG')
    kept = []
    for rule in rules:
        selector, _, body = rule.partition('{')
        # A quote or a second block here could make the renderer read text that _style didn't check.
        if re.fullmatch(r'[\w\s.,#>+~*:-]+', selector) and '{' not in body:
            kept.append(f'{selector.strip()}{{{_style(body)}}}')
    return ''.join(kept)


def _svg(data):
    invalid = ValueError('Unsupported or unsafe SVG')
    if len(data) > _LIMIT:
        raise invalid
    # Nothing loads the DTD a plain DOCTYPE names. One with a [...] subset can define entities: refuse it.
    data = re.sub(rb'<!DOCTYPE[^\[\]<>]*>', b'', data, count=1)
    if b'\0' in data or b'<!DOCTYPE' in data or b'<?xml-stylesheet' in data or data.count(b'<') > 50000:
        raise invalid
    try:
        root = ET.fromstring(data.decode('utf-8'))
        root.tag = root.tag.removeprefix(_SVG_NS)
        if root.tag != 'svg':
            raise invalid
        nodes = [root]
        while nodes:
            node = nodes.pop()
            if node.tag not in _TAGS:
                raise invalid
            for key, value in list(node.items()):
                del node.attrib[key]
                if key == 'style':
                    value = _style(value)
                elif key in _HREFS:
                    key = 'href'
                    if not re.fullmatch(r'#[\w.:-]+', value):
                        raise invalid
                elif key.startswith('on'):
                    raise invalid
                elif not _keep(key, value):
                    continue
                if value:
                    node.set(key, value)
            if node.tag == 'style':
                if len(node):
                    raise invalid
                node.text = _sheet(node.text or '')
            for child in node:
                child.tag = child.tag.removeprefix(_SVG_NS)
            # Other namespaces hold editor data. Filters only add effects such as shadows.
            node[:] = [child for child in node
                       if not child.tag.startswith('{') and child.tag not in ('metadata', 'filter')]
            nodes.extend(node)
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
    try:
        source = unquote(source, errors='strict')
    except UnicodeError:
        raise ValueError('Invalid image URL encoding') from None
    if not source.isprintable() or source.startswith('//') or ':' in source or '\\' in source:
        raise ValueError('Expected a relative project image path')
    # As on GitHub, a leading slash is the project's root, never the host's.
    base = '' if source.startswith('/') else os.path.dirname(path or '')
    filename = os.path.abspath(os.path.join(cwd, base, source.lstrip('/')))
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


_PLUGIN = Path(__file__).resolve().parents[1]
_OLD_NODE = 'Figures need Node.js 22.13 or newer on the Rex host.'
_NO_PACKAGES = 'Figures need extra packages. Run "npm ci --ignore-scripts" in scripts/rex_blocks on the Rex host.'
_render_lock = asyncio.Lock()
_cache = OrderedDict()  # Empty data marks a figure that can't be rendered.
_retry_node_at = 0.0  # Don't start a Node that is too old for every figure.


async def _figure(kind, source, dark):
    """Render in a restricted Node process. Return nothing if the figure itself is at fault."""
    global _retry_node_at
    if shutil.which('node') is None or time.monotonic() < _retry_node_at:
        raise RuntimeError(_OLD_NODE)
    if not (_PLUGIN / 'node_modules' / ('beautiful-mermaid' if kind == 'mermaid' else '@mathjax/src')).is_dir():
        raise RuntimeError(_NO_PACKAGES)
    request = json.dumps(dict(kind=kind, source=source, dark=dark)).encode()
    try:
        proc = await asyncio.create_subprocess_exec(
            'node', '--permission', '--allow-fs-read=.', '--disallow-code-generation-from-strings',
            '--max-old-space-size=128', 'markdown/render.mjs',
            cwd=_PLUGIN, env={'PATH': os.environ.get('PATH', os.defpath)}, stdin=asyncio.subprocess.PIPE,
            stdout=asyncio.subprocess.PIPE, stderr=asyncio.subprocess.DEVNULL)
    except OSError:
        raise RuntimeError('Could not start Node.js on the Rex host.') from None
    try:
        data, _ = await proc.communicate(request)
    finally:
        if proc.returncode is None:
            proc.kill()
            await proc.communicate()  # Drain any buffered output before reaping a cancelled render.
    if proc.returncode == 9:  # Node's "invalid argument": --permission is missing before 22.13.
        _retry_node_at = time.monotonic() + 60
        raise RuntimeError(_OLD_NODE)
    if proc.returncode == 20:
        raise RuntimeError(_NO_PACKAGES)
    if proc.returncode < 0:
        raise RuntimeError('Node.js stopped while rendering this figure.')
    if proc.returncode or not data:
        return b''
    try:
        return await asyncio.to_thread(_svg, data)
    except ValueError:
        return b''


async def _render(kind, source, dark):
    key = kind, source, dark
    # Share finished figures and bound Node memory across all live previews on this host.
    async with _render_lock:
        if key not in _cache:
            try:
                # Start the clock here, so waiting for other figures doesn't count.
                async with asyncio.timeout(_TIMEOUT):
                    _cache[key] = await _figure(kind, source, dark)
            except TimeoutError:
                raise RuntimeError('Markdown figure timed out') from None
        _cache.move_to_end(key)
        svg = _cache[key]
        while len(_cache) > 64 or sum(map(len, _cache.values())) > 2 * _LIMIT:
            _cache.popitem(last=False)
    if not svg:
        raise ValueError('Cannot render this figure. Check its syntax.')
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
        result = _svg_chunk(await _render(kind, source, dark), offset)
    if generation and generation != result['generation']:
        raise ValueError('Asset changed while reading')
    return result
