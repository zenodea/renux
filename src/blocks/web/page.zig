//! Each local block owns the renderer and the helper's two control pipes.
//! Only small toolbar messages pass here. Chromium pixels stay on Wayland.
const std = @import("std");
const gtk = @import("gtk");
const glib = @import("glib");
const gio = @import("gio");
const gobject = @import("gobject");
const json = @import("../../util/json.zig");
const Browser = @import("block.zig").Browser;
const Size = @import("viewport.zig").Size;
const gpa = std.heap.c_allocator;
const Open = *const fn ([*:0]const u8, [*:0]const u8, bool, *?*gio.Subprocess) callconv(.c) ?*gtk.Widget;
const Blocked = *const fn (*gtk.Widget, *const fn (*Page) callconv(.c) void, *Page) callconv(.c) void;
const Dialog = *const fn (*gtk.Widget, *const fn (*Page, bool) callconv(.c) bool, *Page) callconv(.c) void;
var module: ?*anyopaque = null;

pub const Page = struct {
    pub const Access = enum { private, observe, control };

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
    elsewhere: bool = true,
    blank: bool = true,
    access: Access = .private,
    kitty: bool = false,
    inspecting: bool = false,
    viewport: Size = .{},
    resize: *const fn (*gtk.Widget, c_int, c_int) callconv(.c) void,
    inspector_pending: bool = false,
    dialog: bool = false,
    download: [:0]const u8 = "",
    guid: [:0]const u8 = "",
    ready: bool = false,
    received_bytes: i64 = 0,
    /// A link that is on its way to a tab of its own, and the tab once it was sent there.
    link: [:0]const u8 = "",
    link_tab: ?i64 = null,

    pub fn create(id: []const u8, retry: bool) ?*Page {
        if (!@import("build_options").chromium) return null;
        var exe: [4096]u8 = undefined;
        const n = std.process.executableDirPath(@import("../../main.zig").io, &exe) catch return null;
        var buf: [4200]u8 = undefined;
        const folder = "{s}/../" ++ @import("build_options").browser_dir ++ "/";
        const lib_path = std.fmt.bufPrintSentinel(&buf, folder ++ "pane.so", .{exe[0..n]}, 0) catch return null;
        const lib = module orelse std.c.dlopen(lib_path.ptr, .{ .NOW = true }) orelse return null;
        module = lib;
        const open: Open = @ptrCast(std.c.dlsym(lib, "renux_chromium_pane_v5") orelse return null);
        const script = std.fmt.bufPrintSentinel(&buf, folder ++ "tabs.py", .{exe[0..n]}, 0) catch return null;
        if (glib.fileTest(script.ptr, .{ .is_regular = true }) == 0) return null;
        var block_buf: [128]u8 = undefined;
        const block = std.fmt.bufPrintSentinel(&block_buf, "{s}", .{id}, 0) catch return null;
        const resize = std.c.dlsym(lib, "renux_set_viewport") orelse return null;
        const p = gpa.create(Page) catch return null;
        var child: ?*gio.Subprocess = null;
        const root = open(script.ptr, block.ptr, retry, &child) orelse {
            gpa.destroy(p);
            return null;
        };
        const process = child.?;
        p.* = .{ .root = root, .resize = @ptrCast(resize), .child = process, .input = gio.DataInputStream.new(process.getStdoutPipe().?), .output = process.getStdinPipe().?, .cancel = gio.Cancellable.new() };
        _ = p.output.as(gobject.Object).ref();
        root.as(gobject.Object).setDataFull("renux-page", p, &dispose);
        if (std.c.dlsym(lib, "renux_on_blocked")) |f| @as(Blocked, @ptrCast(@alignCast(f)))(root, &blocked, p);
        if (std.c.dlsym(lib, "renux_on_dialog")) |f| @as(Dialog, @ptrCast(@alignCast(f)))(root, &onDialog, p);
        p.read();
        return p;
    }
    pub fn fromWidget(w: *gtk.Widget) *Page {
        return @ptrCast(@alignCast(w.as(gobject.Object).getData("renux-page").?));
    }
    pub fn setViewport(p: *Page, size: Size) void {
        p.viewport = size;
        p.resize(p.root, size.width, size.height);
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
    fn blocked(p: *Page) callconv(.c) void {
        if (p.owner) |b| b.term.server.notifyMessage("Can't show this window here. Try locally with Agent set to Private, or open in desktop Chromium with Ctrl+Shift+Enter.");
    }
    /// Shows Private at once, before the helper confirms. Every change of file chooser or DevTools comes here.
    fn contextChanged(p: *Page) void {
        p.access = .private;
    }
    fn onDialog(p: *Page, active: bool) callconv(.c) bool {
        if (p.closed or p.stopped or (active and (p.owner == null or !p.native() or p.access != .private))) return false;
        p.dialog = active;
        p.contextChanged();
        // A layout change can detach the UI between Escape and the Wayland destroy.
        p.queue(.{ .op = "dialog", .active = active });
        if (p.owner) |b| b.sync();
        return true;
    }
    fn dispose(ctx: ?*anyopaque) callconv(.c) void {
        const p: *Page = @ptrCast(@alignCast(ctx.?));
        p.closed = true;
        p.cancel.cancel();
        p.release();
    }
    fn release(p: *Page) void {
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
        if (p.link.len != 0) gpa.free(p.link);
        gpa.destroy(p);
    }
    pub fn native(p: *const Page) bool {
        return !p.kitty and !p.inspecting and !p.inspector_pending and !p.dialog;
    }
    pub fn toggle(p: *Page, view: enum { kitty, inspector }) void {
        if (p.stopped or p.dialog) return;
        switch (view) {
            // The terminal stream belongs to the block, not the local view.
            .kitty => p.kitty = !p.kitty,
            .inspector => {
                if (p.inspector_pending) return;
                p.inspector_pending = true;
                p.contextChanged();
                p.send(.{ .op = "inspector" });
            },
        }
        if (p.owner) |b| b.sync();
    }
    /// Opens a link in a tab of its own, so that the page which is there stays.
    pub fn visit(p: *Page, url: []const u8) void {
        replace(&p.link, url);
        p.link_tab = null;
        // Chromium starts with a blank tab.
        if (p.active != null and !p.blank) p.send(.{ .op = "newTab" });
        p.follow();
    }
    /// Takes the link to the blank tab, as soon as there is one.
    fn follow(p: *Page) void {
        const tab = p.active orelse return;
        if (p.link.len == 0) return;
        if (p.link_tab == null and p.blank) {
            p.link_tab = tab;
            p.send(.{ .op = "navigate", .url = p.link, .tabId = tab });
        } else if (p.link_tab != null and (p.link_tab != tab or !p.blank)) {
            replace(&p.link, "");
            p.link_tab = null;
        }
    }
    pub fn send(p: *Page, command: anytype) void {
        if (p.closed or p.stopped or p.owner == null) return;
        p.queue(command);
    }
    fn queue(p: *Page, command: anytype) void {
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
        p.dialog = false;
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
        } else if (std.mem.eql(u8, event, "inspector")) {
            p.inspecting = json.boolean(msg, "active") orelse return;
            p.inspector_pending = false;
            p.contextChanged();
        } else if (std.mem.eql(u8, event, "agent")) {
            p.access = std.meta.stringToEnum(@TypeOf(p.access), json.str(msg, "mode") orelse "") orelse .private;
            p.available = json.boolean(msg, "available") orelse true;
            p.elsewhere = json.boolean(msg, "elsewhere") orelse true;
            if (!p.available or p.inspector_pending or p.inspecting or p.dialog) p.access = .private;
        } else if (std.mem.eql(u8, event, "download")) {
            const state = json.str(msg, "state") orelse return;
            p.ready = std.mem.eql(u8, state, "ready");
            const pending = p.ready or std.mem.eql(u8, state, "downloading");
            replace(&p.download, if (pending) json.str(msg, "name") orelse "Download" else "");
            replace(&p.guid, if (pending) json.str(msg, "guid") orelse "" else "");
            p.received_bytes = json.int(msg, "received") orelse 0;
            if (p.owner) |b| {
                if (std.mem.eql(u8, state, "saved")) b.term.server.notifyMessage(json.str(msg, "message") orelse "Saved to Downloads");
                if (std.mem.eql(u8, state, "failed")) b.term.server.notifyMessage(json.str(msg, "message") orelse "Download failed");
            }
        } else if (std.mem.eql(u8, event, "closed")) {
            p.dialog = false;
            p.stopped = true;
        } else if (std.mem.eql(u8, event, "state")) {
            p.active = json.int(msg, "active");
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
            p.follow();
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

test "Kitty switches the local view immediately without changing the Agent grant" {
    var p: Page = .{ .root = undefined, .resize = undefined, .child = undefined, .input = undefined, .output = undefined, .cancel = undefined };
    p.access = .control;
    p.toggle(.kitty);
    try std.testing.expect(p.kitty and p.access == .control);
    p.toggle(.kitty);
    try std.testing.expect(p.native() and p.access == .control);
    p.toggle(.inspector);
    p.toggle(.kitty);
    try std.testing.expect(p.inspector_pending and p.kitty and p.access == .private);
    p.inspector_pending = false;
    p.inspecting = true;
    p.toggle(.kitty);
    try std.testing.expect(!p.kitty and p.inspecting and !p.native());
    p.toggle(.kitty);
    p.toggle(.inspector);
    try std.testing.expect(p.kitty and p.inspector_pending);
}

test "a detached pane can finish a local dialog but cannot open one" {
    var p: Page = .{ .root = undefined, .resize = undefined, .child = undefined, .input = undefined, .output = undefined, .cancel = undefined };
    defer p.queued.deinit(gpa);
    defer p.writing.deinit(gpa);
    try p.writing.append(gpa, '\n'); // Keep the command buffered.
    try std.testing.expect(!Page.onDialog(&p, true));
    p.dialog = true;
    try std.testing.expect(Page.onDialog(&p, false));
    try std.testing.expect(!p.dialog and p.queued.items.len != 0);
}

test "a link goes to a blank tab once, and only when Chromium has one" {
    var p: Page = .{ .root = undefined, .resize = undefined, .child = undefined, .input = undefined, .output = undefined, .cancel = undefined };
    var owner: Browser = undefined;
    p.owner = &owner;
    defer p.queued.deinit(gpa);
    defer p.writing.deinit(gpa);
    try p.writing.append(gpa, '\n'); // Keep the commands buffered.
    p.visit("https://example.org/a");
    try std.testing.expectEqual(0, p.queued.items.len);
    p.active = 7;
    p.follow();
    p.follow();
    try std.testing.expectEqualStrings("{\"op\":\"navigate\",\"url\":\"https://example.org/a\",\"tabId\":7}\n", p.queued.items);
    p.blank = false;
    p.follow();
    try std.testing.expectEqualStrings("", p.link);
    p.queued.clearRetainingCapacity();
    p.visit("https://example.org/b");
    p.follow();
    try std.testing.expectEqualStrings("{\"op\":\"newTab\"}\n", p.queued.items);
    p.active = 8;
    p.blank = true;
    p.follow();
    try std.testing.expect(std.mem.endsWith(u8, p.queued.items, "\"https://example.org/b\",\"tabId\":8}\n"));
    p.blank = false;
    p.follow();
    try std.testing.expect(p.link.len == 0 and p.link_tab == null);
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
