"""A read-only Markdown preview shared by Rex methods and a standalone PTY viewer."""
import asyncio
import hashlib
import html
import json
import os
import re
import select
import stat
import sys
import termios
import time
import tty
import unicodedata


def _method(description, required=(), **properties):
    return {
        'description': description,
        'input_schema': {'type': 'object', 'properties': properties,
                         'required': list(required), 'additionalProperties': False},
        'output_schema': {'type': 'object'},
    }


_LIMIT = 128 * 1024
_JSON_LIMIT = 224 * 1024
_EXTENSIONS = ('.md', '.markdown', '.mdown', '.mkd', '.mkdn', '.mkdown', '.mdwn', '.mdx', '.qmd', '.rmd')
METHODS = {
    'state': _method('Current cwd, path (null for inline text), revision and navigation heading.'),
    'document': _method('Read the source and state. Matching revision omits the unchanged markdown.',
                        revision={'type': 'string', 'maxLength': 128}),
    'open': _method('Watch a UTF-8 Markdown file or README under cwd, up to 128 KiB. No symlinks.',
                    ('path',), path={'type': 'string', 'minLength': 1, 'maxLength': 4096}),
    'render': _method('Preview inline Markdown instead of watching a file. Does not write to the project.',
                      ('markdown',), markdown={'type': 'string', 'maxLength': _LIMIT}),
    'outline': _method('List up to 200 headings, also in quotes and lists, with level and 1-based source line.'),
    'goto': _method('Jump to the first matching heading title, ignoring case.',
                    ('heading',), heading={'type': 'string', 'minLength': 1, 'maxLength': 1024}),
}
_HINT = '''# Markdown preview

Open a Markdown file in this project or send inline text with `render`.
With this block's ID in `$bid`:

```sh
rex block call -b "$bid" open '{"path":"notes.md"}'
```

Use **j / k** or the arrow keys to scroll, **Space** for the next page and **g / G** for top / bottom.
'''


_ESCAPE = re.compile(r'(?:\x1b\[|\x9b)[0-?]*[ -/]*[@-~]|'
                     r'(?:\x1b[]P^_]|[\x90\x9d-\x9f])[^\x07\x1b\x9c]*(?:\x07|\x1b\\|\x9c)?')


def _frontmatter(lines):
    # Match sections.zig: two ordinary horizontal rules aren't YAML.
    if not lines or lines[0].rstrip(' \t') not in ('---', '\ufeff---'):
        return 0
    mapping = False
    for n, raw in enumerate(lines[1:513], 2):
        line = raw.rstrip(' \t')
        if line in ('---', '...'):
            return n if mapping else 0
        if not mapping and line and not line.startswith('#'):
            if not re.match(r'[^:]+:(?:[ \t]|$)', line):
                break
            mapping = True
    return 0


def _lines(text):
    """Yield source line, heading level (0 prose, None code), and safe display text."""
    lines = text.splitlines()
    fence = None
    skip = _frontmatter(lines)
    for n, raw in enumerate(lines, 1):
        if n <= skip:
            continue
        line = ''.join(c for c in _ESCAPE.sub('', raw).expandtabs(4) if c.isprintable())
        if fence:
            if fence.fullmatch(line):
                fence = None
            else:
                yield n, None, line
        elif match := re.match(r' {0,3}(`{3,}|~{3,})', line):
            mark = match[1]
            fence = re.compile(r' {0,3}' + mark[0] + '{%d,} *' % len(mark))
        elif match := re.match(r' {0,3}(#{1,6})(?: +|$)', line):
            yield n, len(match[1]), re.sub(r'(?<! ) +#+$', '', line[match.end():].rstrip())
        elif line.strip() and n < len(lines) and re.fullmatch(r' {0,3}(=+|-+) *', lines[n]):
            skip = n + 1
            yield n, 1 if '=' in lines[n] else 2, line.strip()
        else:
            yield n, 0, line


