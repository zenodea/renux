//! Search the text GTK displays, not the Markdown source or review notes.
const std = @import("std");
const gtk = @import("gtk");
const gdk = @import("gdk");
const glib = @import("glib");
const icons = @import("../../icons/icons.zig");
const TermView = @import("../../terminal/termview.zig").TermView;
const passages = @import("passages.zig");
const selection = @import("selection.zig");
const caret = @import("caret.zig");
const gpa = std.heap.c_allocator;

pub const Search = struct {
    tv: *TermView,
    bar: *gtk.Widget,
    direction: *gtk.Label,
    entry: *gtk.Entry,
    count: *gtk.Label,
    reveal: *gtk.Revealer,
    root: ?*gtk.Widget = null,
    backwards: bool = false,
    index: usize = 0,
    /// Where the reading cursor was when the search began: typing more letters looks from there.
    origin: Position = .{},
    reload_idle: c_uint = 0,

    pub fn create(tv: *TermView, parent: *gtk.Box) *Search {
        const s = gpa.create(Search) catch @panic("out of memory");
        const row = gtk.Box.new(.horizontal, 2);
        s.* = .{ .tv = tv, .bar = row.as(gtk.Widget), .direction = gtk.Label.new("/"), .entry = gtk.Entry.new(), .count = gtk.Label.new(""), .reveal = gtk.Revealer.new() };
        s.bar.setMarginStart(10);
        s.bar.setMarginEnd(10);
        s.direction.setWidthChars(2);
        s.direction.setMnemonicWidget(s.entry.as(gtk.Widget));
        row.append(s.direction.as(gtk.Widget));
        s.entry.as(gtk.Widget).setHexpand(1);
        s.entry.as(gtk.Widget).setValign(.center);
        s.entry.as(gtk.Editable).setWidthChars(5);
        s.entry.setInputHints(.{ .no_spellcheck = true });
        _ = gtk.Editable.signals.changed.connect(s.entry, *Search, &changed, s, .{});
        _ = gtk.Entry.signals.activate.connect(s.entry, *Search, &accept, s, .{});
        const keys = gtk.EventControllerKey.new();
        keys.as(gtk.EventController).setPropagationPhase(.capture);
        _ = gtk.EventControllerKey.signals.key_pressed.connect(keys, *Search, &keyed, s, .{});
        s.entry.as(gtk.Widget).addController(keys.as(gtk.EventController));
        row.append(s.entry.as(gtk.Widget));
        s.count.as(gtk.Widget).addCssClass("find-count");
        row.append(s.count.as(gtk.Widget));
        inline for (.{ .{ icons.Kind.up, "Previous match", &previous }, .{ icons.Kind.down, "Next match", &next }, .{ icons.Kind.close, "Close search (Escape)", &dismiss } }) |b| {
            const button = icons.button(b[0], b[1], null);
            button.as(gtk.Accessible).updateProperty(.label, @as([*:0]const u8, b[1]), @as(c_int, -1));
            button.as(gtk.Widget).setSizeRequest(44, 44);
            button.as(gtk.Widget).setFocusOnClick(0);
            _ = gtk.Button.signals.clicked.connect(button, *Search, b[2], s, .{});
            row.append(button.as(gtk.Widget));
        }
        // Slides in from the top edge.
        s.reveal.setTransitionType(.slide_down);
        s.reveal.setTransitionDuration(140);
        s.reveal.setChild(s.bar);
        parent.append(s.reveal.as(gtk.Widget));
        return s;
    }

    pub fn isOpen(s: *const Search) bool {
        return s.reveal.getRevealChild() != 0;
    }

    pub fn destroy(s: *Search) void {
        if (s.reload_idle != 0) _ = glib.Source.remove(s.reload_idle);
        gpa.destroy(s);
    }

    /// The old tree may already be gone. Only the ordinal survives a render;
    /// let Document restore its scroll position or follow a heading link.
    pub fn load(s: *Search, root: *gtk.Widget) void {
        s.root = root;
        // Under X11, destroying the old GtkLabel releases PRIMARY asynchronously.
        // Wait for that event before selecting in the replacement tree.
        if (s.isOpen() and s.reload_idle == 0) s.reload_idle = glib.idleAdd(&reloaded, s);
    }

    fn reloaded(data: ?*anyopaque) callconv(.c) c_int {
        const s: *Search = @ptrCast(@alignCast(data.?));
        s.reload_idle = 0;
        if (s.isOpen()) s.update(.{ .nth = s.index }, false);
        return 0;
    }

    pub fn open(s: *Search, backwards: bool) void {
        s.backwards = backwards;
        if (s.root) |root| s.origin = .ofCaret(root);
        s.direction.setText(if (backwards) "?" else "/");
        const title: [*:0]const u8 = if (backwards) "Find backwards" else "Find in document";
        s.entry.setPlaceholderText(title);
        s.entry.as(gtk.Accessible).updateProperty(.label, title, @as(c_int, -1));
        s.reveal.setRevealChild(1);
        _ = s.entry.as(gtk.Widget).grabFocus();
        // Transfer PRIMARY to the entry before clearing a native label selection.
        s.entry.as(gtk.Editable).selectRegion(0, -1);
        if (s.root) |root| selection.clear(root);
    }

    pub fn close(s: *Search) bool {
        if (!s.isOpen()) return false;
        _ = s.tv.widget().grabFocus();
        s.reveal.setRevealChild(0);
        s.entry.as(gtk.Editable).setText("");
        s.count.setText("");
        if (s.root) |root| selection.clear(root);
        return true;
    }

    pub fn repeat(s: *Search, reverse: bool) bool {
        if (!s.isOpen() or s.entry.as(gtk.Editable).getText()[0] == 0) return false;
        const root = s.root orelse return false;
        s.update(.{ .near = .{ .from = .ofCaret(root), .backwards = s.backwards != reverse, .past = true } }, true);
        s.origin = .ofCaret(root);
        return true;
    }

    fn update(s: *Search, want: Want, scroll: bool) void {
        const root = s.root orelse return;
        const query = s.entry.as(gtk.Editable).getText();
        const results = find(root, query, want);
        s.index = results.index;
        var buf: [48]u8 = undefined;
        const text = if (query[0] == 0)
            ""
        else if (results.total == 0)
            "0/0"
        else
            std.fmt.bufPrintSentinel(&buf, "{d}/{d}", .{ s.index + 1, results.total }, 0) catch "";
        s.count.setText(text.ptr);
        if (!scroll) {
            // Don't take the primary selection from an editor on a live reload.
            const focus = (s.bar.getRoot() orelse return).getFocus() orelse return;
            if (focus != s.tv.widget() and (focus.isAncestor(s.bar) == 0 or s.entry.as(gtk.Editable).getSelectionBounds(null, null) != 0)) return;
        }
        const hit = results.hit orelse return selection.clear(root);
        // A closed section's body is outside the widget tree until it opens.
        const folded = hit.label.as(gtk.Widget).isAncestor(root) == 0;
        if (folded) {
            if (!scroll) return selection.clear(root);
            unfold(root, hit.label);
        }
        selection.prepareMatch(root);
        hit.select();
        const doc = switch (s.tv.view orelse return) {
            .rip => |r| {
                if (scroll) r.revealMatch(hit.label, hit.start);
                return;
            },
            .markdown => |d| d,
            else => return,
        };
        doc.syncCaret();
        if (scroll) {
            // The section just opened has no size yet.
            const point = if (folded) null else caret.point(root, hit.label, hit.start);
            if (point) |box| doc.revealLine(box) else doc.scrollToByte(hit.label, @intCast(hit.start));
        }
    }

    fn changed(_: *gtk.Entry, s: *Search) callconv(.c) void {
        if (s.isOpen()) s.update(.{ .near = .{ .from = s.origin, .backwards = s.backwards } }, true);
    }

    fn accept(_: *gtk.Entry, s: *Search) callconv(.c) void {
        if (s.entry.as(gtk.Editable).getText()[0] == 0) {
            _ = s.close();
            return;
        }
        if (s.tv.view) |view| if (view == .rip) {
            _ = s.repeat(false);
            return;
        };
        // Enter accepts the preview without skipping it. Return the keyboard
        // to the document so n/N, copy and comment work on this selection.
        _ = s.tv.widget().grabFocus();
        s.update(.{ .nth = s.index }, true);
    }

    fn keyed(_: *gtk.EventControllerKey, key: c_uint, _: c_uint, mods: gdk.ModifierType, s: *Search) callconv(.c) c_int {
        if (key == gdk.KEY_Escape) return @intFromBool(s.close());
        if ((key == gdk.KEY_Return or key == gdk.KEY_KP_Enter) and mods.shift_mask) {
            _ = s.repeat(true);
            return 1;
        }
        return 0;
    }

    fn previous(_: *gtk.Button, s: *Search) callconv(.c) void {
        _ = s.repeat(!s.backwards);
    }
    fn next(_: *gtk.Button, s: *Search) callconv(.c) void {
        _ = s.repeat(s.backwards);
    }
    fn dismiss(_: *gtk.Button, s: *Search) callconv(.c) void {
        _ = s.close();
    }
};

