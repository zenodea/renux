//! Neovim redraw state (ui-linegrid, ui-multigrid, ui-popupmenu).
//! The host can split a frame between replies; only notify the painter on flush.
const std = @import("std");
const glib = @import("glib");
const Value = std.json.Value;
const Args = []const Value;
const Allocator = std.mem.Allocator;
const invalid = error.InvalidRedraw;
const limit = error.RedrawLimit;
pub const max_grids = 256;
const max_cells = 1_000_000;
// Neovim 0.13's vim._core.ui2 creates 10,000-column scratch floats and
// uses column 10,000 for right alignment, even on a narrow screen.
const max_side = 10_000;
const unset = 0x1000000;
const first_overlay = 0xffff0000;
pub const cmdline_id = 0xfffffff0;

pub fn array(v: Value) !Args {
    return if (v == .array) v.array.items else invalid;
}

pub fn string(a: Args, i: usize) ![]const u8 {
    return if (i < a.len and a[i] == .string) a[i].string else invalid;
}

pub fn number(comptime T: type, a: Args, i: usize) !T {
    if (i >= a.len or a[i] != .integer) return invalid;
    return std.math.cast(T, a[i].integer) orelse invalid;
}

fn position(a: Args, i: usize) !i32 {
    if (i < a.len and a[i] == .float) {
        const f = a[i].float;
        if (f >= -max_side and f <= max_side) return @intFromFloat(@floor(f));
        return invalid;
    }
    const n = try number(i32, a, i);
    return if (n >= -max_side and n <= max_side) n else invalid;
}

fn uint(v: Value, key: []const u8, fallback: u32) u32 {
    const field = v.object.get(key) orelse return fallback;
    return if (field == .integer) std.math.cast(u32, field.integer) orelse fallback else fallback;
}

fn flag(v: Value, key: []const u8) bool {
    const field = v.object.get(key) orelse return false;
    return field == .bool and field.bool;
}

const Underline = enum {
    none,
    single,
    double,
    dotted,
    dashed,
    curly,

    fn fromFlags(h: Value) Underline {
        if (flag(h, "undercurl")) return .curly;
        if (flag(h, "underdouble")) return .double;
        if (flag(h, "underdotted")) return .dotted;
        if (flag(h, "underdashed")) return .dashed;
        return if (flag(h, "underline")) .single else .none;
    }
};

pub const Highlight = struct {
    fg: u32 = unset,
    bg: u32 = unset,
    sp: u32 = unset,
    reverse: bool = false,
    bold: bool = false,
    italic: bool = false,
    underline: Underline = .none,
    strikethrough: bool = false,
    // An explicit zero overrides 'pumblend' for this highlight.
    blend: ?u8 = null,
};

pub const Cursor = struct {
    grid: u32 = 1,
    row: u32 = 0,
    col: u32 = 0,
    shape: enum { block, horizontal, vertical } = .block,
    percentage: u8 = 0,
    hl: u32 = 0,
    blink: ?Blink = null,

    pub const Blink = struct { wait: u32, on: u32, off: u32 };
};

pub const Cell = struct {
    hl: u32 = 0,
    // Inline clusters keep scroll and line repeats allocation-free.
    bytes: [31]u8 = @splat(' '),
    len: u8 = 1,

    pub fn set(c: *Cell, bytes: []const u8) void {
        const glyph = if (bytes.len <= c.bytes.len and std.unicode.utf8ValidateSlice(bytes)) bytes else "�";
        @memcpy(c.bytes[0..glyph.len], glyph);
        c.len = @intCast(glyph.len);
    }

    pub fn text(self: *const Cell) []const u8 {
        return self.bytes[0..self.len];
    }
};

