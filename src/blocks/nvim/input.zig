//! Grid-relative pointer input and project file drops. Keyboard input stays on the PTY.
const std = @import("std");
const gtk = @import("gtk");
const glib = @import("glib");
const gio = @import("gio");
const control = @import("../../rex/control.zig");
const Server = @import("../../rex/server.zig").Server;
const keys = @import("../../terminal/keys.zig");
const termview = @import("../../terminal/termview.zig");
const Editor = @import("block.zig").Editor;
const scrolling = @import("scroll.zig");
const grid = @import("grid.zig");
const Hit = @import("renderer.zig").Hit;
const settings = @import("../../settings/settings.zig");
const gpa = std.heap.c_allocator;

// With 'mouse' off, select displayed cells in one window without moving Nvim's cursor.
pub const Selection = struct {
    id: u32,
    cols: usize,
    rows: usize,
    anchor: usize,
    tip: usize,
    cursor: grid.Cursor,
    mode: u32,
    dragging: bool = true,

    fn start(model: *const grid.Model, hit: Hit) ?Selection {
        const g = model.grid(@intCast(hit.grid)) orelse return null;
        if (hit.row >= g.rows or hit.col >= g.cols) return null;
        const index = hit.row * g.cols + hit.col;
        return .{ .id = g.id, .cols = g.cols, .rows = g.rows, .anchor = index, .tip = index, .cursor = model.cursor, .mode = model.mode };
    }

    pub fn valid(s: Selection, model: *const grid.Model) bool {
        const g = model.grid(s.id) orelse return false;
        return !model.mouse_on and g.visible and g.cols == s.cols and g.rows == s.rows and
            g.scroll_rows == 0 and s.mode == model.mode and std.meta.eql(s.cursor, model.cursor);
    }

    fn extend(s: *Selection, hit: Hit) void {
        if (hit.grid == s.id and hit.row < s.rows and hit.col < s.cols) s.tip = hit.row * s.cols + hit.col;
    }

    pub fn span(s: Selection, g: *const grid.Grid, row: usize) ?[2]usize {
        if (s.anchor == s.tip or g.id != s.id or g.cols != s.cols or g.rows != s.rows) return null;
        const base = row * s.cols;
        var left = @min(s.anchor, s.tip) -| base;
        var right = @min(s.cols, (@max(s.anchor, s.tip) + 1) -| base);
        if (left >= right) return null;
        // The second cell of a wide glyph contains no text.
        if (left > 0 and g.cells[base + left].len == 0) left -= 1;
        if (right < s.cols and g.cells[base + right].len == 0) right += 1;
        return .{ left, right };
    }

    fn text(s: Selection, g: *const grid.Grid, out: *std.ArrayList(u8)) !void {
        for (0..g.rows) |row| {
            const left, const right = s.span(g, row) orelse continue;
            if (row != @min(s.anchor, s.tip) / s.cols) try out.append(gpa, '\n');
            for (g.cells[row * s.cols ..][left..right]) |*cell| try out.appendSlice(gpa, cell.text());
            if (right == s.cols) out.shrinkRetainingCapacity(std.mem.trimEnd(u8, out.items, " ").len);
        }
    }
};

pub fn copyLocal(e: *Editor, primary: bool) bool {
    const s = e.paint.selection orelse return false;
    const g = e.model.grid(s.id) orelse return false;
    var text: std.ArrayList(u8) = .empty;
    defer text.deinit(gpa);
    s.text(g, &text) catch return false;
    if (text.items.len == 0) return false;
    text.append(gpa, 0) catch return false;
    if (primary) e.root.getPrimaryClipboard().setText(@ptrCast(text.items.ptr));
    if (!primary or settings.current.copy_on_select) {
        Server.clipboardChanged();
        e.root.getClipboard().setText(@ptrCast(text.items.ptr));
    }
    return true;
}

// The host rejects a whole poll beyond these. scripts/rex_blocks/nvim/ui.py has the same numbers.
pub const max_cols = 1000;
pub const max_rows = 500;
pub const max_cells = 200_000;

