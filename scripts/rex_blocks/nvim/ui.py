"""One remote UI channel per Renux view. The existing PTY still owns keyboard input."""
import asyncio
from collections import deque
import json

try:
    import msgpack
except ImportError:
    msgpack = None


PROPERTIES = {
    'client': {'type': 'string', 'minLength': 1, 'maxLength': 96},
    'seq': {'type': 'integer', 'minimum': 0, 'maximum': 2147483647},
    'cols': {'type': 'integer', 'minimum': 1, 'maximum': 1000},
    'rows': {'type': 'integer', 'minimum': 1, 'maximum': 500},
    'events': {'type': 'array', 'maxItems': 64, 'items': {'type': 'array'}},
    'detach': {'type': 'boolean'},
    'mode': {'type': 'string', 'enum': ['auto', 'terminal', 'graphical']},
}
# The built-in TUI doesn't request multigrid. Without override, Nvim sends
# separate float grids without positions. Closing the channel restores the TUI.
_GRID = dict(rgb=True, ext_linegrid=True)
_OPTIONS = dict(_GRID, ext_multigrid=True, ext_popupmenu=True, override=True)
_WIDGETS = {'ext_cmdline', 'ext_popupmenu', 'ext_tabline', 'ext_wildmenu', 'ext_messages'}
# With override, Nvim externalizes *all* widgets, even if ext_popupmenu is false.
# Let Nvim compose the grid when the user's UI owns prompts or menu layout.
_STATUS = '''
if vim.v.vim_did_enter == 0 then return 'starting' end
local ui = package.loaded['vim._core.ui2']
local noice = package.loaded['noice.ui']
local compose = (ui and ui.cfg and ui.cfg.enable == true)
    or (noice and noice._attached == true)
    or (vim.o.tabline ~= '' and vim.o.showtabline ~= 0)
    or vim.o.pumheight > 0
    or (vim.fn.exists('+pumborder') == 1 and vim.o.pumborder ~= '')
    or (vim.fn.exists('+completeitemalign') == 1 and vim.o.completeitemalign ~= 'abbr,kind,menu')
local n = vim.fn.expand('%:t')
local title = (n == '' and '[No Name]' or n) .. (vim.bo.modified and ' [+]' or '')
return {compose, vim.api.nvim_get_option_info2('guifont', {}).default, title,
    vim.tbl_contains(vim.opt.completeopt:get(), 'popup')}
'''
# Match the plugin's compact ASCII JSON. Msgpack trees can't contain cycles.
_encode = json.JSONEncoder(separators=(',', ':'), allow_nan=False, check_circular=False).encode
_PLACEHOLDER = _encode('\U0010eeee')[1:-1]
_REPLY_LIMIT = 192 * 1024
_BACKLOG_LIMIT = 2 * 1024 * 1024
_IDLE = 10


def _number(n, maximum):
    return type(n) is int and 0 <= n <= maximum


def _event(event):
    if isinstance(event, list) and len(event) == 2:
        if event[0] == 'popup' and _number(event[1], 100000):
            return ['nvim_select_popupmenu_item', [event[1], True, True, {}]]
        if event[0] == 'tab' and _number(event[1], 2147483647) and event[1] > 0:
            return ['nvim_set_current_tabpage', [event[1]]]
    if isinstance(event, list) and len(event) == 7 and event[0] == 'mouse':
        _, button, action, mods, grid, row, col = event
        if ((button in ('left', 'middle', 'right', 'x1', 'x2') and action in ('press', 'drag', 'release')
             or button == 'wheel' and action in ('up', 'down', 'left', 'right')
             or button == 'move' and action == '')
                and isinstance(mods, str) and len(mods) <= 12 and all(c in 'CSAMDTcsamdt-' for c in mods)
                and _number(grid, 2147483647) and _number(row, 499) and _number(col, 999)):
            return ['nvim_input_mouse', event[1:]]
    raise ValueError('Invalid Neovim GUI event')


def _handle(code, data):
    # Buffer, Window and Tabpage handles are Msgpack extension integers.
    if code in (0, 1, 2) and len(data) <= 9:
        value = msgpack.unpackb(data)
        if type(value) is int:
            return value
    raise ValueError('Unexpected Neovim handle')


