//! What is selected on a rendered Markdown content tree: by characters, sentences and lines from
//! the reading cursor, or by a drag over several labels.
const std = @import("std");
const gtk = @import("gtk");
const adw = @import("adw");
const gdk = @import("gdk");
const glib = @import("glib");
const gobject = @import("gobject");
const pango = @import("pango");
const caret = @import("caret.zig");
const passages = @import("passages.zig");
const Quoted = @import("math.zig").Quoted;
const Page = passages.Page;
const Passage = passages.Passage;
const Painted = passages.Painted;
const Span = passages.Span;
const Selection = passages.Selection;
const reveal = passages.reveal;
const layoutIndex = passages.layoutIndex;
const pickedLabel = passages.pickedLabel;
const gpa = std.heap.c_allocator;

fn previousByte(label: *gtk.Label, end: u32) c_int {
    const text = label.getText();
    const prev = glib.utf8OffsetToPointer(text + end, -1);
    return @intCast(@intFromPtr(prev) - @intFromPtr(text));
}

// Keyboard endpoints include the whole unit under the cursor; mouse endpoints
// are insertion points. Keep UTF-8 byte offsets except at GTK/Pango boundaries.
const Unit = struct {
    i: usize,
    span: Span,

    fn chars(items: []const Passage, i: usize, lo: usize, hi: usize) Unit {
        const text = items[i].label.getText();
        const start = glib.utf8OffsetToPointer(text, @intCast(lo));
        const end = glib.utf8OffsetToPointer(start, @intCast(hi - lo));
        return .{ .i = i, .span = .{
            .start = @intCast(@intFromPtr(start) - @intFromPtr(text)),
            .end = @intCast(@intFromPtr(end) - @intFromPtr(text)),
        } };
    }

    fn grapheme(items: []const Passage, box: caret.Box) ?Unit {
        for (items, 0..) |p, i| {
            if (p.label != box.label) continue;
            // A trailing empty row points just past the final newline.
            const byte = if (box.byte == p.text.len) previousByte(p.label, @intCast(p.text.len)) else box.byte;
            const span = caret.grapheme(p.label, byte) orelse return null;
            return .{ .i = i, .span = .{ .start = span.start, .end = span.end } };
        }
        return null;
    }

    fn native(items: []const Passage) ?Unit {
        for (items, 0..) |p, i| {
            var lo: c_int = 0;
            var hi: c_int = 0;
            if (p.label.getSelectionBounds(&lo, &hi) != 0) return chars(items, i, @intCast(lo), @intCast(hi));
        }
        return null;
    }

    fn select(unit: Unit, label: *gtk.Label) void {
        const text = label.getText();
        label.selectRegion(
            @intCast(glib.utf8PointerToOffset(text, text + unit.span.start)),
            @intCast(glib.utf8PointerToOffset(text, text + unit.span.end)),
        );
    }
};

const Endpoint = struct {
    weak: gobject.WeakRef = undefined,
    unit: Unit = undefined,

    fn set(self: *Endpoint, items: []const Passage, unit: Unit) void {
        self.weak.set(items[unit.i].label.as(gobject.Object));
        self.unit = unit;
    }

    fn get(self: *Endpoint, items: []const Passage) ?Unit {
        const obj = self.weak.get() orelse return null;
        defer obj.unref();
        const u = self.unit;
        if (u.i >= items.len or items[u.i].label.as(gobject.Object) != obj or u.span.end > items[u.i].text.len) return null;
        return u;
    }
};

const Interval = struct {
    first: Unit,
    last: Unit,

    fn of(a: Unit, b: Unit) Interval {
        if (a.i != b.i) return if (a.i < b.i) .{ .first = a, .last = b } else .{ .first = b, .last = a };
        return .{
            .first = if (a.span.start < b.span.start) a else b,
            .last = if (a.span.end > b.span.end) a else b,
        };
    }

    // Snap only the painted range: switching back to v must recover the
    // original grapheme, and resizing must not change the text being copied.
    fn wholeLines(range: *Interval, items: []const Passage) void {
        const first = items[range.first.i].label;
        const last = items[range.last.i].label;
        if (lineAt(first, @intCast(range.first.span.start))) |row| range.first.span.start = @intCast(row.getStartIndex());
        if (lineAt(last, previousByte(last, range.last.span.end))) |row| {
            range.last.span.end = @max(range.last.span.end, @as(u32, @intCast(row.getStartIndex() + row.getLength())));
        }
    }

    fn lineAt(label: *gtk.Label, byte: c_int) ?*pango.LayoutLine {
        var line: c_int = 0;
        label.getLayout().indexToLineX(byte, 0, &line, null);
        return label.getLayout().getLineReadonly(line);
    }

    fn part(range: Interval, i: usize, len: usize) ?Span {
        if (i < range.first.i or i > range.last.i) return null;
        const start = if (i == range.first.i) range.first.span.start else 0;
        const end = if (i == range.last.i) range.last.span.end else @as(u32, @intCast(len));
        return if (end > start) .{ .start = start, .end = end } else null;
    }
};