_ESCAPED = r'\\[!-/:-@\[-`{-~]'
_LITERAL = _ESCAPED + r'|\$\$[^$\n]*\$\$|(?<!\$)\$[^$\n]+\$(?!\$)'
_INLINE = re.compile(_LITERAL + r'|`([^`]+)`|\*\*([^*]+)\*\*|__([^_]+)__|\*([^*]+)\*|\b_([^_]+)_\b|'
                     r'~~([^~]+)~~|!?\[([^\[\]]+)\]\([^)]{1,1024}\)')
_AUTOLINK = r'<(?:(?:https?://|mailto:)[^<>\s]+|[\w.+-]+@[\w.-]+)>'
_TOKEN = re.compile(_LITERAL + '|' + _AUTOLINK + r'|&(?:lt|gt|amp|quot|apos|nbsp|#[0-9]{1,7}|#[xX][0-9a-fA-F]{1,6});'
                    r'|(?i:</?(?:kbd|sub|sup|mark)>|<br\s*/?>|'
                    r'</?(?:a|div|span|center|section|article|picture|source|header|footer|p)(?:\s[^<>]*)?/?>)')

# Keep in sync with estimate in math.zig: comments on the page quote inline math like this.
_SYMBOLS = {'pi': 'π', 'alpha': 'α', 'beta': 'β', 'gamma': 'γ', 'delta': 'δ', 'theta': 'θ', 'lambda': 'λ',
            'mu': 'μ', 'sigma': 'σ', 'omega': 'ω', 'infty': '∞', 'times': '×', 'cdot': '·', 'pm': '±',
            'neq': '≠', 'leq': '≤', 'geq': '≥', 'approx': '≈', 'sum': '∑', 'int': '∫'}
_SCRIPT = {'^': str.maketrans('0123456789+-', '⁰¹²³⁴⁵⁶⁷⁸⁹⁺⁻'),
           '_': str.maketrans('0123456789+-', '₀₁₂₃₄₅₆₇₈₉₊₋')}


def _math(match):
    if match[1]:
        return _SYMBOLS.get(match[1], match[0])
    return (match[3] or match[4]).translate(_SCRIPT[match[2]])


def _decode(match):
    token = match[0]
    if token.startswith('\\'):
        return token[1]
    if token.startswith('<'):
        if re.fullmatch(_AUTOLINK, token):
            return token[1:-1]
        return ' ' if token[:3].lower() == '<br' else ''
    if token.startswith('$'):
        if token.startswith('$$'):
            return token
        return re.sub(r'\\([a-zA-Z]+)|([_^])(?:\{([0-9+-]{1,30})\}|([0-9+-]))', _math, token[1:-1])
    # Match the native renderer's entity subset without introducing terminal controls.
    value = html.unescape(token)
    return value if value.isprintable() or value == '\xa0' else '�'


def _inline(part):
    return _TOKEN.sub(_decode, part)


def _spans(line):
    # Keep nested emphasis in one outer span.
    if '`' not in line:
        if '**' in line:
            line = re.sub(r'\*\*([^*]*)\*([^*]+)\*([^*]*)\*\*', r'**\1\2\3**', line)
        if '__' in line:
            line = re.sub(r'\b__([^_]*)_([^_]+)_([^_]*)__\b', r'__\1\2\3__', line)
    start = 0
    for match in _INLINE.finditer(line):
        if match.lastindex is None:  # Escapes and math cannot open a style.
            continue
        yield '', _inline(line[start:match.start()])
        style = ('33', '1', '1', '3', '3', '9', '4;36')[match.lastindex - 1]
        part = match[match.lastindex]
        if style != '33' and '`' in part:
            for inner, text in _spans(part):
                yield inner or style, text
        else:
            yield style, part if style == '33' else _inline(part)
        start = match.end()
    yield '', _inline(line[start:])


def _title(line):
    return ''.join(part for _, part in _spans(line)).strip()


