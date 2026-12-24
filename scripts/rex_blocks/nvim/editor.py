"""Rex methods for the Neovim instance owned by one block (Nvim 0.11+)."""
import asyncio
import json
import os

from . import ui


def _method(description, required=(), **properties):
    return {
        "description": description,
        "input_schema": {"type": "object", "properties": properties,
                         "required": list(required), "additionalProperties": False},
        "output_schema": {"type": "object"},
    }


_LINE = {"type": "integer", "minimum": 1, "maximum": 2147483647}
_COUNT = {"type": "integer", "minimum": 1, "maximum": 200}
METHODS = {
    "state": _method("Current buffer, mode, cwd and cursor (1-based line and byte column)."),
    "buffers": _method("List up to 100 listed buffers and their modified flags."),
    "open": _method("Open a regular file under the editor cwd (up to 8 MiB) at a 1-based line, clamped to EOF.",
                    ("path",), path={"type": "string", "minLength": 1, "maxLength": 4096}, line=_LINE),
    "selection": _method("Read the active Visual selection (up to 200 lines and 32 KiB)."),
    "diagnostics": _method("Current buffer diagnostics (up to 100, 1-based lines and byte columns)."),
    "read": _method("Read current buffer lines (default: 100 from line 1; max 200 lines and 32 KiB).",
                    line=_LINE, count=_COUNT),
    "highlight": _method("Highlight current buffer lines for 1.5 seconds (1-based; count defaults to 1).",
                         ("line",), line=_LINE, count=_COUNT),
}

if ui.msgpack is not None:
    METHODS['gui'] = _method('Renux graphical UI: poll redraws, send mouse, tab or popup events, or detach.',
                             ('client', 'seq', 'cols', 'rows', 'events'), **ui.PROPERTIES)

# luaeval receives JSON as its separate _A argument. Never interpret a path as an Ex command.
_LUA = r'''(function()
  if vim.v.vim_did_enter == 0 then return vim.json.encode({starting=true}) end
  local api, fn = vim.api, vim.fn
  local req = vim.json.decode(_A)
  local method, a = req[1], req[2]
  local line, total = a.line or 1, api.nvim_buf_line_count(0)
  local function info(buf)
    return {buffer=buf, path=api.nvim_buf_get_name(buf), modified=vim.bo[buf].modified}
  end
  local function bounded(first, last)
    return last-first < 200 and api.nvim_buf_get_offset(0,last) - api.nvim_buf_get_offset(0,first-1) <= 32768
  end
  local function run()
    if method == "open" then
      local root = vim.uv.fs_realpath(fn.getcwd())
      local path = vim.uv.fs_realpath(a.path:sub(1,1) == "/" and a.path or root .. "/" .. a.path)
      local stat = path and vim.uv.fs_stat(path)
      if not stat or stat.type ~= "file" or stat.size > 8388608 or
         (root ~= "/" and not vim.startswith(path, root .. "/")) then
        return {error="Expected a regular file under the editor cwd up to 8 MiB"}
      end
      local buf = fn.bufadd(path)
      if buf == 0 then return {error="Cannot open file"} end
      api.nvim_set_current_buf(buf)
      vim.bo[buf].buflisted = true
      total = api.nvim_buf_line_count(buf)
      api.nvim_win_set_cursor(0, {math.min(line,total), 0})
    end
    if method == "preview" then
      local path = api.nvim_buf_get_name(0)
      if vim.bo.buftype ~= "" or not (vim.bo.filetype == "markdown" or path:lower():match("%.md$"))
         or api.nvim_buf_get_offset(0,total) > 131072 then
        return {error="Choose a Markdown buffer up to 128 KiB"}
      end
      local buf, tick = api.nvim_get_current_buf(), api.nvim_buf_get_changedtick(0)
      if a.buffer == buf and a.tick == tick and a.path == path then return {path=path, unchanged=true} end
      return {path=path, buffer=buf, tick=tick, markdown=table.concat(api.nvim_buf_get_lines(0,0,-1,true),"\n")}
    end
    if method == "state" or method == "open" then
      local s = info(api.nvim_get_current_buf())
      local pos = api.nvim_win_get_cursor(0)
      s.cwd, s.mode, s.filetype = fn.getcwd(), fn.mode(), vim.bo.filetype
      s.line, s.column, s.line_count = pos[1], pos[2]+1, total
      return s
    elseif method == "buffers" then
      local list = {}
      for _, buf in ipairs(api.nvim_list_bufs()) do
        if vim.bo[buf].buflisted then
          if #list == 100 then return {buffers=list, truncated=true} end
          table.insert(list, info(buf))
        end
      end
      return {buffers=list, truncated=false}
    elseif method == "diagnostics" then
      local list, all = {}, vim.diagnostic.get(0)
      for i=1,math.min(100,#all) do
        local d = all[i]
        list[i] = {line=d.lnum+1, column=d.col+1, severity=vim.diagnostic.severity[d.severity],
                   message=d.message, source=d.source}
      end
      return {diagnostics=list, truncated=#all > 100}
    elseif method == "selection" then
      local mode = fn.mode()
      if mode ~= "v" and mode ~= "V" and mode ~= "\022" then return {active=false} end
      local p, q = fn.getpos("v"), fn.getpos(".")
      local first, last = math.min(p[2],q[2]), math.max(p[2],q[2])
      if not bounded(first,last) then return {error="Selection too large"} end
      return {active=true, line=first, end_line=last, lines=fn.getregion(p,q,{type=mode})}
    end
    if line > total then return {error="Line past end of buffer"} end
    local last = math.min(total, line + (a.count or (method == "read" and 100 or 1)) - 1)
    if method == "read" then
      if not bounded(line,last) then return {error="Range too large"} end
      return {line=line, lines=api.nvim_buf_get_lines(0,line-1,last,true), line_count=total}
    elseif method == "highlight" then
      local ns = api.nvim_create_namespace("renux.rex.highlight")
      vim.hl.range(0,ns,"Visual",{line-1,0},{last-1,0},{regtype="V", timeout=1500})
      return {line=line, end_line=last}
    end
  end
  local result = vim.json.encode(run())
  if #result > (method == "preview" and 262144 or 65536) then return vim.json.encode({error="Editor response too large"}) end
  return result
end)()'''


