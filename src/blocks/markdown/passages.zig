//! The labels of a rendered Markdown content tree: the quotes found in them and the review
//! highlights painted on them. selection.zig has what is selected in them.
//! No widget references survive a render, and comments never become markup.
const std = @import("std");
const gtk = @import("gtk");
const adw = @import("adw");
const gdk = @import("gdk");
const glib = @import("glib");
const gobject = @import("gobject");
const pango = @import("pango");
const caret = @import("caret.zig");
const selection = @import("selection.zig");
const Place = @import("drafts.zig").Place;
const Quoted = @import("math.zig").Quoted;
const gpa = std.heap.c_allocator;

// The agent block still asks for these here.
pub const selected = selection.selected;
pub const quoted = selection.quoted;
pub const clear = selection.clear;
pub const watch = selection.watch;
pub const Point = selection.Point;

pub const Mark = struct {
    quote: []const u8,
    context: []const u8 = "",
    place: Place = .{},
    number: usize,
    sent: bool = false,
};

/// Borrowed until the selection or document changes. Copy before editing.
/// `start` is the first selected byte of `label`.
pub const Selection = struct { label: *gtk.Label, last: *gtk.Label, start: u32, end: u32, quote: []const u8, context: []const u8 };

const Fold = struct { expander: *gtk.Expander, parent: ?*const Fold };
pub const Passage = struct {
    label: *gtk.Label,
    text: []const u8,
    context: []const u8,
    fold: ?*const Fold,
    offsets: ?[]const u32 = null,
    offset: usize = 0,
    attrs: ?*pango.AttrList = null,
    /// The whole of a figure.
    figure: ?*gtk.Widget = null,

    pub fn byte(self: Passage, pos: usize) u32 {
        return if (self.offsets) |map| map[pos] else @intCast(pos);
    }

    fn openFolds(self: Passage) void {
        var fold = self.fold;
        while (fold) |closed| : (fold = closed.parent) closed.expander.setExpanded(1);
    }
};

/// A formula, a diagram or a drawing in a terminal's view. It is read and commented on as one thing,
/// by the text that the terminal has for it.
pub const Figure = struct {
    const key = "renux-figure";
    const lights = [_][:0]const u8{ "lit1", "lit2", "lit3", "lit4", "lit5", "lit6" };
    name: [:0]const u8,
    text: []u8,
    /// Its caption, or its source, which is out of sight while the picture shows.
    label: *gtk.Label,
    /// Where `text` begins in the caption.
    from: ?u32,

    pub fn set(root: *gtk.Widget, label: *gtk.Label, name: [:0]const u8, text: []const u8, from: ?u32) void {
        if (text.len == 0 or !std.unicode.utf8ValidateSlice(text)) return;
        const f = gpa.create(Figure) catch return;
        f.* = .{ .name = name, .text = gpa.dupe(u8, text) catch return gpa.destroy(f), .label = label, .from = from };
        root.as(gobject.Object).setDataFull(key, f, &free);
        label.as(gobject.Object).setData(key, root);
    }

    fn free(data: ?*anyopaque) callconv(.c) void {
        const f: *Figure = @ptrCast(@alignCast(data.?));
        gpa.free(f.text);
        gpa.destroy(f);
    }

    fn get(root: *gtk.Widget) ?*const Figure {
        if (gobject.ext.cast(gtk.Label, root) != null) return null;
        return @ptrCast(@alignCast(root.as(gobject.Object).getData(key)));
    }

    /// The figure that this label belongs to.
    pub fn around(label: *gtk.Label) ?*gtk.Widget {
        return @ptrCast(@alignCast(label.as(gobject.Object).getData(key)));
    }

    /// What to call it in place of a source that nobody sees.
    pub fn unseen(label: *gtk.Label) ?[:0]const u8 {
        const f = get(around(label) orelse return null) orelse return null;
        return if (f.from == null) f.name else null;
    }

    /// The label of the figure at this place.
    fn at(root: *gtk.Widget, x: f64, y: f64) ?*gtk.Label {
        var w = root.pick(x, y, .{});
        while (w) |here| : (w = here.getParent()) {
            if (here == root) break;
            if (get(here)) |f| return f.label;
        }
        return null;
    }

    fn light(root: *gtk.Widget, number: ?usize) void {
        for (lights) |class| root.removeCssClass(class.ptr);
        if (number) |n| root.addCssClass(lights[(n -| 1) % lights.len].ptr);
    }
};

