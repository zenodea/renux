//! What a click on a link in the rip view does: the link a message, a file reference or a
//! tool card names. A file opens the file peek by the pointer, from the pane's own host. A web
//! page already open in a Browser pane of this session shows as a small live card of that
//! pane. Any other web page opens as a link clicked in the terminal does: through a tunnel
//! when it is on the remote host's own loopback, otherwise in the desktop's browser.
//! With Ctrl held, web pages open in a Browser beside the pane instead.
//!
//! Nothing here types into a terminal or runs a command, and nothing navigates a Browser:
//! a link from an agent never gets the Agent access a Browser keeps Private.
const std = @import("std");
const gtk = @import("gtk");
const gdk = @import("gdk");
const glib = @import("glib");
const gobject = @import("gobject");
const graphene = @import("graphene");
const TermView = @import("../../terminal/termview.zig").TermView;
const Server = @import("../../rex/server.zig").Server;
const Page = @import("../web/page.zig").Page;
const webLink = @import("../web_link.zig").valid;
const browser = @import("../web/link.zig");
const forward = @import("../../rex/forward.zig");
const peek = @import("../../ui/peek.zig");
const popmotion = @import("../../ui/popmotion.zig");

const gpa = std.heap.c_allocator;

/// Acts on a link clicked in the rip view of `ctx`, a `*TermView`. `href` is a path as the
/// agent wrote it, with `:LINE` after it when it named a line, a `file://` URL, or an
/// HTTP(S) address. Anything else is ignored.
pub fn link(ctx: ?*anyopaque, href: []const u8) void {
    const tv: *TermView = @ptrCast(@alignCast(ctx orelse return));
    switch (classify(href)) {
        .ignore => {},
        .web => if (!(browser.held(tv.widget()) and browser.beside(tv, href))) openWeb(tv, href),
        .file => {
            var buf: [4096]u8 = undefined;
            const target = filePath(&buf, href) orelse return;
            // One look at a time: a file's peek takes the place of a Browser's card.
            if (Card.shown) |c| c.remove();
            peek.showFrom(tv.widget(), pointer(tv.widget()), tv.server, tv.session_id, tv.block_id, target, .block);
        },
    }
}

pub fn accepts(href: []const u8) bool {
    return classify(href) != .ignore;
}

const Kind = enum { ignore, web, file };

fn classify(href: []const u8) Kind {
    if (href.len == 0 or href.len > 4096) return .ignore;
    for (href) |c| if (c < ' ' or c == 0x7f) return .ignore;
    if (webLink(href)) return .web;
    if (std.ascii.startsWithIgnoreCase(href, "file://")) return .file;
    // A heading in the same message, or a scheme such as javascript: or vscode:.
    if (href[0] == '#' or std.mem.startsWith(u8, href, "//")) return .ignore;
    const colon = std.mem.indexOfScalar(u8, href, ':') orelse return .file;
    const slash = std.mem.indexOfScalar(u8, href, '/') orelse href.len;
    // A colon after the first slash, or one followed by the line number, is part of a path.
    if (colon > slash) return .file;
    _ = std.fmt.parseInt(u32, href[colon + 1 ..], 10) catch return .ignore;
    return .file;
}

/// The path a file link names, as the file peek takes it: `file://` links lose their host,
/// which is always the pane's, and escapes such as `%20` are read. A `#heading` is left off.
fn filePath(buf: []u8, href: []const u8) ?[]const u8 {
    var rest = href;
    if (std.ascii.startsWithIgnoreCase(rest, "file://")) {
        const start = std.mem.indexOfScalarPos(u8, rest, 7, '/') orelse return null;
        rest = rest[start..];
    }
    if (std.mem.indexOfScalar(u8, rest, '#')) |cut| rest = rest[0..cut];
    if (rest.len == 0 or rest.len >= buf.len) return null;
    @memcpy(buf[0..rest.len], rest);
    buf[rest.len] = 0;
    // A path with a lone `%`, as in 100%.txt, isn't escaped and stays as it is.
    const decoded = glib.Uri.unescapeString(@ptrCast(buf.ptr), null) orelse return buf[0..rest.len];
    defer glib.free(decoded);
    const text = std.mem.span(decoded);
    if (text.len == 0 or !std.unicode.utf8ValidateSlice(text)) return null;
    for (text) |c| if (c < ' ' or c == 0x7f) return null;
    @memcpy(buf[0..text.len], text);
    return buf[0..text.len];
}