class Integration:
    def __init__(self, directory, cwd):
        self.socket = os.path.join(directory, 'editor.sock')
        self.argv = ['nvim', '--listen', self.socket]
        # Rex transports pixels, not host filenames. Request direct Kitty
        # transfers even for a local block; the viewer may be on another host.
        self.env = {key: '1' for key in ('SNACKS_GHOSTTY', 'SNACKS_SSH') if key not in os.environ}
        self.views = {}
        self.terminal_only = False
        self.gui_deadline = None
        self.gui_lock = asyncio.Lock()
        self.image_hold = 0

    async def close(self):
        for view in self.views.values():
            view.close()
        self.views.clear()

    async def call(self, method, args):
        if method == 'gui' and method in METHODS:
            async with self.gui_lock:
                return await ui.poll(self, args)
        return await call(self.socket, method, args)

    async def preview(self, cwd, seen=None):
        """Read the Markdown buffer, or return None if it still is what the caller has seen."""
        known = {key: seen[key] for key in ('path', 'buffer', 'tick')} if seen else {}
        snapshot = await _rpc(self.socket, 'preview', known)
        root = os.path.realpath(cwd)
        path = snapshot['path']
        if not path or os.path.commonpath([root, os.path.realpath(path)]) != root:
            raise ValueError('Choose a named Markdown buffer under the preview directory')
        return None if 'unchanged' in snapshot else snapshot


async def call(socket_path: str, method: str, args: dict) -> dict:
    """Use only the private socket selected by the plugin, never a caller-supplied address."""
    if not isinstance(method, str) or method not in METHODS or method == 'gui' or not isinstance(args, dict):
        raise ValueError("Invalid editor request")
    schema = METHODS[method]["input_schema"]
    props = schema["properties"]
    if not args.keys() <= props.keys() or not args.keys() >= set(schema["required"]):
        raise ValueError("Invalid editor arguments")
    for key, value in args.items():
        if key == "path":
            if not isinstance(value, str) or not 1 <= len(value) <= 4096 or not value.isprintable():
                raise ValueError("Invalid file path")
        elif type(value) is not int or not 1 <= value <= props[key]["maximum"]:
            raise ValueError("Invalid line or count")

    return await _rpc(socket_path, method, args)


async def _eval(socket_path, expr):
    if ui.msgpack is None:
        proc = await asyncio.create_subprocess_exec(
            'nvim', '--server', socket_path, '--remote-expr', expr,
            stdout=asyncio.subprocess.PIPE, stderr=asyncio.subprocess.DEVNULL)
        try:
            raw, _ = await proc.communicate()
        finally:
            if proc.returncode is None:
                proc.kill()
                await proc.wait()
        return raw
    # The same request as --remote-expr, without starting another Neovim to send it.
    reader, writer = await asyncio.open_unix_connection(socket_path)
    try:
        writer.write(ui.msgpack.packb([0, 1, 'nvim_eval', [expr]]))
        unpacker = ui.msgpack.Unpacker(strict_map_key=False)
        while data := await reader.read(65536):
            unpacker.feed(data)
            for msg in unpacker:
                if msg[:2] == [1, 1]:
                    if msg[2] is not None:
                        raise RuntimeError(f'Neovim request failed: {msg[2][1]}'[:300])
                    return msg[3]
        raise OSError('Neovim closed the connection')
    finally:
        writer.transport.abort()


async def _rpc(socket_path, method, args):
    data = json.dumps([method, args]).replace("'", "''")
    expr = f"luaeval('{_LUA}', '{data}')"
    # Neovim starts listening before it has initialized the first buffer. Only
    # retry the explicit pre-start response, never a possibly completed edit.
    try:
        async with asyncio.timeout(3):
            while True:
                if not os.path.exists(socket_path):
                    await asyncio.sleep(.03)
                    continue
                result = json.loads(await _eval(socket_path, expr))
                if result != {'starting': True}:
                    break
                await asyncio.sleep(.05)
    except TimeoutError:
        raise RuntimeError('Neovim timed out; outcome unknown. Check state before retrying.') from None
    except (OSError, ValueError):
        raise RuntimeError('Neovim unavailable or request failed') from None
    if not isinstance(result, dict):
        raise RuntimeError("Invalid Neovim response")
    if "error" in result:
        raise ValueError(result["error"])
    return result