// Materialize reading order once per action, not once per annotation. GtkExpander
// unparents its body when closed: paint it too, but don't select hidden content.
pub const Page = struct {
    arena: std.heap.ArenaAllocator = .init(gpa),
    items: std.ArrayList(Passage) = .empty,
    context: []const u8 = "",
    /// `quoting` is `reading` with each formula as `math.Quoted` has it and with the figures.
    /// `painted` is `all` with the figures.
    mode: enum { reading, quoting, matching, all, painted } = .reading,
    joined: std.ArrayList(u8) = .empty,

    pub fn collect(page: *Page, w: *gtk.Widget, fold: ?*const Fold) !void {
        if (w.getVisible() != 0) try page.enter(w, fold);
    }

    fn enter(page: *Page, w: *gtk.Widget, fold: ?*const Fold) anyerror!void {
        const a = page.arena.allocator();
        if (excluded(w)) return;
        const open_only = page.mode == .reading or page.mode == .quoting;
        // Search also looks into what is closed, which may be hidden as well.
        // A drag must not copy text from in there.
        if (gobject.ext.cast(gtk.Revealer, w)) |panel| if (panel.getRevealChild() == 0) {
            if (open_only) return;
            return page.enter(panel.getChild() orelse return, fold);
        };
        if (page.mode == .quoting or page.mode == .matching or page.mode == .painted) if (Figure.get(w)) |f| {
            if (open_only and fold != null) return;
            const map = try a.alloc(u32, f.text.len + 1);
            for (map, 0..) |*to, i| to.* = if (f.from) |from| from + @as(u32, @intCast(i)) else 0;
            var offsets: ?[]const u32 = map;
            const text = if (page.mode == .matching) try normalized(a, f.text, &offsets) else f.text;
            return page.add(.{ .label = f.label, .text = text, .context = page.context, .fold = fold, .offsets = offsets, .figure = w });
        };
        if (gobject.ext.cast(gtk.Label, w)) |label| {
            if (label.getSelectable() == 0) return;
            const raw = std.mem.span(label.getText());
            var offsets: ?[]const u32 = null;
            const text = switch (page.mode) {
                .reading, .all, .painted => raw,
                .quoting => try Quoted.expand(a, label, raw, &offsets),
                .matching => try normalized(a, try Quoted.expand(a, label, raw, &offsets), &offsets),
            };
            if (w.hasCssClass("md-heading") != 0) page.context = text;
            if (text.len == 0 or (open_only and fold != null)) return;
            return page.add(.{ .label = label, .text = text, .context = page.context, .fold = fold, .offsets = offsets });
        }
        if (gobject.ext.cast(gtk.Expander, w)) |e| {
            const child = e.getChild() orelse return;
            if (e.getExpanded() != 0) return page.collect(child, fold);
            const closed = try a.create(Fold);
            closed.* = .{ .expander = e, .parent = fold };
            return page.collect(child, closed);
        }
        var next = w.getFirstChild();
        while (next) |child| : (next = child.getNextSibling()) try page.collect(child, fold);
    }

    fn add(page: *Page, passage: Passage) !void {
        const a = page.arena.allocator();
        if (page.mode == .matching and page.joined.items.len != 0) try page.joined.append(a, ' ');
        try page.items.append(a, passage);
        page.items.items[page.items.items.len - 1].offset = page.joined.items.len;
        if (page.mode == .matching) try page.joined.appendSlice(a, passage.text);
    }

    const Hit = struct { passages: []Passage, first: usize, start: u32, end: u32 };

    /// Every place a quote starts within the headings of that name (or in the
    /// document if no heading was supplied), in reading order.
    const Matches = struct {
        page: *Page,
        quote: []const u8,
        context: []const u8,
        first: usize = 0,
        pos: usize = 0,

        fn next(m: *Matches) ?Hit {
            const items = m.page.items.items;
            while (std.mem.findPos(u8, m.page.joined.items, m.pos, m.quote)) |i| {
                while (m.first + 1 < items.len and items[m.first + 1].offset <= i) m.first += 1;
                const first = items[m.first];
                // Context anchors the beginning, even for a quote crossing a heading.
                if (m.context.len != 0 and !std.mem.eql(u8, first.context, m.context)) {
                    m.pos = first.offset + first.text.len;
                    continue;
                }
                var last = m.first;
                while (last + 1 < items.len and items[last + 1].offset < i + m.quote.len) last += 1;
                m.pos = i + 1;
                return .{
                    .passages = items[m.first .. last + 1],
                    .first = m.first,
                    .start = first.byte(i - first.offset),
                    .end = items[last].byte(i + m.quote.len - items[last].offset),
                };
            }
            return null;
        }
    };

    fn matches(page: *Page, quote: []const u8, context: []const u8) ?Matches {
        const a = page.arena.allocator();
        const text = normalized(a, quote, null) catch return null;
        if (text.len == 0) return null;
        return .{ .page = page, .quote = text, .context = normalized(a, context, null) catch return null };
    }

    // As in the host: the noted match while there are as many as before, else
    // the only one left. Never guess after a live edit.
    pub fn find(page: *Page, mark: Mark) ?Hit {
        var it = page.matches(mark.quote, mark.context) orelse return null;
        var result: ?Hit = null;
        var n: usize = 0;
        while (it.next()) |match| {
            n += 1;
            if (n == 1 or n == mark.place.occurrence) result = match;
            if (n > @max(1, mark.place.occurrences)) return null;
        }
        return if (n == 1 or n == mark.place.occurrences) result else null;
    }
};

