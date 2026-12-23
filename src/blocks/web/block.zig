//! A local WebKit view over a Rex terminal. A host can suggest an address,
//! never navigate this client or read back where the user browses.
const std = @import("std");
const gtk = @import("gtk");
const adw = @import("adw");
const gdk = @import("gdk");
const gobject = @import("gobject");
const keys = @import("../../terminal/keys.zig");
const TermView = @import("../../terminal/termview.zig").TermView;
const control = @import("../../rex/control.zig");
const json = @import("../../util/json.zig");
const webkit = @import("webkit.zig");
const webLink = @import("../web_link.zig").valid;
const gpa = std.heap.c_allocator;

pub fn attach(body: *gtk.Overlay, tv: *TermView) void {
    const info = tv.server.blockInfo(tv.block_id) orelse return;
    const b = gpa.create(Browser) catch return;
    const view = info.web_view orelse webkit.create() orelse {
        gpa.destroy(b);
        tv.server.notifyMessage("Install WebKitGTK 6.0 for graphical browsing. Using the Rex terminal instead.");
        return;
    };
    if (info.web_view == null) {
        _ = view.as(gobject.Object).refSink();
        info.web_view = view;
    }
    const box = gtk.Box.new(.vertical, 0);
    const bar = gtk.Box.new(.horizontal, 2);
    b.* = .{ .term = tv, .root = box.as(gtk.Widget), .view = view, .address = gtk.Entry.new(), .find = gtk.Entry.new() };
    tv.browser = b;
    _ = b.root.as(gobject.Object).refSink();
    b.root.addCssClass("background");
    bar.as(gtk.Widget).addCssClass("toolbar");
    b.back = b.button(bar, "go-previous-symbolic", "Back (Alt+Left)", &backward);
    b.next = b.button(bar, "go-next-symbolic", "Forward (Alt+Right)", &forward);
    b.reload = b.button(bar, "view-refresh-symbolic", "Reload (Ctrl+R)", &refresh);
    inline for (.{ b.address, b.find }, .{ "Enter a web address", "Find on page" }) |entry, hint| {
        entry.setPlaceholderText(hint);
        entry.as(gtk.Widget).setHexpand(1);
        entry.as(gtk.Editable).setWidthChars(4);
        entry.as(gtk.Widget).as(gtk.Accessible).updateProperty(.label, @as([*:0]const u8, hint), @as(c_int, -1));
        bar.append(entry.as(gtk.Widget));
    }
    b.address.setInputPurpose(.url);
    b.address.setMaxLength(4096);
    const field = gtk.EventControllerFocus.new();
    _ = gtk.EventControllerFocus.signals.leave.connect(field, *Browser, &restoreAddress, b, .{});
    b.address.as(gtk.Widget).addController(field.as(gtk.EventController));
    _ = gtk.Entry.signals.activate.connect(b.address, *Browser, &navigate, b, .{});
    b.find.as(gtk.Widget).setVisible(0);
    _ = gtk.Editable.signals.changed.connect(b.find, *Browser, &search, b, .{});
    _ = gtk.Entry.signals.activate.connect(b.find, *Browser, &nextMatch, b, .{});
    _ = b.button(bar, "edit-find-symbolic", "Find on page (Ctrl+F)", &toggleFind);
    _ = b.button(bar, "insert-link-symbolic", "Use address from Rex (Ctrl+Shift+L)", &importAddress);
    _ = b.button(bar, "utilities-terminal-symbolic", "Show Rex terminal (Ctrl+Shift+U to return)", &terminal);
    box.append(bar.as(gtk.Widget));
    const page = gtk.Overlay.new();
    page.as(gtk.Widget).setVexpand(1);
    page.setChild(view);
    const start = adw.StatusPage.new();
    start.setIconName("web-browser-symbolic");
    start.setTitle("Browse locally");
    start.setDescription("Enter a web address or press Ctrl+Shift+L to review a link from Rex. Pages open on this device, not on the Rex host.");
    b.start = start.as(gtk.Widget);
    b.start.setCanTarget(0);
    page.addOverlay(b.start);
    box.append(page.as(gtk.Widget));
    body.addOverlay(b.root);
    const click = gtk.GestureClick.new();
    click.as(gtk.EventController).setPropagationPhase(.capture);
    _ = gtk.GestureClick.signals.pressed.connect(click, *Browser, &clicked, b, .{});
    b.root.addController(click.as(gtk.EventController));
    inline for (.{ "uri", "title", "is-loading" }, 0..) |detail, i| {
        b.handlers[i] = gobject.Object.signals.notify.connect(view, *Browser, &changed, b, .{ .detail = detail });
    }
    b.sync();
}