pub fn selected(root: *gtk.Widget) ?Selection {
    var page: Page = .{};
    defer page.arena.deinit();
    page.collect(root, null) catch return null;
    const items = page.items.items;
    const listener = Watch.get(root);
    if (listener) |s| if (s.range(root, items)) |range| {
        var first: ?Passage = null;
        var start: u32 = 0;
        var end: u32 = 0;
        var last: *gtk.Label = undefined;
        s.quote.clearRetainingCapacity();
        for (items, 0..) |p, i| {
            const part = range.part(i, p.text.len) orelse continue;
            if (first != null) {
                s.quote.append(gpa, '\n') catch return null;
            } else {
                first = p;
                start = part.start;
            }
            last = p.label;
            end = part.end;
            s.quote.appendSlice(gpa, p.text[part.start..part.end]) catch return null;
        }
        const p = first orelse return null;
        return .{ .label = p.label, .last = last, .start = start, .end = end, .quote = s.quote.items, .context = p.context };
    };
    const u = Unit.native(items) orelse return null;
    if (listener) |s| s.cursor.set(items, u);
    const p = items[u.i];
    return .{ .label = p.label, .last = p.label, .start = u.span.start, .end = u.span.end, .quote = p.text[u.span.start..u.span.end], .context = p.context };
}

/// The selection as a comment has to quote it, with every formula it touches whole and as in
/// `math.Quoted`. The text belongs to `a`.
pub fn quoted(a: std.mem.Allocator, root: *gtk.Widget, s: Selection) !Selection {
    var page: Page = .{ .mode = .quoting };
    defer page.arena.deinit();
    try page.collect(root, null);
    var result = s;
    result.start = Quoted.begin(s.label, s.start);
    var quote: std.ArrayList(u8) = .empty;
    var inside = false;
    for (page.items.items) |p| {
        if (p.label == s.label) {
            inside = true;
            result.context = try a.dupe(u8, p.context);
        } else if (inside) try quote.append(a, '\n');
        if (inside) for (p.text, 0..) |b, i| {
            const at = p.byte(i);
            if (p.label == s.last and at >= s.end) break;
            if (p.label != s.label or at >= result.start) try quote.append(a, b);
        };
        if (p.label == s.last) break;
    }
    result.quote = quote.items;
    return result;
}

// Pango already knows each language's sentence boundaries. Count in characters
// throughout so combining marks and non-ASCII text stay aligned with GtkLabel.
fn sentence(items: []const Passage, i: usize, backwards: bool, byte: ?u32) ?Unit {
    const label = items[i].label;
    const text = label.getText();
    const from: ?usize = if (byte) |offset| @intCast(glib.utf8PointerToOffset(text, text + offset)) else null;
    var n: c_int = 0;
    const attrs = label.getLayout().getLogAttrsReadonly(&n);
    if (n <= 1) return null;
    const last: usize = @intCast(n - 1);
    var lo: usize = 0;
    var hi: usize = last;
    if (backwards) {
        hi = from orelse last;
        while (hi > 0 and attrs[hi].bitfields0.f_is_sentence_end == 0) hi -= 1;
        if (hi == 0) return null;
        lo = hi - 1;
        while (lo > 0 and attrs[lo].bitfields0.f_is_sentence_start == 0) lo -= 1;
    } else {
        lo = from orelse 0;
        while (lo < last and attrs[lo].bitfields0.f_is_sentence_start == 0) lo += 1;
        if (lo == last) return null;
        hi = lo + 1;
        while (hi < last and attrs[hi].bitfields0.f_is_sentence_end == 0) hi += 1;
    }
    return Unit.chars(items, i, lo, hi);
}

