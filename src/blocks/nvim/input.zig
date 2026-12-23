//! Grid-relative pointer input and project file drops. Keyboard input stays on the PTY.
const std = @import("std");
const gtk = @import("gtk");
const glib = @import("glib");
const gio = @import("gio");
const control = @import("../../rex/control.zig");
const Server = @import("../../rex/server.zig").Server;
const keys = @import("../../terminal/keys.zig");
const Editor = @import("block.zig").Editor;
const scrolling = @import("scroll.zig");

pub const Event = struct {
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

pub fn attach(e: *Editor) void {
    const root = e.root;
    e.term.acceptDrops(root);
    const click = gtk.GestureClick.new();
    click.as(gtk.GestureSingle).setButton(0);
    _ = gtk.GestureClick.signals.pressed.connect(click, *Editor, &press, e, .{});
    _ = gtk.GestureClick.signals.released.connect(click, *Editor, &release, e, .{});
    root.addController(click.as(gtk.EventController));
    const motion = gtk.EventControllerMotion.new();
    _ = gtk.EventControllerMotion.signals.motion.connect(motion, *Editor, &onMotion, e, .{});
    root.addController(motion.as(gtk.EventController));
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

pub fn enqueue(e: *Editor, ev: Event) void {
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
    enqueue(e, .{ .button = button, .action = action, .mods = keys.modsFromGdk(@bitCast(ctl.getCurrentEventState())), .grid = hit.grid, .row = hit.row, .col = hit.col });
}

fn press(click: *gtk.GestureClick, _: c_int, x: f64, y: f64, e: *Editor) callconv(.c) void {
    if (e.retired) return;
    scrolling.stopCoast(e);
    _ = e.term.widget().grabFocus();
    if (!e.term.active_pane) if (e.term.on_focus) |f| f.f(f.ctx, e.term.block_id);
    e.x = x;
    e.y = y;
    if (e.chrome.top_rows != 0 and y - e.paint.pad_y < e.paint.cell_h) {
        if (e.chrome.tabAt(@intFromFloat(@max(0, x - e.paint.pad_x) / e.paint.cell_w))) |id| enqueue(e, .{ .tab = id });
        return;
    }
    if (e.paint.hit(x, y).popup) |index| return enqueue(e, .{ .popup = index });
    e.button = switch (click.as(gtk.GestureSingle).getCurrentButton()) {
        1 => "left",
        2 => "middle",
        3 => "right",
        8 => "x1",
        9 => "x2",
        else => return,
    };
    mouse(e, click.as(gtk.EventController), e.button.?, "press");
}

fn release(click: *gtk.GestureClick, _: c_int, x: f64, y: f64, e: *Editor) callconv(.c) void {
    e.x = x;
    e.y = y;
    mouse(e, click.as(gtk.EventController), e.button orelse return, "release");
    e.button = null;
}

fn onMotion(ctl: *gtk.EventControllerMotion, x: f64, y: f64, e: *Editor) callconv(.c) void {
    e.x = x;
    e.y = y;
    if (e.button) |button| {
        mouse(e, ctl.as(gtk.EventController), button, "drag");
    } else if (e.model.mouse_on and e.model.mousemoveevent) {
        mouse(e, ctl.as(gtk.EventController), "move", "");
    } else e.hover = null;
}
