//! What the command palette, Go to Anything and the folder browser share: a dialog with a search
//! field over a list, where typing filters, the arrows move through what's shown and Enter takes
//! the selected row.
const std = @import("std");
const gtk = @import("gtk");
const gdk = @import("gdk");
const adw = @import("adw");
const glib = @import("glib");
const gobject = @import("gobject");

const gpa = std.heap.c_allocator;

pub const Parts = struct {
    dialog: *adw.Dialog,
    /// Holds the search field and the list; callers add their own widgets around them.
    box: *gtk.Box,
    entry: *gtk.SearchEntry,
    list: *gtk.ListBox,
};

pub fn build(title: [:0]const u8, placeholder: [:0]const u8, width: c_int, height: c_int, css_class: [:0]const u8) Parts {
    const dialog = adw.Dialog.new();
    dialog.setTitle(title.ptr);
    dialog.setContentWidth(width);
    dialog.setContentHeight(height);
    const box = gtk.Box.new(.vertical, 8);
    box.as(gtk.Widget).addCssClass(css_class.ptr);
    const entry = gtk.SearchEntry.new();
    entry.setPlaceholderText(placeholder.ptr);
    box.append(entry.as(gtk.Widget));
    const list = gtk.ListBox.new();
    list.as(gtk.Widget).addCssClass("navigation-sidebar");
    list.setActivateOnSingleClick(1);
    const scroller = gtk.ScrolledWindow.new();
    scroller.setPolicy(.never, .external);
    scroller.as(gtk.Widget).setVexpand(1);
    scroller.setChild(list.as(gtk.Widget));
    box.append(scroller.as(gtk.Widget));
    dialog.setChild(box.as(gtk.Widget));

    // Up and down move through the rows shown while typing goes on in the search field.
    const keys = gtk.EventControllerKey.new();
    keys.as(gtk.EventController).setPropagationPhase(.capture);
    _ = gtk.EventControllerKey.signals.key_pressed.connect(keys, *gtk.ListBox, &arrowKey, list, .{});
    entry.as(gtk.Widget).addController(keys.as(gtk.EventController));
    return .{ .dialog = dialog, .box = box, .entry = entry, .list = list };
}

/// Calls `callback` at once on every change to what's typed. The search field's own
/// `search-changed` waits 150 ms, long enough for Enter to act on the rows of the text before.
pub fn onQuery(entry: *gtk.SearchEntry, comptime T: type, callback: *const fn (*gtk.SearchEntry, T) callconv(.c) void, data: T) void {
    _ = gtk.Editable.signals.changed.connect(entry, T, callback, data, .{});
}

/// What's typed in the search field.
pub fn query(entry: *gtk.SearchEntry) []const u8 {
    return std.mem.span(entry.as(gtk.Editable).getText());
}

/// `text` without the difference between capital and small letters, in any alphabet. The caller
/// frees it.
pub fn fold(a: std.mem.Allocator, text: []const u8) ![]u8 {
    if (!std.unicode.utf8ValidateSlice(text)) return std.ascii.allocLowerString(a, text);
    const folded = glib.utf8Casefold(@ptrCast(text.ptr), @intCast(text.len));
    defer glib.free(folded);
    return a.dupe(u8, std.mem.span(folded));
}

/// What a row is searched by, folded: `parts` in a line, its title first. The caller frees it.
pub fn searchText(a: std.mem.Allocator, parts: []const []const u8) ![]u8 {
    const line = try std.mem.join(a, " ", parts);
    defer a.free(line);
    return fold(a, line);
}

/// How well a row's search text answers what's typed, both folded: 0 when it starts with it, 1
/// when each word typed starts a word in it, 2 when one is only found inside a word. Null when a
/// word isn't there at all.
pub fn rank(haystack: []const u8, typed: []const u8) ?usize {
    if (std.mem.startsWith(u8, haystack, std.mem.trim(u8, typed, " "))) return 0;
    var worst: usize = 1;
    var words = std.mem.tokenizeScalar(u8, typed, ' ');
    while (words.next()) |w| {
        if (startsWord(haystack, w)) continue;
        if (std.mem.indexOf(u8, haystack, w) == null) return null;
        worst = 2;
    }
    return worst;
}

fn startsWord(haystack: []const u8, needle: []const u8) bool {
    var from: usize = 0;
    while (std.mem.indexOfPos(u8, haystack, from, needle)) |at| : (from = at + 1) {
        if (at == 0) return true;
        const before = haystack[at - 1];
        // Any byte past ASCII is taken for part of a letter.
        if (before < 0x80 and !std.ascii.isAlphanumeric(before)) return true;
    }
    return false;
}

/// A server is about to be destroyed: closes each dialog in `open` that would still reach for
/// it. Each has its `server`, which is cleared, and its `dialog`.
pub fn closeFor(open: anytype, server: anytype) void {
    // From the end, since a dialog may leave the list as soon as it is closed.
    var i = open.items.len;
    while (i > 0) {
        i -= 1;
        const d = open.items[i];
        if (d.server != server) continue;
        d.server = null;
        _ = d.dialog.close();
    }
}

