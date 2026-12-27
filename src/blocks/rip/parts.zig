//! What the team pages are made of: rows that outlive a new frame, letter
//! avatars, and buttons that press the same control in rip.
const std = @import("std");
const gtk = @import("gtk");
const glib = @import("glib");
const gobject = @import("gobject");
const TermView = @import("../../terminal/termview.zig").TermView;
const json = @import("../../util/json.zig");
const icons = @import("../../icons/icons.zig");
const theme = @import("theme.zig");
const Agent = @import("block.zig").Agent;
const gpa = std.heap.c_allocator;
const Value = json.Value;
const Widget = gtk.Widget;

/// `at` is the place in rip's own list, which moves when something is added above it.
pub const Row = struct { key: u64, hash: u64, at: usize, widget: *Widget };

/// Shows `items` in `box`. A row that says the same keeps its widget, so a press,
/// a selection and the reading position survive whatever changed around it.
/// `maker` has `key(item)` and `make(item)`. Tells how many rows are new.
pub fn sync(box: *gtk.Box, rows: *std.ArrayList(Row), items: []const Value, maker: anytype) usize {
    var next: std.ArrayList(Row) = .empty;
    next.ensureTotalCapacity(gpa, items.len) catch return 0;
    var made: usize = 0;
    for (items) |item| {
        const row = Row{ .key = maker.key(item), .hash = fingerprint(item, Agent.of(maker.tv).?.theme.revision), .at = number(item, "at"), .widget = undefined };
        next.appendAssumeCapacity(row);
    }
    for (rows.items) |old| {
        const kept = for (next.items) |row| {
            if (row.key == old.key and row.hash == old.hash) break true;
        } else false;
        if (!kept) box.remove(old.widget);
    }
    var previous: ?*Widget = null;
    for (next.items, items) |*row, item| {
        const same = for (rows.items) |old| {
            if (row.key == old.key and row.hash == old.hash) break old.widget;
        } else null;
        if (same) |w| {
            row.widget = w;
            box.reorderChildAfter(w, previous);
        } else {
            row.widget = maker.make(item);
            box.insertChildAfter(row.widget, previous);
            made += 1;
        }
        style(row.widget, "team-selected", flag(item, "selected"));
        previous = row.widget;
    }
    rows.deinit(gpa);
    rows.* = next;
    return made;
}

/// All that a row shows. Its place and whether it is picked don't change the widget.
fn fingerprint(item: Value, colors: u64) u64 {
    var hash = std.hash.Wyhash.init(colors);
    if (item == .object) {
        var it = item.object.iterator();
        while (it.next()) |entry| {
            if (std.mem.eql(u8, entry.key_ptr.*, "at") or std.mem.eql(u8, entry.key_ptr.*, "selected")) continue;
            hash.update(entry.key_ptr.*);
            const text = std.json.Stringify.valueAlloc(gpa, entry.value_ptr.*, .{}) catch continue;
            defer gpa.free(text);
            hash.update(text);
        }
    }
    return hash.final();
}

/// A name in its own color.
pub fn person(name: []const u8, class: [:0]const u8) *Widget {
    const w = label(if (eql(name, "you")) "You" else name, class, false).as(Widget);
    w.addCssClass("rip-name");
    theme.person(w, name);
    return w;
}

/// The first letter of a name on its color.
pub fn face(name: []const u8, class: [:0]const u8) *Widget {
    var letter: [8]u8 = undefined;
    const size = std.unicode.utf8ByteSequenceLength(if (name.len == 0) '?' else name[0]) catch 1;
    const shown = if (name.len < size or name.len == 0) "?" else std.ascii.upperString(letter[0..size], name[0..size]);
    const l = label(shown, "team-face", false);
    l.setXalign(0.5);
    const w = l.as(Widget);
    w.setValign(.start);
    w.addCssClass(class);
    theme.person(w, name);
    return w;
}

/// Something small and the text beside it. A horizontal box would ask for the height
/// that a long text has at its narrowest, and leave the page empty for thousands of pixels.
pub fn pair(small: *Widget, text: *Widget, gap: c_int) *Widget {
    const grid = gtk.Grid.new();
    grid.setColumnSpacing(@intCast(gap));
    grid.attach(small, 0, 0, 1, 1);
    text.setHexpand(1);
    grid.attach(text, 1, 0, 1, 1);
    return grid.as(Widget);
}

/// As wide as there is room, up to `width` pixels, from the left edge.
pub fn capped(child: *Widget, comptime width: c_int) *Widget {
    const box = gtk.Box.new(.horizontal, 0);
    box.append(child);
    const Layout = struct {
        fn mode(_: *Widget) callconv(.c) gtk.SizeRequestMode {
            return .height_for_width;
        }
        fn measure(w: *Widget, orientation: gtk.Orientation, size: c_int, min: *c_int, natural: *c_int, min_line: *c_int, natural_line: *c_int) callconv(.c) void {
            min.* = 0;
            natural.* = 0;
            min_line.* = -1;
            natural_line.* = -1;
            const inner = w.getFirstChild() orelse return;
            inner.measure(orientation, if (orientation == .vertical and size > width) width else size, min, natural, null, null);
            if (orientation == .horizontal) natural.* = @max(min.*, @min(natural.*, width));
        }
        fn allocate(w: *Widget, wide: c_int, high: c_int, _: c_int) callconv(.c) void {
            const inner = w.getFirstChild() orelse return;
            inner.allocate(@min(wide, width), high, -1, null);
        }
    };
    box.as(Widget).setLayoutManager(gtk.CustomLayout.new(&Layout.mode, &Layout.measure, &Layout.allocate).as(gtk.LayoutManager));
    return box.as(Widget);
}

