//! One running scroll per document. Retarget the running frame callback rather
//! than queueing a new animation for every key repeat or touchpad flick.
const std = @import("std");
const gtk = @import("gtk");
const gdk = @import("gdk");
const adw = @import("adw");
const termview = @import("../../terminal/termview.zig");
const settings = @import("../../settings/settings.zig");
const keys = @import("../../terminal/keys.zig");
const Document = @import("block.zig").Document;

pub const Motion = struct {
    tick: c_uint = 0,
    target: f64 = 0,
    last: f64 = 0,
    frame_us: i64 = 0,
    /// Pixels a second left from a touchpad flick, or 0 while moving to the target.
    speed: f64 = 0,
    /// The last scroll was a touchpad's and moved the page, so a flick may carry on.
    touch: bool = false,
    /// The part of a Ctrl+scroll zoom step not taken yet.
    zoom: f64 = 0,
};

/// Zoom with Ctrl, and follow a touchpad at the user's scroll speed, as in the other panes.
/// GTK moves the page by wheel notches. Wide tables and the note field scroll themselves first.
pub fn attach(d: *Document) void {
    const wheel = gtk.EventControllerScroll.new(.{ .vertical = true, .horizontal = true, .kinetic = true });
    _ = gtk.EventControllerScroll.signals.scroll_begin.connect(wheel, *Document, &began, d, .{});
    _ = gtk.EventControllerScroll.signals.decelerate.connect(wheel, *Document, &flicked, d, .{});
    _ = gtk.EventControllerScroll.signals.scroll.connect(wheel, *Document, &scrolled, d, .{});
    d.scroll.getChild().?.addController(wheel.as(gtk.EventController));
}

fn began(_: *gtk.EventControllerScroll, d: *Document) callconv(.c) void {
    cancel(&d.motion, d.scroll);
    d.motion.touch = false;
}

fn scrolled(ctl: *gtk.EventControllerScroll, dx: f64, dy: f64, d: *Document) callconv(.c) c_int {
    const m = &d.motion;
    const mods = keys.modsFromGdk(@bitCast(ctl.as(gtk.EventController).getCurrentEventState()));
    const touchpad = ctl.getUnit() == .surface;
    m.touch = false;
    if (mods & keys.ctrl != 0) {
        // One step for each wheel notch, or for a short swipe on a touchpad.
        m.zoom -= if (touchpad) dy / 40 else dy;
        const steps = @trunc(m.zoom);
        m.zoom -= steps;
        if (steps != 0) d.zoom(steps);
        return 1;
    }
    if (!touchpad or mods != 0 or @abs(dx) > @abs(dy)) return 0;
    m.touch = true;
    cancel(m, d.scroll);
    const adj = d.scroll.getVadjustment();
    adj.setValue(adj.getValue() + dy * settings.current.scroll_speed);
    return 1;
}

fn flicked(_: *gtk.EventControllerScroll, _: f64, vy: f64, d: *Document) callconv(.c) void {
    const m = &d.motion;
    const w = d.scroll.as(gtk.Widget);
    if (!m.touch or d.retired or vy == 0 or w.getMapped() == 0 or adw.getEnableAnimations(w) == 0) return;
    m.touch = false;
    m.speed = vy * settings.current.scroll_speed;
    m.last = d.scroll.getVadjustment().getValue();
    run(m, w);
}

pub fn cancel(m: *Motion, scroll: *gtk.ScrolledWindow) void {
    if (m.tick != 0) scroll.as(gtk.Widget).removeTickCallback(m.tick);
}

fn stopped(data: ?*anyopaque) callconv(.c) void {
    const m: *Motion = @ptrCast(@alignCast(data.?));
    m.tick = 0;
}

pub fn by(m: *Motion, scroll: *gtk.ScrolledWindow, delta: f64) void {
    const pos = scroll.getVadjustment().getValue();
    const base = if (m.tick != 0 and m.speed == 0 and pos == m.last) m.target else pos;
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
    m.speed = 0;
    m.target = target;
    m.last = pos;
    run(m, w);
}

fn run(m: *Motion, w: *gtk.Widget) void {
    if (m.tick != 0) return;
    m.frame_us = w.getFrameClock().?.getFrameTime();
    m.tick = w.addTickCallback(&frame, m, &stopped);
}

fn frame(w: *gtk.Widget, clock: *gdk.FrameClock, data: ?*anyopaque) callconv(.c) c_int {
    const m: *Motion = @ptrCast(@alignCast(data.?));
    const adj = gtk.ScrolledWindow.getVadjustment(@ptrCast(w));
    // A wheel, scrollbar or another jump took over since our last frame.
    if (adj.getValue() != m.last) return 0;
    const now = clock.getFrameTime();
    const elapsed: f64 = @floatFromInt(now - m.frame_us);
    m.frame_us = now;
    if (m.speed != 0) {
        const seconds = std.math.clamp(elapsed / 1e6, 0, 0.05);
        const next = m.last + m.speed * seconds;
        m.last = bounded(adj, next);
        adj.setValue(m.last);
        m.speed *= std.math.pow(f64, termview.coast_fade_per_second, seconds);
        return @intFromBool(m.last == next and @abs(m.speed) >= termview.coast_slowest_px_per_second);
    }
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