/// Move the native selection, leaving focus with the document's key handler.
pub fn step(root: *gtk.Widget, backwards: bool) ?*gtk.Widget {
    return motion(root, backwards, false, 1);
}

pub fn motion(root: *gtk.Widget, backwards: bool, paragraph: bool, count: u16) ?*gtk.Widget {
    var page: Page = .{};
    defer page.arena.deinit();
    page.collect(root, null) catch return null;
    const items = page.items.items;
    if (items.len == 0) return null;
    const listener = Watch.get(root);
    const range = if (listener) |s| s.range(root, items) else null;
    const extending = isVisual(root);
    const previous = if (range) |r|
        (if (extending) listener.?.cursor.unit else if (backwards) r.first else r.last)
    else
        Unit.native(items);
    var i: usize = if (backwards) items.len - 1 else 0;
    var next: ?Unit = null;
    if (previous) |u| {
        if (!paragraph) next = sentence(items, u.i, backwards, if (backwards) u.span.start else u.span.end);
        i = advance(u.i, items.len, backwards);
    } else if (root.getAncestor(gtk.Viewport.getGObjectType())) |vp| {
        // After scrolling with no selection, start on the page being read.
        const height: f64 = @floatFromInt(vp.getHeight());
        for (0..items.len) |offset| {
            const index = if (backwards) items.len - offset - 1 else offset;
            const w = items[index].label.as(gtk.Widget);
            var x: f64 = 0;
            var y: f64 = 0;
            if (w.translateCoordinates(vp, 0, 0, &x, &y) == 0) continue;
            if (y >= height or y + @as(f64, @floatFromInt(w.getHeight())) <= 0) continue;
            i = index;
            break;
        }
    }
    for (0..items.len) |_| {
        if (next != null) break;
        // Visual selection cannot wrap through the opposite end of the document.
        if (extending and previous != null and (if (backwards) i >= previous.?.i else i <= previous.?.i)) break;
        next = sentence(items, i, backwards, null);
        i = advance(i, items.len, backwards);
    }
    var u = next orelse return null;
    for (1..count) |_| {
        if (!paragraph) if (sentence(items, u.i, backwards, if (backwards) u.span.start else u.span.end)) |more| {
            u = more;
            continue;
        };
        if (extending and (if (backwards) u.i == 0 else u.i + 1 == items.len)) break;
        u = sentence(items, advance(u.i, items.len, backwards), backwards, null) orelse break;
    }
    if (paragraph) u.span = .{ .start = 0, .end = @intCast(std.mem.len(items[u.i].label.getText())) };
    const label = items[u.i].label;
    _ = caret.point(root, label, @intCast(u.span.start));
    if (extending and previous != null) {
        const s = listener.?;
        if (range == null) s.anchor.set(items, previous.?);
        s.extend(items, u);
    } else {
        if (listener) |s| {
            s.drop(items);
            s.cursor.set(items, u);
        }
        // Transfer PRIMARY directly; clearing it first can asynchronously
        // clear the next owner on X11.
        u.select(label);
        if (previous) |p| {
            const prev = items[p.i].label;
            if (prev != label and prev.getSelectionBounds(null, null) != 0) prev.selectRegion(0, 0);
        }
    }
    return reveal(root, label);
}

fn advance(index: usize, n: usize, backwards: bool) usize {
    return if (backwards) (index + n - 1) % n else (index + 1) % n;
}

pub fn isVisual(root: *gtk.Widget) bool {
    return if (Watch.get(root)) |s| s.visual_mode != null else false;
}

/// Select the sentence containing the reading caret, not the first sentence
/// of the first visible label (which may start many pages above the viewport).
pub fn atCaret(root: *gtk.Widget) ?*gtk.Widget {
    const box = caret.current(root) orelse return null;
    var page: Page = .{};
    defer page.arena.deinit();
    page.collect(root, null) catch return null;
    const items = page.items.items;
    for (items, 0..) |p, i| {
        if (p.label != box.label) continue;
        const text = p.label.getText();
        var n: c_int = 0;
        const attrs = p.label.getLayout().getLogAttrsReadonly(&n);
        var start: usize = @intCast(glib.utf8PointerToOffset(text, text + @as(usize, @intCast(box.byte))));
        while (start > 0 and attrs[start].bitfields0.f_is_sentence_start == 0) start -= 1;
        var end = start + 1;
        while (end < n - 1 and attrs[end].bitfields0.f_is_sentence_end == 0) end += 1;
        if (end >= n) return null;
        const u = Unit.chars(items, i, start, end);
        if (Watch.get(root)) |s| {
            s.drop(items);
            s.cursor.set(items, u);
        }
        u.select(p.label);
        return reveal(root, p.label);
    }
    return null;
}

