//! Neovim external UI events. The editor reserves a row below the root grid
//! and, when tabs are visible, a row above it. Only transient multiline output
//! or completion lists may cover any of the editor itself.
const std = @import("std");
const glib = @import("glib");
const grid = @import("grid.zig");
const array = grid.array;
const number = grid.number;
const string = grid.string;
const Cell = grid.Cell;
const Line = std.ArrayList(Cell);
const Value = std.json.Value;
const Args = []const Value;
const Allocator = std.mem.Allocator;
const invalid = error.InvalidRedraw;
const tabs_id = grid.cmdline_id + 1;
const detail_id = grid.cmdline_id + 2;
const separator_id = grid.cmdline_id + 3;
const max_cells = 8192;
const max_lines = 128;
const max_rows = 4096;

fn flag(a: Args, i: usize) bool {
    return i < a.len and a[i] == .bool and a[i].bool;
}

// The editor sends highlighted UTF-8 chunks, not precomputed grid cells.
fn text(alloc: Allocator, line: *Line, bytes: []const u8, hl: u32) !void {
    var it = (std.unicode.Utf8View.init(bytes) catch return invalid).iterator();
    var join = false;
    while (it.nextCodepointSlice()) |part| {
        if (line.items.len >= max_cells) break;
        const cp = std.unicode.utf8Decode(part) catch return invalid;
        if (join or (cp >= 128 and glib.unicharIszerowidth(cp) != 0) or (cp >= 0x1f3fb and cp <= 0x1f3ff)) {
            join = cp == 0x200d;
            var i = line.items.len;
            if (i > 0 and line.items[i - 1].len == 0) i -= 1;
            if (i > 0) {
                const c = &line.items[i - 1];
                if (c.len + part.len <= c.bytes.len) {
                    @memcpy(c.bytes[c.len..][0..part.len], part);
                    c.len += @intCast(part.len);
                }
                continue;
            }
        }
        const wide = cp >= 128 and glib.unicharIswide(cp) != 0;
        var c = Cell{ .hl = hl };
        c.set(if (cp < ' ' and cp != '\n') " " else part);
        try line.append(alloc, c);
        if (wide) try line.append(alloc, .{ .hl = hl, .len = 0 });
    }
}

fn chunks(alloc: Allocator, line: *Line, content: Value) !void {
    for (try array(content)) |item| {
        const a = try array(item);
        try text(alloc, line, try string(a, 1), try number(u32, a, 0));
    }
}

fn copy(dest: []Cell, src: []const Cell) void {
    var n = @min(dest.len, src.len);
    if (n > 0 and n < src.len and src[n].len == 0) n -= 1;
    @memcpy(dest[0..n], src[0..n]);
}

const Menu = struct {
    const Item = struct { id: u32, end: usize };
    line: Line = .empty,
    items: std.ArrayList(Item) = .empty,
    selected: ?u32 = null,
    offset: usize = 0,

    fn deinit(m: *Menu, alloc: Allocator) void {
        m.line.deinit(alloc);
        m.items.deinit(alloc);
    }

    fn show(m: *Menu, alloc: Allocator, values: Args, tab: ?u32) !void {
        m.line.clearRetainingCapacity();
        m.items.clearRetainingCapacity();
        m.selected = tab;
        for (values, 0..) |v, i| {
            if (m.line.items.len >= max_cells) break;
            var id: u32 = @intCast(i);
            var name = v;
            if (tab != null) {
                if (v != .object) return invalid;
                id = try number(u32, &.{v.object.get("tab") orelse return invalid}, 0);
                name = v.object.get("name") orelse return invalid;
            }
            if (name != .string) return invalid;
            try text(alloc, &m.line, " ", 0);
            try text(alloc, &m.line, name.string, 0);
            try text(alloc, &m.line, " ", 0);
            try m.items.append(alloc, .{ .id = id, .end = m.line.items.len });
        }
    }

    fn draw(m: *Menu, dest: []Cell, normal: u32, selected: u32, fill: u32) void {
        m.offset = 0;
        var start: usize = 0;
        for (m.items.items) |item| {
            const active = item.id == m.selected;
            if (active) m.offset = @min(start, item.end -| dest.len);
            for (m.line.items[start..item.end]) |*cell| cell.hl = if (active) selected else normal;
            start = item.end;
        }
        @memset(dest, .{ .hl = fill });
        copy(dest, m.line.items[m.offset..]);
    }
};