fn clicked(_: *gtk.GestureClick, _: c_int, _: f64, _: f64, b: *Browser) callconv(.c) void {
    const tv = b.term;
    if (!tv.active_pane) if (tv.on_focus) |f| f.f(f.ctx, tv.block_id);
}
fn backward(_: *gtk.Button, b: *Browser) callconv(.c) void {
    webkit.api.web_view_go_back(b.view);
}
fn forward(_: *gtk.Button, b: *Browser) callconv(.c) void {
    webkit.api.web_view_go_forward(b.view);
}
fn refresh(_: *gtk.Button, b: *Browser) callconv(.c) void {
    if (webkit.api.web_view_is_loading(b.view) != 0) webkit.api.web_view_stop_loading(b.view) else webkit.api.web_view_reload(b.view);
}
fn terminal(_: *gtk.Button, b: *Browser) callconv(.c) void {
    b.toggle();
}
fn changed(_: *gtk.Widget, _: *gobject.ParamSpec, b: *Browser) callconv(.c) void {
    b.sync();
}
fn restoreAddress(_: *gtk.EventControllerFocus, b: *Browser) callconv(.c) void {
    if (!b.retired) b.address.as(gtk.Editable).setText(webkit.api.web_view_get_uri(b.view) orelse "");
}
fn navigate(entry: *gtk.Entry, b: *Browser) callconv(.c) void {
    var buf: [4097]u8 = undefined;
    const url = address(&buf, std.mem.span(entry.as(gtk.Editable).getText())) orelse return b.term.server.notifyMessage("Enter an HTTP or HTTPS address without credentials.");
    _ = b.view.grabFocus();
    webkit.api.web_view_load_uri(b.view, url.ptr);
}
fn importAddress(_: *gtk.Button, b: *Browser) callconv(.c) void {
    requestAddress(b);
}
fn requestAddress(b: *Browser) void {
    if (b.pending) return;
    const c = b.term.server.control orelse return b.term.server.notifyMessage("Rex is disconnected");
    b.pending = true;
    c.call("block.method", .{ .session_id = b.term.session_id, .block_id = b.term.block_id, .method = "state", .args = struct {}{} }, control.Callback.of(Browser, b, received));
}
fn received(b: *Browser, result: control.Result) void {
    b.pending = false;
    if (b.dead) return gpa.destroy(b);
    if (!b.visible() or !b.term.active_pane) return;
    const url = if (result == .ok) json.str(result.ok, "url") orelse "" else "";
    if (!webLink(url)) return b.term.server.notifyMessage("No web address set in the Rex terminal");
    var buf: [4097]u8 = undefined;
    const z = std.fmt.bufPrintSentinel(&buf, "{s}", .{url}, 0) catch return;
    b.location();
    b.address.as(gtk.Editable).setText(z.ptr);
    b.address.as(gtk.Editable).selectRegion(0, -1);
}
fn search(entry: *gtk.Entry, b: *Browser) callconv(.c) void {
    const ctl = webkit.api.web_view_get_find_controller(b.view);
    const text = entry.as(gtk.Editable).getText();
    if (text[0] == 0) return webkit.api.find_controller_search_finish(ctl);
    webkit.api.find_controller_search(ctl, text, 1 | 16, 10000); // case-insensitive, wrap
}
fn nextMatch(_: *gtk.Entry, b: *Browser) callconv(.c) void {
    webkit.api.find_controller_search_next(webkit.api.web_view_get_find_controller(b.view));
}
fn toggleFind(_: *gtk.Button, b: *Browser) callconv(.c) void {
    b.searching(b.find.as(gtk.Widget).getVisible() == 0);
}