const Visual = enum { character, line };

pub fn visual(root: *gtk.Widget) void {
    updateVisual(root, .character);
}

pub fn visualLine(root: *gtk.Widget) void {
    updateVisual(root, .line);
}

/// Vim returns to the first selected character after a visual yank. Leave
/// mouse selections and normal-mode sentence copies alone.
pub fn finishYank(root: *gtk.Widget) void {
    const s = Watch.get(root) orelse return;
    if (s.visual_mode == null) return;
    var page: Page = .{};
    defer page.arena.deinit();
    page.collect(root, null) catch return;
    const items = page.items.items;
    const range = s.range(root, items) orelse return;
    const first = range.first;
    _ = caret.point(root, items[first.i].label, @intCast(first.span.start));
    clear(root);
}

/// Call after a successful reading-caret motion. The original endpoint stays
/// fixed even when the moving end crosses it in either direction.
pub fn extendToCaret(root: *gtk.Widget) void {
    updateVisual(root, null);
}

fn updateVisual(root: *gtk.Widget, toggle: ?Visual) void {
    const s = Watch.get(root) orelse return;
    const mode = toggle orelse s.visual_mode orelse return;
    if (toggle != null and s.visual_mode == mode) return clear(root);
    var page: Page = .{};
    defer page.arena.deinit();
    page.collect(root, null) catch return;
    const items = page.items.items;
    const unit = if (caret.current(root)) |box|
        Unit.grapheme(items, box)
    else
        Unit.native(items);
    const to = unit orelse return;
    if (s.visual_mode == null) {
        s.drop(items);
        s.anchor.set(items, to);
    } else if (s.range(root, items) == null) return;
    s.visual_mode = mode;
    s.extend(items, to);
}

fn clearNative(items: []const Passage) void {
    for (items) |p| if (p.label.getSelectionBounds(null, null) != 0) p.label.selectRegion(0, 0);
}

pub fn clear(root: *gtk.Widget) void {
    reset(root, true);
}

/// Transfer the native selection directly between labels. Releasing PRIMARY
/// first on X11 can asynchronously clear the new search match as well.
pub fn prepareMatch(root: *gtk.Widget) void {
    const s = Watch.get(root) orelse return;
    if (s.custom != null) reset(root, false);
}

fn reset(root: *gtk.Widget, native: bool) void {
    var page: Page = .{ .mode = .all };
    defer page.arena.deinit();
    page.collect(root, null) catch return;
    const listener = Watch.get(root);
    if (listener) |s| s.drop(page.items.items);
    if (native) clearNative(page.items.items);
    if (listener) |s| s.changed(s.ctx);
}

/// Closing a comment can cause GTK to focus and select the first label.
/// Restore the passage that opened the editor, but only in the same tree.
pub fn restore(root: *gtk.Widget) void {
    const listener = Watch.get(root) orelse return;
    var page: Page = .{};
    defer page.arena.deinit();
    page.collect(root, null) catch return;
    const items = page.items.items;
    if (listener.range(root, items) != null) return clearNative(items);
    const u = listener.cursor.get(items) orelse return;
    u.select(items[u.i].label);
}