const Command = struct {
    line: Line = .empty,
    active: bool = false,
    prefix: usize = 0,
    pos: usize = 0,
    special: ?Cell = null,
    shift: bool = false,

    fn show(c: *Command, alloc: Allocator, a: Args, indent: u32) !void {
        c.active = true;
        c.special = null;
        c.pos = try number(usize, a, 1);
        c.line.clearRetainingCapacity();
        try text(alloc, &c.line, try string(a, 2), 0);
        if (a[3] == .string) try text(alloc, &c.line, a[3].string, number(u32, a, 6) catch 0);
        try c.line.appendNTimes(alloc, .{}, indent);
        c.prefix = c.line.items.len;
        try chunks(alloc, &c.line, a[0]);
    }

    // Neovim counts bytes of content only, including combining marks.
    fn cellAt(c: *const Command, offset: usize) usize {
        var bytes: usize = 0;
        var col = c.prefix;
        for (c.line.items[c.prefix..]) |*cell| {
            if (cell.len != 0 and bytes >= offset) break;
            bytes += cell.len;
            col += 1;
        }
        return col;
    }

    // Cells scrolled off the left edge to keep the cursor in view.
    fn scrolled(c: *const Command, width: usize) usize {
        return (c.cellAt(c.pos) + 1) -| width;
    }

    fn draw(c: *const Command, dest: []Cell) u32 {
        const col = c.cellAt(c.pos);
        const start = c.scrolled(dest.len);
        const x = col - start;
        copy(dest, c.line.items[start..]);
        if (c.special) |special| {
            if (c.shift) {
                @memset(dest[x..], .{});
                copy(dest[x + 1 ..], c.line.items[col..]);
            }
            dest[x] = special;
        }
        return @intCast(x);
    }
};

const Messages = struct {
    const Message = struct { line: Line = .empty, id: ?u64 = null };
    lines: [max_lines]Message = @splat(.{}),
    len: usize = 0,

    fn deinit(m: *Messages, alloc: Allocator) void {
        for (&m.lines) |*msg| msg.line.deinit(alloc);
    }

    fn add(m: *Messages, alloc: Allocator, content: Value, id: ?u64, replace: bool, append: bool) !void {
        var index = m.len;
        if (id != null) for (m.lines[0..m.len], 0..) |msg, i| {
            if (msg.id == id) index = i;
        };
        if (index == m.len and (replace or append)) index -|= 1;
        if (index == max_lines) {
            std.mem.rotate(Message, &m.lines, 1);
            m.len -= 1;
            index -= 1;
        }
        const msg = &m.lines[index];
        if (!append or index == m.len) msg.line.clearRetainingCapacity();
        msg.id = id;
        try chunks(alloc, &msg.line, content);
        m.len = @max(m.len, index + 1);
    }

    // Rows borrow the message cells only while the overlay is composed.
    fn wrap(m: *const Messages, width: usize, rows: *[max_rows][]const Cell) usize {
        var count: usize = 0;
        for (m.lines[0..m.len]) |*msg| {
            var rest: []const Cell = msg.line.items;
            while (rest.len > 0) {
                var n: usize = 0;
                while (n < @min(rest.len, width) and !std.mem.eql(u8, rest[n].text(), "\n")) n += 1;
                if (n > 1 and n < rest.len and rest[n].len == 0) n -= 1;
                if (count == rows.len) return count;
                rows[count] = rest[0..n];
                count += 1;
                rest = rest[n..];
                if (rest.len > 0 and std.mem.eql(u8, rest[0].text(), "\n")) rest = rest[1..];
            }
        }
        return count;
    }
};

const Event = enum {
    cmdline_show,
    cmdline_pos,
    cmdline_special_char,
    cmdline_hide,
    cmdline_block_show,
    cmdline_block_append,
    cmdline_block_hide,
    msg_show,
    msg_clear,
    msg_showmode,
    msg_showcmd,
    msg_ruler,
    msg_history_show,
    tabline_update,
    option_set,
    hl_group_set,
    wildmenu_show,
    wildmenu_select,
    wildmenu_hide,
    flush,
};