/// Which match of the selected text this is, so a note on a repeated phrase stays on it.
pub fn placeOf(root: *gtk.Widget, s: Selection) Place {
    var page: Page = .{ .mode = .matching };
    defer page.arena.deinit();
    page.collect(root, null) catch return .{};
    const label = for (page.items.items, 0..) |p, i| {
        if (p.label == s.label) break i;
    } else return .{};
    var it = page.matches(s.quote, s.context) orelse return .{};
    var place: Place = .{ .occurrence = 0, .occurrences = 0 };
    while (it.next()) |match| {
        place.occurrences += 1;
        if (place.occurrence == 0 and (match.first > label or (match.first == label and match.start >= s.start))) place.occurrence = place.occurrences;
    }
    // The host stores at most this many.
    return if (place.occurrence == 0 or place.occurrences > 10000) .{} else place;
}

/// Open the closed sections around a rendered label. Their expanders keep the
/// body out of the widget tree, so its parents don't lead back to them.
pub fn unfold(root: *gtk.Widget, label: *gtk.Label) void {
    var page: Page = .{ .mode = .all };
    defer page.arena.deinit();
    page.collect(root, null) catch return;
    for (page.items.items) |p| if (p.label == label) return p.openFolds();
}

/// Match visible text across hard breaks and runs of whitespace. Pango ranges
/// still refer to byte offsets in the original UTF-8, not the compact string.
/// If `text` has offsets of its own already, the new ones include them.
fn normalized(a: std.mem.Allocator, text: []const u8, offsets: ?*?[]const u32) ![]const u8 {
    const view = try std.unicode.Utf8View.init(text);
    var it = view.iterator();
    const buf = try a.alloc(u8, text.len);
    const map = if (offsets != null) try a.alloc(u32, text.len + 1) else null;
    var len: usize = 0;
    var space: ?usize = null;
    while (it.nextCodepointSlice()) |bytes| {
        const pos = it.i - bytes.len;
        if (glib.unicharIsspace(try std.unicode.utf8Decode(bytes)) != 0) {
            if (len != 0 and space == null) space = pos;
            continue;
        }
        if (space) |start| {
            if (map) |m| m[len] = @intCast(start);
            buf[len] = ' ';
            len += 1;
            space = null;
        }
        if (map) |m| @memset(m[len..][0..bytes.len], @intCast(pos));
        @memcpy(buf[len..][0..bytes.len], bytes);
        len += bytes.len;
    }
    if (map) |m| {
        m[len] = @intCast(space orelse text.len);
        if (offsets.?.*) |before| for (m[0 .. len + 1]) |*at| {
            at.* = before[at.*];
        };
        offsets.?.* = m[0 .. len + 1];
    }
    return buf[0..len];
}

pub fn locate(root: *gtk.Widget, mark: Mark) ?*gtk.Widget {
    return locateEdge(root, mark, false);
}