pub const Point = struct {
    x: f64,
    y: f64,

    // Store pointer positions in surface space: the document moves underneath
    // a stationary pointer during autoscroll.
    pub fn relative(self: Point, w: *gtk.Widget) ?Point {
        const native = w.getNative() orelse return null;
        var dx: f64 = 0;
        var dy: f64 = 0;
        native.getSurfaceTransform(&dx, &dy);
        var p: Point = undefined;
        if (native.as(gtk.Widget).translateCoordinates(w, self.x - dx, self.y - dy, &p.x, &p.y) == 0) return null;
        return p;
    }

    fn caret(self: Point, root: *gtk.Widget, items: []const Passage, label: ?*gtk.Label) ?Unit {
        var best: ?usize = null;
        var distance = std.math.inf(f64);
        for (items, 0..) |p, i| {
            if (label != null) {
                if (label == p.label) {
                    best = i;
                    break;
                }
                continue;
            }
            // Between paragraphs, over bullets, or outside the viewport, snap
            // to the nearest visible label, not the original drag target.
            const w = p.label.as(gtk.Widget);
            var x: f64 = 0;
            var y: f64 = 0;
            if (root.translateCoordinates(w, self.x, self.y, &x, &y) == 0) continue;
            const dx = @max(-x, x - @as(f64, @floatFromInt(w.getWidth())), 0);
            const dy = @max(-y, y - @as(f64, @floatFromInt(w.getHeight())), 0);
            const d = dy * 10000 + dx;
            if (d < distance) {
                best = i;
                distance = d;
            }
        }
        const i = best orelse return null;
        const l = items[i].label;
        var index: c_int = 0;
        var trailing: c_int = 0;
        _ = layoutIndex(root, l, self.x, self.y, &index, &trailing);
        const text = l.getText();
        const end = glib.utf8OffsetToPointer(text + @as(usize, @intCast(index)), trailing);
        const byte: u32 = @intCast(@intFromPtr(end) - @intFromPtr(text));
        return .{ .i = i, .span = .{ .start = byte, .end = byte } };
    }
};

const Drag = struct {
    start: Point,
    at: Point,
    last_time: i64 = 0,

    fn scroll(self: *Drag, root: *gtk.Widget, now: i64) bool {
        const w = root.getAncestor(gtk.ScrolledWindow.getGObjectType()) orelse return false;
        const adj = gobject.ext.cast(gtk.ScrolledWindow, w).?.getVadjustment();
        const p = self.at.relative(w) orelse return false;
        const height = adj.getPageSize();
        const edge = @min(72, height * 0.2);
        if (edge < 1) return false;
        const dy = p.y - std.math.clamp(p.y, edge, height - edge);
        if (dy == 0) return false;
        const dt: f64 = @floatFromInt(@min(now - self.last_time, 32_000));
        self.last_time = now;
        const before = adj.getValue();
        adj.setValue(before + std.math.clamp(dy / edge, -1, 1) * dt * 0.00085);
        return adj.getValue() != before;
    }
};

