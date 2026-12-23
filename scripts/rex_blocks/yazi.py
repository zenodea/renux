"""Rex methods for a live Yazi tab, using Yazi and Ya 26.9.1's built-in DDS actions."""
import asyncio
import json
import os
import secrets
import shutil


def _method(description, **properties):
    return {
        'description': description,
        'input_schema': {'type': 'object', 'properties': properties,
                         'required': list(properties), 'additionalProperties': False},
        'output_schema': {'type': 'object'},
    }


_PATH = {'type': 'string', 'minLength': 1, 'maxLength': 4096}
METHODS = {
    'state': _method('Read the active tab cwd, hovered path and selection.'),
    'selected': _method('Read selected paths (up to 100 and 32 KiB, no hovered fallback).'),
    'cd': _method('Change to an existing local directory, relative to the active cwd or absolute.', path=_PATH),
    'reveal': _method('Hover an existing local entry, relative to the active cwd or absolute.', path=_PATH),
    'select': _method('Replace selection with visible entries in the current directory (32 KiB). Empty clears it.',
                      paths={'type': 'array', 'items': _PATH, 'maxItems': 100, 'uniqueItems': True}),
}

_STATE = '''
local tab = cx.active
local c, selected, bytes = tab.current, {}, 0
if not c.stage() then return {loading=true} end
for _, file in pairs(tab.selected) do
  local path = tostring(file.url)
  bytes = bytes + #path
  if #selected == 100 or bytes > 32768 then break end
  selected[#selected+1] = path
end
return {cwd=tostring(c.cwd), hovered=c.hovered and tostring(c.hovered.url),
        selected=selected, truncated=#selected < #tab.selected}
'''

# Resolve every path to a live Yazi File before changing anything. A toggle
# without a File would silently act on the hovered entry instead.
_SELECT = '''
local files, wanted, found = cx.active.current.files, {}, {}
if not cx.active.mode.is_normal then return false end
for i, path in ipairs(paths) do wanted[path] = i end
for i = 1, #files do
  if not next(wanted) then break end
  local file = files[i]
  local path = tostring(file.url)
  if wanted[path] then found[wanted[path]], wanted[path] = file, nil end
end
if next(wanted) then return false end
ya.emit('escape', {select=true})
for _, file in ipairs(found) do ya.emit('toggle', {file, state='on'}) end
return true
'''


class Integration:
    def __init__(self, directory: str, cwd: str):
        if not shutil.which('yazi') or not shutil.which('ya'):
            raise RuntimeError('Yazi and ya are required on the Rex host')
        # DDS addresses an instance by ID, not a path. Zero means broadcast.
        self.client = str(secrets.randbits(63) or 1)
        self.argv = ['yazi', '--client-id', self.client]
        self.env = {}

    async def _exec(self, *action):
        proc = await asyncio.create_subprocess_exec(
            'ya', 'exec', *action, env=dict(os.environ, YAZI_ID=self.client),
            stdout=asyncio.subprocess.PIPE, stderr=asyncio.subprocess.DEVNULL)
        try:
            raw, _ = await proc.communicate()
        finally:
            if proc.returncode is None:
                proc.kill()
                await proc.wait()
        if proc.returncode:
            raise RuntimeError('Yazi unavailable or action failed')
        return json.loads(raw)

    async def _state(self):
        while True:
            try:
                state = await self._exec('lua', _STATE)
            except RuntimeError:
                # Startup can race DDS registration. Only retry reads.
                state = {'loading': True}
            if state != {'loading': True}:
                break
            await asyncio.sleep(.05)
        if (not isinstance(state, dict) or not isinstance(state.get('cwd'), str)
                or not isinstance(state.get('selected'), list)):
            raise RuntimeError('Invalid Yazi state')
        state.setdefault('hovered', None)
        return state

    async def call(self, method: str, args: dict) -> dict:
        if not isinstance(method, str) or method not in METHODS or not isinstance(args, dict):
            raise ValueError('Invalid Yazi request')
        if args.keys() != METHODS[method]['input_schema']['properties'].keys():
            raise ValueError('Invalid Yazi arguments')
        paths = args['paths'] if method == 'select' else list(args.values())
        if not isinstance(paths, list) or len(paths) > 100 or any(
                not isinstance(p, str) or not 1 <= len(p) <= 4096 or not p.isprintable() for p in paths):
            raise ValueError('Expected up to 100 printable paths')
        try:
            async with asyncio.timeout(3):
                state = await self._state()
                if method in ('state', 'selected'):
                    return state
                cwd = state['cwd']
                if not os.path.isabs(cwd):
                    raise ValueError('Expected a local Yazi directory')
                paths = [os.path.normpath(os.path.join(cwd, p)) for p in paths]
                if method == 'select':
                    if len(set(paths)) != len(paths) or sum(len(p.encode()) for p in paths) > 32768:
                        raise ValueError('Expected distinct paths totaling at most 32 KiB')
                    # Printable UTF-8 JSON string literals are also Lua literals.
                    data = ','.join(json.dumps(p, ensure_ascii=False) for p in paths)
                    if not await self._exec('lua', 'local paths={' + data + '}\n' + _SELECT):
                        raise ValueError('Expected visible entries in the current directory and normal mode')
                else:
                    path = paths[0]
                    exists = os.path.isdir if method == 'cd' else os.path.lexists
                    if not await asyncio.to_thread(exists, path):
                        raise ValueError('Expected an existing local directory or entry')
                    await self._exec(method, path, '--raw')
                state = await self._state()
                if method == 'reveal' and state['hovered'] != path:
                    raise ValueError('Yazi could not reveal the entry; check hidden files and filters')
                if ((method == 'cd' and state['cwd'] != path)
                        or (method == 'select' and set(state['selected']) != set(paths))):
                    raise RuntimeError('Yazi state changed unexpectedly; check state before retrying')
                return state
        except TimeoutError:
            raise RuntimeError('Yazi timed out; outcome unknown. Check state before retrying.') from None
        except (OSError, UnicodeDecodeError, json.JSONDecodeError):
            raise RuntimeError('Yazi unavailable or invalid response') from None