pub const Grid = struct {
    id: u32,
    rows: u32 = 0,
    cols: u32 = 0,
    cells: []Cell = &.{},
    row: i32 = 0,
    col: i32 = 0,
    visible: bool = false,
    floating: bool = false,
    focusable: bool = true,
    zindex: i32 = 0,
    compindex: i32 = 0,
    shown: bool = false,
    anchor: u32 = 0,
    offset_row: i32 = 0,
    offset_col: i32 = 0,
    south: bool = false,
    east: bool = false,
    resolved: bool = false,
    margins: [4]u32 = @splat(0),
    viewport_delta: ?i32 = null,
    scroll_rows: i32 = 0,
    far_jump: bool = false,
    scroll_top: u32 = 0,
    scroll_bot: u32 = 0,
    scroll_left: u32 = 0,
    scroll_right: u32 = 0,

    pub fn cell(g: *const Grid, row: u32, col: u32) *const Cell {
        return &g.cells[row * g.cols + col];
    }

    pub fn put(g: *Grid, row: u32, col: u32, text: []const u8, hl: u32) void {
        if (row >= g.rows or col >= g.cols) return;
        const c = &g.cells[row * g.cols + col];
        c.set(text);
        c.hl = hl;
    }

    fn before(_: void, a: Grid, b: Grid) bool {
        if (a.zindex != b.zindex) return a.zindex < b.zindex;
        return a.compindex < b.compindex;
    }

    fn resolve(g: *Grid, model: *Model) void {
        if (g.resolved) return;
        g.resolved = true;
        g.visible = false;
        if (!g.shown or g.cells.len == 0) return;
        // Older Neovim versions omit screen coordinates; anchors can be floats too.
        if (g.anchor != 0) {
            const parent = model.find(g.anchor) orelse return;
            parent.resolve(model);
            if (!parent.visible) return;
            const root = model.grid(1) orelse return;
            const h: i32 = @intCast(g.rows);
            const w: i32 = @intCast(g.cols);
            g.row = std.math.clamp(parent.row + g.offset_row - (if (g.south) h else 0), 0, @max(0, @as(i32, @intCast(root.rows)) - h));
            g.col = std.math.clamp(parent.col + g.offset_col - (if (g.east) w else 0), 0, @max(0, @as(i32, @intCast(root.cols)) - w));
        }
        g.visible = true;
    }

    fn resize(g: *Grid, alloc: Allocator, cols: u32, rows: u32) !void {
        if (cols == g.cols and rows == g.rows) return;
        const cells = try alloc.alloc(Cell, cols * rows);
        @memset(cells, .{});
        const width = @min(cols, g.cols);
        for (0..@min(rows, g.rows)) |r| {
            @memcpy(cells[r * cols ..][0..width], g.cells[r * g.cols ..][0..width]);
        }
        alloc.free(g.cells);
        g.cells = cells;
        g.cols = cols;
        g.rows = rows;
        g.scroll_rows = 0;
        g.far_jump = false;
        g.viewport_delta = null;
    }

    fn line(g: *Grid, a: Args, budget: *usize) !void {
        const row = try number(u32, a, 1);
        var col = try number(u32, a, 2);
        if (row >= g.rows or col >= g.cols or a.len < 4) return invalid;
        var c = Cell{};
        for (try array(a[3])) |entry| {
            const fields = try array(entry);
            c.set(try string(fields, 0));
            if (fields.len > 1) c.hl = try number(u32, fields, 1);
            const count = if (fields.len > 2) try number(u32, fields, 2) else 1;
            // Neovim's intro screen sometimes ends a run with [" ", 0, 0].
            if (count > g.cols - col) return invalid;
            try spend(budget, count);
            @memset(g.cells[row * g.cols + col ..][0..count], c);
            col += count;
        }
    }

    fn scroll(g: *Grid, a: Args, budget: *usize) !void {
        const top = try number(u32, a, 1);
        const bot = try number(u32, a, 2);
        const left = try number(u32, a, 3);
        const right = try number(u32, a, 4);
        const dy = try number(i32, a, 5);
        const dx = try number(i32, a, 6);
        if (top >= bot or bot > g.rows or left >= right or right > g.cols) return invalid;
        const h = bot - top;
        const w = right - left;
        if (@abs(dy) > h or @abs(dx) > w) return invalid;
        try spend(budget, w * h);
        // Copy starting at the destination edge to avoid overwriting a later source row.
        for (0..h) |i| {
            const row = if (dy >= 0) top + i else bot - 1 - i;
            const dst = g.cells[row * g.cols + left ..][0..w];
            if (i >= h - @abs(dy)) {
                @memset(dst, .{});
                continue;
            }
            const source = if (dy >= 0) row + @abs(dy) else row - @abs(dy);
            const src = g.cells[source * g.cols + left ..][0..w];
            const n = @abs(dx);
            if (dx >= 0) {
                @memmove(dst[0 .. w - n], src[n..]);
                @memset(dst[w - n ..], .{});
            } else {
                @memmove(dst[n..], src[0 .. w - n]);
                @memset(dst[0..n], .{});
            }
        }
        g.scroll_top = top;
        g.scroll_bot = bot;
        g.scroll_left = left;
        g.scroll_right = right;
        g.scroll_rows = std.math.clamp(g.scroll_rows + dy, -max_side, max_side);
    }

    fn finishScroll(g: *Grid) void {
        // A viewport update describes editor motion, grid_scroll is only a copy.
        const delta = g.viewport_delta orelse return;
        const top, const bottom, const left, const right = g.margins;
        if (top >= g.rows -| bottom or left >= g.cols -| right) {
            g.scroll_rows = 0;
            return;
        }
        g.scroll_top = top;
        g.scroll_bot = g.rows - bottom;
        g.scroll_left = left;
        g.scroll_right = g.cols - right;
        g.setDelta(delta);
    }

    fn setDelta(g: *Grid, delta: i32) void {
        const height: i32 = @intCast(g.scroll_bot - g.scroll_top);
        g.far_jump = @abs(delta) > height;
        g.scroll_rows = std.math.clamp(delta, -height, height);
    }
};

pub const PopupItem = struct {
    word: []const u8,
    kind: []const u8,
    menu: []const u8,
    info: []const u8,
};

fn displayColumns(s: []const u8) usize {
    var columns: usize = 0;
    var it = (std.unicode.Utf8View.init(s) catch return s.len).iterator();
    var join = false;
    while (it.nextCodepoint()) |cp| {
        if (!join and glib.unicharIszerowidth(cp) == 0 and !(cp >= 0x1f3fb and cp <= 0x1f3ff))
            columns += if (glib.unicharIswide(cp) != 0) @as(usize, 2) else 1;
        join = cp == 0x200d;
    }
    return columns;
}