const Hit = struct {
    label: *gtk.Label,
    start: c_int,
    end: c_int,

    fn select(hit: Hit) void {
        // GRegex returns byte positions in the original UTF-8. GtkLabel takes
        // character offsets. Convert just the chosen hit, even in long code.
        const text = hit.label.getText();
        hit.label.selectRegion(@intCast(glib.utf8Strlen(text, hit.start)), @intCast(glib.utf8Strlen(text, hit.end)));
    }
};

/// A place in the rendered text. Count labels in reading order rather than keep
/// one: a live reload replaces them all.
const Position = struct {
    label: usize = 0,
    byte: c_int = 0,

    fn ofCaret(root: *gtk.Widget) Position {
        const box = caret.current(root) orelse return .{};
        var page: passages.Page = .{ .mode = .all };
        defer page.arena.deinit();
        page.collect(root, null) catch return .{};
        for (page.items.items, 0..) |p, i| if (p.label == box.label) return .{ .label = i, .byte = box.byte };
        return .{};
    }

    fn order(a: Position, b: Position) std.math.Order {
        return if (a.label != b.label) std.math.order(a.label, b.label) else std.math.order(a.byte, b.byte);
    }
};

/// A match by its number, or the first one from a position on. `past` skips one right at it.
/// Both wrap around when nothing is left.
const Want = union(enum) {
    nth: usize,
    near: struct { from: Position, backwards: bool = false, past: bool = false },
};