fn openWeb(tv: *TermView, url: []const u8) void {
    if (browserShowing(tv, url)) |found| return Card.show(tv, found.block, found.page);
    const root: ?*gtk.Window = if (tv.widget().getRoot()) |r| @ptrCast(@alignCast(r)) else null;
    // A page on the remote host's own loopback is reached through a tunnel, as in the terminal.
    if (forward.remoteLink(tv.server.url, url)) return forward.open(tv.server, tv.session_id, url, root);
    const z = gpa.dupeSentinel(u8, url, 0) catch return;
    defer gpa.free(z);
    const launcher = gtk.UriLauncher.new(z.ptr);
    defer launcher.unref();
    launcher.launch(root, null, null, null);
}

/// A Browser pane in the pane's own session with this page in its current tab.
fn browserShowing(tv: *TermView, url: []const u8) ?struct { block: []const u8, page: *Page } {
    const session = tv.server.sessionView(tv.session_id) orelse return null;
    var it = tv.server.blocks.iterator();
    while (it.next()) |entry| {
        const root = @import("../web/block.zig").keptPage(entry.value_ptr) orelse continue;
        if (session.windowOf(entry.key_ptr.*) == null) continue;
        const page = Page.fromWidget(root);
        if (samePage(page.url, url)) return .{ .block = entry.key_ptr.*, .page = page };
    }
    return null;
}

fn samePage(a: []const u8, b: []const u8) bool {
    return std.mem.eql(u8, std.mem.trimEnd(u8, a, "/"), std.mem.trimEnd(u8, b, "/"));
}

/// Where the pointer is in `w`, as a place for a popover to point at. The middle of `w`'s
/// lower edge when the pointer isn't over it.
fn pointer(w: *gtk.Widget) gdk.Rectangle {
    const fallback: gdk.Rectangle = .{ .f_x = @divTrunc(w.getWidth(), 2), .f_y = w.getHeight() - 1, .f_width = 1, .f_height = 1 };
    const native = w.getNative() orelse return fallback;
    const surface = native.getSurface() orelse return fallback;
    const seat = w.getDisplay().getDefaultSeat() orelse return fallback;
    const device = seat.getPointer() orelse return fallback;
    var x: f64 = 0;
    var y: f64 = 0;
    if (surface.getDevicePosition(device, &x, &y, null) == 0) return fallback;
    var sx: f64 = 0;
    var sy: f64 = 0;
    native.getSurfaceTransform(&sx, &sy);
    var at: graphene.Point = undefined;
    if (native.as(gtk.Widget).computePoint(w, &.{ .f_x = @floatCast(x - sx), .f_y = @floatCast(y - sy) }, &at) == 0) return fallback;
    if (at.f_x < 0 or at.f_y < 0 or at.f_x >= @as(f32, @floatFromInt(w.getWidth())) or at.f_y >= @as(f32, @floatFromInt(w.getHeight()))) return fallback;
    return .{ .f_x = @intFromFloat(at.f_x), .f_y = @intFromFloat(at.f_y), .f_width = 1, .f_height = 1 };
}

