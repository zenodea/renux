//! Reading cursor for rendered Markdown. The gutter owns one non-interactive
//! glyph-sized overlay. Its position and the desired column belong to the
//! content tree, not the document or the window; never retain a Pango layout.
const std = @import("std");
const gtk = @import("gtk");
const glib = @import("glib");
const adw = @import("adw");
const gdk = @import("gdk");
const gobject = @import("gobject");
const pango = @import("pango");
const cairo = @import("cairo");
const pangocairo = @import("pangocairo");
const passages = @import("passages.zig");
const settings = @import("../../settings/settings.zig");
const termview = @import("../../terminal/termview.zig");
const draw = @import("../../util/draw.zig");
const SoftEnd = @import("../shared/soft.zig").SoftEnd;
const pane_cursor = @import("../rip/cursor.zig");
const gpa = std.heap.c_allocator;
const name = "md-reading-caret";

const State = struct {
    enabled: bool = false,
    label: gobject.WeakRef = undefined,
    byte: c_int = 0,
    goal: ?f64 = null,
    last_motion: i64 = 0,
    /// The rip pane this belongs to, where the cursor is the terminal's.
    term: ?*termview.TermView = null,
    selecting: bool = false,

    /// `w` and `h`: the glyph's size, at the start of the caret's own area.
    fn paneCursor(self: *const State, w: f64, h: f64) ?termview.PaneCursor {
        return .resolve(self.term orelse return null, if (self.selecting) pane_cursor.hollow else pane_cursor.block, 0, 0, w, h);
    }

    fn get(root: *gtk.Widget) ?*State {
        return @ptrCast(@alignCast(root.as(gobject.Object).getData(name)));
    }

    fn free(data: ?*anyopaque) callconv(.c) void {
        const self: *State = @ptrCast(@alignCast(data.?));
        self.label.clear();
        gpa.destroy(self);
    }

    fn set(self: *State, box: Box) void {
        self.label.set(box.label.as(gobject.Object));
        self.byte = box.byte;
    }

    fn boxAt(self: *State, root: *gtk.Widget) ?Box {
        const obj = self.label.get() orelse return null;
        defer obj.unref();
        const label = gobject.ext.cast(gtk.Label, obj) orelse return null;
        const w = passages.Figure.around(label) orelse label.as(gtk.Widget);
        if (w.isAncestor(root) == 0 or w.getMapped() == 0) return null;
        return Box.at(root, label, self.byte);
    }
};

fn pixels(i: c_int) f64 {
    return @as(f64, @floatFromInt(i)) / pango.SCALE;
}

/// Borrowed until the next layout. Geometry in content coordinates, byte
/// offset in the GtkLabel's displayed UTF-8 (never markup or source text).
pub const Box = struct {
    label: *gtk.Label,
    byte: c_int,
    line: c_int,
    x: f64,
    y: f64,
    width: f64,
    height: f64,
    /// A figure as a whole, which has no letter to be at.
    figure: bool = false,

    pub fn at(root: *gtk.Widget, label: *gtk.Label, byte: c_int) ?Box {
        if (label.as(gtk.Widget).getMapped() == 0) if (passages.Figure.around(label)) |figure| {
            const w = figure.getFirstChild() orelse return null;
            var x: f64 = 0;
            var y: f64 = 0;
            if (w.translateCoordinates(root, 0, 0, &x, &y) == 0) return null;
            return .{ .label = label, .byte = 0, .line = 0, .x = x, .y = y, .width = @floatFromInt(w.getWidth()), .height = @floatFromInt(w.getHeight()), .figure = true };
        };
        const layout = label.getLayout();
        var r: pango.Rectangle = undefined;
        layout.indexToPos(byte, &r);
        var line: c_int = 0;
        layout.indexToLineX(byte, 0, &line, null);
        var ox: c_int = 0;
        var oy: c_int = 0;
        label.getLayoutOffsets(&ox, &oy);
        var x: f64 = 0;
        var y: f64 = 0;
        if (label.as(gtk.Widget).translateCoordinates(root, @floatFromInt(ox), @floatFromInt(oy), &x, &y) == 0) return null;
        return .{
            .label = label,
            .byte = byte,
            .line = line,
            .x = x + pixels(@min(r.f_x, r.f_x + r.f_width)),
            .y = y + pixels(r.f_y),
            .width = if (r.f_width != 0) @abs(pixels(r.f_width)) else @max(2, pixels(r.f_height) * 0.35),
            .height = pixels(r.f_height),
        };
    }

    /// Where the passage begins on the page: a drawing goes before its caption.
    pub fn top(box: Box, root: *gtk.Widget) f64 {
        var y: f64 = 0;
        const figure = passages.Figure.around(box.label) orelse return box.y;
        return if (figure.translateCoordinates(root, 0, 0, null, &y) != 0) @min(y, box.y) else box.y;
    }

    fn onLine(root: *gtk.Widget, label: *gtk.Label, line: c_int, goal: ?f64) ?Box {
        const row = label.getLayout().getLineReadonly(line) orelse return null;
        const first = at(root, label, row.getStartIndex()) orelse return null;
        if (goal == null or row.getLength() == 0) return first;
        var index: c_int = 0;
        var trailing: c_int = 0;
        _ = passages.layoutIndex(root, label, goal.?, first.y + first.height / 2, &index, &trailing);
        return at(root, label, index);
    }

    fn visible(box: Box, root: *gtk.Widget, viewport: *gtk.Widget) bool {
        var x: f64 = 0;
        var y: f64 = 0;
        if (root.translateCoordinates(viewport, box.x, box.y, &x, &y) == 0) return false;
        return y + box.height > 0 and y < @as(f64, @floatFromInt(viewport.getHeight()));
    }
};