test "completion widths count display cells rather than UTF-8 bytes" {
    try std.testing.expectEqual(4, displayColumns("é界é"));
    try std.testing.expectEqual(2, displayColumns("👩‍💻"));
}

test "plain underlines use the resolved foreground unless special is explicit" {
    var m = Model.init(std.testing.allocator);
    defer m.deinit();
    _ = try feed(&m,
        \\[["hl_attr_define",[1,{"foreground":123,"underline":true}],[2,{"special":456,"underline":true}]], ["flush",[]]]
    );
    try std.testing.expectEqual(123, m.highlight(1).sp);
    try std.testing.expectEqual(456, m.highlight(2).sp);
}

pub const Popup = struct {
    word_cols: usize = 0,
    kind_cols: usize = 0,
    menu_cols: usize = 0,
    grid: u32 = 1,
    row: u32 = 0,
    col: u32 = 0,
    // For a command-line menu `col` counts bytes of the command. This is the
    // screen column of the same place, set when the command line is drawn.
    cmd_col: u32 = 0,
    selected: i32 = -1,
    // First item shown after the wheel moved the list. Null follows the selection.
    top: ?usize = null,
    // The host sends part of a long menu: `items[0]` is item `offset` of Neovim's `total`.
    offset: usize = 0,
    total: usize = 0,
    items: std.ArrayList(PopupItem) = .empty,
    arena: std.heap.ArenaAllocator,

    fn hide(p: *Popup) void {
        _ = p.arena.reset(.free_all);
        p.items = .empty;
        p.word_cols = 0;
        p.kind_cols = 0;
        p.menu_cols = 0;
        p.selected = -1;
        p.top = null;
    }

    fn select(p: *Popup, n: i32) void {
        p.selected = if (n >= 0 and n < p.items.items.len) n else -1;
        p.top = null;
    }

    fn show(p: *Popup, a: Args) !void {
        p.hide();
        p.row = try number(u32, a, 2);
        p.col = try number(u32, a, 3);
        if (p.row > max_side or p.col > max_side) return invalid;
        const anchor = if (a.len > 4) try number(i32, a, 4) else 1;
        p.grid = if (anchor == -1) cmdline_id else std.math.cast(u32, anchor) orelse return invalid;
        const all = try array(a[0]);
        const items = all[0..@min(all.len, 8192)];
        p.offset = number(u32, a, 5) catch 0;
        p.total = @max(p.offset + items.len, number(u32, a, 6) catch 0);
        const alloc = p.arena.allocator();
        try p.items.ensureTotalCapacity(alloc, items.len);
        var remaining: usize = 2 * 1024 * 1024;
        for (items) |item| {
            const fields = try array(item);
            var result: PopupItem = undefined;
            inline for (@typeInfo(PopupItem).@"struct".field_names, 0..) |field, i| {
                const bytes = try string(fields, i);
                try spend(&remaining, bytes.len);
                @field(result, field) = try alloc.dupe(u8, bytes);
            }
            p.word_cols = @max(p.word_cols, displayColumns(result.word));
            p.kind_cols = @max(p.kind_cols, displayColumns(result.kind));
            p.menu_cols = @max(p.menu_cols, displayColumns(result.menu));
            p.items.appendAssumeCapacity(result);
        }
        p.select(try number(i32, a, 1));
    }
};

fn spend(budget: *usize, n: usize) !void {
    if (n > budget.*) return limit;
    budget.* -= n;
}

const Event = enum {
    grid_resize,
    grid_clear,
    grid_destroy,
    grid_line,
    grid_scroll,
    grid_cursor_goto,
    win_pos,
    win_float_pos,
    win_hide,
    win_close,
    msg_set_pos,
    win_viewport,
    win_viewport_margins,
    renux_viewport,
    hl_attr_define,
    hl_group_set,
    default_colors_set,
    mode_info_set,
    mode_change,
    popupmenu_show,
    popupmenu_select,
    popupmenu_hide,
    option_set,
    mouse_on,
    mouse_off,
    busy_start,
    busy_stop,
    visual_bell,
    flush,
};

