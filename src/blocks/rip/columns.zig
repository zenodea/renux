//! The columns of Chat: the places, the channel and a thread beside it. The
//! edges between them can be dragged, as the one of Renux's sidebar can.
const std = @import("std");
const gtk = @import("gtk");
const gdk = @import("gdk");
const gobject = @import("gobject");
const settings = @import("../../settings/settings.zig");
const Widget = gtk.Widget;

/// Of a handle, with the edge in its middle.
const grip = 8;
const Edge = enum { side, thread };

pub const Columns = struct {
    box: *Widget,
    side: *Widget,
    page: *Widget,
    /// The page while it is alone, and the thread once `page` is beside it.
    last: *Widget,
    handles: [2]*Widget,
    dragged: ?Edge = null,
    start: f64 = 0,

    pub fn init(self: *Columns, side: *Widget, page: *Widget, last: *Widget) void {
        const box = gtk.Box.new(.horizontal, 0);
        for ([_]*Widget{ side, page, last }) |w| box.append(w);
        self.* = .{ .box = box.as(Widget), .side = side, .page = page, .last = last, .handles = undefined };
        for (&self.handles) |*handle| {
            handle.* = gtk.Box.new(.horizontal, 0).as(Widget);
            handle.*.addCssClass("team-edge");
            handle.*.setCursorFromName("col-resize");
            box.append(handle.*);
        }
        self.box.as(gobject.Object).setData("rip-columns", self);
        self.box.setLayoutManager(gtk.CustomLayout.new(null, &measure, &allocate).as(gtk.LayoutManager));
        const drag = gtk.GestureDrag.new();
        drag.as(gtk.EventController).setPropagationPhase(.capture);
        _ = gtk.GestureDrag.signals.drag_begin.connect(drag, *Columns, &began, self, .{});
        _ = gtk.GestureDrag.signals.drag_update.connect(drag, *Columns, &moved, self, .{});
        _ = gtk.GestureDrag.signals.drag_end.connect(drag, *Columns, &ended, self, .{});
        const click = gtk.GestureClick.new();
        click.as(gtk.EventController).setPropagationPhase(.capture);
        _ = gtk.GestureClick.signals.pressed.connect(click, *Columns, &pressed, self, .{});
        self.box.addController(drag.as(gtk.EventController));
        self.box.addController(click.as(gtk.EventController));
        // Taking the press for one of them must not end the other.
        drag.as(gtk.Gesture).group(click.as(gtk.Gesture));
    }

    /// The widgets can stay a little longer than the pane.
    pub fn deinit(self: *Columns) void {
        self.box.as(gobject.Object).setData("rip-columns", null);
        self.dragged = null;
    }

    fn plan(self: *const Columns, width: c_int) Plan {
        const s = &settings.current;
        return .of(width, self.side.getVisible() != 0, self.page.getVisible() != 0, self.last.getVisible() == 0, s.chat_sidebar_width, s.chat_thread_width);
    }

    fn measure(_: *Widget, _: gtk.Orientation, _: c_int, min: *c_int, natural: *c_int, min_line: *c_int, natural_line: *c_int) callconv(.c) void {
        // The pane has a size of its own, and the columns take what it is.
        min.* = 0;
        natural.* = 0;
        min_line.* = -1;
        natural_line.* = -1;
    }

    fn allocate(box: *Widget, width: c_int, height: c_int, _: c_int) callconv(.c) void {
        const self: *Columns = @ptrCast(@alignCast(box.as(gobject.Object).getData("rip-columns") orelse return));
        const p = self.plan(width);
        put(box, self.side, 0, p.side, width, height);
        put(box, self.page, p.side, width - p.side - p.last, width, height);
        put(box, self.last, width - p.last, p.last, width, height);
        const all = self.last.getVisible() == 0;
        self.handles[0].setChildVisible(@intFromBool(p.side != 0 and !all));
        self.handles[1].setChildVisible(self.page.getVisible());
        put(box, self.handles[0], p.side - grip / 2, grip, width, height);
        // The line between the two is the last pixel of the page.
        put(box, self.handles[1], width - p.last - grip / 2 - 1, grip, width, height);
    }

    fn put(box: *Widget, w: *Widget, x: c_int, wide: c_int, width: c_int, height: c_int) void {
        if (w.getVisible() == 0) return;
        const left = if (box.getDirection() == .rtl) width - x - wide else x;
        // GTK wants every child measured before it gets its size.
        w.measure(.horizontal, -1, null, null, null, null);
        w.sizeAllocate(&.{ .f_x = left, .f_y = 0, .f_width = @max(1, wide), .f_height = @max(1, height) }, -1);
    }

    fn at(self: *Columns, x: f64, y: f64) ?Edge {
        const hit = self.box.pick(x, y, .{}) orelse return null;
        return if (hit == self.handles[0]) .side else if (hit == self.handles[1]) .thread else null;
    }

    fn began(g: *gtk.GestureDrag, x: f64, y: f64, self: *Columns) callconv(.c) void {
        const edge = self.at(x, y) orelse {
            _ = g.as(gtk.Gesture).setState(.denied);
            return;
        };
        _ = g.as(gtk.Gesture).setState(.claimed);
        self.dragged = edge;
        const p = self.plan(self.box.getWidth());
        self.start = @floatFromInt(if (edge == .side) p.side else p.last);
        self.handles[@backingInt(edge)].addCssClass("dragged");
    }

    fn moved(_: *gtk.GestureDrag, dx: f64, _: f64, self: *Columns) callconv(.c) void {
        const edge = self.dragged orelse return;
        const right = (self.box.getDirection() == .rtl) != (edge == .thread);
        self.set(edge, self.start + if (right) -dx else dx);
    }

    fn set(self: *Columns, edge: Edge, want: f64) void {
        const s = &settings.current;
        const kept = if (edge == .side) &s.chat_sidebar_width else &s.chat_thread_width;
        const before = kept.*;
        kept.* = want;
        // What fits, so that a drag beyond that isn't remembered.
        const p = self.plan(self.box.getWidth());
        kept.* = @floatFromInt(if (edge == .side) p.side else p.last);
        if (kept.* != before) self.box.queueAllocate();
    }

    fn ended(_: *gtk.GestureDrag, dx: f64, _: f64, self: *Columns) callconv(.c) void {
        const edge = self.dragged orelse return;
        self.dragged = null;
        self.handles[@backingInt(edge)].removeCssClass("dragged");
        // A click on the edge isn't a choice of its width.
        if (dx != 0) settings.save();
    }

    fn pressed(_: *gtk.GestureClick, n: c_int, x: f64, y: f64, self: *Columns) callconv(.c) void {
        if (n != 2) return;
        const edge = self.at(x, y) orelse return;
        self.start = if (edge == .side) settings.chat_sidebar_usual else settings.chat_thread_usual;
        self.set(edge, self.start);
        settings.save();
    }
};