fn firstVisible(root: *gtk.Widget, vp: *gtk.Widget) ?Box {
    var page: passages.Page = .{};
    defer page.arena.deinit();
    page.collect(root, null) catch return null;
    var partial: ?Box = null;
    for (page.items.items) |p| {
        const w = p.label.as(gtk.Widget);
        var x: f64 = 0;
        var y: f64 = 0;
        if (w.getMapped() == 0 or w.translateCoordinates(vp, 0, 0, &x, &y) == 0) continue;
        if (y >= @as(f64, @floatFromInt(vp.getHeight()))) break;
        if (y + @as(f64, @floatFromInt(w.getHeight())) <= 0) continue;
        var line: c_int = 0;
        if (y < 0) {
            var index: c_int = 0;
            var trailing: c_int = 0;
            _ = passages.layoutIndex(vp, p.label, x, 0, &index, &trailing);
            p.label.getLayout().indexToLineX(index, 0, &line, null);
        }
        const box = Box.onLine(root, p.label, line, null) orelse continue;
        if (!box.visible(root, vp)) continue;
        if (root.translateCoordinates(vp, box.x, box.y, &x, &y) == 0 or y >= 0) return box;
        partial = box;
        const next = Box.onLine(root, p.label, line + 1, null) orelse continue;
        if (next.visible(root, vp)) return next;
    }
    return partial;
}

pub fn current(root: *gtk.Widget) ?Box {
    const s = State.get(root) orelse return null;
    const vp = root.getAncestor(gtk.Viewport.getGObjectType()) orelse return null;
    // Auto-repeat can outrun a smooth edge scroll for a few frames.
    if (s.boxAt(root)) |box| if (glib.getMonotonicTime() - s.last_motion < 200_000 or box.visible(root, vp)) return box;
    const first = firstVisible(root, vp) orelse return null;
    s.goal = null;
    s.set(first);
    return first;
}

fn vertical(root: *gtk.Widget, from: Box, up: bool, count: u16, goal: f64, half_height: ?f64) ?Box {
    var page: passages.Page = .{};
    defer page.arena.deinit();
    page.collect(root, null) catch return null;
    const items = page.items.items;
    var i: usize = 0;
    while (i < items.len and items[i].label != from.label) i += 1;
    if (i == items.len) return null;
    var line = from.line;
    const dir: c_int = if (up) -1 else 1;
    var previous = from;
    for (0..count) |step| {
        if (half_height) |pixels_to_move| {
            const here = Box.onLine(root, items[i].label, line, goal) orelse break;
            const travelled = @abs(here.y - from.y);
            if (travelled >= pixels_to_move and step > 0) {
                // Variable line heights and paragraph gaps make a fixed line
                // count inaccurate. Stop at the closest actual line.
                if (step > 1 and travelled - pixels_to_move > pixels_to_move - @abs(previous.y - from.y)) return previous;
                return here;
            }
            previous = here;
        }
        const next = line + dir;
        if (next >= 0 and next < items[i].label.getLayout().getLineCount()) {
            line = next;
            continue;
        }
        if (if (up) i == 0 else i + 1 == items.len) break;
        const next_item = adjacent: {
            // Table cells share a screen row. Stay in the same visual column
            // rather than taking a vertical step through every sibling cell.
            var best: ?usize = null;
            var distance = std.math.inf(f64);
            const here = Box.onLine(root, items[i].label, line, null) orelse break;
            var j = i;
            while (if (up) j > 0 else j + 1 < items.len) {
                j = if (up) j - 1 else j + 1;
                const label = items[j].label;
                const cell = label.as(gtk.Widget).hasCssClass("md-cell") != 0;
                if (!cell) break :adjacent best orelse j;
                const candidate = Box.onLine(root, label, 0, null) orelse continue;
                if (if (up) candidate.y >= here.y else candidate.y <= here.y) continue;
                if (best) |b| {
                    const row = Box.onLine(root, items[b].label, 0, null) orelse break;
                    if (@abs(candidate.y - row.y) > 1) break;
                }
                const dx = @abs(candidate.x - goal);
                if (dx < distance) {
                    best = j;
                    distance = dx;
                }
            }
            break :adjacent best orelse break;
        };
        i = next_item;
        line = if (up) items[i].label.getLayout().getLineCount() - 1 else 0;
    }
    return Box.onLine(root, items[i].label, line, goal);
}