pub const Model = struct {
    alloc: Allocator,
    grids: std.ArrayList(Grid) = .empty,
    attrs: std.ArrayList(Highlight) = .empty,
    // Hyperlinks by highlight id.
    urls: std.AutoHashMapUnmanaged(u32, [:0]const u8) = .empty,
    defaults: Highlight = .{ .fg = 0xffffff, .bg = 0, .sp = 0xff0000 },
    cursor: Cursor = .{},
    modes: [64]Cursor = @splat(.{}),
    mode: u32 = 0,
    busy: bool = false,
    popup: Popup,
    pmenu: u32 = 0,
    pmenu_sel: u32 = 0,
    pumblend: u8 = 0,
    mousehide: bool = true,
    mousemoveevent: bool = false,
    guifont: [256:0]u8 = @splat(0),
    linespace: i32 = 0,
    font_changed: bool = false,
    mouse_on: bool = false,
    visual_bell: bool = false,
    flushed: bool = false,
    /// What `apply` was reading, to explain an error.
    event: Event = .flush,

    pub fn init(alloc: Allocator) Model {
        return .{ .alloc = alloc, .popup = .{ .arena = .init(alloc) } };
    }

    pub fn deinit(m: *Model) void {
        for (m.grids.items) |g| m.alloc.free(g.cells);
        m.grids.deinit(m.alloc);
        m.attrs.deinit(m.alloc);
        var links = m.urls.valueIterator();
        while (links.next()) |link| m.alloc.free(link.*);
        m.urls.deinit(m.alloc);
        m.popup.arena.deinit();
    }

    fn find(m: *const Model, id: u32) ?*Grid {
        for (m.grids.items) |*g| if (g.id == id) return g;
        return null;
    }

    pub fn grid(m: *const Model, id: u32) ?*const Grid {
        return m.find(id);
    }

    pub fn highlight(m: *const Model, id: u32) Highlight {
        if (id == 0 or id >= m.attrs.items.len) return m.defaults;
        var h = m.attrs.items[id];
        if (h.fg >= unset) h.fg = m.defaults.fg;
        if (h.bg >= unset) h.bg = m.defaults.bg;
        if (h.reverse) std.mem.swap(u32, &h.fg, &h.bg);
        if (h.sp >= unset) h.sp = switch (h.underline) {
            .none, .curly => m.defaults.sp,
            else => h.fg,
        };
        return h;
    }

    /// The hyperlink of a highlight, valid until the next redraw.
    pub fn url(m: *const Model, id: u32) ?[:0]const u8 {
        return m.urls.get(id);
    }

    pub fn cursorColors(m: *const Model, accent: u32) Highlight {
        const id = m.cursor.hl;
        var h = if (id != 0 and id < m.attrs.items.len) m.attrs.items[id] else Highlight{};
        if (h.reverse) return m.highlight(id);
        if (h.bg >= unset) h.bg = if (accent != 0) accent else m.defaults.fg;
        if (h.fg >= unset) h.fg = m.defaults.bg;
        return h;
    }

    fn define(m: *Model, a: Args) !void {
        const id = try number(u32, a, 0);
        if (id >= 65536) return limit;
        if (a.len < 2 or a[1] != .object) return invalid;
        const h = a[1];
        const old = m.attrs.items.len;
        if (id >= old) {
            try m.attrs.resize(m.alloc, id + 1);
            @memset(m.attrs.items[old..], .{});
        }
        m.attrs.items[id] = .{
            .fg = uint(h, "foreground", unset),
            .bg = uint(h, "background", unset),
            .sp = uint(h, "special", unset),
            .reverse = flag(h, "reverse"),
            .bold = flag(h, "bold"),
            .italic = flag(h, "italic"),
            .underline = Underline.fromFlags(h),
            .strikethrough = flag(h, "strikethrough"),
            .blend = if (h.object.contains("blend")) @intCast(@min(100, uint(h, "blend", 0))) else null,
        };
        if (m.urls.fetchRemove(id)) |previous| m.alloc.free(previous.value);
        const link = h.object.get("url") orelse return;
        if (link != .string or link.string.len == 0 or link.string.len > 2048 or m.urls.count() >= 4096 or
            std.mem.indexOfScalar(u8, link.string, 0) != null) return;
        const copy = try m.alloc.dupeSentinel(u8, link.string, 0);
        errdefer m.alloc.free(copy);
        try m.urls.put(m.alloc, id, copy);
    }

    fn setModes(m: *Model, a: Args) !void {
        if (a.len < 2 or a[0] != .bool) return invalid;
        m.modes = @splat(.{});
        if (!a[0].bool) return;
        const modes = try array(a[1]);
        if (modes.len > m.modes.len) return limit;
        for (modes, 0..) |info, i| {
            if (info != .object) return invalid;
            const mode = &m.modes[i];
            if (info.object.get("cursor_shape")) |v| {
                if (v == .string) mode.shape = std.meta.stringToEnum(@TypeOf(mode.shape), v.string) orelse .block;
            }
            const pct = uint(info, "cell_percentage", 0);
            if (pct <= 100) mode.percentage = @intCast(pct);
            mode.hl = uint(info, "attr_id", 0);
            const wait = uint(info, "blinkwait", 0);
            const on = uint(info, "blinkon", 0);
            const off = uint(info, "blinkoff", 0);
            if (wait != 0 and on != 0 and off != 0) mode.blink = .{ .wait = wait, .on = on, .off = off };
        }
    }

    // A position or margins can arrive before the first grid_resize.
    fn ensure(m: *Model, id: u32) !*Grid {
        if (m.find(id)) |g| return g;
        if (m.grids.items.len >= max_grids) return limit;
        const g = try m.grids.addOne(m.alloc);
        g.* = .{ .id = id, .shown = id == 1, .zindex = if (id == 1) -1 else 0 };
        return g;
    }

    fn size(m: *Model, g: *Grid, cols: u32, rows: u32) !void {
        if (cols == 0 or rows == 0 or cols > max_side or rows > 4096) return limit;
        var total: usize = cols * rows;
        for (m.grids.items) |other| {
            if (other.id != g.id) total += other.cells.len;
        }
        if (total > max_cells) return limit;
        try g.resize(m.alloc, cols, rows);
    }

    /// Create a blank layer above Neovim's grids. May invalidate previous grid pointers.
    pub fn overlay(m: *Model, id: u32, cols: u32, rows: u32, row: i32, col: i32) !*Grid {
        if (id < first_overlay) return invalid;
        const g = try m.ensure(id);
        try m.size(g, cols, rows);
        @memset(g.cells, .{});
        g.shown = true;
        g.visible = true;
        g.focusable = false;
        g.zindex = std.math.maxInt(i32);
        g.row = row;
        g.col = col;
        return g;
    }

    pub fn hideOverlay(m: *Model, id: u32) void {
        if (id < first_overlay) return;
        const g = m.find(id) orelse return;
        g.shown = false;
        g.visible = false;
    }

    fn gridEvent(m: *Model, event: Event, a: Args, budget: *usize) !void {
        const id = try number(u32, a, 0);
        if (id == 0) return;
        if (id >= first_overlay) return invalid;
        if (event == .grid_destroy) {
            for (m.grids.items, 0..) |g, i| {
                if (g.id != id) continue;
                m.alloc.free(m.grids.orderedRemove(i).cells);
                break;
            }
            return;
        }
        const g = try m.ensure(id);
        switch (event) {
            .grid_resize => {
                const cols = try number(u32, a, 1);
                const rows = try number(u32, a, 2);
                try m.size(g, cols, rows);
                try spend(budget, cols * rows);
            },
            .grid_clear => {
                try spend(budget, g.cells.len);
                @memset(g.cells, .{});
            },
            .grid_line => try g.line(a, budget),
            .grid_scroll => try g.scroll(a, budget),
            .grid_cursor_goto => {
                const r = try number(u32, a, 1);
                const c = try number(u32, a, 2);
                if (r >= g.rows or c >= g.cols) return invalid;
                m.cursor.grid = id;
                m.cursor.row = r;
                m.cursor.col = c;
            },
            .win_pos => {
                g.row = try position(a, 2);
                g.col = try position(a, 3);
                g.anchor = 0;
                g.zindex = 0;
                g.compindex = 0;
                g.shown = true;
                g.floating = false;
                g.focusable = true;
            },
            .win_float_pos => {
                if (a.len < 8 or a[6] != .bool) return invalid;
                g.focusable = a[6].bool;
                g.zindex = try number(i32, a, 7);
                g.compindex = if (a.len > 8) try number(i32, a, 8) else 0;
                if (a.len >= 11) {
                    g.anchor = 0;
                    g.row = try position(a, 9);
                    g.col = try position(a, 10);
                } else {
                    const anchor = try string(a, 2);
                    if (anchor.len != 2) return invalid;
                    g.south = anchor[0] == 'S';
                    g.east = anchor[1] == 'E';
                    g.anchor = try number(u32, a, 3);
                    g.offset_row = try position(a, 4);
                    g.offset_col = try position(a, 5);
                }
                g.shown = true;
                g.floating = true;
            },
            .msg_set_pos => {
                g.row = try position(a, 1);
                g.col = 0;
                g.anchor = 0;
                g.shown = true;
                g.zindex = 200;
                g.compindex = if (a.len > 5) try number(i32, a, 5) else 0;
            },
            .win_hide, .win_close => g.shown = false,
            .win_viewport_margins => {
                for (&g.margins, 2..) |*margin, i| margin.* = try number(u32, a, i);
            },
            .renux_viewport => {
                // A composed root can hold multiple windows. A real grid_scroll
                // is more precise (pinned margins) and already supplies the delta.
                if (id != 1 or g.scroll_rows != 0) return;
                const x = try number(u32, a, 1);
                const y = try number(u32, a, 2);
                const w = try number(u32, a, 3);
                const h = try number(u32, a, 4);
                if (w == 0 or h == 0 or w > g.cols -| x or h > g.rows -| y) return;
                g.scroll_top = y;
                g.scroll_bot = y + h;
                g.scroll_left = x;
                g.scroll_right = x + w;
                g.setDelta(try number(i32, a, 5));
            },
            .win_viewport => if (a.len > 7) {
                const delta = try number(i32, a, 7);
                g.viewport_delta = (g.viewport_delta orelse 0) +| delta;
            },
            else => unreachable,
        }
    }

    /// On error discard this model and request a fresh attachment.
    pub fn apply(m: *Model, redraw: Value) !bool {
        if (m.flushed) {
            for (m.grids.items) |*g| {
                g.scroll_rows = 0;
                g.far_jump = false;
                g.viewport_delta = null;
            }
            m.flushed = false;
        }
        // Bound expansion of short repeats, clears and scrolls in one host reply.
        var budget: usize = 8 * max_cells;
        for (try array(redraw)) |event| {
            const batch = try array(event);
            const name = try string(batch, 0);
            const kind = std.meta.stringToEnum(Event, name) orelse continue;
            m.event = kind;
            for (batch[1..]) |args| {
                const a = try array(args);
                switch (kind) {
                    .flush => m.flushed = true,
                    .busy_start => m.busy = true,
                    .busy_stop => m.busy = false,
                    .visual_bell => m.visual_bell = true,
                    .mouse_on => m.mouse_on = true,
                    .mouse_off => m.mouse_on = false,
                    .option_set => {
                        const option = try string(a, 0);
                        if (std.mem.eql(u8, option, "pumblend")) m.pumblend = @min(100, try number(u8, a, 1));
                        if (std.mem.eql(u8, option, "guifont")) {
                            const font = try string(a, 1);
                            if (font.len < m.guifont.len and !std.mem.eql(u8, std.mem.sliceTo(&m.guifont, 0), font)) {
                                @memcpy(m.guifont[0..font.len], font);
                                m.guifont[font.len] = 0;
                                m.font_changed = true;
                            }
                        }
                        if (std.mem.eql(u8, option, "linespace")) {
                            const extra = std.math.clamp(try number(i32, a, 1), -32, 128);
                            m.font_changed = m.font_changed or m.linespace != extra;
                            m.linespace = extra;
                        }
                        if (std.mem.eql(u8, option, "mousehide")) {
                            if (a.len < 2 or a[1] != .bool) return invalid;
                            m.mousehide = a[1].bool;
                        }
                        if (std.mem.eql(u8, option, "mousemoveevent")) {
                            if (a.len < 2 or a[1] != .bool) return invalid;
                            m.mousemoveevent = a[1].bool;
                        }
                    },
                    .popupmenu_show => try m.popup.show(a),
                    .popupmenu_hide => m.popup.hide(),
                    .popupmenu_select => m.popup.select(try number(i32, a, 0)),
                    .default_colors_set => {
                        m.defaults.fg = try number(u24, a, 0);
                        m.defaults.bg = try number(u24, a, 1);
                        m.defaults.sp = try number(u24, a, 2);
                    },
                    .hl_attr_define => try m.define(a),
                    .hl_group_set => {
                        const group = try string(a, 0);
                        if (std.mem.eql(u8, group, "Pmenu")) m.pmenu = try number(u32, a, 1);
                        if (std.mem.eql(u8, group, "PmenuSel")) m.pmenu_sel = try number(u32, a, 1);
                    },
                    .mode_info_set => try m.setModes(a),
                    .mode_change => m.mode = try number(u32, a, 1),
                    else => try m.gridEvent(kind, a, &budget),
                }
            }
        }
        if (!m.flushed) return false;
        const mode = if (m.mode < m.modes.len) m.modes[m.mode] else Cursor{};
        m.cursor.shape = mode.shape;
        m.cursor.percentage = mode.percentage;
        m.cursor.hl = mode.hl;
        m.cursor.blink = mode.blink;
        std.mem.sort(Grid, m.grids.items, {}, Grid.before);
        for (m.grids.items) |*g| g.resolved = false;
        for (m.grids.items) |*g| {
            g.resolve(m);
            g.finishScroll();
        }
        return true;
    }
};

