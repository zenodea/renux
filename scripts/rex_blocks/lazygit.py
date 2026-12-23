"""Read the launch repository and request commit diffs in this block's Lazygit (0.68+)."""
import asyncio
import os
import signal


def _method(description, required=(), **properties):
    return {
        "description": description,
        "input_schema": {"type": "object", "properties": properties,
                         "required": list(required), "additionalProperties": False},
        "output_schema": {"type": "object"},
    }


_PATH = {"type": "string", "minLength": 1, "maxLength": 4096, "description": "Literal repository-relative path."}
METHODS = {
    "state": _method("Launch cwd and branch (empty if detached), independent of UI repository switches."),
    "status": _method("Up to 100 changed files with Git porcelain index and worktree codes, including untracked files."),
    "staged": _method("Only staged entries from status, excluding unresolved conflicts."),
    "diff": _method("Read up to 32 KiB of unstaged changes, or indexed changes with staged=true.",
                    path=_PATH, staged={"type": "boolean"}),
    "open_diff": _method("Ask Lazygit to show the commit diff that last changed a 1-based line, not a worktree diff.",
                         ("path", "line"), path=_PATH, line={"type": "integer", "minimum": 1, "maximum": 2147483647}),
}

_GIT = ('git', '--no-pager', '--no-optional-locks', '--literal-pathspecs', '-c', 'core.fsmonitor=false')
_LIMIT = 32768


def _files(raw, truncated, staged):
    # Porcelain v1 -z puts the destination first and the old name in a second record.
    records = iter(raw.decode('utf-8', 'replace').split('\0')[:-1])
    files = []
    for record in records:
        xy = record[:2]
        entry = {'path': record[3:], 'index': xy[0], 'worktree': xy[1]}
        if 'R' in xy or 'C' in xy:
            original = next(records, None)
            if original is None:
                break  # Output limit between the two paths.
            entry['original_path'] = original
        if staged and (xy[0] in ' ?' or 'U' in xy or xy in ('AA', 'DD')):
            continue
        if len(files) == 100:
            truncated = True
            break
        files.append(entry)
    return {'files': files, 'truncated': truncated}


class Integration:
    def __init__(self, directory: str, cwd: str):
        self.cwd = cwd
        self.socket = os.path.join(directory, 'lazygit.sock')
        self.argv = ['lazygit', '--listen', self.socket]
        self.env = {}

    async def _run(self, *argv):
        proc = await asyncio.create_subprocess_exec(
            *argv, cwd=self.cwd, stdin=asyncio.subprocess.DEVNULL, stdout=asyncio.subprocess.PIPE,
            stderr=asyncio.subprocess.DEVNULL, start_new_session=True,
            env=dict(os.environ, GIT_TERMINAL_PROMPT='0', GIT_NO_LAZY_FETCH='1'))
        try:
            raw = await proc.stdout.readexactly(_LIMIT + 1)
            return raw[:_LIMIT], True
        except asyncio.IncompleteReadError as end:
            if await proc.wait():
                raise RuntimeError(f'{argv[0]} request failed in this repository') from None
            return end.partial, False
        finally:
            if proc.returncode is None:
                try:
                    os.killpg(proc.pid, signal.SIGKILL)
                except ProcessLookupError:
                    pass
                await proc.communicate()

    async def call(self, method: str, args: dict) -> dict:
        if not isinstance(method, str) or method not in METHODS or not isinstance(args, dict):
            raise ValueError('Invalid Lazygit request')
        schema = METHODS[method]['input_schema']
        if not set(schema['required']) <= args.keys() <= schema['properties'].keys():
            raise ValueError('Invalid Lazygit arguments')
        path, line, staged = args.get('path'), args.get('line', 1), args.get('staged', False)
        if 'path' in args and (not isinstance(path, str) or not 1 <= len(path) <= 4096 or not path.isprintable()
                               or any(part in ('', '.', '..') for part in path.split('/'))):
            raise ValueError('Expected a literal repository-relative path')
        if type(line) is not int or not 1 <= line <= 2147483647 or type(staged) is not bool:
            raise ValueError('Invalid line or staged flag')

        try:
            async with asyncio.timeout(3):
                if method == 'state':
                    branch, _ = await self._run(*_GIT, 'branch', '--show-current')
                    return {'cwd': self.cwd, 'branch': branch.decode('utf-8', 'replace').rstrip('\n')}
                if method in ('status', 'staged'):
                    untracked = '--untracked-files=no' if method == 'staged' else '--untracked-files=all'
                    raw, truncated = await self._run(*_GIT, 'status', '--porcelain=v1', '-z', untracked)
                    return _files(raw, truncated, method == 'staged')

                if path:
                    root, _ = await self._run(*_GIT, 'rev-parse', '--show-toplevel')
                    absolute = os.path.join(os.fsdecode(root.removesuffix(b'\n')), path)
                if method == 'diff':
                    flags = ['--cached'] if staged else []
                    raw, truncated = await self._run(*_GIT, 'diff', '--no-ext-diff', '--no-textconv', '--no-color',
                                                     '--no-relative', *flags, '--', *([absolute] if path else []))
                    return {'diff': raw.decode('utf-8', 'replace'), 'truncated': truncated}

                # The server accepts arbitrary paths and can switch repos. Only request a tracked, non-symlink file.
                if os.path.realpath(absolute) != absolute or not os.path.isfile(absolute):
                    raise ValueError('Expected a regular file in this repository')
                await self._run(*_GIT, 'cat-file', '-e', 'HEAD:' + path)
                while not os.path.exists(self.socket):
                    await asyncio.sleep(.03)
                await self._run('lazygit', '--server', self.socket, f'--blame={absolute}:{line}')
                return {'path': path, 'line': line}
        except TimeoutError:
            raise RuntimeError('Lazygit request timed out') from None
        except OSError:
            raise RuntimeError('Git or Lazygit unavailable') from None
