//! Optional one-shot GTK window. No Rex connection, session or terminal until launch.
//! Each visible window still has its own process and can outlive all the others.
const std = @import("std");
const glib = @import("glib");
const gio = @import("gio");
const gtk = @import("gtk");
const App = @import("app.zig").App;
const launch = @import("../single_launch.zig");
const xml =
    \\<node><interface name="dev.renux.Standby"><method name="Open">
    \\<arg type="s" direction="in"/><arg type="s" direction="in"/>
    \\<arg type="b" direction="out"/>
    \\</method></interface></node>
;

var owner: c_uint = 0;
var registration: c_uint = 0;
/// This program's path, read at the start: once an upgrade replaces the file, the system only
/// names the deleted one.
var program: [4096]u8 = undefined;

fn borrowed(_: ?*anyopaque) callconv(.c) void {}

pub fn listen(a: *App) bool {
    var buf: [80]u8 = undefined;
    const dest = launch.name(@import("../main.zig").io, "/proc/self/exe", &buf) orelse return false;
    const n = std.process.executablePath(@import("../main.zig").io, &program) catch return false;
    if (n >= program.len) return false;
    program[n] = 0;
    const bus = a.app.as(gio.Application).getDbusConnection() orelse return false;
    const node = gio.DBusNodeInfo.newForXml(xml, null) orelse return false;
    defer node.unref();
    const methods: gio.DBusInterfaceVTable = .{ .f_method_call = &open, .f_get_property = null, .f_set_property = null, .f_padding = undefined };
    registration = bus.registerObject(launch.path, node.lookupInterface(launch.interface).?, &methods, a, &borrowed, null);
    if (registration == 0) return false;
    owner = gio.busOwnNameOnConnection(bus, dest.ptr, .{ .do_not_queue = true }, null, &lost, a, null);
    if (owner == 0) return false;
    // Where the two never match, replacing this window wouldn't help.
    if (!replaced()) _ = glib.timeoutAddSeconds(60, &checkUpgrade, a);
    return true;
}

/// Whether another build has taken this program's place. `renux-single` looks for a window of
/// that build and no longer finds this one. A file missing for a moment, while it is being
/// replaced, doesn't count.
fn replaced() bool {
    const io = @import("../main.zig").io;
    var own_buf: [80]u8 = undefined;
    var new_buf: [80]u8 = undefined;
    const own = launch.name(io, "/proc/self/exe", &own_buf) orelse return false;
    const new = launch.name(io, std.mem.sliceTo(&program, 0), &new_buf) orelse return false;
    return !std.mem.eql(u8, own, new);
}

/// Hands over to the new build after an upgrade, unless this window is already in use.
fn checkUpgrade(ctx: ?*anyopaque) callconv(.c) c_int {
    const a: *App = @ptrCast(@alignCast(ctx.?));
    if (owner == 0) return 0;
    if (!replaced() or !prepareNext()) return 1;
    a.app.as(gio.Application).quit();
    return 0;
}

fn lost(_: *gio.DBusConnection, _: [*:0]const u8, ctx: ?*anyopaque) callconv(.c) void {
    const a: *App = @ptrCast(@alignCast(ctx.?));
    if (owner != 0) a.app.as(gio.Application).quit();
}

fn open(bus: *gio.DBusConnection, _: ?[*:0]const u8, _: [*:0]const u8, _: ?[*:0]const u8, _: [*:0]const u8, args: *glib.Variant, call: *gio.DBusMethodInvocation, ctx: ?*anyopaque) callconv(.c) void {
    const a: *App = @ptrCast(@alignCast(ctx.?));
    const target = args.getChildValue(0);
    defer target.unref();
    const id = std.mem.span(target.getString(null));
    const activation = args.getChildValue(1);
    defer activation.unref();
    const own_id: ?[]u8 = std.heap.c_allocator.dupe(u8, id) catch null;
    // A second request while this window is being claimed starts normally instead.
    const accept = owner != 0 and own_id != null and (id.len == 0 or std.mem.startsWith(u8, id, "window:"));
    call.returnValue(glib.Variant.newTuple(&.{glib.Variant.newBoolean(@intFromBool(accept))}, 1));
    if (!accept) return if (own_id) |o| std.heap.c_allocator.free(o);
    _ = bus.unregisterObject(registration);
    gio.busUnownName(owner);
    owner = 0;
    const token = activation.getString(null);
    if (token[0] != 0) a.window.as(gtk.Window).setStartupId(token);
    a.openPrepared(if (id.len == 0) .new else .{ .existing = own_id.? });
    _ = glib.idleAdd(&refill, null);
}

fn refill(_: ?*anyopaque) callconv(.c) c_int {
    _ = prepareNext();
    return 0;
}

fn prepareNext() bool {
    var argv = [_:null]?[*:0]u8{ @ptrCast(&program), @constCast("--prepare-single") };
    return glib.spawnAsync(null, &argv, null, .{}, null, null, null, null) != 0;
}