const testing = std.testing;

fn feed(m: *Model, data: []const u8) !bool {
    const parsed = try std.json.parseFromSlice(Value, testing.allocator, data, .{ .allocate = .alloc_always });
    defer parsed.deinit();
    return m.apply(parsed.value);
}

test "linegrid owns clusters, repeats highlights and resolves default colors on demand" {
    var m = Model.init(testing.allocator);
    defer m.deinit();
    try testing.expect(!try feed(&m,
        \\[["grid_resize",[1,6,2]], ["default_colors_set",[1,2,3,0,0]],
        \\ ["hl_attr_define",[5,{"foreground":6,"reverse":true,"bold":true,"undercurl":true},{},[]]],
        \\ ["grid_line",[1,0,0,[["界",5],[""],["é"],["x",0,3],[" ",0,0]],false],[1,1,2,[["Z",5]],false]]]
    ));
    try testing.expect(try feed(&m, "[[\"default_colors_set\",[7,8,9]], [\"flush\",[]]]"));
    const g = m.grid(1).?;
    try testing.expect(g.visible);
    try testing.expectEqualStrings("界", g.cell(0, 0).text());
    try testing.expectEqualStrings("", g.cell(0, 1).text());
    try testing.expectEqualStrings("é", g.cell(0, 2).text());
    try testing.expectEqualStrings("x", g.cell(0, 5).text());
    try testing.expectEqualStrings(" ", g.cell(1, 1).text());
    const h = m.highlight(g.cell(0, 2).hl);
    try testing.expect(h.bold and h.underline == .curly and h.fg == 8 and h.bg == 6 and h.sp == 9);
    try testing.expectEqual(7, m.highlight(g.cell(0, 3).hl).fg);
    _ = try feed(&m, "[[\"grid_resize\",[1,4,3]],[\"flush\",[]]]");
    try testing.expectEqualStrings("Z", m.grid(1).?.cell(1, 2).text());
    _ = try feed(&m, "[[\"grid_clear\",[1]],[\"flush\",[]]]");
    try testing.expectEqualStrings(" ", m.grid(1).?.cell(1, 2).text());
}

