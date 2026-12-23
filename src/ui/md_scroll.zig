//! One keyboard scroll per document. Retarget the running frame callback rather
//! than queueing a new animation for every key repeat.
const std = @import("std");
const gtk = @import("gtk");
const gdk = @import("gdk");
const adw = @import("adw");

pub const Motion = struct {
    tick: c_uint = 0,
    target: f64 = 0,
    last: f64 = 0,
    frame_us: i64 = 0,
};

pub fn cancel(m: *Motion, scroll: *gtk.ScrolledWindow) void {
    if (m.tick != 0) scroll.as(gtk.Widget).removeTickCallback(m.tick);
}

fn stopped(data: ?*anyopaque) callconv(.c) void {
    const m: *Motion = @ptrCast(@alignCast(data.?));
    m.tick = 0;
}

pub fn by(m: *Motion, scroll: *gtk.ScrolledWindow, delta: f64) void {
    const pos = scroll.getVadjustment().getValue();
    const base = if (m.tick != 0 and pos == m.last) m.target else pos;
    move(m, scroll, base + delta);
}

pub fn reveal(m: *Motion, scroll: *gtk.ScrolledWindow, top: f64, bottom: f64) void {
    const adj = scroll.getVadjustment();
    move(m, scroll, nearest(adj.getValue(), adj.getPageSize(), top, bottom));
}

fn nearest(pos: f64, page: f64, top: f64, bottom: f64) f64 {
    // If the passage is taller than the viewport, keep it filling the page
    // rather than jumping between its two edges.
    const end = bottom - page;
    return std.math.clamp(pos, @min(top, end), @max(top, end));
}

fn bounded(adj: *gtk.Adjustment, value: f64) f64 {
    return @max(adj.getLower(), @min(value, adj.getUpper() - adj.getPageSize()));
}

fn move(m: *Motion, scroll: *gtk.ScrolledWindow, value: f64) void {
    const adj = scroll.getVadjustment();
    const w = scroll.as(gtk.Widget);
    const pos = adj.getValue();
    const target = bounded(adj, value);
    if (target == pos) return cancel(m, scroll);
    if (w.getMapped() == 0 or adw.getEnableAnimations(w) == 0) {
        cancel(m, scroll);
        return adj.setValue(target);
    }
    m.target = target;
    m.last = pos;
    if (m.tick == 0) {
        m.frame_us = w.getFrameClock().?.getFrameTime();
        m.tick = w.addTickCallback(&frame, m, &stopped);
    }
}

fn frame(w: *gtk.Widget, clock: *gdk.FrameClock, data: ?*anyopaque) callconv(.c) c_int {
    const m: *Motion = @ptrCast(@alignCast(data.?));
    const adj = gtk.ScrolledWindow.getVadjustment(@ptrCast(w));
    // A wheel, scrollbar or another jump took over since our last frame.
    if (adj.getValue() != m.last) return 0;
    const now = clock.getFrameTime();
    const elapsed: f64 = @floatFromInt(now - m.frame_us);
    m.frame_us = now;
    m.target = bounded(adj, m.target);
    // Halve the remaining distance every 18 ms, independent of refresh rate.
    const remaining = (m.target - m.last) * @exp2(-elapsed / 18_000);
    const done = @abs(remaining) < 0.5;
    m.last = if (done) m.target else m.target - remaining;
    adj.setValue(m.last);
    return @intFromBool(!done);
}

test "reveal moves only far enough to clear the clipped edge" {
    try std.testing.expectEqual(80, nearest(80, 100, 80, 180));
    try std.testing.expectEqual(80, nearest(80, 100, 110, 130));
    try std.testing.expectEqual(72, nearest(80, 100, 72, 100));
    try std.testing.expectEqual(92, nearest(80, 100, 155, 192));
    try std.testing.expectEqual(80, nearest(80, 100, 60, 210));
}