/// Hit-test just past the displayed cluster. Pango handles variable advances,
/// ligatures, combining marks and bidi; never stop inside a grapheme.
fn horizontal(root: *gtk.Widget, from: Box, left: bool, count: u16) Box {
    var box = from;
    for (0..count) |_| {
        var index: c_int = 0;
        var trailing: c_int = 0;
        const x = if (left) box.x - 0.25 else box.x + box.width + 0.25;
        if (!passages.layoutIndex(root, box.label, x, box.y + box.height / 2, &index, &trailing)) break;
        if (index == box.byte) break;
        box = Box.at(root, box.label, index) orelse break;
    }
    return box;
}

// Pango's cursor stops are indexed by character, but layout positions and
// selections use UTF-8 bytes. Walk both together, including for long counts.
const Glyph = struct {
    text: [*:0]const u8,
    attrs: []const pango.LogAttr,
    char: usize,
    byte: usize,

    fn at(label: *gtk.Label, byte: usize) Glyph {
        const text = label.getText();
        var n: c_int = 0;
        const attrs = label.getLayout().getLogAttrsReadonly(&n);
        return .{
            .text = text,
            .attrs = attrs[0..@intCast(n)],
            .char = @intCast(glib.utf8PointerToOffset(text, text + byte)),
            .byte = byte,
        };
    }

    fn step(g: Glyph, back: bool) ?Glyph {
        var next = g;
        // Pango's final attribute is the caret after the text, not a glyph.
        const end = g.attrs.len - 1;
        while (true) {
            if (if (back) next.char == 0 else next.char + 1 >= end) return null;
            next.char = if (back) next.char - 1 else next.char + 1;
            if (g.attrs[next.char].bitfields0.f_is_cursor_position != 0) break;
        }
        const delta = @as(c_long, @intCast(next.char)) - @as(c_long, @intCast(g.char));
        next.byte = @intFromPtr(glib.utf8OffsetToPointer(g.text + g.byte, delta)) - @intFromPtr(g.text);
        return next;
    }

    const Kind = enum { space, keyword, punctuation };

    fn kind(g: Glyph, big: bool) Kind {
        const cp = glib.utf8GetChar(g.text + g.byte);
        if (cp == 0 or glib.unicharIsspace(cp) != 0) return .space;
        if (big or cp == '_' or glib.unicharIsalnum(cp) != 0 or glib.unicharIsmark(cp) != 0) return .keyword;
        return .punctuation;
    }

    fn runEnd(g: Glyph, back: bool, big: bool) Glyph {
        const k = g.kind(big);
        var end = g;
        while (end.step(back)) |next| {
            if (next.kind(big) != k) break;
            end = next;
        }
        return end;
    }
};

/// Inclusive visual endpoints select whole graphemes, even if a search
/// placed the caret on a combining mark. Returns a half-open byte range.
pub fn grapheme(label: *gtk.Label, byte: c_int) ?struct { start: u32, end: u32 } {
    const len = std.mem.len(label.getText());
    if (byte < 0 or byte >= len) return null;
    var g = Glyph.at(label, @intCast(byte));
    if (g.attrs[g.char].bitfields0.f_is_cursor_position == 0) g = g.step(true) orelse return null;
    const end = if (g.step(false)) |next| next.byte else len;
    return .{ .start = @intCast(g.byte), .end = @intCast(end) };
}

fn word(root: *gtk.Widget, from: Box, key: c_uint, count: u16) ?Box {
    var page: passages.Page = .{};
    defer page.arena.deinit();
    page.collect(root, null) catch return null;
    const items = page.items.items;
    var i: usize = 0;
    while (i < items.len and items[i].label != from.label) i += 1;
    if (i == items.len) return null;
    const back = key == 'b' or key == 'B';
    const start = key == 'w' or key == 'W';
    const big = key == 'W' or key == 'E' or key == 'B';
    var g = Glyph.at(from.label, @intCast(from.byte));
    outer: for (0..count) |_| {
        // w leaves the current run. e and b first move one glyph, then
        // follow the run to its far end. A label boundary separates runs;
        // a soft line wrap within a label does not.
        if (start) g = g.runEnd(false, big);
        while (true) {
            if (g.step(back)) |next| {
                g = next;
            } else {
                if (if (back) i == 0 else i + 1 == items.len) break :outer;
                i = if (back) i - 1 else i + 1;
                const p = items[i];
                g = Glyph.at(p.label, if (back) p.text.len else 0);
                if (back) g = g.step(true) orelse break :outer;
            }
            if (g.kind(big) != .space) break;
        }
        if (!start) g = g.runEnd(back, big);
    }
    return Box.at(root, items[i].label, @intCast(g.byte));
}