test "multigrid orders messages and floats, resolves anchors, hides and destroys windows" {
    var m = Model.init(testing.allocator);
    defer m.deinit();
    _ = try feed(&m,
        \\[["msg_set_pos",[0,19,false," "],[3,19,false," ",200,3]],
        \\ ["grid_resize",[1,40,20],[2,25,14],[3,40,20],[4,5,3],[5,6,4]],
        \\ ["win_float_pos",[4,20,"SE",2,7.0,10.5,true,60],[5,21,"NW",2,1,1,false,50,1,6,8]],
        \\ ["win_pos",[2,10,2,3,25,14]], ["flush",[]]]
    );
    for (m.grids.items, [_]u32{ 1, 2, 5, 4, 3 }) |g, id| try testing.expect(g.visible and g.id == id);
    try testing.expect(m.grid(4).?.row == 6 and m.grid(4).?.col == 8);
    try testing.expect(m.grid(5).?.row == 6 and !m.grid(5).?.focusable);
    _ = try feed(&m, "[[\"win_hide\",[2]],[\"grid_destroy\",[5]],[\"flush\",[]]]");
    try testing.expect(!m.grid(2).?.visible and !m.grid(4).?.visible and m.grid(5) == null);
}

test "popup blend distinguishes an opaque highlight override and mouse options track the mode" {
    var m = Model.init(testing.allocator);
    defer m.deinit();
    _ = try feed(&m,
        \\[["option_set",["pumblend",30],["mousemoveevent",true],["mousehide",false]], ["mouse_on",[]],
        \\ ["hl_attr_define",[1,{}],[2,{"blend":0}],[3,{"blend":100}]], ["flush",[]]]
    );
    try testing.expect(m.mouse_on and m.mousemoveevent and !m.mousehide);
    try testing.expectEqual(30, m.highlight(1).blend orelse m.pumblend);
    try testing.expectEqual(0, m.highlight(2).blend orelse m.pumblend);
    try testing.expectEqual(100, m.highlight(3).blend.?);
    _ = try feed(&m,
        \\[["mouse_off",[]],["option_set",["mousemoveevent",false],["mousehide",true]], ["flush",[]]]
    );
    try testing.expect(!m.mouse_on and !m.mousemoveevent and m.mousehide);
}