pub const Event = struct {
    button: []const u8 = "",
    action: []const u8 = "",
    mods: u4 = 0,
    grid: usize = 0,
    row: usize = 0,
    col: usize = 0,
    popup: ?usize = null,
    tab: ?u32 = null,
    // Local only: PTY keys and pastes to send once the host accepts this event.
    inputs_after: usize = 0,

    pub fn jsonStringify(ev: Event, jw: anytype) !void {
        if (ev.tab) |id| return jw.write(.{ "tab", id });
        if (ev.popup) |i| return jw.write(.{ "popup", i });
        const names = [_][]const u8{ "", "S", "C", "SC", "A", "SA", "CA", "SCA", "D", "SD", "CD", "SCD", "AD", "SAD", "CAD", "SCAD" };
        // A grid can be larger than any view, such as ui2's 10,000-column scratch floats.
        return jw.write(.{ "mouse", ev.button, ev.action, names[ev.mods], ev.grid, @min(ev.row, max_rows - 1), @min(ev.col, max_cols - 1) });
    }
};

// Keys and pastes typed after a click wait here until the host has written that click to
// Neovim: that order is exact. The click then reaches Neovim by RPC and the keys through the
// PTY, so a busy Neovim can still handle them in another order: that part is best effort.
// Keep the submitted prefix until its reply. A key can arrive both while a
// click waits for the next poll and while that poll is on its way to Rex.
pub const Queue = struct {
    events: [64]Event = undefined,
    count: usize = 0,
    sent: usize = 0,
    held: std.ArrayList(Input) = .empty,
    generation: u64 = 0,
    delivered: usize = 0,

    const Input = union(enum) {
        key: keys.Key,
        paste: ?[]u8,

        fn deinit(item: Input) void {
            if (item == .paste) if (item.paste) |text| gpa.free(text);
        }
    };

    pub fn reset(q: *Queue) void {
        for (q.held.items) |item| item.deinit();
        q.held.clearAndFree(gpa);
        q.generation +%= 1;
        q.delivered = 0;
        q.count = 0;
        q.sent = 0;
    }

    fn push(q: *Queue, ev: Event) void {
        // Coalesce only unsent samples with no intervening key. Reserve a release.
        if (q.count > q.sent) {
            const last = q.events[q.count - 1];
            const drag = std.mem.eql(u8, ev.action, "drag") and std.mem.eql(u8, last.action, "drag");
            const move = std.mem.eql(u8, ev.button, "move") and std.mem.eql(u8, last.button, "move");
            if (last.inputs_after == 0 and (drag or move)) q.count -= 1;
        }
        if (q.count >= q.events.len - @as(usize, @intFromBool(!std.mem.eql(u8, ev.action, "release")))) return;
        q.events[q.count] = ev;
        q.count += 1;
    }

    fn stage(q: *Queue, item: Input) !bool {
        // Hover changes no insertion point. Ignore trailing moves unless they
        // already went out in the same batch as the click we need to wait for.
        var n = q.count;
        while (n != 0 and std.mem.eql(u8, q.events[n - 1].button, "move")) n -= 1;
        if (n == 0) return false;
        try q.held.append(gpa, item);
        q.events[@max(n, q.sent) - 1].inputs_after += 1;
        return true;
    }

    pub fn hold(q: *Queue, key: keys.Key) !bool {
        return q.stage(.{ .key = key });
    }

    pub const Paste = struct { generation: u64, index: usize };

    // Reserve the paste's place between keys before GTK reads the clipboard.
    // An unanswered read never holds up typing once the click is confirmed.
    pub fn reservePaste(q: *Queue) !?Paste {
        if (!try q.stage(.{ .paste = null })) return null;
        return .{ .generation = q.generation, .index = q.delivered + q.held.items.len - 1 };
    }

    pub fn completePaste(q: *Queue, p: Paste, text: []const u8) !bool {
        if (p.generation != q.generation) return true; // The view reset, discard this paste too.
        if (p.index < q.delivered) return false; // The click already arrived. Paste normally.
        q.held.items[p.index - q.delivered].paste = try gpa.dupe(u8, text);
        return true;
    }

    pub fn batch(q: *Queue) []const Event {
        // A batch split at a paste was already accepted. Don't replay it.
        if (q.sent != 0) return &.{};
        // nvim_input_mouse shares one position across pending events. Let Neovim
        // process a press before a fast drag overwrites its anchor.
        for (q.events[0..q.count]) |ev| {
            const first = q.events[0];
            if (ev.grid != first.grid or ev.row != first.row or ev.col != first.col) break;
            q.sent += 1;
            if (ev.inputs_after != 0) break;
        }
        return q.events[0..q.sent];
    }

    pub fn ready(q: *Queue) []const Input {
        if (q.sent == 0) return &.{};
        const items = q.held.items[0..q.events[q.sent - 1].inputs_after];
        // Nvim can process ordinary keys before a bracketed paste from the
        // same PTY read. Give the paste a poll before sending more keys.
        for (items, 0..) |item, i| if (item == .paste and item.paste != null) return items[0 .. i + 1];
        return items;
    }

    pub fn finish(q: *Queue) void {
        if (q.sent == 0) return;
        const items = q.ready();
        for (items) |item| item.deinit();
        q.delivered += items.len;
        if (items.len != 0) q.held.replaceRangeAssumeCapacity(0, items.len, &.{});
        q.events[q.sent - 1].inputs_after -= items.len;
        if (q.events[q.sent - 1].inputs_after != 0) return;
        std.mem.copyForwards(Event, &q.events, q.events[q.sent..q.count]);
        q.count -= q.sent;
        q.sent = 0;
    }
};