_NOTE_ID = r'\[\^([a-zA-Z0-9_.-]{1,64})\]'
_DEFINITION = re.compile(r' {0,3}' + _NOTE_ID + r':(.*)')
_REFERENCE = re.compile(r'`[^`]*`|' + _LITERAL + '|' + _NOTE_ID + r'(?![:(])')
_COMMENT = re.compile(r'^ {0,3}(`{3,}|~{3,})[^\n]*(?:\n.*?(?:^ {0,3}\1[`~]*[ \t\r]*$|\Z)|\Z)|'
                      r'`[^`\n]*`|' + _LITERAL + r'|<!--.*?(?:(-->)|\Z)', re.M | re.S)


_LINK_DEFINITION = re.compile(r' {0,3}\[(?!\^)([^\[\]]{1,256})\]:\s*\S+(?:\s+["\'(].*)?\s*$')
_LINK_REFERENCE = re.compile(r'`[^`]*`|' + _LITERAL + r'|(!?\[([^\[\]]+)\])(?:\[([^\[\]]{0,256})\])?(?![(\[])')


def _reference_links(source):
    # The reader shows only the text of [text][name] and hides the line that defines it.
    lines = source.splitlines()
    prose = [n - 1 for n, level, _ in _lines(source) if level is not None]
    names = set()
    for i in prose:
        if match := _LINK_DEFINITION.match(lines[i]):
            names.add(' '.join(match[1].split()).casefold())
            lines[i] = ''
    if not names:
        return source

    def link(match):
        name = ' '.join((match[3] or match[2] or '').split()).casefold()
        return match[1] + '(#)' if match[1] and name in names else match[0]

    for i in prose:
        lines[i] = _LINK_REFERENCE.sub(link, lines[i])
    return '\n'.join(lines)


def _prepare(source, include_notes=True):
    # Remove complete prose comments before counting footnotes, retaining source lines.
    if '<!--' in source:
        source = _COMMENT.sub(lambda m: '\n' * m[0].count('\n') if m[2] else m[0], source)
    if ']:' in source:
        source = _reference_links(source)
    # Mirror sections.zig: number references by first use, move definitions to Footnotes.
    if '[^' not in source:
        return source
    lines = source.splitlines()
    notes, numbers, prose = {}, {}, []
    for n, level, _ in _lines(source):
        if level is None:
            continue
        match = _DEFINITION.match(lines[n - 1])
        if not match or match[1] in notes:
            prose.append(n - 1)
            continue
        if len(notes) == 96:
            return source
        body = [match[2].strip()]
        lines[n - 1] = ''
        for i in range(n, len(lines)):
            line = lines[i]
            if line.strip() and not line.startswith(('    ', '\t')):
                break
            body.append(line[1:] if line.startswith('\t') else line[4:])
            lines[i] = ''
        notes[match[1]] = '\n'.join(body).rstrip()
    if not notes:
        return source

    def reference(match):
        if match[1] not in notes:
            return match[0]
        number = numbers.setdefault(match[1], len(numbers) + 1)
        return f'[{number}]'

    for i in prose:
        lines[i] = _REFERENCE.sub(reference, lines[i])
    if include_notes:
        ordered = '\n\n'.join(notes[key] for key in numbers | notes)
        lines.extend(('', '### Footnotes', '', ordered))
    return '\n'.join(lines)


_QUOTED = re.compile(r' {0,3}> ?')
_ITEM_HEADING = re.compile(r' *(?:[-+*]|\d{1,9}[.)]) +(#{1,6}) +(.*)')


def _nested_headings(text, depth=0):
    # A quote has its own headings and fences, and a list item can start with a heading.
    quote, start = [], 0
    for n, level, line in (*_lines(text), (0, 0, '')):
        quoted = _QUOTED.match(line) if level == 0 and depth < 8 else None
        if quote and (not quoted or n != start + len(quote)):
            for inner, *heading in _nested_headings('\n'.join(quote), depth + 1):
                yield start + inner - 1, *heading
            quote = []
        if quoted:
            start = start if quote else n
            quote.append(line[quoted.end():])
        elif level:
            yield n, level, line
        elif level == 0 and (item := _ITEM_HEADING.match(line)):
            yield n, len(item[1]), re.sub(r'(?<! ) +#+$', '', item[2].rstrip())