/// Shows the rows whose search text holds every word of `text` and selects the best match. The
/// best come first, and equal ones keep the order of `items`, each of which has a `row` and its
/// `haystack`. A row that is in the list but not in `items` stays above them.
pub fn filter(list: *gtk.ListBox, items: anytype, text: []const u8) void {
    const typed = fold(gpa, text) catch return;
    defer gpa.free(typed);
    var best: ?*gtk.ListBoxRow = null;
    var best_place: usize = std.math.maxInt(usize);
    for (items, 0..) |it, i| {
        const found = rank(it.haystack, typed);
        it.row.as(gtk.Widget).setVisible(@intFromBool(found != null));
        const place = (found orelse continue) * items.len + i + 1;
        it.row.as(gobject.Object).setData(place_key, @ptrFromInt(place));
        if (place < best_place) {
            best_place = place;
            best = it.row;
        }
    }
    // Setting the order also sorts the rows by it.
    list.setSortFunc(&byPlace, null, null);
    list.selectRow(best);
    if (list.getAdjustment()) |adj| adj.setValue(adj.getLower());
}

const place_key = "renux-place";

fn byPlace(a: *gtk.ListBoxRow, b: *gtk.ListBoxRow, _: ?*anyopaque) callconv(.c) c_int {
    const x = @intFromPtr(a.as(gobject.Object).getData(place_key));
    const y = @intFromPtr(b.as(gobject.Object).getData(place_key));
    return @as(c_int, @intFromBool(x > y)) - @intFromBool(x < y);
}

/// The row to select after an arrow key, among `count` rows shown with the one at `at` selected.
pub fn step(at: ?usize, count: usize, down: bool) ?usize {
    if (count == 0) return null;
    const p = at orelse return 0;
    if (down) return @min(p + 1, count - 1);
    return p -| 1;
}

fn arrowKey(_: *gtk.EventControllerKey, keyval: c_uint, _: c_uint, _: gdk.ModifierType, list: *gtk.ListBox) callconv(.c) c_int {
    const down = keyval == gdk.KEY_Down or keyval == gdk.KEY_KP_Down;
    const up = keyval == gdk.KEY_Up or keyval == gdk.KEY_KP_Up;
    if (!down and !up) return 0;
    const selected = list.getSelectedRow();
    var at: ?usize = null;
    var count: usize = 0;
    var i: c_int = 0;
    while (list.getRowAtIndex(i)) |row| : (i += 1) {
        if (!usable(row)) continue;
        if (row == selected) at = count;
        count += 1;
    }
    const want = step(at, count, down) orelse return 1;
    var n: usize = 0;
    i = 0;
    while (list.getRowAtIndex(i)) |row| : (i += 1) {
        if (!usable(row)) continue;
        if (n == want) {
            list.selectRow(row);
            reveal(list, row);
            break;
        }
        n += 1;
    }
    return 1;
}

fn usable(row: *gtk.ListBoxRow) bool {
    return row.as(gtk.Widget).getVisible() != 0 and row.getSelectable() != 0;
}

/// Scrolls the list so a row shows, leaving the keyboard in the search field: giving the row
/// the focus and taking it back would select everything typed, and the next key would replace it.
fn reveal(list: *gtk.ListBox, row: *gtk.ListBoxRow) void {
    const ancestor = list.as(gtk.Widget).getAncestor(gtk.ScrolledWindow.getGObjectType()) orelse return;
    const scroller: *gtk.ScrolledWindow = @ptrCast(@alignCast(ancestor));
    const adj = scroller.getVadjustment();
    var x: f64 = 0;
    var y: f64 = 0;
    if (row.as(gtk.Widget).translateCoordinates(list.as(gtk.Widget), 0, 0, &x, &y) == 0) return;
    const h: f64 = @floatFromInt(row.as(gtk.Widget).getHeight());
    const top = adj.getValue();
    const page = adj.getPageSize();
    if (y < top) adj.setValue(y) else if (y + h > top + page) adj.setValue(y + h - page);
}

test "every word typed must be found, and the closest match ranks first" {
    const row = "close pane app.close-pane kill";
    try std.testing.expectEqual(@as(?usize, 0), rank(row, "clo"));
    try std.testing.expectEqual(@as(?usize, 0), rank(row, " close p"));
    try std.testing.expectEqual(@as(?usize, 1), rank(row, "kill pane"));
    try std.testing.expectEqual(@as(?usize, 2), rank(row, "pane lose"));
    try std.testing.expectEqual(@as(?usize, null), rank(row, "close tab"));
    try std.testing.expectEqual(@as(?usize, 0), rank("anything", ""));
    try std.testing.expectEqual(@as(?usize, 0), rank("anything", "   "));
    try std.testing.expectEqual(@as(?usize, null), rank("ab", "abc"));
    // A word inside another counts as a word start when it also starts one further on.
    try std.testing.expectEqual(@as(?usize, 1), rank("a rebuild build", "build"));
}

test "capital and small letters are the same in any alphabet" {
    const a = std.testing.allocator;
    const row = try searchText(a, &.{ "Über uns", "ΣΕΛΙΔΑ" });
    defer a.free(row);
    for ([_][]const u8{ "über", "ÜBER", "σελιδα" }) |text| {
        const typed = try fold(a, text);
        defer a.free(typed);
        try std.testing.expect(rank(row, typed) != null);
    }
}

test "arrows stop at the ends of the list" {
    try std.testing.expectEqual(@as(?usize, null), step(null, 0, true));
    try std.testing.expectEqual(@as(?usize, 0), step(null, 3, true));
    try std.testing.expectEqual(@as(?usize, 1), step(0, 3, true));
    try std.testing.expectEqual(@as(?usize, 2), step(2, 3, true));
    try std.testing.expectEqual(@as(?usize, 0), step(0, 3, false));
    try std.testing.expectEqual(@as(?usize, 1), step(2, 3, false));
}