const Watch = struct {
    ctx: ?*anyopaque,
    changed: *const fn (?*anyopaque) void,
    pending: bool = false,
    anchor: Endpoint = .{},
    cursor: Endpoint = .{},
    custom: ?Interval = null,
    visual_mode: ?Visual = null,
    quote: std.ArrayList(u8) = .empty,
    drag: ?Drag = null,
    tick: c_uint = 0,

    fn range(self: *Watch, root: *gtk.Widget, items: []const Passage) ?Interval {
        const interval = self.custom orelse return null;
        if (self.anchor.get(items) != null and self.cursor.get(items) != null and
            interval.last.span.end <= items[interval.last.i].text.len) return interval;
        // A folded endpoint is no longer in reading order. Clear inside the
        // closed expander too so the highlight cannot return on reopening.
        clear(root);
        return null;
    }

    fn drop(self: *Watch, items: []const Passage) void {
        if (self.custom != null) for (items) |p| Painted.select(p.label, null);
        self.anchor.weak.set(null);
        self.cursor.weak.set(null);
        self.visual_mode = null;
        self.custom = null;
        self.drag = null;
    }

    fn extend(self: *Watch, items: []const Passage, to: Unit) void {
        const from = self.anchor.get(items) orelse return self.drop(items);
        if (self.custom == null) clearNative(items);
        self.cursor.set(items, to);
        var interval = Interval.of(from, to);
        if (self.visual_mode == .line) interval.wholeLines(items);
        self.custom = interval;
        for (items, 0..) |p, i| Painted.select(p.label, interval.part(i, p.text.len));
    }

    fn get(root: *gtk.Widget) ?*Watch {
        return @ptrCast(@alignCast(root.as(gobject.Object).getData("renux-passage-watch")));
    }

    fn begin(self: *Watch, root: *gtk.Widget, at: Point) void {
        const p = at.relative(root) orelse return;
        const label = pickedLabel(root, p.x, p.y) orelse return;
        var page: Page = .{};
        defer page.arena.deinit();
        page.collect(root, null) catch return;
        const items = page.items.items;
        const unit = p.caret(root, items, label) orelse return;
        self.drop(items);
        self.anchor.set(items, unit);
        self.drag = .{ .start = at, .at = at };
    }

    fn update(self: *Watch, root: *gtk.Widget) void {
        const drag = self.drag orelse return;
        const p = drag.at.relative(root) orelse return;
        const label = pickedLabel(root, p.x, p.y);
        var page: Page = .{};
        defer page.arena.deinit();
        page.collect(root, null) catch return;
        const items = page.items.items;
        const from = self.anchor.get(items) orelse return self.drop(items);
        const to = p.caret(root, items, label) orelse return;
        if (self.custom == null) {
            if (from.i == to.i) return;
            // GtkLabel claims the sequence on press. Cancel its drag and link
            // click only when crossing into another label, never on a click,
            // double-click, or ordinary single-label selection.
            const controllers = items[from.i].label.as(gtk.Widget).observeControllers();
            defer controllers.as(gobject.Object).unref();
            for (0..controllers.getNItems()) |i| {
                const obj = controllers.getObject(@intCast(i)) orelse continue;
                defer obj.unref();
                if (gobject.ext.cast(gtk.Gesture, obj)) |g| g.as(gtk.EventController).reset();
            }
        } else if (std.meta.eql(self.cursor.unit, to)) return;
        self.extend(items, to);
    }

    fn frame(root: *gtk.Widget, clock: *gdk.FrameClock, data: ?*anyopaque) callconv(.c) c_int {
        const self: *Watch = @ptrCast(@alignCast(data.?));
        if (self.drag) |*drag| {
            const scrolling = drag.scroll(root, clock.getFrameTime());
            self.update(root);
            if (scrolling) return 1;
        }
        self.tick = 0;
        return 0;
    }

    // A capture-phase GestureDrag is cancelled when GtkLabel claims the press.
    // Observe raw events instead; leave touch scrolling and native links alone.
    fn event(controller: *gtk.EventControllerLegacy, ev: *gdk.Event, self: *Watch) callconv(.c) c_int {
        const root = controller.as(gtk.EventController).getWidget() orelse return 0;
        const kind = ev.getEventType();
        if (kind == .grab_broken) self.drag = null;
        if (kind == .button_press or kind == .button_release or (kind == .motion_notify and self.drag != null)) {
            if (kind != .motion_notify and @as(*gdk.ButtonEvent, @ptrCast(ev)).getButton() != 1) return 0;
            var at: Point = undefined;
            if (ev.getPosition(&at.x, &at.y) == 0) return 0;
            if (kind == .button_press) {
                self.begin(root, at);
            } else if (self.drag) |*drag| {
                drag.at = at;
                const moved = @max(@abs(at.x - drag.start.x), @abs(at.y - drag.start.y)) >= 2;
                if (kind == .button_release) {
                    if (moved or self.custom != null) self.update(root);
                    self.drag = null;
                } else if (!ev.getModifierState().button1_mask) {
                    self.drag = null;
                } else if (self.tick == 0 and (moved or self.custom != null)) {
                    self.tick = root.addTickCallback(&frame, self, null);
                }
            }
        }
        if (!self.pending and (kind == .button_release or kind == .touch_end)) {
            self.pending = true;
            _ = root.addTickCallback(&notify, self, null);
        }
        return 0;
    }

    fn notify(_: *gtk.Widget, _: *gdk.FrameClock, data: ?*anyopaque) callconv(.c) c_int {
        const self: *Watch = @ptrCast(@alignCast(data.?));
        self.pending = false;
        self.changed(self.ctx);
        return 0;
    }

    fn free(data: ?*anyopaque) callconv(.c) void {
        const self: *Watch = @ptrCast(@alignCast(data.?));
        self.cursor.weak.clear();
        self.anchor.weak.clear();
        self.quote.deinit(gpa);
        gpa.destroy(self);
    }
};

/// Observe releases in capture even when the label claims the drag. A tick
/// belongs to this content widget and runs after GTK finalizes the selection.
pub fn watch(root: *gtk.Widget, ctx: ?*anyopaque, changed: *const fn (?*anyopaque) void) void {
    const obj = root.as(gobject.Object);
    if (Watch.get(root)) |existing| {
        existing.ctx = ctx;
        existing.changed = changed;
        return;
    }
    const listener = gpa.create(Watch) catch return;
    listener.* = .{ .ctx = ctx, .changed = changed };
    listener.cursor.weak.init(null);
    listener.anchor.weak.init(null);
    obj.setDataFull("renux-passage-watch", listener, &Watch.free);
    const controller = gtk.EventControllerLegacy.new();
    controller.as(gtk.EventController).setPropagationPhase(.capture);
    _ = gtk.EventControllerLegacy.signals.event.connect(controller, *Watch, &Watch.event, listener, .{});
    root.addController(controller.as(gtk.EventController));
}