pub fn locateEnd(root: *gtk.Widget, mark: Mark) ?*gtk.Widget {
    return locateEdge(root, mark, true);
}

fn locateEdge(root: *gtk.Widget, mark: Mark, last: bool) ?*gtk.Widget {
    var page: Page = .{ .mode = .matching };
    defer page.arena.deinit();
    page.collect(root, null) catch return null;
    const match = page.find(mark) orelse return null;
    for (match.passages) |p| p.openFolds();
    const label = match.passages[if (last) match.passages.len - 1 else 0].label;
    if (!last) _ = caret.point(root, label, @intCast(match.start));
    return reveal(root, label);
}

// The host scrolls the document vertically. A wide table also has its own
// horizontal viewport; keyboard navigation must not leave its cell offscreen.
pub fn reveal(root: *gtk.Widget, label: *gtk.Label) *gtk.Widget {
    const w = label.as(gtk.Widget);
    if (w.getMapped() != 0) {
        if (w.getAncestor(gtk.Viewport.getGObjectType())) |vp| {
            if (vp.isAncestor(root) != 0) gobject.ext.cast(gtk.Viewport, vp).?.scrollTo(w, null);
        }
    }
    return w;
}

const original = "renux-passage-attrs";

pub fn highlighted(label: *gtk.Label) bool {
    return Painted.get(label) != null;
}
const palette = [_]adw.AccentColor{ .yellow, .blue, .pink, .teal, .purple, .orange };

// Attached to the label, never to the document. Keep only offsets, not draft
// strings or pointers into a review model that may be replaced on the next poll.
pub const Span = struct { start: u32, end: u32 };
pub const Painted = struct {
    const Range = struct { start: u32, end: u32, number: usize, first: bool };
    base: ?*pango.AttrList,
    clean: ?*pango.AttrList = null,
    review: ?*pango.AttrList = null,
    selection: ?Span = null,
    ranges: std.ArrayList(Range) = .empty,

    fn get(label: *gtk.Label) ?*Painted {
        return @ptrCast(@alignCast(label.as(gobject.Object).getData(original)));
    }

    fn ensure(label: *gtk.Label) ?*Painted {
        if (get(label)) |existing| return existing;
        const state = gpa.create(Painted) catch return null;
        state.* = .{ .base = if (label.getAttributes()) |list| list.ref() else null };
        // GTK 4.22 sometimes merges label attributes into the shared markup
        // list itself. Retain a clean layer to overwrite old background ranges
        // when shrinking or clearing, without resetting text, links or focus.
        if (label.getUseMarkup() != 0 and std.mem.find(u8, std.mem.span(label.getLabel()), "<a ") == null) {
            const clean = pango.AttrList.new();
            clean.insert(pango.attrBackgroundAlphaNew(1));
            if (label.getLayout().getAttributes()) |attrs| clean.splice(attrs, 0, 0);
            state.clean = clean;
        }
        label.as(gobject.Object).setDataFull(original, state, &free);
        return state;
    }

    // Keep the independently refreshed review layer under the drag highlight.
    fn apply(state: *Painted, label: *gtk.Label) void {
        const under = state.review orelse state.clean orelse state.base;
        if (state.selection) |span| {
            const list = pango.AttrList.copy(under) orelse pango.AttrList.new();
            defer list.unref();
            // As strong as GTK draws the selection of one label.
            var accent: gdk.RGBA = undefined;
            if (label.as(gtk.Widget).getStyleContext().lookupColor("accent_bg_color", &accent) == 0) adw.StyleManager.getDefault().getAccentColor().toRgba(&accent);
            highlight(list, span, accent, 0.3);
            label.setAttributes(list);
        } else {
            label.setAttributes(under);
            if (state.review == null) {
                if (state.clean != null) {
                    _ = label.getLayout();
                    label.setAttributes(state.base);
                }
                label.as(gobject.Object).setData(original, null);
            }
        }
    }

    pub fn select(label: *gtk.Label, span: ?Span) void {
        const state = if (span != null) ensure(label) orelse return else get(label) orelse return;
        if (std.meta.eql(state.selection, span)) return;
        state.selection = span;
        state.apply(label);
    }

    fn free(ptr: ?*anyopaque) callconv(.c) void {
        const state: *Painted = @ptrCast(@alignCast(ptr.?));
        if (state.base) |base| base.unref();
        if (state.clean) |list| list.unref();
        if (state.review) |review| review.unref();
        state.ranges.deinit(gpa);
        gpa.destroy(state);
    }
};