pub const Browser = struct {
    term: *TermView,
    root: *gtk.Widget,
    view: *gtk.Widget,
    address: *gtk.Entry,
    start: *gtk.Widget = undefined,
    find: *gtk.Entry,
    back: *gtk.Button = undefined,
    next: *gtk.Button = undefined,
    reload: *gtk.Button = undefined,
    handlers: [3]c_ulong = undefined,
    pending: bool = false,
    dead: bool = false,
    retired: bool = false,

    fn button(b: *Browser, bar: *gtk.Box, icon: [*:0]const u8, tip: [*:0]const u8, comptime callback: *const fn (*gtk.Button, *Browser) callconv(.c) void) *gtk.Button {
        const btn = gtk.Button.newFromIconName(icon);
        btn.as(gtk.Widget).setTooltipText(tip);
        btn.as(gtk.Widget).setFocusOnClick(0);
        _ = gtk.Button.signals.clicked.connect(btn, *Browser, callback, b, .{});
        bar.append(btn.as(gtk.Widget));
        return btn;
    }
    pub fn retire(b: *Browser) void {
        if (b.retired) return;
        b.retired = true;
        for (b.handlers) |id| gobject.signalHandlerDisconnect(b.view.as(gobject.Object), id);
        webkit.api.find_controller_search_finish(webkit.api.web_view_get_find_controller(b.view));
        gobject.ext.cast(gtk.Overlay, b.view.getParent().?).?.setChild(null);
    }
    pub fn destroy(b: *Browser) void {
        b.dead = true;
        b.retire();
        b.root.as(gobject.Object).unref();
        if (!b.pending) gpa.destroy(b);
    }
    pub fn visible(b: *Browser) bool {
        return !b.retired and b.root.getMapped() != 0;
    }
    pub fn title(b: *Browser) [*:0]const u8 {
        return webkit.api.web_view_get_title(b.view) orelse "Browser";
    }
    fn sync(b: *Browser) void {
        const api = &webkit.api;
        b.back.as(gtk.Widget).setSensitive(api.web_view_can_go_back(b.view));
        b.next.as(gtk.Widget).setSensitive(api.web_view_can_go_forward(b.view));
        const loading = api.web_view_is_loading(b.view) != 0;
        const blank = api.web_view_get_uri(b.view) == null;
        b.start.setVisible(@intFromBool(blank));
        b.reload.as(gtk.Widget).setSensitive(@intFromBool(!blank));
        b.reload.setIconName(if (loading) "process-stop-symbolic" else "view-refresh-symbolic");
        b.reload.as(gtk.Widget).setTooltipText(if (loading) "Stop loading" else "Reload (Ctrl+R)");
        if (!b.editing()) b.address.as(gtk.Editable).setText(api.web_view_get_uri(b.view) orelse "");
        b.term.updateTitle();
    }
    fn editing(b: *Browser) bool {
        const root = b.root.getRoot() orelse return false;
        const f = root.getFocus() orelse return false;
        return f.isAncestor(b.address.as(gtk.Widget)) != 0;
    }
    fn toggle(b: *Browser) void {
        const show = !b.visible();
        b.root.setVisible(@intFromBool(show));
        if (show) _ = b.focusTarget().grabFocus() else _ = b.term.widget().grabFocus();
        b.term.updateTitle();
    }
    pub fn focusTarget(b: *Browser) *gtk.Widget {
        return if (webkit.api.web_view_get_uri(b.view) == null) b.address.as(gtk.Widget) else b.view;
    }
    fn location(b: *Browser) void {
        b.searching(false);
        _ = b.address.as(gtk.Widget).grabFocus();
        b.address.as(gtk.Editable).selectRegion(0, -1);
    }
    fn searching(b: *Browser, enabled: bool) void {
        b.find.as(gtk.Widget).setVisible(@intFromBool(enabled));
        b.address.as(gtk.Widget).setVisible(@intFromBool(!enabled));
        if (enabled) {
            _ = b.find.as(gtk.Widget).grabFocus();
            b.find.as(gtk.Editable).selectRegion(0, -1);
        } else {
            b.find.as(gtk.Editable).setText("");
            _ = b.view.grabFocus();
        }
    }
    pub fn zoom(b: *Browser, step: f64) void {
        const level = webkit.api.web_view_get_zoom_level(b.view);
        webkit.api.web_view_set_zoom_level(b.view, if (step == 0) 1 else std.math.clamp(level + step * 0.1, 0.3, 4));
    }
    pub fn key(b: *Browser, keyval: c_uint, mods: u4) bool {
        const k = gdk.keyvalToLower(keyval);
        if (b.term.copy_mode != null) return false;
        if (mods == keys.ctrl | keys.shift and k == 'u') {
            b.toggle();
            return true;
        }
        if (!b.visible()) return false;
        if (mods == 0 and k == gdk.KEY_F12) {
            const api = &webkit.api;
            api.settings_set_enable_developer_extras(api.web_view_get_settings(b.view), 1);
            api.web_inspector_show(api.web_view_get_inspector(b.view));
            return true;
        }
        if (mods == keys.ctrl | keys.shift and k == 'l') {
            requestAddress(b);
            return true;
        }
        if (mods == keys.ctrl | keys.shift and k == '+') {
            b.zoom(1);
            return true;
        }
        if (mods == keys.ctrl) switch (k) {
            'l' => b.location(),
            'r' => webkit.api.web_view_reload(b.view),
            'f' => b.searching(true),
            '0' => b.zoom(0),
            '=', '+' => b.zoom(1),
            '-' => b.zoom(-1),
            else => return false,
        } else if (mods == keys.alt and k == gdk.KEY_Left) {
            webkit.api.web_view_go_back(b.view);
        } else if (mods == keys.alt and k == gdk.KEY_Right) {
            webkit.api.web_view_go_forward(b.view);
        } else if (mods == keys.shift and k == gdk.KEY_Return and b.find.as(gtk.Widget).getVisible() != 0) {
            webkit.api.find_controller_search_previous(webkit.api.web_view_get_find_controller(b.view));
        } else if (mods == 0 and k == gdk.KEY_Escape and (b.editing() or b.find.as(gtk.Widget).getVisible() != 0)) {
            b.searching(false);
            b.sync();
        } else return false;
        return true;
    }
};