fn lineEdge(root: *gtk.Widget, from: Box, key: c_uint, count: u16) ?Box {
    const target = if (key == '$' and count > 1)
        vertical(root, from, false, count - 1, from.x + 0.25, null) orelse return null
    else
        from;
    const layout = target.label.getLayout();
    const row = layout.getLineReadonly(target.line) orelse return null;
    const first = row.getStartIndex();
    const end = first + row.getLength();
    if (key == '0' or first == end) return Box.at(root, target.label, first);
    var g = Glyph.at(target.label, @intCast(if (key == '$') end else first));
    if (key == '^') {
        while (g.kind(false) == .space) {
            const next = g.step(false) orelse break;
            if (next.byte >= end) break;
            g = next;
        }
    } else {
        // A collapsed space at a soft wrap belongs to the layout line,
        // but is not a visible cell. Keep real trailing spaces in code.
        while (g.step(true)) |prev| {
            g = prev;
            if (g.byte <= first or g.kind(false) != .space) break;
            var r: pango.Rectangle = undefined;
            layout.indexToPos(@intCast(g.byte), &r);
            if (r.f_width != 0) break;
        }
    }
    return Box.at(root, target.label, @intCast(g.byte));
}

fn documentLine(root: *gtk.Widget, last: bool, count: u16) ?Box {
    var page: passages.Page = .{};
    defer page.arena.deinit();
    page.collect(root, null) catch return null;
    const items = page.items.items;
    if (last and count == 0 and items.len != 0) {
        const label = items[items.len - 1].label;
        return Box.onLine(root, label, label.getLayout().getLineCount() - 1, null);
    }
    var line: c_int = count -| 1;
    for (items, 0..) |p, i| {
        const n = p.label.getLayout().getLineCount();
        if (line < n or i + 1 == items.len) return Box.onLine(root, p.label, @min(line, n - 1), null);
        line -= n;
    }
    return null;
}

/// Resume normal movement where a search or keyboard selection left off.
pub fn point(root: *gtk.Widget, label: *gtk.Label, byte: c_int) ?Box {
    const s = State.get(root) orelse return null;
    const to = Box.at(root, label, byte) orelse return null;
    s.set(to);
    s.goal = null;
    s.last_motion = glib.getMonotonicTime();
    return to;
}

pub fn move(root: *gtk.Widget, key: c_uint, count: u16) ?Box {
    return motion(root, key, count, null);
}

pub fn halfPage(root: *gtk.Widget, up: bool, page_height: f64, count: u16) ?Box {
    return motion(root, if (up) 'k' else 'j', if (count == 0) std.math.maxInt(u16) else count, if (count == 0) page_height / 2 else null);
}

fn motion(root: *gtk.Widget, key: c_uint, count: u16, distance: ?f64) ?Box {
    const s = State.get(root) orelse return null;
    if (!passages.isVisual(root) and passages.selected(root) != null) passages.clear(root);
    // Absolute jumps also work from a viewport with no selectable text.
    const from = if (key == 'g' or key == 'G') null else current(root);
    var goal: ?f64 = null;
    const to = switch (key) {
        'j', 'k', gdk.KEY_Down, gdk.KEY_Up => blk: {
            const start = from orelse return null;
            goal = s.goal orelse start.x + 0.25;
            break :blk vertical(root, start, key == 'k' or key == gdk.KEY_Up, count, goal.?, distance);
        },
        'h', 'l', gdk.KEY_Left, gdk.KEY_Right => horizontal(root, from orelse return null, key == 'h' or key == gdk.KEY_Left, count),
        'w', 'e', 'b', 'W', 'E', 'B' => word(root, from orelse return null, key, count),
        '0', '^', '$' => lineEdge(root, from orelse return null, key, count),
        'g', 'G' => documentLine(root, key == 'G', count),
        else => return null,
    } orelse return null;
    s.goal = goal;
    s.set(to);
    s.last_motion = glib.getMonotonicTime();
    invalidate(root);
    return to;
}

pub fn reset(root: *gtk.Widget) void {
    const s = State.get(root) orelse return;
    s.label.set(null);
    s.goal = null;
    invalidate(root);
}

pub fn show(root: *gtk.Widget, enabled: bool) void {
    const s = State.get(root) orelse return;
    // Do not query selections from the overlay allocation callback. Resolving
    // a folded selection can itself clear attributes and queue a new layout.
    s.enabled = enabled and (passages.isVisual(root) or passages.selected(root) == null);
    invalidate(root);
}