fn channel(value: f32) u16 {
    return @intFromFloat(@round(value * 65535));
}

fn highlight(list: *pango.AttrList, span: Span, color: gdk.RGBA, alpha: f32) void {
    for ([_]*pango.Attribute{
        pango.attrBackgroundNew(channel(color.f_red), channel(color.f_green), channel(color.f_blue)),
        pango.attrBackgroundAlphaNew(channel(alpha)),
    }) |attr| {
        attr.f_start_index = span.start;
        attr.f_end_index = span.end;
        list.change(attr);
    }
}

/// Overlay only background and alpha. Keep the renderer's line heights,
/// syntax colors and inline/link markup; replace the list once per label.
pub fn paint(root: *gtk.Widget, marks: []const Mark) void {
    var page: Page = .{ .mode = if (marks.len == 0) .painted else .matching };
    defer page.arena.deinit();
    page.collect(root, null) catch return;
    for (marks) |mark| {
        const match = page.find(mark) orelse continue;
        for (match.passages, 0..) |*p, i| {
            const state = Painted.ensure(p.label) orelse continue;
            if (p.attrs == null) {
                state.ranges.clearRetainingCapacity();
                p.attrs = pango.AttrList.copy(state.clean orelse state.base) orelse pango.AttrList.new();
            }
            const start = if (i == 0) match.start else p.byte(0);
            const end = if (i + 1 == match.passages.len) match.end else p.byte(p.text.len);
            state.ranges.append(gpa, .{ .start = start, .end = end, .number = mark.number, .first = i == 0 }) catch continue;
            var color: gdk.RGBA = undefined;
            palette[(mark.number -| 1) % palette.len].toRgba(&color);
            highlight(p.attrs.?, .{ .start = start, .end = end }, color, if (mark.sent) 0.18 else 0.28);
        }
    }
    for (page.items.items) |p| {
        const state = Painted.get(p.label) orelse continue;
        if (state.review) |review| review.unref() else if (p.attrs == null) continue;
        state.review = p.attrs;
        if (p.attrs == null) state.ranges.clearRetainingCapacity();
        if (p.figure) |w| Figure.light(w, if (state.ranges.getLastOrNull()) |range| range.number else null);
        state.apply(p.label);
    }
}

/// Resolve gutter targets after paint without reopening folded sections or
/// matching text again. Results are borrowed until the content tree changes.
pub fn markers(root: *gtk.Widget, marks: []const Mark, out: []?*gtk.Widget) void {
    @memset(out, null);
    const count = @min(out.len, marks.len);
    if (count == 0) return;
    var page: Page = .{ .mode = .painted };
    defer page.arena.deinit();
    page.collect(root, null) catch return;
    for (page.items.items) |p| {
        const state = Painted.get(p.label) orelse continue;
        for (state.ranges.items) |range| {
            if (!range.first) continue;
            for (marks[0..count], 0..) |mark, i| {
                if (out[i] == null and mark.number == range.number) out[i] = p.label.as(gtk.Widget);
            }
        }
    }
}

/// Where the painted passage with this number begins.
pub fn anchor(root: *gtk.Widget, number: usize) ?struct { at: *gtk.Widget, byte: u32 } {
    var page: Page = .{ .mode = .painted };
    defer page.arena.deinit();
    page.collect(root, null) catch return null;
    for (page.items.items) |p| {
        const state = Painted.get(p.label) orelse continue;
        for (state.ranges.items) |range| if (range.first and range.number == number) {
            const hidden = p.figure != null and p.label.as(gtk.Widget).getMapped() == 0;
            return .{ .at = if (hidden) p.figure.? else p.label.as(gtk.Widget), .byte = range.start };
        };
    }
    return null;
}

fn excluded(w: *gtk.Widget) bool {
    return w.hasCssClass("md-review") != 0 or w.hasCssClass("md-metadata") != 0;
}

