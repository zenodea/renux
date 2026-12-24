//! Each local block owns the renderer and the helper's two control pipes.
//! Only small toolbar messages pass here. Chromium pixels stay on Wayland.
const std = @import("std");
const gtk = @import("gtk");
const glib = @import("glib");
const gio = @import("gio");
const gobject = @import("gobject");
const json = @import("../../util/json.zig");
const Browser = @import("block.zig").Browser;
const gpa = std.heap.c_allocator;
const Open = *const fn ([*:0]const u8, [*:0]const u8, *?*gio.Subprocess) callconv(.c) ?*gtk.Widget;
const Zoom = *const fn (*gtk.Widget, c_int) callconv(.c) void;
var module: ?*anyopaque = null;

pub const Page = struct {
    pub const Access = enum { private, observe, control };
    pub const View = enum { native, kitty, inspector };

    owner: ?*Browser = null,
    root: *gtk.Widget,
    child: *gio.Subprocess,
    input: *gio.DataInputStream,
    output: *gio.OutputStream,
    cancel: *gio.Cancellable,
    queued: std.ArrayList(u8) = .empty,
    writing: std.ArrayList(u8) = .empty,
    refs: usize = 1,
    closed: bool = false,
    failed: bool = false,
    stopped: bool = false,
    active: ?i64 = null,
    tabs: std.ArrayList(i64) = .empty,
    url: [:0]const u8 = "",
    title: [:0]const u8 = "",
    loading: bool = false,
    back: bool = false,
    forward: bool = false,
    available: bool = true,
    blank: bool = true,
    access: Access = .private,
    view: View = .native,
    switching: ?View = null,
    kitty_allowed: bool = false,
    kitty_prompt: ?i64 = null,
    download: [:0]const u8 = "",
    guid: [:0]const u8 = "",
    ready: bool = false,
    received_bytes: i64 = 0,

    pub fn create(id: []const u8) ?*Page {
        if (!@import("build_options").chromium) return null;
        var exe: [4096]u8 = undefined;
        const n = std.process.executableDirPath(@import("../../main.zig").io, &exe) catch return null;
        var buf: [4200]u8 = undefined;
        const folder = "{s}/../lib/renux/browser-v4/";
        const lib_path = std.fmt.bufPrintSentinel(&buf, folder ++ "pane.so", .{exe[0..n]}, 0) catch return null;
        const lib = module orelse std.c.dlopen(lib_path.ptr, .{ .NOW = true }) orelse return null;
        module = lib;
        const open: Open = @ptrCast(std.c.dlsym(lib, "renux_chromium_pane_v4") orelse return null);
        const script = std.fmt.bufPrintSentinel(&buf, folder ++ "tabs.py", .{exe[0..n]}, 0) catch return null;
        if (glib.fileTest(script.ptr, .{ .is_regular = true }) == 0) return null;
        var block_buf: [128]u8 = undefined;
        const block = std.fmt.bufPrintSentinel(&block_buf, "{s}", .{id}, 0) catch return null;
        const p = gpa.create(Page) catch return null;
        var child: ?*gio.Subprocess = null;
        const root = open(script.ptr, block.ptr, &child) orelse {
            gpa.destroy(p);
            return null;
        };
        const process = child.?;
        p.* = .{ .root = root, .child = process, .input = gio.DataInputStream.new(process.getStdoutPipe().?), .output = process.getStdinPipe().?, .cancel = gio.Cancellable.new() };
        _ = p.output.as(gobject.Object).ref();
        root.as(gobject.Object).setDataFull("renux-page", p, &dispose);
        p.read();
        return p;
    }
    pub fn fromWidget(w: *gtk.Widget) *Page {
        return @ptrCast(@alignCast(w.as(gobject.Object).getData("renux-page").?));
    }
    pub fn adjacent(p: *const Page, reverse: bool) ?i64 {
        const tabs = p.tabs.items;
        if (tabs.len < 2) return null;
        for (tabs, 0..) |tab, i| {
            if (tab != p.active) continue;
            const next = if (reverse) i + tabs.len - 1 else i + 1;
            return tabs[next % tabs.len];
        }
        return null;
    }
    pub fn zoom(p: *Page, direction: c_int) void {
        const apply: Zoom = @ptrCast(std.c.dlsym(module.?, "renux_zoom") orelse return);
        apply(p.root.getFirstChild() orelse return, direction);
    }
    fn dispose(ctx: ?*anyopaque) callconv(.c) void {
        const p: *Page = @ptrCast(@alignCast(ctx.?));
        p.closed = true;
        p.cancel.cancel();
        p.release();
    }
    pub fn release(p: *Page) void {
        p.refs -= 1;
        if (p.refs != 0) return;
        p.input.as(gobject.Object).unref();
        p.output.as(gobject.Object).unref();
        p.cancel.as(gobject.Object).unref();
        p.writing.deinit(gpa);
        p.queued.deinit(gpa);
        p.tabs.deinit(gpa);
        if (p.download.len != 0) gpa.free(p.download);
        if (p.guid.len != 0) gpa.free(p.guid);
        if (p.url.len != 0) gpa.free(p.url);
        if (p.title.len != 0) gpa.free(p.title);
        gpa.destroy(p);
    }
    pub fn native(p: *const Page) bool {
        return p.view == .native and p.switching == null;
    }
    pub fn toggle(p: *Page, view: View) void {
        if (p.stopped or p.switching != null or (p.view != view and p.view != .native)) return;
        const show = p.view != view;
        if (view == .kitty and show and !p.kitty_allowed) return;
        p.switching = view;
        // Revoke even if a previous grant has not been acknowledged yet.
        if (show) p.send(.{ .op = "agentAccess", .mode = "private", .tabId = p.active });
        switch (view) {
            .kitty => p.send(.{ .op = "terminal", .show = show, .blank = p.blank, .tabId = p.active }),
            .inspector => p.send(.{ .op = "inspector" }),
            .native => unreachable,
        }
        if (p.owner) |b| b.sync();
    }
    fn switched(p: *Page, view: View, active: bool) void {
        if (active and view == .kitty and p.view != .kitty and (!p.kitty_allowed or p.switching != .kitty)) {
            p.send(.{ .op = "terminal", .show = false, .blank = p.blank });
            return;
        }
        if (p.switching == view) p.switching = null;
        if (active) {
            p.view = view;
            p.access = .private;
        } else if (p.view == view) p.view = .native;
    }
    pub fn send(p: *Page, command: anytype) void {
        if (p.closed or p.stopped or p.owner == null) return;
        const text = std.json.Stringify.valueAlloc(gpa, command, .{}) catch return p.fail();
        defer gpa.free(text);
        // Never silently drop an access change. Fail closed on a stuck pipe.
        if (p.queued.items.len + text.len > 128 * 1024) return p.fail();
        p.queued.ensureUnusedCapacity(gpa, text.len + 1) catch return p.fail();
        p.queued.appendSliceAssumeCapacity(text);
        p.queued.appendAssumeCapacity('\n');
        if (p.writing.items.len == 0) p.flush();
    }
    fn flush(p: *Page) void {
        std.mem.swap(std.ArrayList(u8), &p.queued, &p.writing);
        p.refs += 1;
        p.output.writeAllAsync(p.writing.items.ptr, p.writing.items.len, 0, p.cancel, &sent, p);
    }
    fn sent(_: ?*gobject.Object, result: *gio.AsyncResult, ctx: ?*anyopaque) callconv(.c) void {
        const p: *Page = @ptrCast(@alignCast(ctx.?));
        defer p.release();
        p.writing.clearRetainingCapacity();
        if (p.output.writeAllFinish(result, null, null) == 0) return p.fail();
        if (!p.closed and !p.stopped and p.queued.items.len > 0) p.flush();
    }
    fn fail(p: *Page) void {
        if (p.closed or p.stopped) return;
        p.failed = true;
        p.stopped = true;
        if (@import("builtin").os.tag == .linux) p.child.sendSignal(15);
        if (p.owner) |b| b.sync();
    }
    fn read(p: *Page) void {
        p.refs += 1;
        p.input.readLineAsync(0, p.cancel, &received, p);
    }
    fn received(_: ?*gobject.Object, result: *gio.AsyncResult, ctx: ?*anyopaque) callconv(.c) void {
        const p: *Page = @ptrCast(@alignCast(ctx.?));
        defer p.release();
        var len: usize = 0;
        const line = p.input.readLineFinish(result, &len, null) orelse return p.fail();
        defer glib.free(line);
        if (p.closed or p.stopped) return;
        p.read();
        if (len > 1024 * 1024) return;
        const parsed = std.json.parseFromSlice(json.Value, gpa, line[0..len], .{}) catch return;
        defer parsed.deinit();
        const msg = parsed.value;
        const event = json.str(msg, "event") orelse return;
        if (std.mem.eql(u8, event, "error")) {
            if (p.owner) |b| b.term.server.notifyMessage(json.str(msg, "message") orelse "Chromium could not complete that action");
            return;
        } else if (std.mem.eql(u8, event, "find")) {
            if (p.owner) |b| b.findResult(json.str(msg, "text") orelse "", json.boolean(msg, "matched") orelse false);
            return;
        } else if (std.mem.eql(u8, event, "mirror")) {
            p.switched(.kitty, json.boolean(msg, "active") orelse return);
        } else if (std.mem.eql(u8, event, "inspector")) {
            p.switched(.inspector, json.boolean(msg, "active") orelse return);
        } else if (std.mem.eql(u8, event, "agent")) {
            p.access = std.meta.stringToEnum(@TypeOf(p.access), json.str(msg, "mode") orelse "") orelse .private;
            p.available = json.boolean(msg, "available") orelse true;
            if (!p.available or !p.native()) p.access = .private;
        } else if (std.mem.eql(u8, event, "download")) {
            const state = json.str(msg, "state") orelse return;
            p.ready = std.mem.eql(u8, state, "ready");
            const pending = p.ready or std.mem.eql(u8, state, "downloading");
            replace(&p.download, if (pending) json.str(msg, "name") orelse "Download" else "");
            replace(&p.guid, if (pending) json.str(msg, "guid") orelse "" else "");
            p.received_bytes = json.int(msg, "received") orelse 0;
            if (p.owner) |b| {
                if (std.mem.eql(u8, state, "saved")) b.term.server.notifyMessage("Saved to Downloads");
                if (std.mem.eql(u8, state, "failed")) b.term.server.notifyMessage("Download failed");
            }
        } else if (std.mem.eql(u8, event, "closed")) {
            p.stopped = true;
        } else if (std.mem.eql(u8, event, "state")) {
            const active = json.int(msg, "active");
            if (p.active != active) p.kitty_allowed = false;
            p.active = active;
            const tabs = json.array(msg, "tabs");
            p.tabs.ensureTotalCapacity(gpa, tabs.len) catch return p.fail();
            p.tabs.clearRetainingCapacity();
            for (tabs) |entry| p.tabs.appendAssumeCapacity(json.int(entry, "id") orelse continue);
            replace(&p.url, json.str(msg, "url") orelse "");
            replace(&p.title, json.str(msg, "title") orelse "");
            p.blank = json.boolean(msg, "blank") orelse false;
            p.loading = json.boolean(msg, "loading") orelse false;
            p.back = json.boolean(msg, "back") orelse false;
            p.forward = json.boolean(msg, "forward") orelse false;
        } else return;
        if (p.owner) |b| b.sync();
    }
    fn replace(slot: *[:0]const u8, value: []const u8) void {
        if (std.mem.eql(u8, slot.*, value)) return;
        const next = if (value.len == 0) "" else gpa.dupeSentinel(u8, value, 0) catch return;
        if (slot.len != 0) gpa.free(slot.*);
        slot.* = next;
    }
};