/// Draw it as the cursor of this rip pane.
pub fn belongs(root: *gtk.Widget, term: *termview.TermView) void {
    const s = State.get(root) orelse return;
    s.term = term;
}

pub fn select(root: *gtk.Widget, selecting: bool) void {
    const s = State.get(root) orelse return;
    if (s.selecting == selecting) return;
    s.selecting = selecting;
    invalidate(root);
}

/// It blinks, or the pane got the keyboard or lost it.
pub fn redraw(root: *gtk.Widget) void {
    const s = State.get(root) orelse return;
    const gutter = root.getAncestor(gtk.Overlay.getGObjectType()) orelse return;
    if (s.enabled) if (layer(gutter)) |w| w.queueDraw();
}

fn pressed(click: *gtk.GestureClick, n: c_int, x: f64, y: f64, _: ?*anyopaque) callconv(.c) void {
    if (n != 1) return;
    const root = click.as(gtk.EventController).getWidget() orelse return;
    const s = State.get(root) orelse return;
    const label = passages.pickedLabel(root, x, y) orelse return;
    var byte: c_int = 0;
    var trailing: c_int = 0;
    _ = passages.layoutIndex(root, label, x, y, &byte, &trailing);
    s.set(Box.at(root, label, byte) orelse return);
    s.goal = null;
    invalidate(root);
}

fn layer(gutter: *gtk.Widget) ?*gtk.Widget {
    var next = gutter.getFirstChild();
    while (next) |w| : (next = w.getNextSibling()) if (w.hasCssClass(name) != 0) return w;
    return null;
}

fn invalidate(root: *gtk.Widget) void {
    const gutter = root.getAncestor(gtk.Overlay.getGObjectType()) orelse return;
    const cursor = layer(gutter) orelse return;
    cursor.queueDraw();
    gutter.queueAllocate();
    @import("../../ui/cursor_layer.zig").documentChanged(root);
    if (State.get(root)) |s| if (s.term) |tv| {
        if (s.enabled) pane_cursor.moved(tv);
        pane_cursor.changed(tv);
    };
}

fn content(overlay: *gtk.Overlay) ?*gtk.Widget {
    const child = overlay.getChild() orelse return null;
    if (gobject.ext.cast(adw.Clamp, child)) |clamp| return clamp.getChild();
    // rip also keeps a floating Jump to latest button on its transcript overlay.
    const scroll = SoftEnd.within(child) orelse return null;
    const viewport = gobject.ext.cast(gtk.Viewport, scroll.getChild() orelse return null) orelse return null;
    // It can be in a box that keeps it in the middle.
    var page = viewport.getChild();
    while (page) |w| : (page = w.getFirstChild()) if (State.get(w) != null) return w;
    return null;
}

fn position(overlay: *gtk.Overlay, child: *gtk.Widget, rect: *gdk.Rectangle, _: ?*anyopaque) callconv(.c) c_int {
    if (child.hasCssClass(name) == 0) return 0;
    rect.* = .{ .f_x = -2, .f_y = -2, .f_width = 1, .f_height = 1 };
    const root = content(overlay) orelse return 1;
    const s = State.get(root) orelse return 1;
    if (!s.enabled) return 1;
    const box = s.boxAt(root) orelse current(root) orelse return 1;
    if (box.figure) return 1;
    var x: f64 = 0;
    var y: f64 = 0;
    if (root.translateCoordinates(overlay.as(gtk.Widget), box.x, box.y, &x, &y) == 0) return 1;
    rect.* = .{ .f_x = @intFromFloat(@round(x)), .f_y = @intFromFloat(@round(y)), .f_width = @intFromFloat(@ceil(box.width)), .f_height = @intFromFloat(@ceil(box.height)) };
    return 1;
}

/// Give the window shader the actual GTK caret allocation, not the hidden PTY cursor.
pub fn shaderCursor(root: *gtk.Widget, look: *@import("../../terminal/shader.zig").Look) ?*gtk.Widget {
    const s = State.get(root) orelse return null;
    if (!s.enabled) return null;
    const gutter = root.getAncestor(gtk.Overlay.getGObjectType()) orelse return null;
    const cursor = layer(gutter) orelse return null;
    const vp = root.getAncestor(gtk.Viewport.getGObjectType()) orelse return null;
    const box = s.boxAt(root) orelse return null;
    if (box.figure or cursor.getHeight() <= 1 or !box.visible(root, vp)) return null;
    if (s.paneCursor(@floatFromInt(cursor.getWidth()), @floatFromInt(cursor.getHeight()))) |c| {
        pane_cursor.describe(look, c, box.label);
        return cursor;
    }
    var fg: gdk.RGBA = undefined;
    box.label.as(gtk.Widget).getColor(&fg);
    look.cursor_visible = true;
    look.cursor = .{ 0, 0, @floatFromInt(cursor.getWidth()), @floatFromInt(cursor.getHeight()) };
    look.cursor_color = if (termview.cursor_accent != 0) termview.cursor_accent else draw.rgb(fg);
    look.cursor_style = switch (settings.current.cursor_style) {
        .bar => 2,
        .underline => 3,
        .program, .block => if (passages.isVisual(root) or passages.highlighted(box.label)) 1 else 0,
    };
    return cursor;
}