const Plan = struct {
    side: c_int = 0,
    last: c_int = 0,

    /// The page keeps enough to read in. The thread gives way before the places do.
    const page_min = 360;
    const side_min = 180;
    const thread_min = 300;

    fn of(width: c_int, side: bool, thread: bool, only_side: bool, side_want: f64, thread_want: f64) Plan {
        if (only_side) return .{ .side = width };
        const others: c_int = page_min + if (thread) @as(c_int, thread_min) else 0;
        const s = if (side) fit(side_want, side_min, width - others) else 0;
        return .{ .side = s, .last = if (thread) fit(thread_want, thread_min, width - s - page_min) else width - s };
    }

    fn fit(want: f64, min: c_int, max: c_int) c_int {
        return std.math.clamp(@as(c_int, @intFromFloat(@round(std.math.clamp(want, 0, 10_000)))), min, @max(min, max));
    }
};

test "the columns of Chat share a pane" {
    // As they are at first, and in the narrowest pane that has all three.
    try std.testing.expectEqual(Plan{ .side = 248, .last = 418 }, Plan.of(1500, true, true, false, 248, 418));
    try std.testing.expectEqual(Plan{ .side = 248, .last = 418 }, Plan.of(1080, true, true, false, 248, 418));
    // Without a thread the page takes what the places leave.
    try std.testing.expectEqual(Plan{ .side = 248, .last = 652 }, Plan.of(900, true, false, false, 248, 418));
    try std.testing.expectEqual(Plan{ .side = 0, .last = 520 }, Plan.of(520, false, false, false, 248, 418));
    try std.testing.expectEqual(Plan{ .side = 520 }, Plan.of(520, true, false, true, 248, 418));
    // Wider than there is room for: the wish stays, and the page can still be read.
    try std.testing.expectEqual(Plan{ .side = 420, .last = 300 }, Plan.of(1080, true, true, false, 480, 900));
    try std.testing.expectEqual(Plan{ .side = 180, .last = 300 }, Plan.of(1500, true, true, false, 10, 10));
}