pub const Chrome = struct {
    alloc: Allocator,
    top_rows: u32 = 0,
    bottom_rows: u32 = 1,
    tabs: Menu = .{},
    wild: Menu = .{},
    showtabline: u32 = 1,
    tab: u32 = 0,
    tab_sel: u32 = 0,
    tab_fill: u32 = 0,
    separator: u32 = 0,
    commands: [8]Command = @splat(.{}),
    saved: grid.Cursor = .{},
    block: Messages = .{},
    messages: Messages = .{},
    first_row: usize = 0,
    page_size: usize = 0,
    batch: bool = false,
    mode: Line = .empty,
    showcmd: Line = .empty,
    ruler: Line = .empty,

    pub fn init(alloc: Allocator) Chrome {
        return .{ .alloc = alloc };
    }

    pub fn deinit(c: *Chrome) void {
        c.tabs.deinit(c.alloc);
        c.wild.deinit(c.alloc);
        for (&c.commands) |*cmd| cmd.line.deinit(c.alloc);
        c.block.deinit(c.alloc);
        c.messages.deinit(c.alloc);
        c.mode.deinit(c.alloc);
        c.showcmd.deinit(c.alloc);
        c.ruler.deinit(c.alloc);
    }

    pub fn tabAt(c: *const Chrome, col: usize) ?u32 {
        if (c.top_rows != 0) for (c.tabs.items.items) |item| {
            if (col +| c.tabs.offset < item.end) return item.id;
        };
        return null;
    }

    fn command(c: *Chrome, a: Args, i: usize) !*Command {
        const level = try number(u32, a, i);
        if (level == 0 or level > c.commands.len) return invalid;
        return &c.commands[level - 1];
    }

    fn event(c: *Chrome, kind: Event, a: Args, indent_budget: *usize) !void {
        switch (kind) {
            .flush => c.batch = false,
            .cmdline_show => {
                const cmd = try c.command(a, 5);
                const indent = try number(u32, a, 4);
                if (indent > 4096 or indent > indent_budget.*) return error.RedrawLimit;
                indent_budget.* -= indent;
                // confirm() sends its question a flush before its input prompt.
                if (!c.batch and (try string(a, 2)).len != 0) c.messages.len = 0;
                try cmd.show(c.alloc, a, indent);
            },
            .cmdline_hide => {
                (try c.command(a, 0)).active = false;
                if (!c.batch) c.messages.len = 0;
            },
            .cmdline_pos => (try c.command(a, 1)).pos = try number(usize, a, 0),
            .cmdline_special_char => {
                const cmd = try c.command(a, 2);
                cmd.special = .{};
                cmd.special.?.set(try string(a, 0));
                cmd.shift = flag(a, 1);
            },
            .cmdline_block_show => {
                if (a.len == 0) return invalid;
                c.block.len = 0;
                for (try array(a[0])) |line| try c.block.add(c.alloc, line, null, false, false);
            },
            .cmdline_block_append => {
                if (a.len == 0) return invalid;
                try c.block.add(c.alloc, a[0], null, false, false);
            },
            .cmdline_block_hide => c.block.len = 0,
            .msg_show => {
                if (a.len < 2) return invalid;
                const append = flag(a, 4);
                if (!c.batch and !append) {
                    c.messages.len = 0;
                    c.first_row = 0;
                }
                if (std.mem.eql(u8, try string(a, 0), "empty")) return;
                const id: ?u64 = if (a.len <= 5) null else switch (a[5]) {
                    .integer => |n| std.math.cast(u64, n),
                    .string => |s| std.hash.Wyhash.hash(0, s) | (1 << 63),
                    else => null,
                };
                try c.messages.add(c.alloc, a[1], id, flag(a, 2), append);
                c.batch = true;
            },
            .msg_clear => c.messages.len = 0,
            .msg_history_show => {
                if (a.len == 0) return invalid;
                c.messages.len = 0;
                c.first_row = 0;
                for (try array(a[0])) |entry| {
                    const fields = try array(entry);
                    if (fields.len < 2) return invalid;
                    try c.messages.add(c.alloc, fields[1], null, false, flag(fields, 2));
                }
                c.batch = true;
            },
            .msg_showmode, .msg_showcmd, .msg_ruler => {
                if (a.len == 0) return invalid;
                const line = if (kind == .msg_showmode) &c.mode else if (kind == .msg_showcmd) &c.showcmd else &c.ruler;
                line.clearRetainingCapacity();
                try chunks(c.alloc, line, a[0]);
                if (!c.batch and kind != .msg_ruler and line.items.len != 0) c.messages.len = 0;
            },
            .tabline_update => {
                if (a.len < 2) return invalid;
                try c.tabs.show(c.alloc, try array(a[1]), try number(u32, a, 0));
            },
            .option_set => {
                if (std.mem.eql(u8, try string(a, 0), "showtabline")) c.showtabline = try number(u32, a, 1);
            },
            .hl_group_set => {
                const name = try string(a, 0);
                if (std.mem.eql(u8, name, "TabLine")) c.tab = try number(u32, a, 1);
                if (std.mem.eql(u8, name, "TabLineSel")) c.tab_sel = try number(u32, a, 1);
                if (std.mem.eql(u8, name, "TabLineFill")) c.tab_fill = try number(u32, a, 1);
                if (std.mem.eql(u8, name, "MsgSeparator")) c.separator = try number(u32, a, 1);
            },
            .wildmenu_show => {
                if (a.len == 0) return invalid;
                try c.wild.show(c.alloc, try array(a[0]), null);
            },
            .wildmenu_select => c.wild.selected = std.math.cast(u32, try number(i32, a, 0)),
            .wildmenu_hide => c.wild.items.clearRetainingCapacity(),
        }
    }

    pub fn apply(c: *Chrome, redraw: Value, model: *grid.Model, flush: bool) !void {
        var indent_budget: usize = 65536;
        for (try array(redraw)) |v| {
            const batch = try array(v);
            const kind = std.meta.stringToEnum(Event, try string(batch, 0)) orelse continue;
            for (batch[1..]) |args| try c.event(kind, try array(args), &indent_budget);
        }
        if (flush) try c.compose(model);
    }

    pub fn page(c: *Chrome, model: *grid.Model, delta: i32) !void {
        if (delta == 0) {
            c.messages.len = 0;
        } else if (delta < 0) {
            c.first_row -|= @abs(delta);
        } else c.first_row +|= @abs(delta);
        try c.compose(model);
    }

    // Neovim's own separator is part of the message grid, which it doesn't send
    // with external messages. Draw one so messages don't read as buffer text.
    fn separate(c: *const Chrome, model: *grid.Model, width: u32, top: u32) !void {
        if (top == 0) return model.hideOverlay(separator_id);
        const line = try model.overlay(separator_id, width, 1, @intCast(top - 1), 0);
        @memset(line.cells, .{ .hl = c.separator });
    }

    fn compose(c: *Chrome, model: *grid.Model) !void {
        const root = model.grid(1) orelse return;
        const w = root.cols;
        const h = root.rows;
        if (w == 0 or h == 0) return;
        const tabs_len = c.tabs.items.items.len;
        c.top_rows = @intFromBool(tabs_len != 0 and (c.showtabline == 2 or (c.showtabline == 1 and tabs_len > 1)));
        if (c.top_rows != 0) {
            const tabs = try model.overlay(tabs_id, w, 1, -1, 0);
            c.tabs.draw(tabs.cells, c.tab, c.tab_sel, c.tab_fill);
        } else model.hideOverlay(tabs_id);

        // An incsearch may move the real cursor while the command line is up.
        // Preserve that position, but let mode_change always own the cursor shape.
        const cursor = &model.cursor;
        if (cursor.grid != grid.cmdline_id) c.saved = cursor.*;
        var current: ?*const Command = null;
        for (&c.commands) |*cmd| {
            if (cmd.active) current = cmd;
        }
        const footer = try model.overlay(grid.cmdline_id, w, 1, @intCast(h), 0);
        var rows: [max_rows][]const Cell = undefined;
        var count = if (current != null and c.block.len != 0) c.block.wrap(w, &rows) else c.messages.wrap(w, &rows);
        c.page_size = 0;
        if (current) |cmd| {
            cursor.grid = grid.cmdline_id;
            cursor.row = 0;
            cursor.col = cmd.draw(footer.cells);
            model.popup.cmd_col = @intCast(cmd.cellAt(model.popup.col) -| cmd.scrolled(w));
        } else {
            cursor.grid = c.saved.grid;
            cursor.row = c.saved.row;
            cursor.col = c.saved.col;
            if (count > 1 and c.wild.items.items.len == 0) {
                const n: u32 = @intCast(@min(count, h));
                c.first_row = @min(c.first_row, count - n);
                c.page_size = n;
                var buf: [96]u8 = undefined;
                const hint = try std.fmt.bufPrint(&buf, "{d}-{d}/{d}  {s}Esc close", .{ c.first_row + 1, c.first_row + n, count, if (count > n) "PgUp/PgDn  " else "" });
                for (footer.cells[0..@min(w, hint.len)], 0..) |*cell, i| cell.set(hint[i..][0..1]);
                const detail = try model.overlay(detail_id, w, n, @intCast(h - n), 0);
                for (rows[c.first_row..][0..n], 0..) |row, i| copy(detail.cells[i * w ..][0..w], row);
                return c.separate(model, w, h - n);
            } else if (count != 0) {
                count -= 1;
                copy(footer.cells, rows[count]);
            } else {
                copy(footer.cells, c.mode.items);
                const right = w -| c.ruler.items.len;
                copy(footer.cells[right..], c.ruler.items);
                copy(footer.cells[right -| (c.showcmd.items.len + 1)..right], c.showcmd.items);
            }
        }
        if (c.wild.items.items.len != 0) {
            const menu = try model.overlay(detail_id, w, 1, @intCast(h - 1), 0);
            c.wild.draw(menu.cells, model.pmenu, model.pmenu_sel, model.pmenu);
            try c.separate(model, w, 0);
        } else if (count != 0) {
            const n: u32 = @intCast(@min(count, @max(1, h / 3)));
            const detail = try model.overlay(detail_id, w, n, @intCast(h - n), 0);
            for (rows[count - n .. count], 0..) |row, i| copy(detail.cells[i * w ..][0..w], row);
            try c.separate(model, w, h - n);
        } else {
            model.hideOverlay(detail_id);
            model.hideOverlay(separator_id);
        }
    }
};