test "hyperlinks follow their highlight id and go away when it is redefined" {
    var m = Model.init(testing.allocator);
    defer m.deinit();
    _ = try feed(&m,
        \\[["hl_attr_define",[1,{"url":"https://a.example"}],[2,{"url":"https://b.example"}],[1,{"url":"https://c.example"}],[2,{}]], ["flush",[]]]
    );
    try testing.expectEqualStrings("https://c.example", m.url(1).?);
    try testing.expect(m.url(2) == null and m.url(0) == null);
}

test "scroll copies only the rectangle; viewport wins without counting the same movement twice" {
    var m = Model.init(testing.allocator);
    defer m.deinit();
    try testing.expect(!try feed(&m,
        \\[["win_viewport_margins",[2,10,1,1,0,0]], ["grid_resize",[2,4,5]],
        \\ ["grid_line",[2,1,0,[["a",1,4]]],[2,2,0,[["b",2,4]]],[2,3,0,[["c",3,4]]]],
        \\ ["grid_scroll",[2,1,4,1,3,1,0]]]
    ));
    _ = try feed(&m, "[[\"win_viewport\",[2,10,1,4,2,0,10,1]], [\"flush\",[]]]");
    const g = m.grid(2).?;
    try testing.expect(g.scroll_rows == 1 and g.scroll_top == 1 and g.scroll_bot == 4 and g.scroll_right == 4);
    try testing.expectEqualStrings("a", g.cell(1, 0).text());
    try testing.expectEqualStrings("b", g.cell(1, 1).text());
    try testing.expectEqualStrings("c", g.cell(2, 2).text());
    try testing.expectEqualStrings(" ", g.cell(3, 2).text());
    _ = try feed(&m, "[[\"grid_scroll\",[2,1,4,1,3,-1,0]], [\"flush\",[]]]");
    try testing.expect(g.scroll_rows == -1 and g.scroll_left == 1 and g.scroll_right == 3);
    try testing.expectEqualStrings("b", g.cell(2, 1).text());
    try testing.expectEqualStrings("c", g.cell(3, 2).text());
    _ = try feed(&m, "[[\"flush\",[]]]");
    try testing.expectEqual(0, g.scroll_rows);
}

test "far jumps use the correct window and never count a composed scroll twice" {
    var m = Model.init(testing.allocator);
    defer m.deinit();
    _ = try feed(&m,
        \\[ ["grid_resize",[1,10,8],[2,4,6]], ["win_viewport",[2,10,0,6,0,0,100,-7]],
        \\  ["renux_viewport",[1,5,1,5,6,80]], ["flush",[]]]
    );
    const root = m.grid(1).?;
    try testing.expect(root.far_jump and root.scroll_left == 5 and root.scroll_bot == 7);
    try testing.expect(m.grid(2).?.far_jump and m.grid(2).?.scroll_rows == -6);
    _ = try feed(&m,
        \\[ ["grid_scroll",[1,1,7,5,10,2,0]], ["renux_viewport",[1,5,1,5,6,2]],
        \\  ["win_viewport",[2,10,6,12,6,0,100,6]], ["flush",[]]]
    );
    try testing.expect(!root.far_jump and root.scroll_rows == 2);
    try testing.expect(!m.grid(2).?.far_jump and m.grid(2).?.scroll_rows == 6);
}

