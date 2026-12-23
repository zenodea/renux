//! The terminal owns keyboard input, IME, clipboard paste and Rex bindings. A second
//! UI on the same editor supplies redraws and accepts grid-relative pointer events.
const std = @import("std");
const gtk = @import("gtk");
const glib = @import("glib");
const gio = @import("gio");
const gobject = @import("gobject");
const control = @import("../../rex/control.zig");
const Server = @import("../../rex/server.zig").Server;
const json = @import("../../util/json.zig");
const termview = @import("../../terminal/termview.zig");
const TermView = termview.TermView;
const settings = @import("../../settings/settings.zig");
const gdk = @import("gdk");
const adw = @import("adw");
const keys = @import("../../terminal/keys.zig");
const Model = @import("grid.zig").Model;
const Paint = @import("renderer.zig").Paint;
const Chrome = @import("chrome.zig").Chrome;
const gpa = std.heap.c_allocator;

pub fn attach(body: *gtk.Overlay, tv: *TermView) void {
    const view = tv.server.sessionView(tv.session_id) orelse return;
    const win = view.windowOf(tv.block_id) orelse return;
    const block = win.findBlock(tv.block_id) orelse return;
    if (!std.mem.eql(u8, block.flavor, Server.nvim_flavor)) return;
    const e = gpa.create(Editor) catch return;
    const area = gtk.DrawingArea.new();
    const root = area.as(gtk.Widget);
    e.* = .{ .term = tv, .root = root };
    _ = std.fmt.bufPrint(&e.client, "{x:0>8}{x:0>8}", .{ glib.randomInt(), glib.randomInt() }) catch unreachable;
    tv.editor = e;
    root.as(gtk.Accessible).updateProperty(.label, @as([*:0]const u8, "Neovim editor"), @as(c_int, -1));
    root.addCssClass("renux-nvim");
    root.setVisible(0);
    body.addOverlay(root);
    // The terminal and overlay are siblings, released in unspecified order.
    _ = root.as(gobject.Object).ref();
    e.paint.init(area, &e.model, tv);
    tv.acceptDrops(root);
    const click = gtk.GestureClick.new();
    click.as(gtk.GestureSingle).setButton(0);
    _ = gtk.GestureClick.signals.pressed.connect(click, *Editor, &Editor.press, e, .{});
    _ = gtk.GestureClick.signals.released.connect(click, *Editor, &Editor.release, e, .{});
    root.addController(click.as(gtk.EventController));
    const motion = gtk.EventControllerMotion.new();
    _ = gtk.EventControllerMotion.signals.motion.connect(motion, *Editor, &Editor.motion, e, .{});
    root.addController(motion.as(gtk.EventController));
    const wheel = gtk.EventControllerScroll.new(.{ .vertical = true, .horizontal = true, .kinetic = true });
    _ = gtk.EventControllerScroll.signals.scroll_begin.connect(wheel, *Editor, &Editor.beginScroll, e, .{});
    _ = gtk.EventControllerScroll.signals.decelerate.connect(wheel, *Editor, &Editor.decelerate, e, .{});
    _ = gtk.EventControllerScroll.signals.scroll.connect(wheel, *Editor, &Editor.scroll, e, .{});
    root.addController(wheel.as(gtk.EventController));
    _ = gtk.Widget.signals.map.connect(tv.widget(), *Editor, &Editor.mapped, e, .{});
    _ = gtk.Widget.signals.unmap.connect(tv.widget(), *Editor, &Editor.unmapped, e, .{});
    if (tv.widget().getMapped() != 0) e.schedule(1);
}