pub fn pickedLabel(root: *gtk.Widget, x: f64, y: f64) ?*gtk.Label {
    var current = root.pick(x, y, .{});
    var label: ?*gtk.Label = null;
    while (current) |w| : (current = w.getParent()) {
        if (excluded(w)) return null;
        if (gobject.ext.cast(gtk.Label, w)) |l| label = l;
        if (w == root) break;
    }
    return if (label != null and label.?.getSelectable() != 0) label else null;
}

/// The same, also for a figure, which has no words to pick.
pub fn pickedPassage(root: *gtk.Widget, x: f64, y: f64) ?*gtk.Label {
    return pickedLabel(root, x, y) orelse Figure.at(root, x, y);
}

/// Coordinates are relative to the rendered content root. With an empty marks
/// slice all currently painted numbers are eligible. Last-painted range wins.
pub fn hit(root: *gtk.Widget, marks: []const Mark, x: f64, y: f64) ?usize {
    const label = pickedLabel(root, x, y) orelse return null;
    var byte: c_int = 0;
    var trailing: c_int = 0;
    if (!layoutIndex(root, label, x, y, &byte, &trailing)) return null;
    return numberAt(label, byte, marks);
}

pub fn noteAtCaret(root: *gtk.Widget) ?usize {
    const box = caret.current(root) orelse return null;
    return numberAt(box.label, box.byte, &.{});
}

fn numberAt(label: *gtk.Label, byte: c_int, marks: []const Mark) ?usize {
    const state = Painted.get(label) orelse return null;
    var it = std.mem.reverseIterator(state.ranges.items);
    while (it.next()) |range| {
        if (byte < range.start or byte >= range.end) continue;
        if (marks.len == 0) return range.number;
        for (marks) |mark| if (mark.number == range.number) return mark.number;
    }
    return null;
}

/// Pango units as pixels.
pub fn pixels(units: c_int) f64 {
    return @as(f64, @floatFromInt(units)) / pango.SCALE;
}

/// Where a label's corner is in the viewport, when some of the label is in sight.
pub fn inSight(label: *gtk.Label, vp: *gtk.Widget) ?selection.Point {
    const w = label.as(gtk.Widget);
    var at: selection.Point = .{ .x = 0, .y = 0 };
    if (w.getMapped() == 0 or w.translateCoordinates(vp, 0, 0, &at.x, &at.y) == 0) return null;
    if (at.y >= @as(f64, @floatFromInt(vp.getHeight())) or at.y + @as(f64, @floatFromInt(w.getHeight())) <= 0) return null;
    return at;
}

pub fn layoutIndex(root: *gtk.Widget, label: *gtk.Label, x: f64, y: f64, byte: *c_int, trailing: *c_int) bool {
    const w = label.as(gtk.Widget);
    var lx: f64 = 0;
    var ly: f64 = 0;
    if (root.translateCoordinates(w, x, y, &lx, &ly) == 0) return false;
    var ox: c_int = 0;
    var oy: c_int = 0;
    label.getLayoutOffsets(&ox, &oy);
    const px = (lx - @as(f64, @floatFromInt(ox))) * pango.SCALE;
    const py = (ly - @as(f64, @floatFromInt(oy))) * pango.SCALE;
    return label.getLayout().xyToIndex(std.math.lossyCast(c_int, px), std.math.lossyCast(c_int, py), byte, trailing) != 0;
}