test "a click far into an oversized grid stays within what the host accepts" {
    const text = try std.json.Stringify.valueAlloc(std.testing.allocator, Event{ .button = "left", .action = "press", .grid = 7, .row = 4000, .col = 9999 }, .{});
    defer std.testing.allocator.free(text);
    try std.testing.expectEqualStrings("[\"mouse\",\"left\",\"press\",\"\",7,499,999]", text);
}

test "hover never delays typing, even when it follows a click" {
    var q: Queue = .{};
    defer q.reset();
    const x = keys.forChar('x', 0);
    q.push(.{ .button = "move" });
    try std.testing.expect(!try q.hold(x));
    _ = q.batch();
    try std.testing.expect(!try q.hold(x));
    q.finish();
    q.push(.{ .action = "press" });
    q.push(.{ .button = "move", .row = 1 });
    try std.testing.expect(try q.hold(x));
    try std.testing.expect(q.batch().len == 1 and q.ready().len == 1);
    q.finish();
    try std.testing.expect(!try q.hold(x));
}

test "clipboard text follows the click and retains its place between keys" {
    var q: Queue = .{};
    defer q.reset();
    try std.testing.expect(try q.reservePaste() == null);
    q.push(.{ .action = "press" });
    try std.testing.expect(try q.hold(keys.forChar('a', 0)));
    const p = (try q.reservePaste()).?;
    try std.testing.expect(try q.hold(keys.forChar('b', 0)));
    _ = q.batch();
    try std.testing.expect(try q.completePaste(p, "hi"));
    try std.testing.expectEqualStrings("a", q.ready()[0].key.text());
    try std.testing.expectEqualStrings("hi", q.ready()[1].paste.?);
    try std.testing.expect(q.ready().len == 2);
    q.finish();
    try std.testing.expect(q.batch().len == 0);
    try std.testing.expectEqualStrings("b", q.ready()[0].key.text());
    q.finish();
    q.push(.{ .action = "press" });
    const slow = (try q.reservePaste()).?;
    _ = q.batch();
    q.finish();
    try std.testing.expect(!try q.completePaste(slow, "late"));
    q.reset();
    try std.testing.expect(try q.completePaste(slow, "stale"));
}

test "only keys following a confirmed pointer batch reach the PTY" {
    var q: Queue = .{};
    defer q.reset();
    const x = keys.forChar('x', 0);
    var up = x;
    up.action = .release;
    try std.testing.expect(q.batch().len == 0);
    try std.testing.expect(!try q.hold(x)); // An ordinary redraw doesn't block typing.
    q.push(.{ .action = "press" });
    q.push(.{ .action = "drag", .row = 1 });
    try std.testing.expect(try q.hold(x));
    try std.testing.expect(q.ready().len == 0);
    q.finish();
    try std.testing.expect(q.batch().len == 1);
    try std.testing.expect(q.ready().len == 0); // Only the press was sent.
    q.finish();
    q.push(.{ .action = "drag", .row = 1 });
    try std.testing.expect(q.batch().len == 1); // Don't merge across the key.
    try std.testing.expect(try q.hold(up));
    try std.testing.expect(q.ready().len == 1 and q.ready()[0].key.action == .press);
    q.finish();
    try std.testing.expect(q.batch().len == 1);
    try std.testing.expect(try q.hold(x)); // The last drag is already in flight.
    try std.testing.expect(q.ready().len == 2 and q.ready()[0].key.action == .release and q.ready()[1].key.action == .press);
    q.reset(); // A failed poll must not replay keys after reconnect.
    try std.testing.expect(q.ready().len == 0 and !try q.hold(x));
}

