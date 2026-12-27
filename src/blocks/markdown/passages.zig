//! Native selections and review highlights on a rendered Markdown content tree.
//! No widget references survive a render, and comments never become markup.
const std = @import("std");
const gtk = @import("gtk");
const adw = @import("adw");
const gdk = @import("gdk");
const glib = @import("glib");
const gobject = @import("gobject");
const pango = @import("pango");
const caret = @import("caret.zig");
const Place = @import("drafts.zig").Place;
const Quoted = @import("math.zig").Quoted;
const gpa = std.heap.c_allocator;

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
const Passage = struct {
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
fn reveal(root: *gtk.Widget, label: *gtk.Label) *gtk.Widget {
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
const Span = struct { start: u32, end: u32 };
const Painted = struct {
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

    fn select(label: *gtk.Label, span: ?Span) void {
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
pub fn inSight(label: *gtk.Label, vp: *gtk.Widget) ?Point {
    const w = label.as(gtk.Widget);
    var at: Point = .{ .x = 0, .y = 0 };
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

test "Markdown passages keep native selection, links, styles and folded matches" {
    if (std.c.getenv("RENUX_MARKDOWN_TEST") == null) return error.SkipZigTest;
    adw.init();
    const window = gtk.Window.new();
    defer window.destroy();
    const box = gtk.Box.new(.vertical, 0);
    const root = box.as(gtk.Widget);
    window.setChild(root);
    watch(root, null, &struct {
        fn changed(_: ?*anyopaque) void {}
    }.changed);
    try std.testing.expect(step(root, false) == null);
    try std.testing.expect(selected(root) == null);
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
    finishYank(root);
    const current = selected(root).?;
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
    try std.testing.expectEqualStrings("Grüße", selected(root).?.quote);
    try std.testing.expect(step(root, false) == label.as(gtk.Widget));
    h.selectRegion(0, -1);
    restore(root);
    try std.testing.expectEqualStrings("Next line.", selected(root).?.quote);
    var targets: [2]?*gtk.Widget = undefined;
    markers(root, &marks, &targets);
    for (targets) |target| try std.testing.expect(target == label.as(gtk.Widget));
    try std.testing.expect(hit(root, &marks, 0, 0) == null);
    try std.testing.expect(step(root, true) == label.as(gtk.Widget));
    try std.testing.expectEqualStrings("🎉 Grüße!", selected(root).?.quote);
    paint(root, &.{});
    try std.testing.expect(label.getAttributes().?.equal(base) != 0);

    // Inline review controls are not document text, even when selectable.
    const panel = gtk.Box.new(.vertical, 0);
    panel.as(gtk.Widget).addCssClass("md-review");
    const editor = gtk.Label.new("Review");
    editor.setSelectable(1);
    panel.append(editor.as(gtk.Widget));
    box.insertChildAfter(panel.as(gtk.Widget), h.as(gtk.Widget));
    visual(root);
    try std.testing.expect(isVisual(root));
    try std.testing.expect(step(root, true) == h.as(gtk.Widget));
    try std.testing.expect(step(root, true) == null);
    const multi = selected(root).?;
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
    try std.testing.expect(step(root, false) == label.as(gtk.Widget));
    try std.testing.expectEqualStrings("🎉 Grüße!", selected(root).?.quote);
    clear(root);
    try std.testing.expect(!isVisual(root) and selected(root) == null);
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
    try std.testing.expectEqual(Place{ .occurrence = 1, .occurrences = 2 }, placeOf(root, selected(root).?));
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
    const selection: Selection = .{ .label = label, .last = label, .start = formula + 1, .end = @intCast(shown.len - 2), .quote = "", .context = "" };
    const quote = try quoted(arena.allocator(), page, selection);
    try std.testing.expectEqualStrings("(C_i) — and <  $\\pi_{pk}$", quote.quote);
    try std.testing.expectEqual(formula, quote.start);

    // The Markdown host knows a few symbols, also in the heading that a comment is under.
    const document = @import("renderer.zig").renderWith("# Area $x_i^2$\n\n" ++ text, .{});
    window.setChild(document);
    const body = gobject.ext.cast(gtk.Label, document.getFirstChild().?.getNextSibling().?).?;
    const note = try quoted(arena.allocator(), document, .{ .label = body, .last = body, .start = selection.start, .end = selection.end, .quote = "", .context = "" });
    try std.testing.expectEqualStrings("(C_i) — and <  π_{pk}", note.quote);
    try std.testing.expectEqualStrings("Area x_i²", note.context);
    try std.testing.expectEqual(Place{ .occurrence = 1, .occurrences = 1 }, placeOf(document, note));
    paint(document, &.{.{ .quote = note.quote, .context = note.context, .number = 1 }});
    try std.testing.expectEqual(formula, anchor(document, 1).?.byte);
}