class View:
    def __init__(self, reader, writer, size, compose, probe):
        self.writer, self.size = writer, size
        self.seq = self.pending = self.next_status = 0
        self.title = None
        self.queue = deque()
        self.timer = None
        self.attached = asyncio.Event()
        self.task = asyncio.create_task(self.receive(reader))
        self.composed = compose
        self.configured = self.starting = False
        self.widgets = set()
        self.probe = probe
        self.popup_info = True
        self.placeholders = False
        self.image_rows = {}
        self.default_font = None
        self.send([0, 3, 'nvim_exec_lua', [_STATUS, []]])

    def send(self, message):
        self.writer.write(msgpack.packb(message, use_bin_type=True))

    def images(self, event):
        # One bit per composed cell. Partial redraws and scrolls can remove just part of an image.
        rows = self.image_rows
        for grid, *args in event[1:]:
            if grid != 1:
                continue
            if event[0] == 'grid_clear':
                rows.clear()
            elif event[0] == 'grid_line':
                row, col, cells, *_ = args
                bits = rows.get(row, 0)
                for cell in cells:
                    count = cell[2] if len(cell) > 2 else 1
                    if not (0 <= row < 500 and 0 <= col <= col + count <= 1000):
                        raise ValueError
                    mask = ((1 << count) - 1) << col
                    bits = bits | mask if cell[0].startswith('\U0010eeee') else bits & ~mask
                    col += count
                rows[row] = bits
            elif event[0] == 'grid_scroll':
                top, bot, left, right, delta, _ = args
                if not (0 <= top <= bot <= 500 and 0 <= left <= right <= 1000):
                    raise ValueError
                mask = (1 << right) - (1 << left)
                old = rows.copy()
                for row in range(top, bot):
                    source = old.get(row + delta, 0) if top <= row + delta < bot else 0
                    rows[row] = (old.get(row, 0) & ~mask) | (source & mask)

    async def receive(self, reader):
        unpacker = msgpack.Unpacker(ext_hook=_handle, unicode_errors='replace', max_buffer_size=1024 * 1024,
                                    max_array_len=65536, max_map_len=4096)
        loop = asyncio.get_running_loop()
        retry_after = loop.time() + .25
        try:
            while data := await reader.read(65536):
                unpacker.feed(data)
                for msg in unpacker:
                    if msg[:2] in ([1, 2], [1, 3]):
                        if msg[3] == 'starting':
                            if loop.time() >= retry_after:
                                self.starting = True
                                return
                            await asyncio.sleep(.02)
                            self.send([0, 3, 'nvim_exec_lua', [_STATUS, []]])
                            continue
                        self.next_status = loop.time() + .5
                        if isinstance(msg[3], list) and len(msg[3]) == 4:
                            configured, self.default_font, title, popup_info = msg[3]
                            self.configured = configured is True
                            self.popup_info = popup_info is True
                            if isinstance(title, str) and title.isprintable():
                                self.title = title[:256]
                        if msg[1] == 3:
                            self.composed = self.composed or self.configured
                            self.probe = self.probe and not self.composed
                            options = _GRID if self.composed or self.probe else _OPTIONS
                            self.send([0, 1, 'nvim_ui_attach', [*self.size, options]])
                    elif msg[:2] == [1, 1]:
                        if msg[2] is not None:
                            return
                        # Only before override does option_set reveal widgets owned by vim.ui_attach().
                        if self.probe:
                            self.probe = False
                            if self.widgets:
                                self.composed = True
                                self.attached.set()
                            else:
                                # Renegotiating override in place can deliver grid_line
                                # before grid_resize on reconnect. Start a fresh frame.
                                self.send([0, 4, 'nvim_ui_detach', []])
                        else:
                            self.attached.set()
                    elif msg[:2] == [1, 4]:
                        # The probe can emit a final partial flush before detach.
                        if msg[2] is not None:
                            return
                        self.queue.clear()
                        self.pending = 0
                        self.placeholders = False
                        self.send([0, 1, 'nvim_ui_attach', [*self.size, _OPTIONS]])
                    elif msg[:2] == [2, 'redraw']:
                        for event in msg[2]:
                            if not isinstance(event, list) or not event or not isinstance(event[0], str):
                                return
                            # Even without multigrid, Nvim can report viewport changes for
                            # private windows. Only grid 1 is rendered in this mode.
                            if self.composed and event[0].startswith('win_'):
                                continue
                            # Nvim 0.13 supplies a nonempty platform default even when
                            # the user has not opted out of the terminal's font.
                            if event[0] == 'option_set':
                                for option in event[1:]:
                                    if (self.probe or self.composed) and option[0] in _WIDGETS:
                                        if option[1]:
                                            self.widgets.add(option[0])
                                        else:
                                            self.widgets.discard(option[0])
                                    if option == ['guifont', self.default_font]:
                                        option[1] = ''
                            encoded = _encode(event)
                            if event[0] == 'grid_line' and _PLACEHOLDER in encoded:
                                self.placeholders = True
                            if self.composed and self.placeholders:
                                if event[0] in ('grid_line', 'grid_scroll', 'grid_clear'):
                                    self.images(event)
                                elif event[0] == 'flush':
                                    self.placeholders = any(self.image_rows.values())
                            length = len(encoded) + 1
                            self.pending += length
                            if length > _REPLY_LIMIT or self.pending > _BACKLOG_LIMIT:
                                return
                            self.queue.append((length, event))
        except (OSError, ValueError, TypeError, IndexError, KeyError, RecursionError, msgpack.BufferFull):
            pass
        finally:
            self.writer.transport.abort()
            self.attached.set()

    def redraw(self):
        # Don't return the beginning of another frame after a flush. Large
        # frames can span multiple replies; clients paint only on flush.
        count = flushed = length = 0
        for size, event in self.queue:
            length += size
            if length > _REPLY_LIMIT:
                break
            count += 1
            if event[0] == 'flush':
                flushed = count
        out = []
        for _ in range(flushed or count):
            size, event = self.queue.popleft()
            self.pending -= size
            out.append(event)
        return out

    def close(self):
        if self.timer:
            self.timer.cancel()
        self.task.cancel()
        self.writer.transport.abort()