const testing = std.testing;

fn feed(c: *Chrome, m: *grid.Model, data: []const u8) !void {
    const parsed = try std.json.parseFromSlice(Value, testing.allocator, data, .{ .allocate = .alloc_always });
    defer parsed.deinit();
    try c.apply(parsed.value, m, try m.apply(parsed.value));
}

test "cmdline tracks byte offsets across flushes, nested prompts and incsearch" {
    var m = grid.Model.init(testing.allocator);
    defer m.deinit();
    var c = Chrome.init(testing.allocator);
    defer c.deinit();
    try feed(&c, &m,
        \\[["grid_resize",[1,8,12]], ["grid_cursor_goto",[1,3,4]],
        \\ ["cmdline_show",[[[7,"界éx",0]],6,":","",0,1,-1]]]
    );
    try testing.expect(m.grid(grid.cmdline_id) == null);
    try feed(&c, &m, "[[\"flush\",[]]]");
    const footer = m.grid(grid.cmdline_id).?;
    try testing.expectEqual(12, footer.row);
    try testing.expectEqualStrings("界", footer.cell(0, 1).text());
    try testing.expectEqualStrings("", footer.cell(0, 2).text());
    try testing.expectEqualStrings("é", footer.cell(0, 3).text());
    try testing.expectEqual(7, footer.cell(0, 3).hl);
    try testing.expectEqual(grid.cmdline_id, m.cursor.grid);
    try testing.expectEqual(4, m.cursor.col);
    try feed(&c, &m,
        \\[["cmdline_pos",[3,1]], ["cmdline_special_char",["^",true,1]],
        \\ ["cmdline_show",[[],0,"=","",0,2,-1]], ["grid_cursor_goto",[1,7,6]], ["flush",[]]]
    );
    try testing.expectEqual(1, m.cursor.col);
    try feed(&c, &m, "[[\"cmdline_hide\",[2,true]], [\"flush\",[]]]");
    try testing.expectEqual(3, m.cursor.col);
    try testing.expectEqualStrings("^", m.grid(grid.cmdline_id).?.cell(0, 3).text());
    try feed(&c, &m, "[[\"cmdline_hide\",[1,false]], [\"flush\",[]]]");
    try testing.expect(m.cursor.grid == 1 and m.cursor.row == 7 and m.cursor.col == 6);
    try feed(&c, &m,
        \\[["msg_show",["confirm",[[21,"Save?"]],false,false,false,8]], ["flush",[]],
        \\ ["cmdline_show",[[[0,"",0]],0,"","[Y]es: ",0,1,10]], ["flush",[]]]
    );
    try testing.expectEqualStrings("S", m.grid(detail_id).?.cell(0, 0).text());
    try testing.expectEqual(7, m.cursor.col);
}