def _headings(text):
    # Only source headings have a line number; omit the generated Footnotes section.
    for n, level, line in _nested_headings(_prepare(text, include_notes=False)):
        title = _title(line)
        if 0 < len(title) <= 1024:
            yield {'heading': title, 'level': level, 'line': n}


def open_regular(path):
    # Resolve every component relative to a pinned directory, including on reload.
    parts = path.lstrip('/').split('/')
    flags = os.O_DIRECTORY | os.O_NOFOLLOW | getattr(os, 'O_PATH', os.O_RDONLY)
    fd = os.open('/', flags)
    try:
        for part in parts[:-1]:
            child = os.open(part, flags, dir_fd=fd)
            os.close(fd)
            fd = child
        if not stat.S_ISREG(os.stat(parts[-1], dir_fd=fd, follow_symlinks=False).st_mode):
            raise ValueError('Expected a regular file, not a directory, device or symlink')
        file = os.open(parts[-1], os.O_RDONLY | os.O_NONBLOCK | os.O_NOFOLLOW | os.O_NOCTTY, dir_fd=fd)
    finally:
        os.close(fd)
    if not stat.S_ISREG(os.fstat(file).st_mode):
        os.close(file)
        raise ValueError('Expected a regular file')
    return os.fdopen(file, 'rb')


def _read_file(path, previous):
    with open_regular(path) as source:
        info = os.fstat(source.fileno())
        if not stat.S_ISREG(info.st_mode) or info.st_size > _LIMIT:
            raise ValueError('Expected a regular file up to 128 KiB')
        stamp = info.st_dev, info.st_ino, info.st_size, info.st_mtime_ns, info.st_ctime_ns
        if previous == stamp:
            return None, stamp
        return source.read(_LIMIT + 1).decode('utf-8'), stamp