fn address(buf: *[4097]u8, input: []const u8) ?[:0]const u8 {
    const s = std.mem.trim(u8, input, " \t\r\n");
    if (s.len == 0) return null;
    const host = s[0 .. std.mem.indexOfAny(u8, s, ":/?#") orelse s.len];
    const local = std.ascii.eqlIgnoreCase(host, "localhost") or std.mem.eql(u8, host, "127.0.0.1") or std.mem.startsWith(u8, s, "[::1]");
    const prefix: []const u8 = if (std.mem.indexOf(u8, s, "://") != null) "" else if (local) "http://" else "https://";
    const url = std.fmt.bufPrintSentinel(buf, "{s}{s}", .{ prefix, s }, 0) catch return null;
    return if (webLink(url)) url else null;
}

test "browser accepts web addresses and local development ports, never executable schemes" {
    var buf: [4097]u8 = undefined;
    try std.testing.expectEqualStrings("http://localhost:8080/demo", address(&buf, "localhost:8080/demo").?);
    try std.testing.expectEqualStrings("https://example.com", address(&buf, "example.com").?);
    for ([_][]const u8{ "file:///etc/passwd", "javascript:alert(1)", "https://user:pass@example.org", "", "data:text/plain,x" }) |s| try std.testing.expect(address(&buf, s) == null);
}
