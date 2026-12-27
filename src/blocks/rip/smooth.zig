//! A box that glides to its content's new height. What is around it then moves
//! along, where it would jump if a line, a row or a button came or went.
const std = @import("std");
const gtk = @import("gtk");
const gdk = @import("gdk");
const adw = @import("adw");
const glib = @import("glib");
const gobject = @import("gobject");
const Widget = gtk.Widget;

const time_us = 140_000;

const State = struct {
    /// Which end of the content stays in view while the box is too small for it.
    keep: enum { top, bottom },
    /// The size the content was last laid out for. Another width is a resized pane, not a change.
    width: c_int = -1,
    target: c_int = -1,
    shown: f64 = 0,
    from: f64 = 0,
    /// When the first frame of this movement was drawn, or 0 before that.
    start: i64 = 0,
    tick: c_uint = 0,

    fn of(w: *Widget) ?*State {
        return @ptrCast(@alignCast(w.as(gobject.Object).getData("rip-smooth")));
    }

    fn rest(s: *State, w: *Widget) void {
        if (s.tick != 0) w.removeTickCallback(s.tick);
        s.tick = 0;
    }
};

pub fn new(child: *Widget, keep: @FieldType(State, "keep")) *Widget {
    const box = gtk.Box.new(.vertical, 0);
    const w = box.as(Widget);
    box.append(child);
    w.setOverflow(.hidden);
    const s: *State = @ptrCast(@alignCast(glib.malloc(@sizeOf(State))));
    s.* = .{ .keep = keep };
    w.as(gobject.Object).setDataFull("rip-smooth", s, &glib.free);
    _ = gtk.Widget.signals.map.connect(w, *State, &appeared, s, .{});
    w.setLayoutManager(gtk.CustomLayout.new(&mode, &measure, &allocate).as(gtk.LayoutManager));
    return w;
}

/// What it held the last time it was on the screen is nothing to glide from.
fn appeared(w: *Widget, s: *State) callconv(.c) void {
    s.rest(w);
    s.width = -1;
}

/// How much taller the box will still get, or shorter when below zero.
pub fn left(w: *Widget) c_int {
    const s = State.of(w) orelse return 0;
    return if (s.tick == 0 or w.getMapped() == 0) 0 else s.target - @as(c_int, @intFromFloat(@round(s.shown)));
}

fn mode(_: *Widget) callconv(.c) gtk.SizeRequestMode {
    return .height_for_width;
}

/// A box inside another one leaves the movement to the outer one, so that they don't add up.
fn inside(w: *Widget) bool {
    var at = w.getParent();
    while (at) |p| : (at = p.getParent()) if (State.of(p) != null) return true;
    return false;
}

fn measure(w: *Widget, orientation: gtk.Orientation, size: c_int, min: *c_int, natural: *c_int, min_line: *c_int, natural_line: *c_int) callconv(.c) void {
    min.* = 0;
    natural.* = 0;
    min_line.* = -1;
    natural_line.* = -1;
    const child = w.getFirstChild() orelse return;
    child.measure(orientation, size, min, natural, null, null);
    const s = State.of(w) orelse return;
    if (orientation == .horizontal or size < 0 or size != s.width or s.target < 0) return;
    if (w.getMapped() == 0 or adw.getEnableAnimations(w) == 0 or inside(w)) return s.rest(w);
    if (natural.* != s.target) {
        s.from = s.shown;
        s.target = natural.*;
        s.start = 0;
        if (s.tick == 0) s.tick = w.addTickCallback(&step, s, null);
    }
    if (s.tick == 0) return;
    natural.* = @intFromFloat(@round(s.shown));
    min.* = @min(min.*, natural.*);
}

fn allocate(w: *Widget, width: c_int, height: c_int, _: c_int) callconv(.c) void {
    const child = w.getFirstChild() orelse return;
    const s = State.of(w) orelse return;
    if (width != s.width) s.rest(w);
    s.width = width;
    if (s.tick == 0) {
        var all: c_int = 0;
        child.measure(.vertical, width, null, &all, null, null);
        s.target = all;
        s.shown = @floatFromInt(all);
        return child.allocate(width, height, -1, null);
    }
    const whole = @max(height, s.target);
    child.sizeAllocate(&.{ .f_x = 0, .f_y = if (s.keep == .bottom) height - whole else 0, .f_width = width, .f_height = whole }, -1);
}

fn step(w: *Widget, clock: *gdk.FrameClock, data: ?*anyopaque) callconv(.c) c_int {
    const s: *State = @ptrCast(@alignCast(data.?));
    const now = clock.getFrameTime();
    // The first frame already moves. Counting from it, and not from the click, keeps a slow
    // start from swallowing half of the way.
    if (s.start == 0) s.start = now - 12_000;
    const rest = 1 - std.math.clamp(@as(f64, @floatFromInt(now - s.start)) / time_us, 0, 1);
    const target: f64 = @floatFromInt(s.target);
    s.shown = target - (target - s.from) * rest * rest * rest;
    w.queueResize();
    if (rest > 0) return 1;
    s.shown = target;
    s.tick = 0;
    return 0;
}