class Integration:
    def __init__(self, directory, cwd):
        self.cwd = os.path.realpath(cwd)
        self.snapshot = os.path.join(directory, 'preview.json')
        self.argv = [sys.executable, '-IB', os.path.abspath(__file__), self.snapshot]
        self.env = {}
        self.doc = self.stamp = self.watcher = self.read = None
        self.navigation = 0
        self.heading_line = None

    def configure(self, options):
        if (not isinstance(options, dict) or options.keys() - {'cwd', 'path', 'markdown'}
                or {'path', 'markdown'} <= options.keys()):
            raise ValueError('Provide either path or markdown')
        if 'path' in options:
            self._open(options['path'])
        elif 'markdown' in options:
            self._publish(None, options['markdown'])
        else:
            for name in ('README.md', 'README.markdown', 'README'):
                try:
                    self._open(name)
                    return
                except ValueError:
                    continue
            self._publish(None, _HINT)

    def preview(self, snapshot):
        # Keep the real file identity for relative links, media and comments,
        # but never let a disk refresh replace the editor's unsaved content.
        path = os.path.realpath(snapshot['path'])
        text = snapshot['markdown']
        if not self.doc['following'] or path != self.doc['path'] or text != self.doc['markdown']:
            self._publish(path, text, following=True)
            self.stamp = None

    async def follow(self, editor, alive, seen):
        """Keep copying an Nvim block's buffer until that block closes. `seen` is the last copy."""
        wait, checked = .6, time.monotonic()
        while alive():
            await asyncio.sleep(wait)
            now = time.monotonic()
            # A visible reader keeps asking for the document. Once it stops, look only now and then:
            # someone may still be watching the plain terminal view.
            if self.read is not None and now - self.read > 10 and now - checked < 30:
                continue
            checked = now
            wait = min(wait * 1.1, 2)
            try:
                snapshot = await editor.preview(self.cwd, seen)
                if snapshot is not None:
                    self.preview(snapshot)
                    seen, wait = snapshot, .6
            except (RuntimeError, ValueError):
                # Pausing on a non-Markdown buffer keeps the last preview without
                # publishing arbitrary editor contents to the document.
                continue
        # The editor is gone: stop following, so the watcher shows the file on disk again.
        doc = self.doc
        self._publish(doc['path'], doc['markdown'], doc['heading'])
        if self.watcher is None or self.watcher.done():
            self.watcher = asyncio.create_task(self._watch())

    def _publish(self, path, markdown, heading=None, following=False):
        if not isinstance(markdown, str) or '\0' in markdown:
            raise ValueError('Expected Markdown text without NUL characters')
        try:
            if len(markdown.encode()) > _LIMIT or len(json.dumps(markdown)) > _JSON_LIMIT:
                raise ValueError('Markdown exceeds 128 KiB or the JSON response limit')
        except UnicodeError:
            raise ValueError('Expected UTF-8 Markdown') from None
        # The line tells the reader which heading was meant, however it displays the title.
        doc = dict(cwd=self.cwd, path=path, heading=heading, heading_line=heading and self.heading_line,
                   markdown=markdown, following=following)
        if path is None:
            # Navigation does not create a new document. Replacing its text does:
            # never silently publish old feedback on a different inline draft.
            doc['inline_id'] = hashlib.sha256(markdown.encode()).hexdigest()
        # Explicitly visiting the same heading twice must also scroll clients
        # that have manually moved away from it since the first request.
        doc['revision'] = hashlib.sha256(json.dumps([self.navigation, doc]).encode()).hexdigest()
        if doc == self.doc:
            return
        # Publish a whole generation before committing it to the methods' state.
        try:
            with open(self.snapshot + '.new', 'w') as file:
                json.dump(doc, file)
            os.replace(self.snapshot + '.new', self.snapshot)
        except OSError:
            raise RuntimeError('Could not publish Markdown preview') from None
        self.doc = doc

    def _open(self, path):
        if not isinstance(path, str) or not 1 <= len(path) <= 4096 or not path.isprintable():
            raise ValueError('Invalid Markdown path')
        path = os.path.abspath(os.path.join(self.cwd, path))
        if os.path.commonpath([self.cwd, path]) != self.cwd:
            raise ValueError('Choose a file under the project directory')
        name = os.path.basename(path).lower()
        if name != 'readme' and not name.endswith(_EXTENSIONS):
            raise ValueError('Choose a Markdown file or README')
        previous = self.stamp if self.doc and path == self.doc['path'] else None
        try:
            text, stamp = _read_file(path, previous)
        except UnicodeError:
            raise ValueError('Expected a UTF-8 file') from None
        except OSError:
            error = ValueError('Cannot read file. Check the path, permissions and symlinks.')
            error.code = 'file_unreadable'  # Renux tells this apart from other failures.
            raise error from None
        if text is not None:
            heading = self.doc['heading'] if previous and text == self.doc['markdown'] else None
            self._publish(path, text, heading)
            self.stamp = stamp
        if self.watcher is None or self.watcher.done():
            try:
                loop = asyncio.get_running_loop()
            except RuntimeError:
                return  # Synchronous setup; the first call will start the watcher.
            self.watcher = loop.create_task(self._watch())

    def _refresh(self):
        if self.doc['path'] and not self.doc['following']:
            try:
                self._open(self.doc['path'])
            except (ValueError, RuntimeError):
                pass  # Keep the last good revision during an invalid or interrupted save.

    async def _watch(self):
        while self.doc['path'] and not self.doc['following']:
            await asyncio.sleep(.4)
            self._refresh()

    async def close(self):
        if self.watcher and not self.watcher.done():
            self.watcher.cancel()
            await asyncio.gather(self.watcher, return_exceptions=True)

    async def call(self, method, args):
        if not isinstance(method, str) or method not in METHODS or not isinstance(args, dict):
            raise ValueError('Invalid Markdown request')
        schema = METHODS[method]['input_schema']
        if not set(schema['required']) <= args.keys() <= schema['properties'].keys():
            raise ValueError('Invalid Markdown arguments')
        for key, value in args.items():
            prop = schema['properties'][key]
            if not isinstance(value, str) or not prop.get('minLength', 0) <= len(value) <= prop['maxLength']:
                raise ValueError('Invalid Markdown argument: ' + key)
        if method == 'document':
            self.read = time.monotonic()
        if self.doc is None:
            self.configure({})
        if method == 'open':
            self._open(args['path'])
        elif method == 'render':
            if self.doc['path'] or self.doc['markdown'] != args['markdown']:
                self._publish(None, args['markdown'])
        else:
            self._refresh()
        if method == 'outline':
            headings, size = [], 0
            for entry in _headings(self.doc['markdown']):
                size += len(json.dumps(entry)) + 2
                if len(headings) == 200 or size > _JSON_LIMIT:
                    return dict(headings=headings, truncated=True)
                headings.append(entry)
            return dict(headings=headings, truncated=False)
        if method == 'goto':
            title = args['heading'].strip().casefold()
            # Hidden comments can leave adjacent spaces. Prefer exact spacing,
            # but always send the actual label back to the reader for scrolling.
            target = None
            for entry in _headings(self.doc['markdown']):
                candidate = entry['heading'].casefold()
                if candidate == title:
                    target = entry
                    break
                if target is None and candidate.split() == title.split():
                    target = entry
            if target is None:
                raise ValueError('Heading not found')
            self.navigation += 1
            self.heading_line = target['line']
            self._publish(self.doc['path'], self.doc['markdown'], target['heading'], self.doc['following'])
        result = self.doc.copy()
        if method != 'document' or args.get('revision') == result['revision']:
            del result['markdown']
        return result