test "guicursor colors, percentages and timings follow the active mode" {
    var m = Model.init(testing.allocator);
    defer m.deinit();
    _ = try feed(&m,
        \\[ ["default_colors_set",[11,22,33]], ["hl_attr_define",[1,{"foreground":0,"background":75}],[2,{"reverse":true}],[3,{"background":0}]],
        \\ ["mode_info_set",[true,[{"attr_id":1,"blinkwait":700,"blinkon":250,"blinkoff":400},
        \\ {"attr_id":2,"blinkwait":700,"blinkon":0,"blinkoff":400},{"attr_id":3},{"attr_id":4,"cell_percentage":101}]]], ["flush",[]]]
    );
    try testing.expectEqual(Cursor.Blink{ .wait = 700, .on = 250, .off = 400 }, m.cursor.blink.?);
    try testing.expectEqual(75, m.cursorColors(99).bg);
    try testing.expectEqual(0, m.cursorColors(99).fg);
    _ = try feed(&m, "[[\"mode_change\",[\"insert\",1]],[\"flush\",[]]]");
    try testing.expect(m.cursor.blink == null);
    try testing.expectEqual(11, m.cursorColors(99).bg);
    try testing.expectEqual(22, m.cursorColors(99).fg);
    _ = try feed(&m, "[[\"mode_change\",[\"replace\",2]],[\"flush\",[]]]");
    try testing.expectEqual(0, m.cursorColors(99).bg);
    try testing.expectEqual(22, m.cursorColors(99).fg);
    _ = try feed(&m, "[[\"mode_change\",[\"visual\",3]],[\"flush\",[]]]");
    try testing.expectEqual(0, m.cursor.percentage);
    try testing.expectEqual(99, m.cursorColors(99).bg);
    try testing.expectEqual(11, m.cursorColors(0).bg);
}

test "cursor modes, popup and command line layer" {
    var m = Model.init(testing.allocator);
    defer m.deinit();
    _ = try feed(&m,
        \\[["grid_resize",[1,40,5]], ["grid_cursor_goto",[1,1,3]], ["busy_start",[]],
        \\ ["mode_info_set",[true,[{},{"cursor_shape":"vertical","cell_percentage":20,"attr_id":5}]]],
        \\ ["mode_change",["insert",1]], ["hl_group_set",["Pmenu",6],["PmenuSel",7]],
        \\ ["popupmenu_show",[[["item","word","menu","info"]],-1,0,2,-1]], ["flush",[]]]
    );
    try testing.expect(m.busy and m.cursor.shape == .vertical and m.cursor.percentage == 20 and m.cursor.hl == 5 and m.cursor.col == 3);
    const cmd = try m.overlay(cmdline_id, 40, 1, 5, 0);
    cmd.put(0, 0, ":", 0);
    try testing.expectEqualStrings(":", m.grid(m.popup.grid).?.cell(0, 0).text());
    try testing.expect(m.pmenu == 6 and m.pmenu_sel == 7 and m.popup.selected == -1);
    try testing.expectEqualStrings("item", m.popup.items.items[0].word);
    _ = try feed(&m, "[[\"busy_stop\",[]],[\"popupmenu_select\",[0]],[\"flush\",[]]]");
    try testing.expect(!m.busy and m.popup.selected == 0);
    try testing.expect(m.popup.offset == 0 and m.popup.total == 1);
    _ = try feed(&m, "[[\"popupmenu_show\",[[[\"item\",\"\",\"\",\"\"]],0,0,2,-1,4000,9000]],[\"flush\",[]]]");
    try testing.expect(m.popup.offset == 4000 and m.popup.total == 9000);
    m.hideOverlay(cmdline_id);
    _ = try feed(&m, "[[\"popupmenu_hide\",[]],[\"flush\",[]]]");
    try testing.expect(!m.grid(cmdline_id).?.visible and m.popup.items.items.len == 0);
}

test "ui2 startup accepts wide scratch floats while retaining the total cell limit" {
    var m = Model.init(testing.allocator);
    defer m.deinit();
    try testing.expect(try feed(&m,
        \\[["grid_resize",[1,80,24],[7,10000,1]],
        \\ ["grid_line",[7,0,0,[[" ",187,10000]],false]],
        \\ ["win_float_pos",[7,1004,"NE",1,1,10000,false,50]], ["flush",[]]]
    ));
    try testing.expectEqual(187, m.grid(7).?.cell(0, 9999).hl);
    try testing.expectError(limit, feed(&m, "[[\"grid_resize\",[7,10000,100]]]"));
}

test "invalid dimensions, out-of-range writes, and malformed batches fail closed" {
    var m = Model.init(testing.allocator);
    defer m.deinit();
    try testing.expectError(limit, feed(&m, "[[\"grid_resize\",[1,4096,4096]]]"));
    try testing.expectError(limit, feed(&m, "[[\"hl_attr_define\",[999999,{}]]]"));
    try testing.expectError(invalid, feed(&m, "[[\"grid_resize\",[1,4,4]],[\"grid_line\",[1,1,2,[[\"x\",0,4294967295]]]]]"));
    try testing.expectError(invalid, feed(&m, "[[\"grid_scroll\",[1,0,4,0,4,-2147483648,0]]]"));
    try testing.expectError(invalid, feed(&m, "[[\"win_pos\",[2,0,1e300,2]]]"));
    try testing.expectError(invalid, feed(&m, "[[\"popupmenu_show\",[]]]"));
    try testing.expectError(invalid, feed(&m, "[null]"));
}
