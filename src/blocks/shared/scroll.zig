//! One running scroll per document. Retarget the running frame callback rather
//! than queueing a new animation for every key repeat or touchpad flick.
const std = @import("std");
const gtk = @import("gtk");
const gdk = @import("gdk");
const adw = @import("adw");
const glib = @import("glib");
const gobject = @import("gobject");
const termview = @import("../../terminal/termview.zig");
const settings = @import("../../settings/settings.zig");
const keys = @import("../../terminal/keys.zig");

pub const Motion = struct {
    tick: c_uint = 0,
    target: f64 = 0,
    last: f64 = 0,
    frame_us: i64 = 0,
    /// Pixels a second left from a touchpad flick, or 0 while moving to the target.
    speed: f64 = 0,
    /// The last scroll was a touchpad's and moved the page, so a flick may carry on.
    touch: bool = false,
    /// The last event that moved this page. When the fingers leave the touchpad with it, GTK would
    /// take it further up all the same: there it moves the page again, which ends the flick.
    taken: ?*gdk.Event = null,
    taken_at: u32 = 0,
    /// The part of a Ctrl+scroll zoom step not taken yet.
    zoom: f64 = 0,
};

/// Zoom with Ctrl, and follow a touchpad at the user's scroll speed, as in the other panes.
/// GTK moves the page by wheel notches. Wide tables and the note field scroll themselves first.
pub fn attach(d: anytype) void {
    listen(d, d.scroll.getChild().?, &Gestures(@TypeOf(d)).scrolled);
}

/// The empty sides of a centered column scroll its page too. They are outside
/// the scrolled window, so GTK doesn't handle wheel notches there.
pub fn attachAround(d: anytype, around: *gtk.Widget) void {
    listen(d, around, &Gestures(@TypeOf(d)).scrolledAround);
}

/// The same for a smaller part of what `d` shows, such as a list: it goes on after a flick too, and
/// Ctrl zooms all of `d`. Without a motion of the caller's it gets one of its own.
pub fn attachPart(d: anytype, scroll: *gtk.ScrolledWindow, motion: ?*Motion) void {
    const Part = struct {
        scroll: *gtk.ScrolledWindow,
        motion: *Motion,
        own: Motion,
        retired: bool,
        all: @TypeOf(d),

        pub fn zoom(self: *@This(), steps: f64) void {
            self.all.zoom(steps);
        }
    };
    const part: *Part = @ptrCast(@alignCast(glib.malloc(@sizeOf(Part))));
    part.* = .{ .scroll = scroll, .motion = motion orelse &part.own, .own = .{}, .retired = false, .all = d };
    // GTK drops the widget's frame callbacks before this.
    scroll.as(gobject.Object).setDataFull("renux-scroll-part", part, &glib.free);
    listen(part, scroll.getChild().?, &Gestures(*Part).scrolled);
}

/// What is scrolled in `w` stays there, instead of moving the page behind it once `w` is at its end.
/// Ctrl still zooms that page.
pub fn contain(w: *gtk.Widget) void {
    const wheel = gtk.EventControllerScroll.new(.{ .vertical = true, .horizontal = true });
    _ = gtk.EventControllerScroll.signals.scroll.connect(wheel, ?*anyopaque, &contained, null, .{});
    w.addController(wheel.as(gtk.EventController));
}

fn contained(ctl: *gtk.EventControllerScroll, _: f64, _: f64, _: ?*anyopaque) callconv(.c) c_int {
    const mods = keys.modsFromGdk(@bitCast(ctl.as(gtk.EventController).getCurrentEventState()));
    return @intFromBool(mods & keys.ctrl == 0);
}

fn listen(d: anytype, on: *gtk.Widget, scroll: *const fn (*gtk.EventControllerScroll, f64, f64, @TypeOf(d)) callconv(.c) c_int) void {
    const Input = Gestures(@TypeOf(d));
    // GTK asks the last one added first.
    const end = gtk.EventControllerLegacy.new();
    _ = gtk.EventControllerLegacy.signals.event.connect(end, @TypeOf(d), &Input.passing, d, .{});
    on.addController(end.as(gtk.EventController));
    const wheel = gtk.EventControllerScroll.new(.{ .vertical = true, .horizontal = true, .kinetic = true });
    _ = gtk.EventControllerScroll.signals.scroll_begin.connect(wheel, @TypeOf(d), &Input.began, d, .{});
    _ = gtk.EventControllerScroll.signals.decelerate.connect(wheel, @TypeOf(d), &Input.flicked, d, .{});
    _ = gtk.EventControllerScroll.signals.scroll.connect(wheel, @TypeOf(d), scroll, d, .{});
    on.addController(wheel.as(gtk.EventController));
}