fn paint(area: *gtk.DrawingArea, cr: *cairo.Context, w: c_int, h: c_int, _: ?*anyopaque) callconv(.c) void {
    const parent = area.as(gtk.Widget).getParent() orelse return;
    const root = content(gobject.ext.cast(gtk.Overlay, parent) orelse return) orelse return;
    const s = State.get(root) orelse return;
    if (!s.enabled or h <= 1) return;
    const box = s.boxAt(root) orelse return;
    if (s.paneCursor(@floatFromInt(w), @floatFromInt(h))) |c| return pane_cursor.paint(cr, c, box);
    const prefs = &settings.current;
    var fg: gdk.RGBA = undefined;
    box.label.as(gtk.Widget).getColor(&fg);
    draw.setColor(cr, if (termview.cursor_accent != 0) termview.cursor_accent else draw.rgb(fg));
    const width: f64 = @floatFromInt(w);
    const height: f64 = @floatFromInt(h);
    switch (prefs.cursor_style) {
        .bar => cr.rectangle(0, 0, prefs.cursor_width, height),
        .underline => cr.rectangle(0, height - prefs.cursor_width, width, prefs.cursor_width),
        .program, .block => {
            // Leave active selection and review backgrounds visible.
            if (passages.isVisual(root) or passages.highlighted(box.label)) {
                draw.setColor(cr, draw.rgb(fg));
                cr.setLineWidth(1.5);
                cr.rectangle(0.75, 0.75, @max(1, width - 1.5), @max(1, height - 1.5));
                cr.stroke();
                return;
            }
            cr.paint();
            draw.setColor(cr, if (prefs.cursor_text_color != 0) prefs.cursor_text_color else termview.theme_bg);
            return paintGlyph(cr, box);
        },
    }
    cr.fill();
}

// A line path includes even transparent backgrounds left after visual mode.
// Draw the original shaped run instead, clipped by the caret's drawing area.
// This keeps ligatures, font fallback and color emoji without painting markup.
pub fn paintGlyph(cr: *cairo.Context, box: Box) void {
    const layout = box.label.getLayout();
    const iter = layout.getIter();
    defer iter.free();
    for (0..@intCast(box.line)) |_| if (iter.nextLine() == 0) return;
    while (iter.getRunReadonly()) |run| {
        const item = run.f_item.?;
        if (box.byte >= item.f_offset and box.byte < item.f_offset + item.f_length) {
            var cell: pango.Rectangle = undefined;
            layout.indexToPos(box.byte, &cell);
            var bounds: pango.Rectangle = undefined;
            iter.getRunExtents(null, &bounds);
            const left = cell.f_x + @min(0, cell.f_width);
            cr.moveTo(pixels(bounds.f_x - left), pixels(iter.getRunBaseline() - cell.f_y));
            return pangocairo.showGlyphString(cr, item.f_analysis.f_font orelse return, run.f_glyphs.?);
        }
        if (iter.nextRun() == 0) break;
    }
}

/// Keep a search position even in views without a painted block cursor.
pub fn track(root: *gtk.Widget) void {
    if (State.get(root) != null) return;
    const s = gpa.create(State) catch return;
    s.* = .{};
    s.label.init(null);
    root.as(gobject.Object).setDataFull(name, s, &State.free);
    const click = gtk.GestureClick.new();
    click.as(gtk.GestureSingle).setButton(1);
    click.as(gtk.EventController).setPropagationPhase(.capture);
    _ = gtk.GestureClick.signals.pressed.connect(click, ?*anyopaque, &pressed, null, .{});
    root.addController(click.as(gtk.EventController));
}

/// The page moved under an overlay that stays where it is. Take the caret along.
fn scrolled(_: *gtk.Adjustment, overlay: *gtk.Overlay) callconv(.c) void {
    const s = State.get(content(overlay) orelse return) orelse return;
    if (s.enabled) overlay.as(gtk.Widget).queueAllocate();
}