test "Markdown visual mode extends both ways from one grapheme or rendered line" {
    if (std.c.getenv("RENUX_MARKDOWN_TEST") == null) return error.SkipZigTest;
    adw.init();
    const window = gtk.Window.new();
    defer window.destroy();
    const scroll = gtk.ScrolledWindow.new();
    const overlay = gtk.Overlay.new();
    const clamp = adw.Clamp.new();
    const body = gtk.Box.new(.vertical, 8);
    const root = body.as(gtk.Widget);
    const first = gtk.Label.new("One.");
    const middle = gtk.Label.new("ae\u{301}z cat.\n  Dog!");
    const last = gtk.Label.new("🐈 End.");
    for ([_]*gtk.Label{ first, middle, last }) |label| {
        label.setSelectable(1);
        label.setXalign(0);
        label.as(gtk.Widget).setFocusable(0);
        body.append(label.as(gtk.Widget));
    }
    clamp.setChild(root);
    overlay.setChild(clamp.as(gtk.Widget));
    scroll.setChild(overlay.as(gtk.Widget));
    window.setChild(scroll.as(gtk.Widget));
    window.setDefaultSize(360, 240);
    caret.attach(root, scroll);
    watch(root, null, &struct {
        fn changed(_: ?*anyopaque) void {}
    }.changed);
    window.present();
    for (0..100) |_| {
        if (root.getWidth() > 0) break;
        _ = glib.MainContext.default().iteration(0);
    }
    const move = struct {
        fn check(w: *gtk.Widget, key: c_uint, quote: []const u8) !void {
            try std.testing.expect(caret.move(w, key, if (key == 'G') 0 else 1) != null);
            extendToCaret(w);
            try std.testing.expectEqualStrings(quote, selected(w).?.quote);
        }
    }.check;
    _ = caret.point(root, middle, 1);
    first.selectRegion(0, -1);
    visual(root);
    try std.testing.expectEqualStrings("e\u{301}", selected(root).?.quote);
    try move(root, 'l', "e\u{301}z");
    try move(root, 'h', "e\u{301}");
    try move(root, 'h', "ae\u{301}");
    try move(root, 'k', "One.\nae\u{301}");
    try move(root, 'j', "ae\u{301}");
    try move(root, 'w', "e\u{301}z c");
    try move(root, 'e', "e\u{301}z cat");
    try move(root, '$', "e\u{301}z cat.");
    try move(root, 'W', "e\u{301}z cat.\n  D");
    try move(root, 'E', "e\u{301}z cat.\n  Dog!");
    try move(root, '0', "e\u{301}z cat.\n ");
    try move(root, '^', "e\u{301}z cat.\n  D");
    try move(root, 'W', "e\u{301}z cat.\n  Dog!\n🐈");
    try move(root, 'B', "e\u{301}z cat.\n  D");
    visualLine(root);
    try std.testing.expectEqualStrings("ae\u{301}z cat.\n  Dog!", selected(root).?.quote);
    try move(root, 'b', "ae\u{301}z cat.");
    visual(root);
    try std.testing.expectEqualStrings("e\u{301}z cat.", selected(root).?.quote);
    visual(root);
    try std.testing.expect(!isVisual(root) and selected(root) == null);
    visualLine(root);
    try move(root, 'k', "One.\nae\u{301}z cat.");
    try move(root, 'G', "ae\u{301}z cat.\n  Dog!\n🐈 End.");
    finishYank(root);
    try std.testing.expect(!isVisual(root) and selected(root) == null);
    try std.testing.expect(caret.current(root).?.label == middle and caret.current(root).?.byte == 0);
    visual(root);
    try move(root, 'l', "ae\u{301}");
    finishYank(root);
    try std.testing.expect(caret.current(root).?.byte == 0);
    visual(root);
    clear(root);
    extendToCaret(root);
    try std.testing.expect(!isVisual(root) and selected(root) == null);
}