pub fn typing(e: *Editor) void {
    if (!e.model.mousehide or !e.visible() or e.button != null or e.root.getCursor() != null) return;
    if (e.paint.selection) |s| if (s.dragging) return;
    e.root.setCursorFromName("none");
}

pub fn attach(e: *Editor) void {
    const root = e.root;
    e.term.acceptDrops(root);
    const click = gtk.GestureClick.new();
    click.as(gtk.GestureSingle).setButton(0);
    _ = gtk.GestureClick.signals.pressed.connect(click, *Editor, &press, e, .{});
    _ = gtk.GestureClick.signals.released.connect(click, *Editor, &release, e, .{});
    root.addController(click.as(gtk.EventController));
    const motion = gtk.EventControllerMotion.new();
    _ = gtk.EventControllerMotion.signals.enter.connect(motion, *Editor, &onEnter, e, .{});
    _ = gtk.EventControllerMotion.signals.motion.connect(motion, *Editor, &onMotion, e, .{});
    root.addController(motion.as(gtk.EventController));
}

// Use the host's cwd-confined open method. A filename is never editor input.
pub fn openDropped(e: *Editor, files: []const *gio.File) bool {
    const tv = e.term;
    const c = tv.server.control orelse return false;
    var paths: [16][*:0]u8 = undefined;
    if (files.len > paths.len) {
        tv.server.notifyMessage("Drop up to 16 files at a time");
        return false;
    }
    var count: usize = 0;
    defer for (paths[0..count]) |path| glib.free(path);
    for (files) |file| {
        if (file.isNative() == 0) return false;
        const path = file.getPath() orelse return false;
        paths[count] = path;
        count += 1;
        if (!std.unicode.utf8ValidateSlice(std.mem.span(path))) return false;
    }
    for (paths[0..count]) |path| {
        c.call("block.method", .{ .session_id = tv.session_id, .block_id = tv.block_id, .method = "open", .args = .{ .path = std.mem.span(path) } }, control.Callback.of(Server, tv.server, opened));
    }
    e.wake();
    return true;
}

fn opened(server: *Server, result: control.Result) void {
    if (result == .err) server.notifyMessage(result.err.message);
}

pub fn enqueue(e: *Editor, ev: Event) void {
    if (e.life != .live or !e.visible() or e.seq == 0 or e.replacement != null) return;
    e.queue.push(ev);
    e.wake();
}

fn mouse(e: *Editor, ctl: *gtk.EventController, button: []const u8, action: []const u8) void {
    const hit = e.paint.hit(e.x, e.y);
    if (std.mem.eql(u8, button, "move")) {
        if (hit.popup != null or hit.chrome or (e.chrome.top_rows != 0 and e.y - e.paint.pad_y < e.paint.cell_h)) {
            e.hover = null;
            return;
        }
        if (e.hover) |previous| if (std.meta.eql(previous, hit)) return;
        e.hover = hit;
    } else e.hover = null;
    const state: u32 = @bitCast(ctl.getCurrentEventState());
    var mods = keys.modsFromGdk(state);
    // X11 pointer events can carry only Mod4 for Super.
    if (@import("builtin").os.tag == .linux and state & (1 << 6) != 0) mods |= keys.super;
    enqueue(e, .{ .button = button, .action = action, .mods = mods, .grid = hit.grid, .row = hit.row, .col = hit.col });
}

// Neovim marks a hyperlink with a highlight. Ctrl+click opens it, as in the terminal.
fn linkAt(e: *Editor, click: *gtk.GestureClick, hit: Hit) ?[:0]const u8 {
    const mods = keys.modsFromGdk(@bitCast(click.as(gtk.EventController).getCurrentEventState()));
    if (mods & keys.ctrl == 0 or hit.popup != null or hit.chrome) return null;
    if (click.as(gtk.GestureSingle).getCurrentButton() != 1) return null;
    const g = e.model.grid(@intCast(hit.grid)) orelse return null;
    if (hit.row >= g.rows or hit.col >= g.cols) return null;
    return e.model.url(g.cells[hit.row * g.cols + hit.col].hl);
}