pub fn attach(root: *gtk.Widget, scroll: *gtk.ScrolledWindow) void {
    if (State.get(root) != null) return;
    const gutter = root.getAncestor(gtk.Overlay.getGObjectType()) orelse return;
    const overlay = gobject.ext.cast(gtk.Overlay, gutter) orelse return;
    track(root);
    if (layer(gutter) != null) return invalidate(root);
    const area = gtk.DrawingArea.new();
    area.as(gtk.Widget).setCanTarget(0);
    area.as(gtk.Widget).addCssClass(name);
    area.setDrawFunc(&paint, null, null);
    _ = gtk.Overlay.signals.get_child_position.connect(overlay, ?*anyopaque, &position, null, .{});
    overlay.addOverlay(area.as(gtk.Widget));
    // Around the page, and not in it as in a Markdown pane.
    if (overlay.as(gtk.Widget).isAncestor(scroll.as(gtk.Widget)) != 0) return;
    overlay.setClipOverlay(area.as(gtk.Widget), 1);
    _ = gtk.Adjustment.signals.value_changed.connect(scroll.getVadjustment(), *gtk.Overlay, &scrolled, overlay, .{});
}

test "Markdown block cursor paints glyphs but not Pango backgrounds" {
    if (std.c.getenv("RENUX_MARKDOWN_TEST") == null) return error.SkipZigTest;
    adw.init();
    const window = gtk.Window.new();
    defer window.destroy();
    const label = gtk.Label.new(null);
    window.setChild(label.as(gtk.Widget));
    // Reproduce the almost transparent attribute GTK can leave after v, Esc.
    var masks: [2][64 * 64]u8 align(4) = @splat(@splat(0));
    for (&masks, [_][*:0]const u8{
        "First line\n<b>T</b>",
        "First line\n<span background='#aaccee' background_alpha='1'><b>T</b></span>",
    }) |*mask, markup| {
        label.setMarkup(markup);
        const box = Box.at(label.as(gtk.Widget), label, "First line\n".len).?;
        const surface = cairo.Surface.imageCreateForData(mask, .a8, 64, 64, 64);
        defer surface.destroy();
        const cr = cairo.Context.create(surface);
        defer cr.destroy();
        paintGlyph(cr, box);
        surface.flush();
    }
    try std.testing.expect(!std.mem.allEqual(u8, &masks[0], 0));
    try std.testing.expectEqualSlices(u8, &masks[0], &masks[1]);
}

test "Markdown reading cursor follows wrapped lines, graphemes and live content" {
    if (std.c.getenv("RENUX_MARKDOWN_TEST") == null) return error.SkipZigTest;
    adw.init();
    const saved = settings.current;
    defer settings.current = saved;
    settings.current.cursor_style = .block;
    settings.current.cursor_text_color = 0;
    const window = gtk.Window.new();
    defer window.destroy();
    const scroll = gtk.ScrolledWindow.new();
    scroll.setPolicy(.never, .automatic);
    const overlay = gtk.Overlay.new();
    const clamp = adw.Clamp.new();
    const body = gtk.Box.new(.vertical, 10);
    const root = body.as(gtk.Widget);
    const prose = "Repeated sentence for wrapping. Another sentence for wrapping. A third sentence for wrapping. ";
    const long = prose ++ prose ++ prose ++ prose;
    const label = gtk.Label.new("e\u{301}clair café. " ++ long ++ long ++ long ++ long ++ "The final sentence.");
    label.setWrap(1);
    label.setSelectable(1);
    label.setXalign(0);
    label.as(gtk.Widget).setFocusable(0);
    body.append(label.as(gtk.Widget));
    clamp.setChild(root);
    overlay.setChild(clamp.as(gtk.Widget));
    scroll.setChild(overlay.as(gtk.Widget));
    window.setChild(scroll.as(gtk.Widget));
    window.setDefaultSize(280, 120);
    attach(root, scroll);
    show(root, true);
    window.present();
    for (0..100) |_| {
        if (root.getWidth() > 0) break;
        _ = glib.MainContext.default().iteration(0);
    }
    const lines = label.getLayout().getLineCount();
    try std.testing.expect(lines > 3);
    try std.testing.expectEqual(0, current(root).?.byte);
    try std.testing.expectEqual(3, move(root, 'l', 1).?.byte);
    try std.testing.expectEqual(0, move(root, 'h', 1).?.byte);
    const edge = move(root, '$', 2).?;
    try std.testing.expectEqual(1, edge.line);
    try std.testing.expect(std.mem.span(label.getText())[@intCast(edge.byte)] != ' ');
    try std.testing.expectEqual(label.getLayout().getLineReadonly(1).?.getStartIndex(), move(root, '0', 1).?.byte);
    try std.testing.expectEqual(0, move(root, 'g', 0).?.byte);
    const first_y = current(root).?.y;
    const two_lines = move(root, 'j', 2).?;
    try std.testing.expectEqual(2, two_lines.line);
    try std.testing.expectEqual(0, move(root, 'k', 2).?.line);
    const height = 2 * (two_lines.y - first_y);
    try std.testing.expectEqual(2, halfPage(root, false, height, 0).?.line);
    try std.testing.expectEqual(0, halfPage(root, true, height, 0).?.line);
    try std.testing.expectEqual(1, halfPage(root, false, height, 1).?.line);
    try std.testing.expectEqual(lines - 1, move(root, 'j', 999).?.line);
    _ = move(root, 'l', 999);
    try std.testing.expect(passages.atCaret(root) != null);
    try std.testing.expectEqualStrings("The final sentence.", passages.selected(root).?.quote);
    _ = move(root, 'k', 1);
    try std.testing.expect(passages.selected(root) == null);
    // Constrain the viewport independently of the display's scale, font
    // settings and the size the window manager chose for the toplevel.
    const adj = scroll.getVadjustment();
    scroll.as(gtk.Widget).allocate(280, 100, -1, null);
    adj.setValue(adj.getUpper());
    try std.testing.expect(adj.getValue() > 0);
    scroll.as(gtk.Widget).allocate(280, 100, -1, null);
    reset(root);
    try std.testing.expect(current(root).?.line > 0);
    const empty = gtk.Box.new(.vertical, 0).as(gtk.Widget);
    clamp.setChild(empty);
    attach(empty, scroll);
    try std.testing.expect(current(empty) == null);
    try std.testing.expect(layer(overlay.as(gtk.Widget)).?.getNextSibling() == null);
}