test "a command-line menu starts at the completed word, not at its byte offset" {
    var m = grid.Model.init(testing.allocator);
    defer m.deinit();
    var c = Chrome.init(testing.allocator);
    defer c.deinit();
    try feed(&c, &m,
        \\[["grid_resize",[1,40,5]], ["cmdline_show",[[[0,"e ééé src/",0]],13,":","",0,1,-1]],
        \\ ["popupmenu_show",[[["a.zig","","",""]],-1,0,13,-1]], ["flush",[]]]
    );
    try testing.expectEqual(11, m.popup.cmd_col);
    // The footer drops the start of a long command to show the cursor.
    try feed(&c, &m, "[[\"grid_resize\",[1,8,5]], [\"flush\",[]]]");
    try testing.expectEqual(7, m.popup.cmd_col);
}

test "long output pages from the first row to the last and closes locally" {
    var m = grid.Model.init(testing.allocator);
    defer m.deinit();
    var c = Chrome.init(testing.allocator);
    defer c.deinit();
    try feed(&c, &m,
        \\[["grid_resize",[1,40,5]], ["msg_show",["echo",[[0,"A\nB\nC\nD\nE\nF\nG\nH\nI\nJ\nK"]],false,false,false]], ["flush",[]]]
    );
    try testing.expectEqualStrings("A", m.grid(detail_id).?.cell(0, 0).text());
    try c.page(&m, 5);
    try testing.expectEqualStrings("F", m.grid(detail_id).?.cell(0, 0).text());
    try c.page(&m, 5);
    try testing.expectEqualStrings("K", m.grid(detail_id).?.cell(4, 0).text());
    try c.page(&m, -100);
    try testing.expectEqualStrings("A", m.grid(detail_id).?.cell(0, 0).text());
    try c.page(&m, 0);
    try testing.expect(!m.grid(detail_id).?.visible);
}