// Walk afresh when stepping: expanders can close and media can be replaced
// without a document reload. Keep only one borrowed label, never a hit list.
const Results = struct {
    total: usize = 0,
    index: usize = 0,
    hit: ?Hit = null,
    reached: bool = false,

    /// Whether the next match in reading order is a better answer than the one kept so far.
    fn better(r: *Results, want: Want, at: Position) bool {
        switch (want) {
            .nth => |n| return r.total == 0 or r.total == n,
            .near => |near| {
                const order = at.order(near.from);
                const reached = if (order == .eq) !near.past else (order == .lt) == near.backwards;
                defer r.reached = r.reached or reached;
                // Backwards takes the last one before the cursor, or the last of all.
                if (near.backwards) return reached or !r.reached;
                return r.total == 0 or (reached and !r.reached);
            },
        }
    }
};

fn find(root: *gtk.Widget, query: [*:0]const u8, want: Want) Results {
    var results: Results = .{};
    if (query[0] == 0) return results;
    const pattern = compile(query) orelse return results;
    defer pattern.unref();
    var page: passages.Page = .{ .mode = .all };
    defer page.arena.deinit();
    page.collect(root, null) catch return results;
    for (page.items.items, 0..) |p, i| {
        var info: *glib.MatchInfo = undefined;
        var matched = pattern.match(p.label.getText(), .{}, &info);
        defer info.free();
        while (matched != 0) : (matched = info.next(null)) {
            var hit: Hit = .{ .label = p.label, .start = 0, .end = 0 };
            if (info.fetchPos(0, &hit.start, &hit.end) == 0) break;
            if (results.better(want, .{ .label = i, .byte = hit.start })) {
                results.hit = hit;
                results.index = results.total;
            }
            results.total += 1;
        }
    }
    return results;
}

/// The query as typed, except that a space matches any whitespace, as it does for notes.
fn compile(query: [*:0]const u8) ?*glib.Regex {
    const literal = glib.Regex.escapeString(query, -1);
    defer glib.free(literal);
    var pattern: std.ArrayList(u8) = .empty;
    defer pattern.deinit(gpa);
    const view = std.unicode.Utf8View.init(std.mem.span(literal)) catch return null;
    var it = view.iterator();
    var space = false;
    while (it.nextCodepointSlice()) |bytes| {
        const was_space = space;
        space = glib.unicharIsspace(std.unicode.utf8Decode(bytes) catch return null) != 0;
        if (space and was_space) continue;
        pattern.appendSlice(gpa, if (space) "[\\s\\p{Z}]+" else bytes) catch return null;
    }
    const z = gpa.dupeSentinel(u8, pattern.items, 0) catch return null;
    defer gpa.free(z);
    return glib.Regex.new(z.ptr, .{ .caseless = true }, .{}, null);
}