fn press(click: *gtk.GestureClick, _: c_int, x: f64, y: f64, e: *Editor) callconv(.c) void {
    if (e.life != .live) return;
    scrolling.stopCoast(e);
    e.root.setCursor(null);
    _ = e.term.widget().grabFocus();
    if (!e.term.active_pane) if (e.term.on_focus) |f| f.f(f.ctx, e.term.block_id);
    e.x = x;
    e.y = y;
    if (e.seq == 0 or e.replacement != null) return;
    if (e.paint.selection != null) {
        e.paint.selection = null;
        e.root.queueDraw();
    }
    if (e.chrome.top_rows != 0 and y - e.paint.pad_y < e.paint.cell_h) {
        if (e.chrome.tabAt(@intFromFloat(@max(0, x - e.paint.pad_x) / e.paint.cell_w))) |id| enqueue(e, .{ .tab = id });
        return;
    }
    const hit = e.paint.hit(x, y);
    if (hit.popup) |index| return enqueue(e, .{ .popup = index });
    // The release opens a link, so Neovim never hears of the click.
    if (hit.chrome or linkAt(e, click, hit) != null) return;
    const button = click.as(gtk.GestureSingle).getCurrentButton();
    if (!e.model.mouse_on) {
        if (button == 1) e.paint.selection = Selection.start(&e.model, hit);
        return;
    }
    e.button = switch (button) {
        1 => "left",
        2 => "middle",
        3 => "right",
        8 => "x1",
        9 => "x2",
        else => return,
    };
    mouse(e, click.as(gtk.EventController), e.button.?, "press");
}

fn release(click: *gtk.GestureClick, _: c_int, x: f64, y: f64, e: *Editor) callconv(.c) void {
    e.x = x;
    e.y = y;
    if (e.paint.selection) |*s| {
        s.extend(e.paint.hit(x, y));
        s.dragging = false;
        if (!copyLocal(e, true)) e.paint.selection = null;
        e.root.queueDraw();
        return;
    }
    const button = e.button orelse {
        const url = linkAt(e, click, e.paint.hit(x, y)) orelse return;
        const col = @max(0, x - termview.pad_x) / e.term.cell_w;
        const row = @max(0, y - termview.pad_y) / e.term.cell_h;
        return e.term.previewLink(url, .{ @intFromFloat(@min(col, 9999)), @intFromFloat(@min(row, 9999)) });
    };
    mouse(e, click.as(gtk.EventController), button, "release");
    e.button = null;
}

// A tab switch or a new layout can put this view under a pointer that never moves.
fn onEnter(_: *gtk.EventControllerMotion, x: f64, y: f64, e: *Editor) callconv(.c) void {
    e.x = x;
    e.y = y;
}

fn onMotion(ctl: *gtk.EventControllerMotion, x: f64, y: f64, e: *Editor) callconv(.c) void {
    // GTK can synthesize motion after a redraw even if the pointer didn't move.
    if (e.x == x and e.y == y) return;
    e.root.setCursor(null);
    e.x = x;
    e.y = y;
    if (e.paint.selection) |*s| {
        if (!s.dragging) return;
        s.extend(e.paint.hit(x, y));
        e.root.queueDraw();
    } else if (e.button) |button| {
        mouse(e, ctl.as(gtk.EventController), button, "drag");
    } else if (e.model.mouse_on and e.model.mousemoveevent) {
        mouse(e, ctl.as(gtk.EventController), "move", "");
    } else e.hover = null;
}

test "mouse-off selection stays in one grid and copies wide text in reading order" {
    var model = grid.Model.init(std.testing.allocator);
    defer model.deinit();
    const g = try model.overlay(grid.cmdline_id, 5, 2, 0, 0);
    for ([_][]const u8{ "界", "", "a" }, g.cells[0..3]) |glyph, *cell| cell.set(glyph);
    for ([_][]const u8{ "b", "c" }, g.cells[g.cols..][0..2]) |glyph, *cell| cell.set(glyph);
    var s = Selection.start(&model, .{ .grid = g.id, .row = 1, .col = 0 }).?;
    s.extend(.{ .grid = 1 });
    try std.testing.expect(s.span(g, 1) == null);
    s.extend(.{ .grid = g.id, .col = 1 });
    var text: std.ArrayList(u8) = .empty;
    defer text.deinit(gpa);
    try s.text(g, &text);
    try std.testing.expectEqualStrings("界a\nb", text.items);
    try std.testing.expect(s.valid(&model));
    model.mouse_on = true;
    try std.testing.expect(!s.valid(&model));
}