test "chrome reserves tabs and footer, displays messages and wildmenu" {
    var m = grid.Model.init(testing.allocator);
    defer m.deinit();
    var c = Chrome.init(testing.allocator);
    defer c.deinit();
    try feed(&c, &m,
        \\[["grid_resize",[1,10,9]], ["hl_group_set",["TabLineSel",42],["PmenuSel",36],["MsgSeparator",5]],
        \\ ["tabline_update",[2,[{"tab":1,"name":"aa"},{"tab":2,"name":"界"}]]],
        \\ ["msg_show",["echo",[[0,"A"]],false,false,false,1], ["echo",[[0,"B"]],false,false,false,2],
        \\ ["echo",[[7,"C"]],false,false,false,2], ["echo",[[8,"D"]],false,false,true,3]], ["flush",[]]]
    );
    try testing.expectEqual(1, c.top_rows);
    try testing.expectEqual(-1, m.grid(tabs_id).?.row);
    try testing.expectEqual(42, m.grid(tabs_id).?.cell(0, 5).hl);
    try testing.expectEqual(2, c.tabAt(6).?);
    try testing.expectEqual(null, c.tabAt(9));
    try testing.expectEqualStrings("A", m.grid(detail_id).?.cell(0, 0).text());
    try testing.expectEqualStrings("C", m.grid(detail_id).?.cell(1, 0).text());
    try testing.expectEqualStrings("D", m.grid(detail_id).?.cell(1, 1).text());
    try testing.expect(m.grid(separator_id).?.row == 6 and m.grid(separator_id).?.cell(0, 9).hl == 5);
    try feed(&c, &m,
        \\[["tabline_update",[1,[{"tab":1,"name":"aa"}]]], ["msg_clear",[]],
        \\ ["msg_showmode",[[[9,"INS"]]]], ["wildmenu_show",[["a","b"]]], ["wildmenu_select",[1]], ["flush",[]]]
    );
    try testing.expectEqual(0, c.top_rows);
    try testing.expect(!m.grid(tabs_id).?.visible);
    try testing.expectEqual(9, m.grid(grid.cmdline_id).?.cell(0, 0).hl);
    try testing.expectEqual(36, m.grid(detail_id).?.cell(0, 4).hl);
    try testing.expect(!m.grid(separator_id).?.visible);
    try feed(&c, &m, "[[\"wildmenu_hide\",[]], [\"flush\",[]]]");
    try testing.expect(!m.grid(detail_id).?.visible);
    try testing.expectError(error.InvalidRedraw, feed(&c, &m, "[[\"cmdline_pos\",[1,0]]]"));
    try testing.expectError(error.RedrawLimit, feed(&c, &m,
        \\[["cmdline_show",[[],0,":","",999999,1,-1]]]
    ));
}
