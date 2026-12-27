//! Turn wheel and trackpad gestures into Neovim mouse events.
const std = @import("std");
const gtk = @import("gtk");
const glib = @import("glib");
const gdk = @import("gdk");
const adw = @import("adw");
const termview = @import("../../terminal/termview.zig");
const settings = @import("../../settings/settings.zig");
const keys = @import("../../terminal/keys.zig");
const Editor = @import("block.zig").Editor;
const completion = @import("completion.zig");
const input = @import("input.zig");

pub fn attach(e: *Editor) void {
    const wheel = gtk.EventControllerScroll.new(.{ .vertical = true, .horizontal = true, .kinetic = true });
    _ = gtk.EventControllerScroll.signals.scroll_begin.connect(wheel, *Editor, &beginScroll, e, .{});
    _ = gtk.EventControllerScroll.signals.decelerate.connect(wheel, *Editor, &decelerate, e, .{});
    _ = gtk.EventControllerScroll.signals.scroll.connect(wheel, *Editor, &scroll, e, .{});
    e.root.addController(wheel.as(gtk.EventController));
}

fn scroll(ctl: *gtk.EventControllerScroll, dx: f64, dy: f64, e: *Editor) callconv(.c) c_int {
    stopCoast(e);
    const base = ctl.as(gtk.EventController);
    const mods = keys.modsFromGdk(@bitCast(base.getCurrentEventState()));
    const pixels = ctl.getUnit() == .surface;
    if (mods & keys.ctrl != 0) {
        // One step for each wheel notch, or for 40 pixels of a trackpad swipe.
        const amount = steps(&e.zoom_rest, if (pixels) -dy / 40 else -dy);
        if (amount != 0) e.zoom(@floatFromInt(amount));
        return 1;
    }
    if (mods == 0 and dy != 0 and e.chrome.page_size != 0) {
        const root = e.model.grid(1) orelse return 1;
        const top = e.paint.pad_y + @as(f64, @floatFromInt(root.rows + e.chrome.top_rows -| e.chrome.page_size)) * e.paint.cell_h;
        if (e.y >= top) {
            const rows = listRows(e, dy, pixels);
            // Paging by zero rows closes the pager.
            if (rows == 0 or e.pageMessages(rows)) return 1;
        }
    }
    const hit = e.paint.hit(e.x, e.y);
    if (hit.popup != null) {
        completion.scrollMenu(&e.paint, listRows(e, dy, pixels));
        return 1;
    }
    e.coast_hit = .{ .button = "wheel", .mods = mods, .grid = hit.grid, .row = hit.row, .col = hit.col };
    e.trackpad = pixels;
    for ([_]f64{ dx, dy }, 0..) |delta, axis| {
        const cell = if (axis == 0) e.paint.cell_w else e.paint.cell_h;
        sendWheel(e, axis, if (e.trackpad) trackpadSteps(delta, cell, settings.current.scroll_speed) else delta);
    }
    return 1;
}

fn trackpadSteps(pixels: f64, cell: f64, speed: f64) f64 {
    return pixels * speed / @max(1, cell);
}

// Rows to move a list Renux scrolls itself: three for a wheel notch, the distance for a trackpad.
fn listRows(e: *Editor, dy: f64, pixels: bool) i32 {
    return steps(&e.wheel[1], if (pixels) trackpadSteps(dy, e.paint.cell_h, settings.current.scroll_speed) else 3 * dy);
}

fn steps(rest: *f64, delta: f64) i32 {
    const amount = std.math.clamp(rest.* + delta, -48, 48);
    rest.* = amount - @trunc(amount);
    return @intFromFloat(amount);
}

test "trackpad speed retains subcell motion and fast flicks" {
    var rest: f64 = 0;
    try std.testing.expectEqual(0, steps(&rest, trackpadSteps(4, 20, 2)));
    try std.testing.expectEqual(1, steps(&rest, trackpadSteps(6, 20, 2)));
    try std.testing.expectEqual(-20, steps(&rest, trackpadSteps(-200, 20, 2)));
    try std.testing.expectEqual(48, steps(&rest, trackpadSteps(9000, 20, 5)));
}

test "a trackpad swipe moves a list by its distance, a wheel notch by three rows" {
    const saved = settings.current;
    defer settings.current = saved;
    settings.current.scroll_speed = 1;
    var e: Editor = .{ .term = undefined, .root = undefined };
    e.paint.cell_h = 20;
    var rows: i32 = 0;
    for (0..16) |_| rows += listRows(&e, 5, true);
    try std.testing.expectEqual(4, rows);
    try std.testing.expectEqual(-3, listRows(&e, -1, false));
}

fn sendWheel(e: *Editor, axis: usize, delta: f64) void {
    const amount = steps(&e.wheel[axis], delta);
    var event = e.coast_hit;
    event.action = if (axis == 0) (if (amount < 0) "left" else "right") else (if (amount < 0) "up" else "down");
    // Leave space for clicks and releases even if a remote host falls behind.
    for (0..@min(e.queue.events.len -| (e.queue.count + 8), @abs(amount))) |_| input.enqueue(e, event);
}

pub fn stopCoast(e: *Editor) void {
    if (e.coast_tick != 0) e.root.removeTickCallback(e.coast_tick);
    e.coast_tick = 0;
    e.trackpad = false;
}

fn beginScroll(_: *gtk.EventControllerScroll, e: *Editor) callconv(.c) void {
    stopCoast(e);
}

fn decelerate(_: *gtk.EventControllerScroll, _: f64, vy: f64, e: *Editor) callconv(.c) void {
    if (!e.trackpad or e.life != .live or !e.visible() or e.coast_hit.mods != 0 or adw.getEnableAnimations(e.root) == 0) return;
    e.coast_speed = vy * settings.current.scroll_speed;
    e.coast_us = glib.getMonotonicTime();
    if (e.coast_tick == 0) e.coast_tick = e.root.addTickCallback(&coast, e, null);
}

fn coast(_: *gtk.Widget, clock: *gdk.FrameClock, data: ?*anyopaque) callconv(.c) c_int {
    const e: *Editor = @ptrCast(@alignCast(data.?));
    const now = clock.getFrameTime();
    const seconds = std.math.clamp(@as(f64, @floatFromInt(now - e.coast_us)) / 1e6, 0, 0.05);
    e.coast_us = now;
    sendWheel(e, 1, e.coast_speed * seconds / e.paint.cell_h);
    e.coast_speed *= std.math.pow(f64, termview.coast_fade_per_second, seconds);
    if (@abs(e.coast_speed) >= termview.coast_slowest_px_per_second) return 1;
    e.coast_tick = 0;
    return 0;
}