const Size = struct { cols: usize, rows: usize };
const Event = struct {
    button: []const u8 = "",
    action: []const u8 = "",
    mods: u4 = 0,
    grid: usize = 0,
    row: usize = 0,
    col: usize = 0,
    popup: ?usize = null,
    tab: ?u32 = null,

    pub fn jsonStringify(ev: Event, jw: anytype) !void {
        if (ev.tab) |id| return jw.write(.{ "tab", id });
        if (ev.popup) |i| return jw.write(.{ "popup", i });
        const names = [_][]const u8{ "", "S", "C", "SC", "A", "SA", "CA", "SCA" };
        return jw.write(.{ "mouse", ev.button, ev.action, names[ev.mods & 7], ev.grid, ev.row, ev.col });
    }
};

pub const Editor = struct {
    term: *TermView,
    root: *gtk.Widget,
    paint: Paint = .{},
    model: Model = Model.init(gpa),
    chrome: Chrome = Chrome.init(gpa),
    title: []const u8 = "",
    client: [16]u8 = undefined,
    terminal_only: bool = false,
    enable: bool = false,
    copy_generation: u64 = 0,
    seq: i64 = 0,
    pending: bool = false,
    requested: bool = false,
    copying: bool = false,
    stale: bool = false,
    disabled: bool = false,
    retired: bool = false,
    dead: bool = false,
    timer: c_uint = 0,
    poll_ms: c_uint = 1,
    urgent: bool = false,
    failures: u8 = 0,
    events: [64]Event = undefined,
    count: usize = 0,
    button: ?[]const u8 = null,
    hover: ?@import("renderer.zig").Hit = null,
    x: f64 = 0,
    y: f64 = 0,
    wheel: [2]f64 = .{ 0, 0 },
    coast_tick: c_uint = 0,
    coast_us: i64 = 0,
    coast_speed: f64 = 0,
    coast_hit: Event = .{},
    trackpad: bool = false,

    pub fn visible(e: *Editor) bool {
        return e.root.getVisible() != 0;
    }

    pub fn size(e: *Editor, width: c_int, height: c_int) Size {
        const fit = e.paint.size(@max(width, 0), @max(height, 0));
        const cols: usize = @min(fit.cols, 1000);
        return .{ .cols = cols, .rows = @min(fit.rows -| (e.chrome.top_rows + e.chrome.bottom_rows), 500, 200000 / @max(cols, 1)) };
    }

    fn refit(e: *Editor) void {
        const w = e.term.widget();
        e.term.resized(w.getWidth(), w.getHeight());
        w.queueDraw();
    }

    pub fn zoom(e: *Editor, delta: f64) void {
        if (e.paint.zoom(if (delta == 0) 0 else if (delta > 0) 1 else -1)) {
            e.refit();
            e.wake();
        }
    }

    pub fn focusChanged(e: *Editor, active: bool) void {
        e.root.queueDraw();
        if (active) e.wake() else e.stopCoast();
    }

    fn mapped(_: *gtk.Widget, e: *Editor) callconv(.c) void {
        e.schedule(1);
    }

    fn unmapped(_: *gtk.Widget, e: *Editor) callconv(.c) void {
        if (!e.retired) e.stop(false);
    }

    pub fn toggle(e: *Editor) void {
        if (e.disabled or e.terminal_only) {
            e.disabled = false;
            e.terminal_only = false;
            e.enable = true;
            e.failures = 0;
            e.schedule(1);
        } else {
            e.terminal_only = true;
            e.enable = false;
            e.stop(true);
            e.schedule(1000);
        }
    }

    fn stop(e: *Editor, switch_block: bool) void {
        e.stopCoast();
        e.wheel = .{ 0, 0 };
        if (e.timer != 0) _ = glib.Source.remove(e.timer);
        e.timer = 0;
        if (e.requested or switch_block) {
            e.requested = false;
            if (e.term.server.control) |c| c.fire("block.method", .{
                .session_id = e.term.session_id,
                .block_id = e.term.block_id,
                .method = "gui",
                .args = .{ .client = &e.client, .seq = e.seq, .cols = 80, .rows = 24, .events = &[_]Event{}, .detach = true, .mode = if (switch_block) "terminal" else "auto" },
            });
        }
        e.urgent = false;
        e.poll_ms = 1;
        e.stale = e.pending;
        e.seq = 0;
        e.count = 0;
        e.button = null;
        e.hover = null;
        if (e.title.len != 0) {
            gpa.free(e.title);
            e.title = "";
            if (!e.retired) e.term.updateLiveTitle();
        }
        if (e.visible() and !e.retired) {
            if (e.term.term()) |t| t.invalidateFrame();
            e.root.setVisible(0);
            e.refit();
        }
    }

    pub fn retire(e: *Editor) void {
        if (e.retired) return;
        e.retired = true;
        e.stop(false);
    }

    pub fn destroy(e: *Editor) void {
        e.retire();
        e.dead = true;
        e.paint.deinit();
        e.root.as(gobject.Object).unref();
        e.chrome.deinit();
        e.model.deinit();
        if (!e.pending and !e.copying) gpa.destroy(e);
    }

    fn schedule(e: *Editor, delay: c_uint) void {
        if (e.disabled or e.retired or e.pending or e.term.widget().getMapped() == 0) return;
        if (e.timer != 0) _ = glib.Source.remove(e.timer);
        e.timer = glib.timeoutAdd(delay, &poll, e);
    }

    pub fn wake(e: *Editor) void {
        if (e.retired or e.disabled or e.terminal_only or e.failures != 0 or e.urgent) return;
        e.poll_ms = 1;
        e.urgent = true;
        e.schedule(1);
    }

    fn poll(ctx: ?*anyopaque) callconv(.c) c_int {
        const e: *Editor = @ptrCast(@alignCast(ctx.?));
        e.timer = 0;
        e.fetch();
        return 0;
    }

    fn fetch(e: *Editor) void {
        e.urgent = false;
        const c = e.term.server.control orelse return e.schedule(500);
        const w = e.term.widget();
        const fit = e.size(w.getWidth(), w.getHeight());
        if (fit.cols < 2 or fit.rows < 2) return e.schedule(100);
        if (e.term.copy_mode != null) return e.schedule(200);
        const events = e.events[0..e.count];
        e.count = 0;
        e.pending = true;
        e.requested = true;
        const mode: []const u8 = if (e.enable) "graphical" else "auto";
        e.enable = false;
        c.callTimeout("block.method", .{
            .session_id = e.term.session_id,
            .block_id = e.term.block_id,
            .method = "gui",
            .args = .{ .client = &e.client, .seq = e.seq, .cols = fit.cols, .rows = fit.rows, .events = events, .mode = mode },
        }, 2500, control.Callback.of(Editor, e, received));
    }

    fn failed(e: *Editor, reason: []const u8) void {
        e.failures +|= 1;
        e.stop(e.failures >= 3);
        if (e.failures >= 3) {
            e.disabled = true;
            e.term.server.notifyMessage(reason);
        } else e.schedule(500);
    }

    // Keys, pointer input, PTY output and focus wake us even during a long idle interval.
    fn nextPoll(previous: c_uint, active: bool, redraw: bool, urgent: bool) c_uint {
        if (urgent) return 1;
        if (redraw) return 8;
        const cap: c_uint = if (active) 250 else 1000;
        return std.math.clamp(previous * 2, 8, cap);
    }

    test "empty polls back off until input or a redraw" {
        var delay: c_uint = 1;
        for ([_]c_uint{ 8, 16, 32, 64, 128, 250, 250 }) |expected| {
            delay = nextPoll(delay, true, false, false);
            try std.testing.expectEqual(expected, delay);
        }
        try std.testing.expectEqual(1000, nextPoll(1000, false, false, false));
        try std.testing.expectEqual(8, nextPoll(1000, false, true, false));
        try std.testing.expectEqual(1, nextPoll(1000, false, false, true));
        try std.testing.expectEqual(1, nextPoll(8, true, true, true));
    }

    fn received(e: *Editor, result: control.Result) void {
        e.pending = false;
        if (e.dead) {
            if (!e.copying) gpa.destroy(e);
            return;
        }
        if (e.stale) {
            e.stale = false;
            return e.schedule(1);
        }
        if (result == .err) return e.failed("Nvim is using the terminal. Check the host plugin and Python msgpack, then toggle the graphical view to retry.");
        if (json.boolean(result.ok, "terminal") orelse false) {
            e.requested = false;
            e.terminal_only = true;
            e.stop(false);
            return e.schedule(1000);
        }
        e.terminal_only = false;
        if (e.term.copy_mode != null) {
            e.stop(false);
            return e.schedule(200);
        }
        const invalid = "Nvim returned an invalid redraw. Switched to the terminal.";
        const seq = json.int(result.ok, "seq") orelse return e.failed(invalid);
        if (seq == 1) {
            e.model.deinit();
            e.model = Model.init(gpa);
            e.model.font_changed = true;
            e.chrome.deinit();
            e.chrome = Chrome.init(gpa);
            // With a composed grid Neovim already drew tabs, messages and the
            // command line. Don't overlay them or reserve a second footer.
            if (json.boolean(result.ok, "composed") orelse false) e.chrome.bottom_rows = 0;
            e.count = 0;
        } else if (seq <= 1 or seq - 1 != e.seq) return e.failed(invalid);
        e.seq = seq;
        const redraw = json.get(result.ok, "redraw") orelse return e.failed(invalid);
        if (redraw != .array) return e.failed(invalid);
        const changed = redraw.array.items.len != 0;
        var partial = false;
        if (changed) {
            const flush = e.model.apply(redraw) catch return e.failed(invalid);
            if (e.chrome.bottom_rows != 0) e.chrome.apply(redraw, &e.model, flush) catch return e.failed(invalid);
            if (flush and e.model.grid(1) != null) {
                if (!e.visible() or e.paint.top_rows != e.chrome.top_rows or e.model.font_changed) {
                    if (e.model.font_changed) {
                        e.paint.fontChanged();
                        e.model.font_changed = false;
                    }
                    e.paint.top_rows = e.chrome.top_rows;
                    e.root.setVisible(1);
                    e.refit();
                }
                e.failures = 0;
                e.paint.changed();
            }
            partial = !flush;
        }
        if (json.str(result.ok, "title")) |title| {
            if (title.len <= 224 and !std.mem.eql(u8, title, e.title) and std.mem.indexOfScalar(u8, title, 0) == null) {
                if (gpa.dupe(u8, title)) |copy| {
                    gpa.free(e.title);
                    e.title = copy;
                    e.term.updateLiveTitle();
                } else |_| {}
            }
        }
        // Drain a frame split across replies without waiting a full frame between chunks.
        e.poll_ms = nextPoll(e.poll_ms, e.term.active_pane, changed, partial or e.urgent or e.count != 0);
        e.schedule(e.poll_ms);
    }

    /// Copy from Neovim's Visual region, not a stale selection in the covered terminal.
    pub fn copySelection(e: *Editor) void {
        if (e.retired or e.copying) return;
        const c = e.term.server.control orelse return;
        Server.clipboardChanged();
        e.copy_generation = Server.clipboardGeneration();
        e.copying = true;
        c.call("block.method", .{ .session_id = e.term.session_id, .block_id = e.term.block_id, .method = "selection", .args = struct {}{} }, control.Callback.of(Editor, e, copied));
    }

    fn copied(e: *Editor, result: control.Result) void {
        e.copying = false;
        if (e.dead) {
            if (!e.pending) gpa.destroy(e);
            return;
        }
        if (e.retired or !e.visible() or e.copy_generation != Server.clipboardGeneration()) return;
        if (result == .err) return e.term.server.notifyMessage(result.err.message);
        if (!(json.boolean(result.ok, "active") orelse false)) return;
        var text: std.ArrayList(u8) = .empty;
        defer text.deinit(gpa);
        for (json.array(result.ok, "lines"), 0..) |line, i| {
            if (line != .string or line.string.len > 32768 -| text.items.len) return;
            if (i != 0) text.append(gpa, '\n') catch return;
            text.appendSlice(gpa, line.string) catch return;
        }
        if (text.items.len == 0) return;
        text.append(gpa, 0) catch return;
        e.term.widget().getClipboard().setText(@ptrCast(text.items.ptr));
    }

    // Use the host's cwd-confined open method. A filename is never editor input.
    pub fn openDropped(e: *Editor, files: []const *gio.File) bool {
        const tv = e.term;
        const c = tv.server.control orelse return false;
        var paths: [16][*:0]u8 = undefined;
        if (files.len > paths.len) {
            tv.server.notifyMessage("Drop up to 16 files at a time");
            return false;
        }
        var count: usize = 0;
        defer for (paths[0..count]) |path| glib.free(path);
        for (files) |file| {
            if (file.isNative() == 0) return false;
            const path = file.getPath() orelse return false;
            paths[count] = path;
            count += 1;
            if (!std.unicode.utf8ValidateSlice(std.mem.span(path))) return false;
        }
        for (paths[0..count]) |path| {
            c.call("block.method", .{ .session_id = tv.session_id, .block_id = tv.block_id, .method = "open", .args = .{ .path = std.mem.span(path) } }, control.Callback.of(Server, tv.server, opened));
        }
        e.wake();
        return true;
    }

    fn opened(server: *Server, result: control.Result) void {
        if (result == .err) server.notifyMessage(result.err.message);
    }

    fn enqueue(e: *Editor, ev: Event) void {
        if (e.retired or !e.visible()) return;
        // Coalesce rapid pointer samples; leave room for the matching release.
        if (e.count != 0) {
            const last = e.events[e.count - 1];
            if ((std.mem.eql(u8, ev.action, "drag") and std.mem.eql(u8, last.action, "drag")) or
                (std.mem.eql(u8, ev.button, "move") and std.mem.eql(u8, last.button, "move"))) e.count -= 1;
        }
        if (e.count >= e.events.len - @as(usize, @intFromBool(!std.mem.eql(u8, ev.action, "release")))) return;
        e.events[e.count] = ev;
        e.count += 1;
        e.wake();
    }

    fn mouse(e: *Editor, ctl: *gtk.EventController, button: []const u8, action: []const u8) void {
        const hit = e.paint.hit(e.x, e.y);
        if (std.mem.eql(u8, button, "move")) {
            if (hit.popup != null or (e.chrome.top_rows != 0 and e.y - e.paint.pad_y < e.paint.cell_h)) {
                e.hover = null;
                return;
            }
            if (e.hover) |previous| if (std.meta.eql(previous, hit)) return;
            e.hover = hit;
        } else e.hover = null;
        e.enqueue(.{ .button = button, .action = action, .mods = keys.modsFromGdk(@bitCast(ctl.getCurrentEventState())), .grid = hit.grid, .row = hit.row, .col = hit.col });
    }

    fn press(click: *gtk.GestureClick, _: c_int, x: f64, y: f64, e: *Editor) callconv(.c) void {
        if (e.retired) return;
        e.stopCoast();
        _ = e.term.widget().grabFocus();
        if (!e.term.active_pane) if (e.term.on_focus) |f| f.f(f.ctx, e.term.block_id);
        e.x = x;
        e.y = y;
        if (e.chrome.top_rows != 0 and y - e.paint.pad_y < e.paint.cell_h) {
            if (e.chrome.tabAt(@intFromFloat(@max(0, x - e.paint.pad_x) / e.paint.cell_w))) |id| e.enqueue(.{ .tab = id });
            return;
        }
        if (e.paint.hit(x, y).popup) |index| return e.enqueue(.{ .popup = index });
        e.button = switch (click.as(gtk.GestureSingle).getCurrentButton()) {
            1 => "left",
            2 => "middle",
            3 => "right",
            8 => "x1",
            9 => "x2",
            else => return,
        };
        e.mouse(click.as(gtk.EventController), e.button.?, "press");
    }

    fn release(click: *gtk.GestureClick, _: c_int, x: f64, y: f64, e: *Editor) callconv(.c) void {
        e.x = x;
        e.y = y;
        e.mouse(click.as(gtk.EventController), e.button orelse return, "release");
        e.button = null;
    }

    fn motion(ctl: *gtk.EventControllerMotion, x: f64, y: f64, e: *Editor) callconv(.c) void {
        e.x = x;
        e.y = y;
        if (e.button) |button| {
            e.mouse(ctl.as(gtk.EventController), button, "drag");
        } else if (e.model.mouse_on and e.model.mousemoveevent) {
            e.mouse(ctl.as(gtk.EventController), "move", "");
        } else e.hover = null;
    }

    fn scroll(ctl: *gtk.EventControllerScroll, dx: f64, dy: f64, e: *Editor) callconv(.c) c_int {
        e.stopCoast();
        const base = ctl.as(gtk.EventController);
        const mods = keys.modsFromGdk(@bitCast(base.getCurrentEventState()));
        if (mods & keys.ctrl != 0) {
            if (dy != 0) e.zoom(-dy);
            return 1;
        }
        const hit = e.paint.hit(e.x, e.y);
        e.coast_hit = .{ .button = "wheel", .mods = mods, .grid = hit.grid, .row = hit.row, .col = hit.col };
        e.trackpad = ctl.getUnit() == .surface;
        for ([_]f64{ dx, dy }, 0..) |delta, axis| {
            const cell = if (axis == 0) e.paint.cell_w else e.paint.cell_h;
            e.sendWheel(axis, if (e.trackpad) trackpadSteps(delta, cell, settings.current.scroll_speed) else delta);
        }
        return 1;
    }

    fn trackpadSteps(pixels: f64, cell: f64, speed: f64) f64 {
        return pixels * speed / @max(1, cell);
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

    fn sendWheel(e: *Editor, axis: usize, delta: f64) void {
        const amount = steps(&e.wheel[axis], delta);
        var event = e.coast_hit;
        event.action = if (axis == 0) (if (amount < 0) "left" else "right") else (if (amount < 0) "up" else "down");
        // Leave space for clicks and releases even if a remote host falls behind.
        for (0..@min(e.events.len -| (e.count + 8), @abs(amount))) |_| e.enqueue(event);
    }

    fn stopCoast(e: *Editor) void {
        if (e.coast_tick != 0) e.root.removeTickCallback(e.coast_tick);
        e.coast_tick = 0;
        e.trackpad = false;
    }

    fn beginScroll(_: *gtk.EventControllerScroll, e: *Editor) callconv(.c) void {
        e.stopCoast();
    }

    fn decelerate(_: *gtk.EventControllerScroll, _: f64, vy: f64, e: *Editor) callconv(.c) void {
        if (!e.trackpad or e.retired or !e.visible() or e.coast_hit.mods != 0 or adw.getEnableAnimations(e.root) == 0) return;
        e.coast_speed = vy * settings.current.scroll_speed;
        e.coast_us = glib.getMonotonicTime();
        if (e.coast_tick == 0) e.coast_tick = e.root.addTickCallback(&coast, e, null);
    }

    fn coast(_: *gtk.Widget, clock: *gdk.FrameClock, data: ?*anyopaque) callconv(.c) c_int {
        const e: *Editor = @ptrCast(@alignCast(data.?));
        const now = clock.getFrameTime();
        const seconds = std.math.clamp(@as(f64, @floatFromInt(now - e.coast_us)) / 1e6, 0, 0.05);
        e.coast_us = now;
        e.sendWheel(1, e.coast_speed * seconds / e.paint.cell_h);
        e.coast_speed *= std.math.pow(f64, termview.coast_fade_per_second, seconds);
        if (@abs(e.coast_speed) >= termview.coast_slowest_px_per_second) return 1;
        e.coast_tick = 0;
        return 0;
    }
};
