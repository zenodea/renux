"""Shared Markdown comments. The preview supplies the document, never the caller."""
from contextlib import contextmanager
import fcntl
import hashlib
import json
import os
import re
import secrets
import stat
import time

from . import document


_NOTE = {
    'quote': {'type': 'string', 'minLength': 1, 'maxLength': 2048},
    'text': {'type': 'string', 'minLength': 1, 'maxLength': 4096},
    'context': {'type': 'string', 'maxLength': 1024},
}
_ID = {'type': 'string', 'minLength': 32, 'maxLength': 32}
_BOOL = {'type': 'boolean'}
METHODS = {
    'comments': document._method('List shared comments. Matching version omits unchanged comments.',
                                 version={'type': 'string', 'maxLength': 128}),
    'comment': document._method('Share a note on a rendered quote. Use context for its nearest heading.',
                                ('quote', 'text'), **_NOTE),
    'reply': document._method('Reply to a shared comment.', ('id', 'text'), id=_ID, text=_NOTE['text']),
    'resolve': document._method('Resolve a shared comment, or reopen with resolved=false.',
                                ('id',), id=_ID, resolved=_BOOL),
    'publish': document._method('Share a batch of notes together. Exact duplicates are ignored.', ('notes',),
                                notes={'type': 'array', 'minItems': 1, 'maxItems': 64,
                                       'items': {'type': 'object', 'properties': _NOTE,
                                                 'required': ['quote', 'text'], 'additionalProperties': False}}),
}
for method in METHODS.values():
    method['input_schema']['properties']['revision'] = {
        'type': 'string', 'maxLength': 128, 'description': 'Reject the request if the preview revision changed.'}

_REPLY = {'type': 'object', 'properties': {'text': _NOTE['text']}, 'required': ['text']}
_FIELDS = dict(_NOTE, id=_ID, resolved=_BOOL, replies={'type': 'array', 'maxItems': 64, 'items': _REPLY})
_STORED = {'type': 'array', 'maxItems': 128,
           'items': {'type': 'object', 'properties': _FIELDS, 'required': list(_FIELDS)}}
_LIMIT = 220 * 1024  # Leave room for detached flags and the response envelope.


def _valid(value, schema):
    kind = schema['type']
    if kind == 'object':
        props = schema['properties']
        return (isinstance(value, dict) and set(schema['required']) <= value.keys() <= props.keys()
                and all(_valid(v, props[k]) for k, v in value.items()))
    if kind == 'array':
        return (isinstance(value, list) and schema.get('minItems', 0) <= len(value) <= schema['maxItems']
                and all(_valid(v, schema['items']) for v in value))
    if kind == 'boolean':
        return isinstance(value, bool)
    return (isinstance(value, str) and len(value) <= schema['maxLength']
            and len(value.strip()) >= schema.get('minLength', 0)
            and not re.search(r'[\x00-\x08\x0b\x0c\x0e-\x1f\x7f-\x9f\ud800-\udfff]', value))


def _flat(text):
    return ' '.join(text.split())


def _visible(text):
    for _, level, line in document._lines(text):
        if level is not None:
            if not level:
                line = re.sub(r'^ *(?:> *)*(?:(?:[-+*]|\d{1,9}[.)]) +(?:\[[ xX]\] +)?)?', '', line)
            line = document._title(line)
        yield level, line


def _sections(source):
    # Selections span labels and headings. Constrain only the first character
    # to its original heading and never join non-adjacent sections by name.
    lines, ranges = [], {'': []}
    length = 0
    current = None
    for level, line in _visible(document._prepare(source)):
        line = _flat(line)
        if not line:
            continue
        if level:
            ranges.setdefault(line, []).append([length, None])
            current = ranges[line][-1]
        lines.append(line)
        length += len(line) + 1
        if current is not None:
            current[1] = length
    ranges[''] = [(0, length)]
    return ' '.join(lines), ranges


def _matches(sections, context, quote):
    text, ranges = sections
    for start, end in ranges.get(context, ()):
        # The tail of the selection can continue into the next section.
        limit = end + len(quote) - 1
        while (at := text.find(quote, start, limit)) >= 0:
            yield at
            start = at + 1


def _anchor(note, sections):
    # Prefer literal selections (especially code); agents may instead quote the Markdown source.
    context = _flat(note.get('context', ''))
    if context and context not in sections[1]:
        context = _flat(' '.join(line for _, line in _visible(context))) or context
    quote = _flat(note['quote'])
    if next(_matches(sections, context, quote), None) is None:
        quote = _flat(' '.join(line for _, line in _visible(note['quote']))) or quote
    return dict(quote=quote, context=context, text=note['text'])


def _detached(comment, sections):
    hits = _matches(sections, comment['context'], comment['quote'])
    return next(hits, None) is None or next(hits, None) is not None