fn Gestures(comptime View: type) type {
    return struct {
        fn motionOf(d: View) *Motion {
            return if (@TypeOf(d.motion) == Motion) &d.motion else d.motion;
        }

        fn began(_: *gtk.EventControllerScroll, d: View) callconv(.c) void {
            const m = motionOf(d);
            cancel(m, d.scroll);
            m.touch = false;
        }

        fn take(ctl: *gtk.EventControllerScroll, m: *Motion) void {
            m.taken = ctl.as(gtk.EventController).getCurrentEvent();
            m.taken_at = ctl.as(gtk.EventController).getCurrentEventTime();
        }

        /// Comes after the others on the same widget.
        fn passing(_: *gtk.EventControllerLegacy, event: *gdk.Event, d: View) callconv(.c) c_int {
            const m = motionOf(d);
            return @intFromBool(event == m.taken and event.getTime() == m.taken_at);
        }

        fn scrolled(ctl: *gtk.EventControllerScroll, dx: f64, dy: f64, d: View) callconv(.c) c_int {
            const m = motionOf(d);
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
            take(ctl, m);
            cancel(m, d.scroll);
            const adj = d.scroll.getVadjustment();
            adj.setValue(adj.getValue() + dy * settings.current.scroll_speed);
            return 1;
        }

        fn scrolledAround(ctl: *gtk.EventControllerScroll, dx: f64, dy: f64, d: View) callconv(.c) c_int {
            if (d.scroll.as(gtk.Widget).getMapped() == 0) return 0;
            if (scrolled(ctl, dx, dy, d) != 0) return 1;
            const mods = keys.modsFromGdk(@bitCast(ctl.as(gtk.EventController).getCurrentEventState()));
            if (ctl.getUnit() == .surface or mods != 0 or @abs(dx) > @abs(dy)) return 0;
            cancel(motionOf(d), d.scroll);
            const adj = d.scroll.getVadjustment();
            // The distance GTK moves for one notch.
            adj.setValue(adj.getValue() + dy * std.math.pow(f64, adj.getPageSize(), 2.0 / 3.0));
            return 1;
        }

        fn flicked(ctl: *gtk.EventControllerScroll, _: f64, vy: f64, d: View) callconv(.c) void {
            const m = motionOf(d);
            const w = d.scroll.as(gtk.Widget);
            if (!m.touch) return;
            take(ctl, m);
            if (d.retired or vy == 0 or w.getMapped() == 0 or adw.getEnableAnimations(w) == 0) return;
            m.touch = false;
            m.speed = vy * settings.current.scroll_speed;
            m.last = d.scroll.getVadjustment().getValue();
            run(m, w);
        }
    };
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

pub fn to(m: *Motion, scroll: *gtk.ScrolledWindow, target: f64) void {
    move(m, scroll, target);
}

/// The page moved in its window. Take the view along, and a scroll that is on its way.
pub fn shift(m: *Motion, scroll: *gtk.ScrolledWindow, distance: f64) void {
    const adj = scroll.getVadjustment();
    const running = m.tick != 0 and adj.getValue() == m.last;
    adj.setValue(adj.getValue() + distance);
    if (!running) return;
    m.last = adj.getValue();
    m.target += distance;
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

/// Move only far enough to show this part of the page, without an animation of
/// its own: for something that is already growing.
pub fn keep(scroll: *gtk.ScrolledWindow, top: f64, bottom: f64) void {
    const adj = scroll.getVadjustment();
    adj.setValue(nearest(adj.getValue(), adj.getPageSize(), top, bottom));
}

/// Calls back once GTK has given everything its new size, but before that frame
/// is drawn. An idle callback would correct the scroll position a frame late.
pub const AfterLayout = struct {
    clock: ?*gdk.FrameClock = null,
    id: c_ulong = 0,

    pub fn run(self: *AfterLayout, w: *gtk.Widget, comptime T: type, call: *const fn (*gdk.FrameClock, T) callconv(.c) void, data: T) void {
        if (self.clock != null) return;
        const clock = w.getFrameClock() orelse return;
        _ = clock.as(gobject.Object).ref();
        self.clock = clock;
        self.id = gdk.FrameClock.signals.layout.connect(clock, T, call, data, .{ .after = true });
        clock.requestPhase(.{ .layout = true });
    }

    pub fn stop(self: *AfterLayout) void {
        const clock = self.clock orelse return;
        self.clock = null;
        gobject.signalHandlerDisconnect(clock.as(gobject.Object), self.id);
        clock.as(gobject.Object).unref();
    }
};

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