test "Markdown Vim motions use visible graphemes and cross label boundaries" {
    if (std.c.getenv("RENUX_MARKDOWN_TEST") == null) return error.SkipZigTest;
    adw.init();
    const window = gtk.Window.new();
    defer window.destroy();
    const scroll = gtk.ScrolledWindow.new();
    const overlay = gtk.Overlay.new();
    const clamp = adw.Clamp.new();
    const body = gtk.Box.new(.vertical, 0);
    const root = body.as(gtk.Widget);
    const first = gtk.Label.new(null);
    first.setMarkup("  <b>e\u{301}clair_2</b>::猫好\u{2003}xy");
    const last = gtk.Label.new("abc!?\n   def e\u{301}");
    for ([_]*gtk.Label{ first, last }) |label| {
        label.setSelectable(1);
        label.as(gtk.Widget).setFocusable(0);
        body.append(label.as(gtk.Widget));
    }
    clamp.setChild(root);
    overlay.setChild(clamp.as(gtk.Widget));
    scroll.setChild(overlay.as(gtk.Widget));
    window.setChild(scroll.as(gtk.Widget));
    window.setDefaultSize(640, 180);
    attach(root, scroll);
    passages.watch(root, null, &struct {
        fn changed(_: ?*anyopaque) void {}
    }.changed);
    window.present();
    for (0..100) |_| {
        if (root.getWidth() > 0) break;
        _ = glib.MainContext.default().iteration(0);
    }
    const cluster = grapheme(first, 3).?;
    try std.testing.expectEqual(2, cluster.start);
    try std.testing.expectEqual(5, cluster.end);
    try std.testing.expectEqual(2, move(root, '^', 1).?.byte);
    try std.testing.expectEqual(11, move(root, 'e', 1).?.byte);
    try std.testing.expectEqual(13, move(root, 'e', 1).?.byte);
    try std.testing.expectEqual(14, move(root, 'w', 1).?.byte);
    try std.testing.expectEqual(17, move(root, 'e', 1).?.byte);
    try std.testing.expectEqual(0, move(root, 'w', 2).?.byte);
    try std.testing.expect(current(root).?.label == last);
    try std.testing.expectEqual(2, move(root, 'B', 2).?.byte);
    try std.testing.expect(current(root).?.label == first);
    try std.testing.expectEqual(17, move(root, 'E', 1).?.byte);
    try std.testing.expectEqual(9, move(root, 'W', 3).?.byte);
    try std.testing.expectEqual(3, move(root, 'b', 1).?.byte);
    try std.testing.expectEqual(23, move(root, 'b', 2).?.byte);
    try std.testing.expectEqual(4, move(root, '$', 2).?.byte);
    try std.testing.expectEqual(6, move(root, 'G', 0).?.byte);
    try std.testing.expectEqual(9, move(root, '^', 1).?.byte);
    try std.testing.expectEqual(13, move(root, '$', 1).?.byte);
    try std.testing.expectEqual(13, move(root, 'e', 999).?.byte);
    try std.testing.expectEqual(6, move(root, '0', 1).?.byte);
    try std.testing.expectEqual(0, move(root, 'g', 2).?.byte);
    try std.testing.expect(current(root).?.label == last);
    try std.testing.expect(move(root, 'G', 1).?.label == first);
    try std.testing.expectEqual(0, move(root, 'b', 999).?.byte);
    _ = move(root, '^', 1);
    passages.visual(root);
    show(root, true);
    try std.testing.expect(State.get(root).?.enabled);
    _ = move(root, 'w', 1);
    try std.testing.expect(passages.isVisual(root) and passages.selected(root) != null);
    show(root, false);
    try std.testing.expect(!State.get(root).?.enabled);
}