def _detach(views, client):
    if view := views.pop(client, None):
        view.close()


async def _attach(socket, size, compose, probe):
    # The first block call may be what just launched Nvim.
    async with asyncio.timeout(1.5):
        while True:
            try:
                reader, writer = await asyncio.open_unix_connection(socket)
                break
            except (FileNotFoundError, ConnectionRefusedError):
                await asyncio.sleep(.01)
        view = View(reader, writer, size, compose, probe)
        try:
            await view.attached.wait()
            return view
        except asyncio.CancelledError:
            view.close()
            raise


async def poll(editor, args):
    """Serialized by the owning Block. Only its private socket can be used."""
    socket, views = editor.socket, editor.views
    if not isinstance(args, dict) or args.keys() - PROPERTIES.keys():
        raise ValueError('Invalid Neovim GUI arguments')
    client, seq, events = args.get('client'), args.get('seq'), args.get('events')
    cols, rows, detach = args.get('cols'), args.get('rows'), args.get('detach', False)
    if not (isinstance(client, str) and 1 <= len(client) <= 96 and client.isprintable()
            and _number(seq, 2147483647) and _number(cols, 1000) and _number(rows, 500)
            and 0 < cols * rows <= 200000 and isinstance(events, list) and len(events) <= 64
            and type(detach) is bool and not (detach and events)):
        raise ValueError('Invalid Neovim GUI arguments')
    inputs = [_event(e) for e in events]
    mode = args.get('mode', 'auto')
    if mode not in ('auto', 'terminal', 'graphical') or (mode != 'auto' and events):
        raise ValueError('Invalid Neovim GUI mode')
    # Nvim negotiates externalized prompts globally. Switching just one view
    # to the terminal would leave that user typing into an invisible prompt.
    if mode == 'terminal':
        editor.terminal_only = True
        for attached in list(views):
            _detach(views, attached)
    elif mode == 'graphical':
        editor.terminal_only = False
    if editor.terminal_only:
        return {'terminal': True, 'seq': 0, 'redraw': []}
    if detach:
        _detach(views, client)
        return {'seq': 0, 'redraw': []}
    # Multigrid suppresses the TUI's image positions. Switch all views back
    # together once the last placeholder or custom widget is gone.
    composed = any(v.placeholders or v.configured or v.widgets for v in views.values())
    if any(v.composed != composed for v in views.values()):
        for attached in list(views):
            _detach(views, attached)
    view = views.get(client)
    size = (cols, rows)
    try:
        if not view or seq != view.seq or seq == 0:
            _detach(views, client)
            if len(views) >= 4:
                raise ValueError('Too many Neovim GUI clients')
            loop = asyncio.get_running_loop()
            if editor.gui_deadline is None:
                editor.gui_deadline = loop.time() + 30
            try:
                view = await _attach(socket, size, composed, not views)
            except TimeoutError:
                # A synchronous plugin install may block even the startup query.
                # Keep the PTY usable and release the channel between attempts.
                if loop.time() < editor.gui_deadline:
                    return {'seq': 1, 'redraw': []}
                raise
            if view.starting:
                # A live editor still running init.lua is not a failed GUI. Poll again after VimEnter.
                return {'seq': 1, 'redraw': []}
            editor.gui_deadline = 0
            views[client] = view
            inputs.clear()  # Never replay a stale click against a new layout.
        if view.task.done() or view.writer.transport.get_write_buffer_size() > 65536:
            raise OSError
        if size != view.size:
            view.send([2, 'nvim_ui_try_resize', size])
            view.size = size
        for method, params in inputs:
            if view.composed and method == 'nvim_input_mouse':
                params[3] = 0  # Screen coordinates, including floats and popup menus.
            view.send([2, method, params])
        loop = asyncio.get_running_loop()
        if loop.time() >= view.next_status:
            view.send([0, 2, 'nvim_exec_lua', [_STATUS, []]])
            view.next_status = float('inf')
        if view.timer:
            view.timer.cancel()
        view.timer = loop.call_later(_IDLE, _detach, views, client)
        view.seq += 1
        result = {'seq': view.seq, 'redraw': view.redraw(), 'composed': view.composed,
                  'popup_info': view.popup_info}
        if view.title:
            result['title'] = view.title
        return result
    except OSError:
        _detach(views, client)
        raise RuntimeError('Neovim GUI unavailable or redraw limit exceeded') from None