fn unfold(root: *gtk.Widget, label: *gtk.Label) void {
    var page: passages.Page = .{ .mode = .all };
    defer page.arena.deinit();
    page.collect(root, null) catch return;
    for (page.items.items) |p| if (p.label == label) {
        var fold = p.fold;
        while (fold) |closed| : (fold = closed.parent) closed.expander.setExpanded(1);
    };
}

test "a search starts at the cursor, repeats past it and wraps" {
    const matches = [_]Position{ .{ .byte = 3 }, .{ .label = 2, .byte = 5 }, .{ .label = 2, .byte = 9 } };
    const Case = struct { want: Want, index: usize };
    for ([_]Case{
        .{ .want = .{ .nth = 1 }, .index = 1 },
        .{ .want = .{ .nth = 7 }, .index = 0 },
        .{ .want = .{ .near = .{ .from = .{ .label = 2, .byte = 5 } } }, .index = 1 },
        .{ .want = .{ .near = .{ .from = .{ .label = 2, .byte = 5 }, .past = true } }, .index = 2 },
        .{ .want = .{ .near = .{ .from = .{ .label = 2, .byte = 9 }, .past = true } }, .index = 0 },
        .{ .want = .{ .near = .{ .from = .{ .label = 1 }, .backwards = true } }, .index = 0 },
        .{ .want = .{ .near = .{ .from = .{ .label = 2, .byte = 9 }, .backwards = true, .past = true } }, .index = 1 },
        .{ .want = .{ .near = .{ .from = .{}, .backwards = true, .past = true } }, .index = 2 },
    }) |case| {
        var r: Results = .{};
        for (matches) |at| {
            if (r.better(case.want, at)) r.index = r.total;
            r.total += 1;
        }
        try std.testing.expectEqual(case.index, r.index);
    }
}

test "Markdown search uses visible text, Unicode offsets and literal queries" {
    if (std.c.getenv("RENUX_MARKDOWN_TEST") == null) return error.SkipZigTest;
    @import("adw").init();
    const window = gtk.Window.new();
    defer window.destroy();
    const box = gtk.Box.new(.vertical, 0);
    const root = box.as(gtk.Widget);
    window.setChild(root);
    const title = gtk.Label.new(null);
    title.setMarkup("🌱 <b>É</b>té.\u{a0}Été!");
    title.setSelectable(1);
    box.append(title.as(gtk.Widget));
    box.append(gtk.Label.new("été").as(gtk.Widget));
    for ([_][*:0]const u8{ "md-review", "md-metadata", "hidden" }, 0..) |class, i| {
        const section = gtk.Box.new(.vertical, 0);
        section.as(gtk.Widget).addCssClass(class);
        if (i == 2) section.as(gtk.Widget).setVisible(0);
        const child = gtk.Label.new("été");
        child.setSelectable(1);
        section.append(child.as(gtk.Widget));
        box.append(section.as(gtk.Widget));
    }
    const details = gtk.Expander.new("Details");
    const folded = gtk.Label.new("ÉTÉ");
    folded.setSelectable(1);
    details.setChild(folded.as(gtk.Widget));
    box.append(details.as(gtk.Widget));
    const first: Want = .{ .nth = 0 };
    try std.testing.expectEqual(0, find(root, "", first).total);
    try std.testing.expectEqual(0, find(root, "b>", first).total);
    try std.testing.expectEqual(1, find(root, "été.", first).total);
    // A typed space also matches a non-breaking one.
    try std.testing.expectEqual(1, find(root, "été. é", first).total);
    const second = find(root, "été", .{ .nth = 1 });
    try std.testing.expectEqual(3, second.total);
    try std.testing.expectEqual(1, second.index);
    second.hit.?.select();
    var lo: c_int = 0;
    var hi: c_int = 0;
    try std.testing.expect(title.getSelectionBounds(&lo, &hi) != 0);
    try std.testing.expectEqual(7, lo);
    try std.testing.expectEqual(10, hi);
    try std.testing.expectEqual(0, find(root, "ÉTÉ", .{ .nth = 3 }).index);
    // Text in a closed section is found, and its section opens to show it.
    const last = find(root, "été", .{ .near = .{ .from = .{}, .backwards = true, .past = true } }).hit.?;
    try std.testing.expect(last.label == folded and folded.as(gtk.Widget).isAncestor(root) == 0);
    unfold(root, last.label);
    try std.testing.expect(details.getExpanded() != 0 and folded.as(gtk.Widget).isAncestor(root) != 0);
}