test "Markdown passages keep native selection, links, styles and folded matches" {
    if (std.c.getenv("RENUX_MARKDOWN_TEST") == null) return error.SkipZigTest;
    adw.init();
    const window = gtk.Window.new();
    defer window.destroy();
    const box = gtk.Box.new(.vertical, 0);
    const root = box.as(gtk.Widget);
    window.setChild(root);
    selection.watch(root, null, &struct {
        fn changed(_: ?*anyopaque) void {}
    }.changed);
    try std.testing.expect(selection.step(root, false) == null);
    try std.testing.expect(selection.selected(root) == null);
    const h = gtk.Label.new("Überblick");
    h.as(gtk.Widget).addCssClass("md-heading");
    h.setSelectable(1);
    box.append(h.as(gtk.Widget));
    box.append(gtk.Button.newWithLabel("Copy").as(gtk.Widget));
    const label = gtk.Label.new(null);
    const markup = "🎉 <b>Grüße</b>! Next <a href='https://example.org'>line</a>.";
    label.setMarkup(markup);
    label.setSelectable(1);
    const base = pango.AttrList.new();
    defer base.unref();
    base.insert(pango.attrLineHeightNew(1.25));
    label.setAttributes(base);
    box.append(label.as(gtk.Widget));
    label.selectRegion(7, 2);
    selection.finishYank(root);
    const current = selection.selected(root).?;
    try std.testing.expectEqualStrings("Grüße", current.quote);
    try std.testing.expectEqualStrings("Überblick", current.context);
    const marks = [_]Mark{
        .{ .quote = current.quote, .context = current.context, .number = 1 },
        .{ .quote = "Next line", .number = 2, .sent = true },
    };
    paint(root, &marks);
    const first = label.getAttributes().?.ref();
    defer first.unref();
    try std.testing.expect(first.equal(base) == 0);
    paint(root, &marks);
    try std.testing.expect(first.equal(label.getAttributes().?) != 0);
    try std.testing.expectEqualStrings(markup, std.mem.span(label.getLabel()));
    try std.testing.expectEqualStrings("Grüße", selection.selected(root).?.quote);
    try std.testing.expect(selection.step(root, false) == label.as(gtk.Widget));
    h.selectRegion(0, -1);
    selection.restore(root);
    try std.testing.expectEqualStrings("Next line.", selection.selected(root).?.quote);
    var targets: [2]?*gtk.Widget = undefined;
    markers(root, &marks, &targets);
    for (targets) |target| try std.testing.expect(target == label.as(gtk.Widget));
    try std.testing.expect(hit(root, &marks, 0, 0) == null);
    try std.testing.expect(selection.step(root, true) == label.as(gtk.Widget));
    try std.testing.expectEqualStrings("🎉 Grüße!", selection.selected(root).?.quote);
    paint(root, &.{});
    try std.testing.expect(label.getAttributes().?.equal(base) != 0);

    // Inline review controls are not document text, even when selectable.
    const panel = gtk.Box.new(.vertical, 0);
    panel.as(gtk.Widget).addCssClass("md-review");
    const editor = gtk.Label.new("Review");
    editor.setSelectable(1);
    panel.append(editor.as(gtk.Widget));
    box.insertChildAfter(panel.as(gtk.Widget), h.as(gtk.Widget));
    selection.visual(root);
    try std.testing.expect(selection.isVisual(root));
    try std.testing.expect(selection.step(root, true) == h.as(gtk.Widget));
    try std.testing.expect(selection.step(root, true) == null);
    const multi = selection.selected(root).?;
    try std.testing.expectEqualStrings("Überblick\n🎉 Grüße!", multi.quote);
    try std.testing.expect(multi.label == h and multi.last == label);
    const across: Mark = .{ .quote = "Überblick  🎉\nGrüße!", .context = multi.context, .number = 8 };
    paint(root, &.{across});
    try std.testing.expect(locate(root, across) == h.as(gtk.Widget));
    try std.testing.expectEqual(8, numberAt(h, 0, &.{}).?);
    try std.testing.expectEqual(8, numberAt(label, 0, &.{}).?);
    try std.testing.expect(numberAt(label, @intCast(std.mem.len(label.getText())), &.{}) == null);
    try std.testing.expect(locateEnd(root, across) == label.as(gtk.Widget));
    markers(root, &.{across}, &targets);
    try std.testing.expect(targets[0] == h.as(gtk.Widget));
    try std.testing.expect(Painted.get(editor) == null);
    try std.testing.expect(selection.step(root, false) == label.as(gtk.Widget));
    try std.testing.expectEqualStrings("🎉 Grüße!", selection.selected(root).?.quote);
    selection.clear(root);
    try std.testing.expect(!selection.isVisual(root) and selection.selected(root) == null);
    try std.testing.expect(Painted.get(label).?.ranges.items.len == 1);
    paint(root, &.{});
    try std.testing.expect(label.getAttributes().?.equal(base) != 0);

    const expander = gtk.Expander.new("Details");
    const folded = gtk.Label.new("line\n  two\u{a0}…");
    folded.setSelectable(1);
    expander.setChild(folded.as(gtk.Widget));
    box.append(expander.as(gtk.Widget));
    try std.testing.expect(locate(root, .{ .quote = "line", .number = 1 }) == null);
    // A repeated phrase keeps the match it was written on, until their number changes.
    try std.testing.expect(locate(root, .{ .quote = "line", .number = 1, .place = .{ .occurrence = 1, .occurrences = 2 } }) == label.as(gtk.Widget));
    try std.testing.expect(locate(root, .{ .quote = "line", .number = 1, .place = .{ .occurrence = 2, .occurrences = 3 } }) == null);
    label.selectRegion(14, 18);
    try std.testing.expectEqual(Place{ .occurrence = 1, .occurrences = 2 }, placeOf(root, selection.selected(root).?));
    try std.testing.expect(locate(root, .{ .quote = "line two", .number = 1, .context = "Other" }) == null);
    const mark: Mark = .{ .quote = "line two …", .number = 7 };
    paint(root, &.{mark});
    markers(root, &.{mark}, &targets);
    try std.testing.expect(targets[0] == folded.as(gtk.Widget) and targets[1] == null);
    try std.testing.expect(expander.getExpanded() == 0);
    try std.testing.expect(folded.getAttributes() != null);
    paint(root, &.{});
    try std.testing.expect(folded.as(gobject.Object).getData(original) == null);
    try std.testing.expect(locate(root, mark) == folded.as(gtk.Widget));
    try std.testing.expect(expander.getExpanded() != 0);
}