test "only an acknowledged switch uncovers Kitty and re-enables Agent on exit" {
    var p: Page = .{ .root = undefined, .child = undefined, .input = undefined, .output = undefined, .cancel = undefined };
    p.switched(.kitty, true);
    try std.testing.expect(p.native());
    p.kitty_allowed = true;
    p.access = .control;
    p.toggle(.kitty);
    try std.testing.expect(p.view == .native and !p.native());
    p.switched(.kitty, true);
    try std.testing.expect(p.view == .kitty and p.access == .private);
    p.toggle(.kitty);
    try std.testing.expect(p.view == .kitty and !p.native());
    p.switched(.kitty, false);
    try std.testing.expect(p.native());
    p.toggle(.inspector);
    p.switched(.inspector, true);
    p.toggle(.kitty);
    try std.testing.expect(p.view == .inspector and p.switching == null and !p.native());
    p.switched(.inspector, false);
    try std.testing.expect(p.native());
}

test "tab cycling uses Chromium order and wraps both ways" {
    var p: Page = undefined;
    p.tabs = .empty;
    defer p.tabs.deinit(std.testing.allocator);
    p.active = 43;
    try std.testing.expect(p.adjacent(false) == null);
    try p.tabs.appendSlice(std.testing.allocator, &.{ 43, 7, 32 });
    try std.testing.expectEqual(@as(?i64, 32), p.adjacent(true));
    try std.testing.expectEqual(@as(?i64, 7), p.adjacent(false));
    p.active = 32;
    try std.testing.expectEqual(@as(?i64, 43), p.adjacent(false));
    p.active = null;
    try std.testing.expect(p.adjacent(true) == null);
}