/// A small live look at a Browser pane, by the link that names its page. The button and a
/// click on the picture go to that pane.
const Card = struct {
    pop: *gtk.Popover,
    parent: *gtk.Widget,
    server: *Server,
    sid: []u8,
    bid: []u8,
    destroyed: c_ulong = 0,
    removed: bool = false,

    var shown: ?*Card = null;
    var styled = false;
    const width = 360;
    const height = 225;

    fn show(tv: *TermView, block: []const u8, page: *Page) void {
        if (shown) |old| old.remove();
        peek.closeFor(tv.widget());
        const c = gpa.create(Card) catch return;
        const sid = gpa.dupe(u8, tv.session_id) catch return gpa.destroy(c);
        const bid = gpa.dupe(u8, block) catch {
            gpa.free(sid);
            return gpa.destroy(c);
        };
        style();
        const box = gtk.Box.new(.vertical, 10);

        const head = gtk.Box.new(.horizontal, 8);
        head.as(gtk.Widget).addCssClass("peek-head");
        const globe = gtk.Image.newFromIconName(globeIcon(tv.widget()));
        globe.as(gtk.Widget).addCssClass("dim-label");
        head.append(globe.as(gtk.Widget));
        const name = gtk.Label.new(if (page.title.len > 0) page.title.ptr else "Browser");
        name.as(gtk.Widget).addCssClass("heading");
        name.setEllipsize(.end);
        name.setXalign(0);
        head.append(name.as(gtk.Widget));
        const where = gtk.Label.new(hostOf(page.url).ptr);
        where.as(gtk.Widget).addCssClass("dim-label");
        where.as(gtk.Widget).addCssClass("monospace");
        where.setEllipsize(.end);
        where.setXalign(0);
        where.as(gtk.Widget).setHexpand(1);
        head.append(where.as(gtk.Widget));
        const go = iconButton("view-dual-symbolic", "Go to Browser pane");
        head.append(go.as(gtk.Widget));
        const close = iconButton("window-close-symbolic", "Close");
        head.append(close.as(gtk.Widget));
        box.append(head.as(gtk.Widget));

        // The picture is laid over a blank of its size: GTK closes a popover whose size
        // changes while it is open, and a live page changes all the time.
        const body = gtk.Overlay.new();
        body.as(gtk.Widget).addCssClass("peek-body");
        body.as(gtk.Widget).setOverflow(.hidden);
        const blank = gtk.Box.new(.vertical, 0);
        blank.as(gtk.Widget).setSizeRequest(width, height);
        body.setChild(blank.as(gtk.Widget));
        if (page.root.getMapped() != 0) {
            const live = gtk.WidgetPaintable.new(page.root);
            const picture = gtk.Picture.newForPaintable(live.as(gdk.Paintable));
            live.as(gobject.Object).unref();
            picture.setCanShrink(1);
            picture.setContentFit(.cover);
            body.addOverlay(picture.as(gtk.Widget));
        } else {
            const note = gtk.Label.new("Open in a Browser pane that isn't on screen");
            note.as(gtk.Widget).addCssClass("dim-label");
            note.setWrap(1);
            body.addOverlay(note.as(gtk.Widget));
        }
        const click = gtk.GestureClick.new();
        _ = gtk.GestureClick.signals.released.connect(click, *Card, &pictureClicked, c, .{});
        body.as(gtk.Widget).addController(click.as(gtk.EventController));
        box.append(body.as(gtk.Widget));

        const pop = gtk.Popover.new();
        pop.as(gtk.Widget).addCssClass("peek");
        pop.setChild(box.as(gtk.Widget));
        pop.as(gtk.Widget).setParent(tv.widget());
        const at = pointer(tv.widget());
        pop.setPointingTo(&at);
        pop.setPosition(.bottom);
        pop.setHasArrow(0);
        pop.setOffset(0, 4);
        popmotion.attach(pop);
        // Ours until GTK has finished with it: it is still in use while it says it closed.
        _ = pop.as(gobject.Object).ref();
        c.* = .{ .pop = pop, .parent = tv.widget(), .server = tv.server, .sid = sid, .bid = bid };
        _ = gtk.Popover.signals.closed.connect(pop, *Card, &closed, c, .{});
        _ = gtk.Button.signals.clicked.connect(go, *Card, &goClicked, c, .{});
        _ = gtk.Button.signals.clicked.connect(close, *Card, &closeClicked, c, .{});
        // The pane may close while the card is up, and the card goes with it.
        c.destroyed = gtk.Widget.signals.destroy.connect(tv.widget(), *Card, &parentGone, c, .{});
        shown = c;
        pop.popup();
    }

    /// Off its pane and freed once GTK has finished with it.
    fn remove(c: *Card) void {
        if (c.removed) return;
        c.removed = true;
        if (shown == c) shown = null;
        gobject.signalHandlerDisconnect(c.parent.as(gobject.Object), c.destroyed);
        c.pop.as(gtk.Widget).unparent();
        _ = glib.idleAdd(&free, c);
    }

    fn free(data: ?*anyopaque) callconv(.c) c_int {
        const c: *Card = @ptrCast(@alignCast(data.?));
        c.pop.as(gobject.Object).unref();
        gpa.free(c.sid);
        gpa.free(c.bid);
        gpa.destroy(c);
        return 0;
    }

    fn goToPane(c: *Card) void {
        if (c.server.isLive()) c.server.focusBlock(c.sid, c.bid);
        c.pop.popdown();
    }

    fn closed(_: *gtk.Popover, c: *Card) callconv(.c) void {
        c.remove();
    }
    fn parentGone(_: *gtk.Widget, c: *Card) callconv(.c) void {
        c.remove();
    }
    fn goClicked(_: *gtk.Button, c: *Card) callconv(.c) void {
        c.goToPane();
    }
    fn closeClicked(_: *gtk.Button, c: *Card) callconv(.c) void {
        c.pop.popdown();
    }
    fn pictureClicked(_: *gtk.GestureClick, _: c_int, _: f64, _: f64, c: *Card) callconv(.c) void {
        c.goToPane();
    }

    /// The peek's buttons are wide for their key caps; the card's are just icons.
    fn style() void {
        if (styled) return;
        styled = true;
        const provider = gtk.CssProvider.new();
        provider.loadFromString(".peek button.rip-link-icon { padding: 4px; min-width: 24px; min-height: 24px; border-radius: 7px; }");
        gtk.StyleContext.addProviderForDisplay(gdk.Display.getDefault() orelse return, provider.as(gtk.StyleProvider), gtk.STYLE_PROVIDER_PRIORITY_APPLICATION);
    }
};