test "Markdown GTK integration: comments quote formulas as the other side shows them" {
    if (std.c.getenv("RENUX_MARKDOWN_TEST") == null) return error.SkipZigTest;
    adw.init();
    const window = gtk.Window.new();
    defer window.destroy();
    const text = "A **map** \\(C_i\\) — and <  $\\pi_{pk}$.\n\n- $x$ \\\\(is) $5";
    const page = @import("renderer.zig").renderWith(text, .{ .plain_quotes = true });
    window.setChild(page);
    const label = gobject.ext.cast(gtk.Label, page.getFirstChild().?).?;
    const shown = std.mem.span(label.getText());
    try std.testing.expectEqualStrings("A map Ci — and <  πpk.", shown);

    var quoting: Page = .{ .mode = .quoting };
    defer quoting.arena.deinit();
    try quoting.collect(page, null);
    try std.testing.expectEqual(2, quoting.items.items.len);
    try std.testing.expectEqualStrings("A map (C_i) — and <  $\\pi_{pk}$.", quoting.items.items[0].text);
    try std.testing.expectEqualStrings("$x$ \\(is) $5", quoting.items.items[1].text);
    const formula: u32 = @intCast(std.mem.find(u8, shown, "Ci").?);
    try std.testing.expectEqual(formula, Quoted.begin(label, formula + 1));
    try std.testing.expectEqual(formula + 2, Quoted.begin(label, formula + 2));

    paint(page, &.{.{ .quote = "(C_i) — and < $\\pi_{pk}$", .number = 1 }});
    const range = (Painted.get(label) orelse return error.NotFound).ranges.items[0];
    try std.testing.expectEqualStrings("Ci — and <  πpk", shown[range.start..range.end]);
    try std.testing.expectEqual(formula, anchor(page, 1).?.byte);

    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const picked: Selection = .{ .label = label, .last = label, .start = formula + 1, .end = @intCast(shown.len - 2), .quote = "", .context = "" };
    const quote = try selection.quoted(arena.allocator(), page, picked);
    try std.testing.expectEqualStrings("(C_i) — and <  $\\pi_{pk}$", quote.quote);
    try std.testing.expectEqual(formula, quote.start);

    // The Markdown host knows a few symbols, also in the heading that a comment is under.
    const document = @import("renderer.zig").renderWith("# Area $x_i^2$\n\n" ++ text, .{});
    window.setChild(document);
    const body = gobject.ext.cast(gtk.Label, document.getFirstChild().?.getNextSibling().?).?;
    const note = try selection.quoted(arena.allocator(), document, .{ .label = body, .last = body, .start = picked.start, .end = picked.end, .quote = "", .context = "" });
    try std.testing.expectEqualStrings("(C_i) — and <  π_{pk}", note.quote);
    try std.testing.expectEqualStrings("Area x_i²", note.context);
    try std.testing.expectEqual(Place{ .occurrence = 1, .occurrences = 1 }, placeOf(document, note));
    paint(document, &.{.{ .quote = note.quote, .context = note.context, .number = 1 }});
    try std.testing.expectEqual(formula, anchor(document, 1).?.byte);
}