_RESET = '\x1b[0m'


def _width(c):
    if unicodedata.combining(c):
        return 0
    return 2 if unicodedata.east_asian_width(c) in 'WF' else 1


def _wrap(text, width, style='', literal=False):
    """Wrap spans by terminal cells, preserving inline styles across breaks."""
    row, used = [], 0
    for color, part in [('', text)] if literal else _spans(text):
        prefix = f'\x1b[{color or style}m' if color or style else _RESET
        row.append(prefix)
        for word in re.findall(r' +|[^ ]+', part):
            if not literal and used and word[0] != ' ' and used + sum(map(_width, word)) > width:
                yield ''.join(row) + _RESET, used
                row, used = [prefix], 0
            for c in word:
                cells = _width(c)
                if used and used + cells > width:
                    if not literal and c == ' ':
                        continue
                    yield ''.join(row) + _RESET, used
                    row, used = [prefix], 0
                row.append(c if cells <= width else '?')
                used += min(cells, width)
    yield ''.join(row) + _RESET, used


def _cells(line):
    return [s.strip() for s in line.strip().removeprefix('|').removesuffix('|').split('|')]


def _table(lines, start, width, rows):
    header, divider = _cells(lines[start][2]), _cells(lines[start + 1][2])
    count = len(header)
    if (not 2 <= count <= 16 or len(divider) != count or width < 6 * count
            or not all(re.fullmatch(':?-{2,}:?', s) for s in divider)):
        return start
    size = (width + 3) // count - 3
    i = start
    while i < len(lines) and lines[i][1] == 0:
        cells = _cells(lines[i][2])
        if len(cells) != count:
            break
        columns = [list(_wrap(s, size, '1;36' if i == start else '')) for s in cells]
        for n in range(max(map(len, columns))):
            row = []
            for column in columns:
                text, used = column[n] if n < len(column) else ('', 0)
                row.append(text + ' ' * (size - used))
            rows.append(' │ '.join(row))
        if i == start:
            rows.append('─┼─'.join(['─' * size] * count))
            i += 1
        i += 1
    return i


