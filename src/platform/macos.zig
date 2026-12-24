//! The Mac-only touches for development builds: the Dock shows Renux's icon, and the window can
//! be frosted glass behind see-through panes. Linux desktops take the icon from the desktop
//! entry and blur see-through windows themselves.
const std = @import("std");
const builtin = @import("builtin");

const Id = ?*anyopaque;
const Sel = ?*anyopaque;
extern fn objc_getClass(name: [*:0]const u8) Id;
extern fn sel_registerName(name: [*:0]const u8) Sel;
extern fn objc_msgSend() void;
extern fn objc_msgSend_stret() void;
extern fn gdk_macos_surface_get_native_window(surface: *anyopaque) Id;

const Rect = extern struct { x: f64, y: f64, w: f64, h: f64 };

fn send(comptime R: type, target: Id, sel: [*:0]const u8, args: anytype) R {
    // Intel returns a struct over 16 bytes, such as a rectangle, through memory, which has a
    // call of its own. Apple silicon has only the one.
    const by_memory = comptime builtin.cpu.arch == .x86_64 and @typeInfo(R) == .@"struct" and @sizeOf(R) > 16;
    const msg_send = if (by_memory) &objc_msgSend_stret else &objc_msgSend;
    const s = sel_registerName(sel);
    switch (args.len) {
        0 => {
            const f: *const fn (Id, Sel) callconv(.c) R = @ptrCast(msg_send);
            return f(target, s);
        },
        1 => {
            const f: *const fn (Id, Sel, @TypeOf(args[0])) callconv(.c) R = @ptrCast(msg_send);
            return f(target, s, args[0]);
        },
        3 => {
            const f: *const fn (Id, Sel, @TypeOf(args[0]), @TypeOf(args[1]), @TypeOf(args[2])) callconv(.c) R = @ptrCast(msg_send);
            return f(target, s, args[0], args[1], args[2]);
        },
        else => @compileError("unsupported argument count"),
    }
}

pub fn setDockIcon(png_path: [:0]const u8) void {
    const ns_string = objc_getClass("NSString");
    const path = send(Id, ns_string, "stringWithUTF8String:", .{@as([*:0]const u8, png_path.ptr)});
    const image = send(Id, send(Id, objc_getClass("NSImage"), "alloc", .{}), "initWithContentsOfFile:", .{path});
    if (image == null) return std.log.warn("couldn't load the Dock icon from {s}", .{png_path});
    // The picture fills its square, as Linux desktops expect, but the Dock's own icons leave a
    // margin around theirs (an 824-point shape on a 1024-point square). Drawn edge to edge it
    // looks a size bigger than its neighbors, so it goes onto a clear square with that margin.
    const Size = extern struct { w: f64, h: f64 };
    const side: f64 = 512;
    const inset = side * (1024.0 - 824.0) / 1024.0 / 2.0;
    const canvas = send(Id, send(Id, objc_getClass("NSImage"), "alloc", .{}), "initWithSize:", .{Size{ .w = side, .h = side }});
    if (canvas == null) return;
    send(void, canvas, "lockFocus", .{});
    const draw: *const fn (Id, Sel, Rect, Rect, c_ulong, f64) callconv(.c) void = @ptrCast(&objc_msgSend);
    // A zero source rect means the whole picture; 2 is "source over".
    draw(image, sel_registerName("drawInRect:fromRect:operation:fraction:"), .{ .x = inset, .y = inset, .w = side - 2 * inset, .h = side - 2 * inset }, .{ .x = 0, .y = 0, .w = 0, .h = 0 }, 2, 1);
    send(void, canvas, "unlockFocus", .{});
    const app = send(Id, objc_getClass("NSApplication"), "sharedApplication", .{});
    send(void, app, "setApplicationIconImage:", .{canvas});
}

var effect: Id = null;

/// Puts the system's frosted glass behind the window's content, or takes it away. `surface` is
/// the window's GdkSurface; `radius` matches the window's rounded corners.
pub fn setBlur(surface: *anyopaque, on: bool, radius: f64) void {
    const window = gdk_macos_surface_get_native_window(surface) orelse return;
    if (effect == null) {
        if (!on) return;
        const content = send(Id, window, "contentView", .{});
        const frame_view = send(Id, content, "superview", .{}) orelse return;
        const bounds = send(Rect, content, "bounds", .{});
        const v = send(Id, send(Id, objc_getClass("NSVisualEffectView"), "alloc", .{}), "initWithFrame:", .{bounds}) orelse return;
        send(void, v, "setBlendingMode:", .{@as(isize, 0)}); // behind the window
        send(void, v, "setMaterial:", .{@as(isize, 21)}); // under the window background
        send(void, v, "setState:", .{@as(isize, 1)}); // always active
        send(void, v, "setAutoresizingMask:", .{@as(usize, 2 | 16)}); // follows width and height
        send(void, v, "setWantsLayer:", .{true});
        const layer = send(Id, v, "layer", .{});
        send(void, layer, "setCornerRadius:", .{radius});
        send(void, layer, "setMasksToBounds:", .{true});
        send(void, frame_view, "addSubview:positioned:relativeTo:", .{ v, @as(isize, -1), content });
        send(void, window, "setOpaque:", .{false});
        send(void, window, "setBackgroundColor:", .{send(Id, objc_getClass("NSColor"), "clearColor", .{})});
        effect = v;
    }
    send(void, effect, "setHidden:", .{!on});
}

/// Development: a test run that must never take the keyboard from the app being used. The
/// window still draws, and RENUX_SHOT pictures still work.
pub fn neverActivate() void {
    const app = send(Id, objc_getClass("NSApplication"), "sharedApplication", .{});
    send(void, app, "setActivationPolicy:", .{@as(isize, 2)}); // prohibited
}

/// Whether macOS is set to Dark appearance, whatever Renux itself shows.
pub fn systemDark() bool {
    const defaults = send(Id, objc_getClass("NSUserDefaults"), "standardUserDefaults", .{});
    const key = send(Id, objc_getClass("NSString"), "stringWithUTF8String:", .{@as([*:0]const u8, "AppleInterfaceStyle")});
    const value = send(Id, defaults, "stringForKey:", .{key}) orelse return false;
    const text = send(?[*:0]const u8, value, "UTF8String", .{}) orelse return false;
    return std.mem.eql(u8, std.mem.span(text), "Dark");
}

/// The number on Renux's Dock icon, or none for zero.
pub fn setBadge(n: u32) void {
    const app = send(Id, objc_getClass("NSApplication"), "sharedApplication", .{});
    const tile = send(Id, app, "dockTile", .{});
    var buf: [16]u8 = undefined;
    const text = std.fmt.bufPrintSentinel(&buf, "{d}", .{n}, 0) catch return;
    const label: Id = if (n == 0) null else send(Id, objc_getClass("NSString"), "stringWithUTF8String:", .{@as([*:0]const u8, text.ptr)});
    send(void, tile, "setBadgeLabel:", .{label});
}