/// Presses `name` in rip. The argument of a button in a row is wherever that row is by then.
pub const Click = struct {
    tv: *TermView,
    name: [40]u8 = undefined,
    len: usize = 0,
    arg: ?usize,

    pub fn set(self: *Click, name: []const u8, arg: ?usize) void {
        self.len = @min(name.len, self.name.len);
        @memcpy(self.name[0..self.len], name[0..self.len]);
        self.arg = arg;
    }

    fn run(b: *gtk.Button, data: *Click) callconv(.c) void {
        const w = b.as(Widget);
        if (w.getMapped() == 0 or w.isSensitive() == 0 or data.len == 0) return;
        const call = data.*;
        _ = call.tv.widget().grabFocus();
        const rip = Agent.of(call.tv) orelse return;
        const arg = call.arg orelse rip.team.place(w) orelse return;
        rip.team.pressed(call.name[0..call.len]);
        rip.composer.dispatch(call.name[0..call.len], arg);
    }
};

pub fn action(tv: *TermView, name: []const u8, arg: ?usize) *gtk.Button {
    const b = gtk.Button.new();
    const w = b.as(Widget);
    w.addCssClass("flat");
    w.addCssClass("team-action");
    w.setFocusOnClick(0);
    w.setCursorFromName("pointer");
    const click: *Click = @ptrCast(@alignCast(glib.malloc(@sizeOf(Click))));
    click.* = .{ .tv = tv, .arg = arg };
    click.set(name, arg);
    b.as(gobject.Object).setDataFull("rip-team-action", click, &glib.free);
    _ = gtk.Button.signals.clicked.connect(b, *Click, &Click.run, click, .{});
    return b;
}

/// Another press for the same button.
pub fn retarget(b: *gtk.Button, name: []const u8, arg: ?usize) void {
    const click: *Click = @ptrCast(@alignCast(b.as(gobject.Object).getData("rip-team-action") orelse return));
    click.set(name, arg);
}

/// One of Renux's icons as a button. In this pane nothing pops up under the pointer.
pub fn iconButton(kind: icons.Kind, says: [:0]const u8) *gtk.Button {
    const b = icons.button(kind, says, null);
    b.as(Widget).setTooltipText(null);
    return b;
}

/// What a screen reader says.
pub fn hint(w: *Widget, text: [*:0]const u8) void {
    w.as(gtk.Accessible).updateProperty(.label, text, @as(c_int, -1));
}

pub fn stack(parent: *gtk.Box, spacing: c_int) *gtk.Box {
    const box = gtk.Box.new(.vertical, spacing);
    parent.append(box.as(Widget));
    return box;
}

pub fn line(parent: *gtk.Box) *gtk.Box {
    const box = gtk.Box.new(.horizontal, 5);
    box.as(Widget).addCssClass("team-line");
    parent.append(box.as(Widget));
    return box;
}

pub fn clear(box: *gtk.Box) void {
    while (box.as(Widget).getFirstChild()) |w| box.remove(w);
}

pub fn setLabel(l: *gtk.Label, text: []const u8) void {
    if (std.mem.eql(u8, text, std.mem.span(l.getText()))) return;
    const copy = gpa.dupeSentinel(u8, text, 0) catch return;
    defer gpa.free(copy);
    l.setText(copy.ptr);
}

pub fn label(text: []const u8, class: [:0]const u8, wrap: bool) *gtk.Label {
    const l = gtk.Label.new("");
    l.as(Widget).addCssClass(class);
    l.setXalign(0);
    if (std.mem.eql(u8, class, "team-badge")) l.as(Widget).setValign(.center);
    if (wrap) {
        l.setWrap(1);
        l.setWrapMode(.word_char);
    } else {
        l.setEllipsize(.end);
        l.setSingleLineMode(1);
    }
    setLabel(l, text);
    if (wrap) @import("../markdown/renderer.zig").wrapLongWords(l);
    l.setMaxWidthChars(if (wrap) 1 else 32);
    return l;
}

pub fn append(parent: *gtk.Box, text: []const u8, class: [:0]const u8) void {
    if (text.len > 0) parent.append(label(text, class, parent.as(Widget).hasCssClass("team-line") == 0).as(Widget));
}

pub fn style(w: *Widget, class: [*:0]const u8, on: bool) void {
    if (on) w.addCssClass(class) else w.removeCssClass(class);
}

pub fn number(value: ?Value, key: []const u8) usize {
    return std.math.cast(usize, json.int(value, key) orelse 0) orelse 0;
}

pub fn string(value: ?Value, key: []const u8) []const u8 {
    return json.str(value, key) orelse "";
}

pub fn flag(value: ?Value, key: []const u8) bool {
    return json.boolean(value, key) orelse false;
}

pub fn eql(a: []const u8, b: []const u8) bool {
    return std.mem.eql(u8, a, b);
}

test "a message is as high as its text, not as that would be at its narrowest" {
    if (std.c.getenv("RENUX_MARKDOWN_TEST") == null) return error.SkipZigTest;
    if (gtk.initCheck() == 0) return error.SkipZigTest;
    var words: [4000:0]u8 = @splat('w');
    for (&words, 0..) |*c, i| if (i % 8 == 7) {
        c.* = ' ';
    };
    const text = gtk.Label.new(&words);
    text.setWrap(1);
    const w = pair(gtk.Label.new("A").as(Widget), text.as(Widget), 12);
    _ = w.as(gobject.Object).refSink();
    defer w.as(gobject.Object).unref();
    var least: c_int = 0;
    var natural: c_int = 0;
    w.measure(.vertical, 600, &least, &natural, null, null);
    try std.testing.expectEqual(natural, least);
}