@contextmanager
def _store(block, write):
    # Pin each private directory. Never follow project paths to locate comment data.
    base = block or os.environ.get('XDG_STATE_HOME')
    if not base or not os.path.isabs(base):
        base = os.path.expanduser('~/.local/state')
    if not os.path.isabs(base):
        raise RuntimeError('No host state directory')
    flags = os.O_DIRECTORY | os.O_NOFOLLOW | os.O_RDONLY
    try:
        if not block:
            os.makedirs(base, mode=0o700, exist_ok=True)
        fd = os.open(base, flags)
        try:
            for name in (('markdown',) if block else ('renux', 'markdown')):
                try:
                    os.mkdir(name, 0o700, dir_fd=fd)
                except FileExistsError:
                    pass
                child = os.open(name, flags, dir_fd=fd)
                os.close(fd)
                fd = child
                info = os.fstat(fd)
                if info.st_uid != os.geteuid() or info.st_mode & (0o077 if name == 'markdown' else 0o022):
                    raise RuntimeError('Unsafe Markdown state directory')
            if write:
                deadline = time.monotonic() + .1
                while True:
                    try:
                        fcntl.flock(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
                        break
                    except BlockingIOError:
                        if time.monotonic() >= deadline:
                            raise RuntimeError('Comments busy. Retry the request.') from None
                        time.sleep(.005)
            yield fd
        finally:
            os.close(fd)
    except OSError:
        raise RuntimeError('Could not access Markdown comments') from None


def _read(fd, name):
    try:
        file = os.open(name, os.O_RDONLY | os.O_NONBLOCK | os.O_NOFOLLOW | os.O_NOCTTY, dir_fd=fd)
    except FileNotFoundError:
        return b'[]'
    with os.fdopen(file, 'rb') as stream:
        info = os.fstat(file)
        if (not stat.S_ISREG(info.st_mode) or info.st_uid != os.geteuid() or info.st_mode & 0o077
                or info.st_nlink > 1 or info.st_size > _LIMIT):
            raise RuntimeError('Unsafe Markdown comment file')
        return stream.read(_LIMIT + 1)


def _save(fd, name, data):
    temp = secrets.token_hex(16) + '.tmp'
    file = os.open(temp, os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o600, dir_fd=fd)
    try:
        with os.fdopen(file, 'wb') as stream:
            stream.write(data)
            stream.flush()
            os.fsync(file)
        os.replace(temp, name, src_dir_fd=fd, dst_dir_fd=fd)
    except OSError:
        os.unlink(temp, dir_fd=fd)
        raise


def _update(comments, method, args, sections):
    if method in ('comment', 'publish'):
        for note in [args] if method == 'comment' else args['notes']:
            anchor = _anchor(note, sections)
            if not any(anchor.items() <= c.items() for c in comments):
                comments.append(dict(anchor, id=secrets.token_hex(16), resolved=False, replies=[]))
    else:
        comment = next((c for c in comments if c['id'] == args['id']), None)
        if comment is None:
            raise ValueError('Comment not found in this document')
        if method == 'resolve':
            comment['resolved'] = args.get('resolved', True)
        elif {'text': args['text']} not in comment['replies']:
            comment['replies'].append({'text': args['text']})
    data = json.dumps(comments, separators=(',', ':')).encode()
    if len(data) > _LIMIT or not _valid(comments, _STORED):
        raise ValueError('Comment or reply limit exceeded')
    return data


class Threads:
    def __init__(self, directory, cwd):
        self.directory = os.path.abspath(directory)
        self.cwd = os.path.realpath(cwd)

    def call(self, method, args, doc):
        if (not isinstance(method, str) or method not in METHODS
                or not _valid(args, METHODS[method]['input_schema'])):
            raise ValueError('Invalid Markdown comment arguments')
        if 'revision' in args and args['revision'] != doc['revision']:
            raise ValueError('Markdown preview changed. Read the current document and retry.')
        path = doc['path']
        if (doc['cwd'] != self.cwd or (path is not None and
                (not os.path.isabs(path) or os.path.commonpath([self.cwd, os.path.abspath(path)]) != self.cwd))):
            raise ValueError('Expected a document in the current project')
        identity = [self.cwd, path]
        if path is None:
            identity.append(doc.get('inline_id'))
        name = hashlib.sha256(json.dumps(identity).encode()).hexdigest() + '.json'
        sections = _sections(doc['markdown']) if method in ('comment', 'publish') else None
        with _store(self.directory if path is None else None, method != 'comments') as fd:
            data = _read(fd, name)
            revision = name.encode() + doc['revision'].encode()
            version = hashlib.sha256(revision + data).hexdigest()
            if args.get('version') == version:
                return {'version': version}
            try:
                comments = json.loads(data)
                if not _valid(comments, _STORED) or len({c['id'] for c in comments}) != len(comments):
                    raise ValueError
            except (ValueError, RecursionError):
                raise RuntimeError('Invalid Markdown comment file') from None
            if method != 'comments':
                new = _update(comments, method, args, sections)
                if new != data:
                    _save(fd, name, new)
                    version = hashlib.sha256(revision + new).hexdigest()
        if comments and sections is None:
            sections = _sections(doc['markdown'])
        for comment in comments:
            comment['detached'] = _detached(comment, sections)
        return {'comments': comments, 'version': version}
