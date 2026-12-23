//! Search the text GTK displays, not the Markdown source or review notes.
const std = @import("std");
const gtk = @import("gtk");
const gdk = @import("gdk");
const glib = @import("glib");
const gobject = @import("gobject");
const icons = @import("../icons/icons.zig");
const TermView = @import("../terminal/termview.zig").TermView;
const passages = @import("md_passages.zig");
const gpa = std.heap.c_allocator;

pub const Search = struct {
    tv: *TermView,
    bar: *gtk.Widget,
    direction: *gtk.Label,
    entry: *gtk.Entry,
    count: *gtk.Label,
    root: ?*gtk.Widget = null,
    backwards: bool = false,
    index: usize = 0,
    reload_idle: c_uint = 0,

    pub fn create(tv: *TermView, parent: *gtk.Box) *Search {
        const s = gpa.create(Search) catch @panic("out of memory");
        const row = gtk.Box.new(.horizontal, 2);
        s.* = .{ .tv = tv, .bar = row.as(gtk.Widget), .direction = gtk.Label.new("/"), .entry = gtk.Entry.new(), .count = gtk.Label.new("") };
        s.bar.setVisible(0);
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
        parent.append(s.bar);
        return s;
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
        if (s.bar.getVisible() != 0 and s.reload_idle == 0) s.reload_idle = glib.idleAdd(&reloaded, s);
    }

    fn reloaded(data: ?*anyopaque) callconv(.c) c_int {
        const s: *Search = @ptrCast(@alignCast(data.?));
        s.reload_idle = 0;
        if (s.bar.getVisible() != 0) s.update(s.index, false);
        return 0;
    }

    pub fn open(s: *Search, backwards: bool) void {
        s.backwards = backwards;
        s.direction.setText(if (backwards) "?" else "/");
        const title: [*:0]const u8 = if (backwards) "Find backwards" else "Find in document";
        s.entry.setPlaceholderText(title);
        s.entry.as(gtk.Accessible).updateProperty(.label, title, @as(c_int, -1));
        s.bar.setVisible(1);
        _ = s.entry.as(gtk.Widget).grabFocus();
        // Transfer PRIMARY to the entry before clearing a native label selection.
        s.entry.as(gtk.Editable).selectRegion(0, -1);
        if (s.root) |root| passages.clear(root);
    }

    pub fn close(s: *Search) bool {
        if (s.bar.getVisible() == 0) return false;
        _ = s.tv.widget().grabFocus();
        s.bar.setVisible(0);
        s.entry.as(gtk.Editable).setText("");
        s.count.setText("");
        if (s.root) |root| passages.clear(root);
        return true;
    }

    pub fn repeat(s: *Search, reverse: bool) bool {
        if (s.bar.getVisible() == 0 or s.entry.as(gtk.Editable).getText()[0] == 0) return false;
        const previous_index = if (s.index == 0) null else s.index - 1;
        s.update(if (s.backwards != reverse) previous_index else s.index + 1, true);
        return true;
    }

    fn update(s: *Search, want: ?usize, scroll: bool) void {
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
        const hit = results.hit orelse return passages.clear(root);
        passages.prepareMatch(root);
        hit.select();
        const doc = s.tv.document orelse return;
        doc.syncCaret();
        if (scroll) {
            if (@import("md_caret.zig").point(root, hit.label, hit.start)) |box| {
                doc.revealLine(box);
            } else doc.scrollTo(hit.label.as(gtk.Widget));
        }
    }

    fn changed(_: *gtk.Entry, s: *Search) callconv(.c) void {
        if (s.bar.getVisible() != 0) s.update(if (s.backwards) null else 0, true);
    }

    fn accept(_: *gtk.Entry, s: *Search) callconv(.c) void {
        if (s.entry.as(gtk.Editable).getText()[0] == 0) {
            _ = s.close();
            return;
        }
        // Enter accepts the preview without skipping it. Return the keyboard
        // to the document so n/N, copy and comment work on this selection.
        _ = s.tv.widget().grabFocus();
        s.update(s.index, true);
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

// Walk afresh when stepping: expanders can close and media can be replaced
// without a document reload. Keep only one borrowed label, never a hit list.
const Results = struct {
    total: usize = 0,
    index: usize = 0,
    hit: ?Hit = null,

    fn visit(r: *Results, w: *gtk.Widget, pattern: *glib.Regex, want: ?usize) void {
        if (w.getVisible() == 0 or w.getChildVisible() == 0 or w.hasCssClass("md-review") != 0 or w.hasCssClass("md-metadata") != 0) return;
        if (gobject.ext.cast(gtk.Label, w)) |label| {
            if (label.getSelectable() == 0) return;
            var info: *glib.MatchInfo = undefined;
            var matched = pattern.match(label.getText(), .{}, &info);
            defer info.free();
            while (matched != 0) : (matched = info.next(null)) {
                // null seeks the last match; past the end wraps to the first.
                if (r.total == 0 or want == null or want == r.total) {
                    var hit: Hit = .{ .label = label, .start = 0, .end = 0 };
                    if (info.fetchPos(0, &hit.start, &hit.end) == 0) break;
                    r.hit = hit;
                    r.index = r.total;
                }
                r.total += 1;
            }
            return;
        }
        var child = w.getFirstChild();
        while (child) |c| : (child = c.getNextSibling()) r.visit(c, pattern, want);
    }
};

fn find(root: *gtk.Widget, query: [*:0]const u8, want: ?usize) Results {
    if (query[0] == 0) return .{};
    const literal = glib.Regex.escapeString(query, -1);
    defer glib.free(literal);
    const pattern = glib.Regex.new(literal, .{ .caseless = true }, .{}, null) orelse return .{};
    defer pattern.unref();
    var results: Results = .{};
    results.visit(root, pattern, want);
    return results;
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
    title.setMarkup("🌱 <b>É</b>té. Été!");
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
    try std.testing.expectEqual(0, find(root, "", 0).total);
    try std.testing.expectEqual(0, find(root, "b>", 0).total);
    try std.testing.expectEqual(1, find(root, "été.", 0).total);
    const last = find(root, "été", null);
    try std.testing.expectEqual(2, last.total);
    try std.testing.expectEqual(1, last.index);
    last.hit.?.select();
    var lo: c_int = 0;
    var hi: c_int = 0;
    try std.testing.expect(title.getSelectionBounds(&lo, &hi) != 0);
    try std.testing.expectEqual(7, lo);
    try std.testing.expectEqual(10, hi);
    try std.testing.expectEqual(0, find(root, "ÉTÉ", 2).index);
    details.setExpanded(1);
    try std.testing.expect(find(root, "été", 2).hit.?.label == folded);
}