fn iconButton(icon: [*:0]const u8, tip: [*:0]const u8) *gtk.Button {
    const b = gtk.Button.newFromIconName(icon);
    b.as(gtk.Widget).addCssClass("flat");
    b.as(gtk.Widget).addCssClass("rip-link-icon");
    b.as(gtk.Accessible).updateProperty(.label, tip, @as(c_int, -1));
    b.as(gtk.Widget).setValign(.center);
    return b;
}

/// The same globe the Browser's start page uses, from whichever name the theme has.
fn globeIcon(w: *gtk.Widget) [*:0]const u8 {
    const icons = gtk.IconTheme.getForDisplay(w.getDisplay());
    for ([_][*:0]const u8{ "web-browser-symbolic", "internet-web-browser-symbolic", "applications-internet-symbolic" }) |name| {
        if (icons.hasIcon(name) != 0) return name;
    }
    return "applications-internet-symbolic";
}

/// An address without its scheme, as the card's header shows it: `localhost:4820/tern`.
fn hostOf(url: [:0]const u8) [:0]const u8 {
    const start = if (std.mem.indexOf(u8, url, "://")) |i| i + 3 else 0;
    return url[start..];
}

test "rip links: what a link is" {
    try std.testing.expectEqual(Kind.web, classify("https://example.org/a"));
    try std.testing.expectEqual(Kind.web, classify("http://localhost:4820/tern"));
    for ([_][]const u8{ "src/main.zig", "src/main.zig:42", "/etc/hosts", "~/notes.md", "./a b.png", "file:///tmp/x.png", "docs/a:b/c.md", "README.md#install" }) |p| {
        try std.testing.expectEqual(Kind.file, classify(p));
    }
    for ([_][]const u8{ "", "#install", "javascript:alert(1)", "data:text/plain,a", "vscode://file/x", "mailto:a@b", "//example.org", "https://a@b", "a\nb", "src/x.zig\x00", "c:x" }) |p| {
        try std.testing.expectEqual(Kind.ignore, classify(p));
    }
}

test "rip links: the path a file link names" {
    var buf: [4096]u8 = undefined;
    try std.testing.expectEqualStrings("src/main.zig:42", filePath(&buf, "src/main.zig:42").?);
    try std.testing.expectEqualStrings("/tmp/a b.png", filePath(&buf, "file:///tmp/a%20b.png").?);
    try std.testing.expectEqualStrings("/tmp/x", filePath(&buf, "file://host/tmp/x").?);
    try std.testing.expectEqualStrings("docs/a b.md", filePath(&buf, "docs/a%20b.md#usage").?);
    try std.testing.expectEqualStrings("100%.txt", filePath(&buf, "100%.txt").?);
    try std.testing.expect(filePath(&buf, "file://host") == null);
    try std.testing.expect(filePath(&buf, "a%0Ab") == null);
    // GLib refuses an escaped NUL, so the name is kept as written.
    try std.testing.expectEqualStrings("a%00b", filePath(&buf, "a%00b").?);
}

test "rip links: a Browser's page" {
    try std.testing.expect(samePage("http://localhost:4820/tern/", "http://localhost:4820/tern"));
    try std.testing.expect(!samePage("http://localhost:4820/tern", "http://localhost:4820/"));
    try std.testing.expectEqualStrings("localhost:4820/tern", hostOf("http://localhost:4820/tern"));
}

test "rip links: the click handler builds" {
    // Nothing in the tests calls it, and Zig checks only what is used.
    const handler: *const fn (?*anyopaque, []const u8) void = &link;
    _ = handler;
}
