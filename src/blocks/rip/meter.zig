//! Shows how loud the microphone is: a few bars whose movement starts in the middle and runs out to
//! both ends. They lie flat while nobody speaks.
const std = @import("std");
const gtk = @import("gtk");
const gdk = @import("gdk");
const adw = @import("adw");
const glib = @import("glib");
const gobject = @import("gobject");
const cairo = @import("cairo");
const draw = @import("../../util/draw.zig");

/// From the middle to one end.
const half = 4;
const bar = 2.5;
const gap = 2.5;
const height = 16;

const State = struct {
    level: f64 = 0,
    bars: [half]f64 = @splat(0),
    tick: c_uint = 0,
    frame_us: i64 = 0,
};

pub const Meter = struct {
    area: *gtk.DrawingArea,

    pub fn init() Meter {
        const area = gtk.DrawingArea.new();
        const w = area.as(gtk.Widget);
        area.setContentWidth(@round((2 * half - 1) * (bar + gap) - gap));
        area.setContentHeight(height);
        w.setValign(.center);
        const s: *State = @ptrCast(@alignCast(glib.malloc(@sizeOf(State))));
        s.* = .{};
        w.as(gobject.Object).setDataFull("rip-meter", s, &glib.free);
        area.setDrawFunc(&paint, s, null);
        return .{ .area = area };
    }

    /// `level` goes from 0 to 100.
    pub fn show(self: Meter, level: usize) void {
        const w = self.area.as(gtk.Widget);
        const s: *State = @ptrCast(@alignCast(w.as(gobject.Object).getData("rip-meter").?));
        const now = @as(f64, @floatFromInt(@min(level, 100))) / 100;
        if (now == s.level) return;
        s.level = now;
        if (w.getMapped() == 0 or adw.getEnableAnimations(w) == 0) {
            for (&s.bars, 0..) |*b, i| b.* = now * std.math.pow(f64, falloff, @floatFromInt(i));
            return w.queueDraw();
        }
        if (s.tick != 0) return;
        s.frame_us = w.getFrameClock().?.getFrameTime();
        s.tick = w.addTickCallback(&step, s, &stopped);
    }
};

/// Every bar follows the one nearer to the middle, a little later and a little lower.
const falloff = 0.8;

fn step(w: *gtk.Widget, clock: *gdk.FrameClock, data: ?*anyopaque) callconv(.c) c_int {
    const s: *State = @ptrCast(@alignCast(data.?));
    const now = clock.getFrameTime();
    const ms = std.math.clamp(@as(f64, @floatFromInt(now - s.frame_us)) / 1000, 0, 50);
    s.frame_us = now;
    var lead = s.level;
    var rest: f64 = 0;
    for (&s.bars) |*b| {
        // Up at once with the voice, and down slower.
        const pace: f64 = if (lead > b.*) 30 else 85;
        b.* += (lead - b.*) * (1 - @exp(-ms / pace));
        rest = @max(rest, @abs(lead - b.*));
        lead = b.* * falloff;
    }
    w.queueDraw();
    return @intFromBool(rest > 0.004);
}

fn stopped(data: ?*anyopaque) callconv(.c) void {
    const s: *State = @ptrCast(@alignCast(data.?));
    s.tick = 0;
}

fn paint(area: *gtk.DrawingArea, cr: *cairo.Context, _: c_int, tall: c_int, data: ?*anyopaque) callconv(.c) void {
    const s: *State = @ptrCast(@alignCast(data.?));
    var color: gdk.RGBA = undefined;
    area.as(gtk.Widget).getColor(&color);
    draw.setRgba(cr, color, 1);
    const all: f64 = @floatFromInt(tall);
    for (0..2 * half - 1) |i| {
        const from_middle = if (i < half) half - 1 - i else i - (half - 1);
        const h = bar + (all - bar) * std.math.clamp(s.bars[from_middle], 0, 1);
        draw.roundRect(cr, @as(f64, @floatFromInt(i)) * (bar + gap), (all - h) / 2, bar, h, bar / 2.0);
        cr.fill();
    }
}