def _layout(doc, width):
    lines = list(_lines(_prepare(doc['markdown'] or _HINT)))
    rows, target = [], None
    i = 0
    while i < len(lines):
        n, level, text = lines[i]
        if target is None and doc['heading'] and n == doc.get('heading_line'):
            target = len(rows)
        if level == 0 and '|' in text and i + 1 < len(lines) and lines[i + 1][1] == 0:
            end = _table(lines, i, width, rows)
            if end != i:
                i = end
                continue
        i += 1
        prefix = style = ''
        if level:
            style = '1;36' if level == 1 else '1;34' if level == 2 else '1;35'
        elif level is None:
            prefix, style = '▎ ', '33'
        elif text.startswith('>'):
            prefix, style, text = '│ ', '3;36', text[1:].lstrip()
        elif re.fullmatch(r' *(?:-{3,}|\*{3,}|_{3,}) *', text):
            text, style = '─' * min(width, 60), '2'
        elif match := re.match(r' *([0-9]{1,9}[.)]|[-*+]) +', text):
            prefix = (match[1] if match[1][0].isdigit() else '•') + ' '
            text = text[match.end():]
        if len(prefix) >= width:
            prefix = ''
        for row, _ in _wrap(text, width - len(prefix), style, literal=level is None):
            rows.append(prefix + row)
            if prefix not in ('▎ ', '│ '):
                prefix = ' ' * len(prefix)
    return rows, target


def _terminal(path):
    stamp = frame = doc = None
    top = 0
    while True:
        width, lines = os.get_terminal_size()
        width, height = max(1, min(width, 320)), max(1, min(lines - 1, 512))
        info = os.stat(path)
        now = info.st_ino, info.st_mtime_ns, width
        if stamp != now:
            with open(path) as file:
                new = json.load(file)
            rows, target = _layout(new, width)
            if doc is None or doc['path'] != new['path'] or doc['heading'] != new['heading']:
                top = target or 0
            elif target is not None and (stamp[2] != width or doc['revision'] != new['revision']):
                top = target
            stamp, doc = now, new
        bottom = max(0, len(rows) - height)
        top = max(0, min(top, bottom))
        if frame != (stamp, top, height):
            frame = stamp, top, height
            view = rows[top:top + height]
            status = f' {top + len(view)}/{len(rows)}   j/k scroll   Space/b page   g/G top/end   q close '
            screen = '\x1b[H\x1b[2J' + '\r\n'.join(view)
            if lines > 1:
                screen += f'\x1b[{height + 1};1H\x1b[7m' + status[:width] + _RESET
            sys.stdout.buffer.write(screen.encode())
            sys.stdout.buffer.flush()
        if not select.select([0], [], [], .15)[0]:
            continue
        data = os.read(0, 1024)
        if not data:
            return
        for key in re.findall(rb'\x1b(?:\[[1-6]~|[O\[][ABHF])|.', data):
            if key in (b'q', b'\x03'):
                return
            if key in (b'g', b'\x1b[H', b'\x1bOH', b'\x1b[1~'):
                top = 0
            elif key in (b'G', b'\x1b[F', b'\x1bOF', b'\x1b[4~'):
                top = bottom
            elif key in (b'j', b'\x1b[B', b'\x1bOB'):
                top += 1
            elif key in (b'k', b'\x1b[A', b'\x1bOA'):
                top -= 1
            elif key in (b' ', b'\x1b[6~'):
                top += height
            elif key in (b'b', b'\x1b[5~'):
                top -= height


if __name__ == '__main__':
    saved = termios.tcgetattr(0)
    try:
        tty.setraw(0)
        print('\x1b[?1049h\x1b[?25l', end='', flush=True)
        _terminal(sys.argv[1])
    finally:
        print(_RESET + '\x1b[?25h\x1b[?1049l', end='', flush=True)
        termios.tcsetattr(0, termios.TCSANOW, saved)
