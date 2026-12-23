//! Native GTK controls for a local Chromium surface. Other hosts stay in the terminal.
const std = @import("std");
const gtk = @import("gtk");
const adw = @import("adw");
const gdk = @import("gdk");
const gobject = @import("gobject");
const keys = @import("../../terminal/keys.zig");
const TermView = @import("../../terminal/termview.zig").TermView;
const control = @import("../../rex/control.zig");
const json = @import("../../util/json.zig");
const Page = @import("page.zig").Page;
const webLink = @import("../web_link.zig").valid;
const gpa = std.heap.c_allocator;
const start_hint = "Press Ctrl+L for an address or ?search. Enter opens it here. Ctrl+Shift+Enter opens desktop Chromium. Anyone attached to this block can join the inline page.";

pub fn attach(body: *gtk.Overlay, tv: *TermView) void {
    if (tv.server.ssh != null or !std.mem.startsWith(u8, tv.server.url, "unix://")) return;
    const info = tv.server.blockInfo(tv.block_id) orelse return;
    const session = if (info.web_view) |w| Page.fromWidget(w) else Page.create(tv.block_id) orelse {
        tv.server.notifyMessage("Local browser unavailable. Use the Kitty browser in this terminal.");
        return;
    };
    if (info.web_view == null) {
        _ = session.root.as(gobject.Object).refSink();
        info.web_view = session.root;
    }
    if (session.owner != null or session.root.getParent() != null) return;
    const b = gpa.create(Browser) catch return;
    const box = gtk.Box.new(.vertical, 0);
    const bar = gtk.Box.new(.horizontal, 2);
    b.* = .{ .term = tv, .root = box.as(gtk.Widget), .view = session.root.getFirstChild().?, .page = session, .address = gtk.Entry.new(), .find = gtk.Entry.new() };
    session.owner = b;
    tv.browser = b;
    _ = b.root.as(gobject.Object).refSink();
    b.root.addCssClass("background");
    _ = gtk.Widget.signals.unmap.connect(b.root, *Browser, &unmapped, b, .{});
    bar.as(gtk.Widget).addCssClass("toolbar");
    b.back = b.button(bar, "go-previous-symbolic", "Back (Alt+Left)", &backward);
    b.next = b.button(bar, "go-next-symbolic", "Forward (Alt+Right)", &forward);
    b.reload = b.button(bar, "view-refresh-symbolic", "Reload (Ctrl+R)", &refresh);
    inline for (.{ b.address, b.find }, .{ "Address or ?search", "Find on page" }) |entry, hint| {
        entry.setPlaceholderText(hint);
        entry.as(gtk.Widget).setHexpand(1);
        entry.as(gtk.Editable).setWidthChars(4);
        entry.as(gtk.Widget).as(gtk.Accessible).updateProperty(.label, @as([*:0]const u8, hint), @as(c_int, -1));
        bar.append(entry.as(gtk.Widget));
    }
    b.address.setInputPurpose(.url);
    b.address.setMaxLength(4096);
    const address_click = gtk.GestureClick.new();
    address_click.as(gtk.EventController).setPropagationPhase(.capture);
    _ = gtk.GestureClick.signals.pressed.connect(address_click, *Browser, &addressPressed, b, .{});
    b.address.as(gtk.Widget).addController(address_click.as(gtk.EventController));
    const field = gtk.EventControllerFocus.new();
    _ = gtk.EventControllerFocus.signals.leave.connect(field, *Browser, &restoreAddress, b, .{});
    b.address.as(gtk.Widget).addController(field.as(gtk.EventController));
    _ = gtk.Entry.signals.activate.connect(b.address, *Browser, &navigate, b, .{});
    b.find.as(gtk.Widget).setVisible(0);
    _ = gtk.Editable.signals.changed.connect(b.find, *Browser, &search, b, .{});
    _ = gtk.Entry.signals.activate.connect(b.find, *Browser, &nextMatch, b, .{});
    b.address.setIconFromIconName(.secondary, "adw-external-link-symbolic");
    b.address.setIconTooltipText(.secondary, "Open in default browser · Ctrl+Shift+Enter for Chromium");
    _ = gtk.Entry.signals.icon_release.connect(b.address, *Browser, &external, b, .{});
    _ = gtk.Editable.signals.changed.connect(b.address, *Browser, &syncExternal, b, .{});
    b.find.setMaxLength(4096);
    box.append(bar.as(gtk.Widget));
    b.decision = gtk.Box.new(.vertical, 6);
    const prompt = b.decision.as(gtk.Widget);
    prompt.addCssClass("card");
    prompt.addCssClass("toolbar");
    prompt.setValign(.start);
    prompt.setMarginTop(12);
    prompt.setMarginStart(12);
    prompt.setMarginEnd(12);
    b.summary = gtk.Label.new(null);
    b.summary.setWrap(1);
    b.summary.setWrapMode(.word_char);
    b.summary.setXalign(0);
    b.summary.as(gtk.Widget).setHexpand(1);
    const details = gtk.ScrolledWindow.new();
    details.setPolicy(.never, .automatic);
    details.setMaxContentHeight(100);
    details.setPropagateNaturalHeight(1);
    details.setChild(b.summary.as(gtk.Widget));
    b.decision.append(details.as(gtk.Widget));
    const choices = gtk.Box.new(.horizontal, 6);
    choices.as(gtk.Widget).setHalign(.end);
    b.decision.append(choices.as(gtk.Widget));
    const deny = gtk.Button.newWithLabel("Deny");
    b.approve = gtk.Button.newWithLabel("Approve once");
    for ([_]*gtk.Button{ deny, b.approve }) |btn| {
        btn.as(gtk.Widget).setValign(.center);
        _ = gtk.Button.signals.clicked.connect(btn, *Browser, &decide, b, .{});
        choices.append(btn.as(gtk.Widget));
    }
    b.transfer = gtk.Box.new(.horizontal, 4);
    b.transfer.as(gtk.Widget).addCssClass("toolbar");
    b.filename = gtk.Label.new(null);
    b.filename.setEllipsize(.middle);
    b.filename.as(gtk.Widget).setHexpand(1);
    b.filename.setXalign(0);
    b.transfer.append(b.filename.as(gtk.Widget));
    b.save = gtk.Button.newWithLabel("Save");
    b.save.as(gtk.Widget).setTooltipText("Save to Downloads");
    _ = gtk.Button.signals.clicked.connect(b.save, *Browser, &saveDownload, b, .{});
    b.transfer.append(b.save.as(gtk.Widget));
    _ = b.button(b.transfer, "window-close-symbolic", "Discard download", &discardDownload);
    box.append(b.transfer.as(gtk.Widget));
    const page = gtk.Overlay.new();
    page.as(gtk.Widget).setVexpand(1);
    b.canvas = page;
    page.setChild(session.root);
    const start = adw.StatusPage.new();
    const icons = gtk.IconTheme.getForDisplay(b.root.getDisplay());
    for ([_][*:0]const u8{ "web-browser-symbolic", "internet-web-browser-symbolic", "applications-internet-symbolic" }) |name| {
        if (icons.hasIcon(name) != 0) {
            start.setIconName(name);
            break;
        }
    }
    start.setTitle("Browser");
    start.setDescription(start_hint);
    b.start = start.as(gtk.Widget);
    b.start.setCanTarget(0);
    b.start.addCssClass("background");
    page.addOverlay(b.start);
    page.addOverlay(prompt);
    b.attachAgent();
    box.append(page.as(gtk.Widget));
    b.root.setVisible(@intFromBool(session.active));
    body.addOverlay(b.root);
    const click = gtk.GestureClick.new();
    click.as(gtk.EventController).setPropagationPhase(.capture);
    _ = gtk.GestureClick.signals.pressed.connect(click, *Browser, &clicked, b, .{});
    b.root.addController(click.as(gtk.EventController));
    b.sync();
}

fn clicked(_: *gtk.GestureClick, _: c_int, x: f64, y: f64, b: *Browser) callconv(.c) void {
    if (b.retired) return;
    if (b.agent.getActive() != 0) {
        const hit = b.root.pick(x, y, .{});
        if (hit == null or (hit != b.dock and hit.?.isAncestor(b.dock) == 0)) b.agent.setActive(0);
    }
    const tv = b.term;
    if (!tv.active_pane) if (tv.on_focus) |f| f.f(f.ctx, tv.block_id);
}
fn backward(_: *gtk.Button, b: *Browser) callconv(.c) void {
    b.page.send(.{ .op = "back" });
}
fn forward(_: *gtk.Button, b: *Browser) callconv(.c) void {
    b.page.send(.{ .op = "forward" });
}
fn refresh(_: *gtk.Button, b: *Browser) callconv(.c) void {
    if (b.page.failed) return b.retry();
    if (b.page.loading) b.page.send(.{ .op = "stop" }) else b.page.send(.{ .op = "reload" });
}
fn syncExternal(_: *gtk.Entry, b: *Browser) callconv(.c) void {
    if (!b.retired) b.address.setIconSensitive(.secondary, @intFromBool(b.canOpenExternal()));
}
fn external(_: *gtk.Entry, pos: gtk.EntryIconPosition, b: *Browser) callconv(.c) void {
    if (!b.retired and pos == .secondary and b.canOpenExternal()) b.openExternal();
}
fn addressPressed(click: *gtk.GestureClick, count: c_int, x: f64, y: f64, b: *Browser) callconv(.c) void {
    // Claim only the first click. Subsequent clicks position the caret or select a word.
    if (b.retired or count != 1 or b.editing() or b.address.getIconAtPos(@intFromFloat(x), @intFromFloat(y)) >= 0) return;
    _ = click.as(gtk.Gesture).setState(.claimed);
    _ = b.address.as(gtk.Widget).grabFocus();
    b.address.as(gtk.Editable).selectRegion(0, -1);
}
fn restoreAddress(_: *gtk.EventControllerFocus, b: *Browser) callconv(.c) void {
    if (!b.retired) b.address.as(gtk.Editable).setText(b.page.url.ptr);
}
fn navigate(entry: *gtk.Entry, b: *Browser) callconv(.c) void {
    b.openUrl(std.mem.span(entry.as(gtk.Editable).getText()));
}
fn unmapped(_: *gtk.Widget, b: *Browser) callconv(.c) void {
    if (b.retired) return;
    b.agent.setActive(0);
}
const modes = [_]struct { name: [:0]const u8, icon: [:0]const u8 }{
    .{ .name = "Private", .icon = "changes-prevent-symbolic" },
    .{ .name = "Observe", .icon = "view-reveal-symbolic" },
    .{ .name = "Control", .icon = "input-mouse-symbolic" },
};

fn agentStyle(display: *gdk.Display) void {
    const obj = display.as(gobject.Object);
    if (obj.getData("renux-agent-css") != null) return;
    const css = gtk.CssProvider.new();
    defer css.as(gobject.Object).unref();
    css.loadFromString(
        \\.agent-dock { background: @popover_bg_color; color: @window_fg_color; border-radius: 0 18px 0 0; box-shadow: 2px -3px 10px alpha(black, 0.18), 6px -7px 28px alpha(black, 0.16); }
        \\.agent-dock button { background: transparent; transform: none; box-shadow: none; transition: background-color 120ms; }
        \\.agent-dock button:hover { background: alpha(@window_fg_color, 0.08); }
        \\.agent-dock button.agent-tab { border-radius: 0; padding: 0 19px; min-height: 48px; }
        \\.agent-dock button.agent-tab:checked { background: transparent; box-shadow: inset 0 1px alpha(@window_fg_color, 0.12); }
        \\.agent-tab .chevron { transition: transform 180ms ease-out; }
        \\.agent-tab:checked .chevron { transform: rotate(180deg); }
        \\.agent-options { padding: 8px; }
        \\.agent-options button { padding: 0 10px; min-height: 44px; }
        \\.agent-options button.current { background: alpha(currentColor, 0.13); }
    );
    gtk.StyleContext.addProviderForDisplay(display, css.as(gtk.StyleProvider), gtk.STYLE_PROVIDER_PRIORITY_APPLICATION);
    obj.setData("renux-agent-css", css);
}

fn drawAgent(area: *gtk.DrawingArea, cr: *@import("cairo").Context, _: c_int, _: c_int, _: ?*anyopaque) callconv(.c) void {
    const draw = @import("../../util/draw.zig");
    var color: gdk.RGBA = undefined;
    area.as(gtk.Widget).getColor(&color);
    draw.setRgba(cr, color, 1);
    cr.setLineWidth(1.6);
    cr.setLineCap(.round);
    draw.roundRect(cr, 3, 5, 12, 10, 2);
    cr.moveTo(9, 2);
    cr.lineTo(9, 5);
    for ([_]f64{ 1, 7, 11, 17 }) |x| {
        cr.moveTo(x, 9);
        cr.lineTo(x, 11);
    }
    cr.stroke();
}
fn toggleAgent(btn: *gtk.ToggleButton, b: *Browser) callconv(.c) void {
    const open = btn.getActive();
    b.panel.setTransitionDuration(if (open != 0) 195 else 155);
    b.panel.setRevealChild(open);
    b.panel.as(gtk.Widget).setCanTarget(open);
    if (open != 0) _ = b.options[0].as(gtk.Widget).grabFocus();
}
fn leaveAgent(_: *gtk.EventControllerFocus, b: *Browser) callconv(.c) void {
    if (!b.retired) b.agent.setActive(0);
}
fn selectAccess(btn: *gtk.Button, b: *Browser) callconv(.c) void {
    if (!b.visible() or b.agent.getActive() == 0) return;
    b.agent.setActive(0);
    _ = b.agent.as(gtk.Widget).grabFocus();
    for (std.enums.values(Page.Access), b.options) |mode, option| {
        if (btn != option) continue;
        if (mode == .private) return b.page.revoke();
        // A pending grant might differ from the last acknowledged mode.
        b.page.send(.{ .op = "agentAccess", .mode = @tagName(mode), .scope = "pane" });
    }
}
fn decide(btn: *gtk.Button, b: *Browser) callconv(.c) void {
    if (!b.visible() or b.page.access != .observe or b.page.decision_id.len == 0) return;
    b.page.send(.{ .op = "agentDecision", .id = b.page.decision_id, .allow = btn == b.approve });
}
fn saveDownload(_: *gtk.Button, b: *Browser) callconv(.c) void {
    b.page.send(.{ .op = "saveDownload", .guid = b.page.guid });
}
fn discardDownload(_: *gtk.Button, b: *Browser) callconv(.c) void {
    b.page.send(.{ .op = "cancelDownload", .guid = b.page.guid });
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
    b.page.send(.{ .op = "find", .text = std.mem.span(entry.as(gtk.Editable).getText()) });
}
fn nextMatch(_: *gtk.Entry, b: *Browser) callconv(.c) void {
    b.page.send(.{ .op = "find", .text = std.mem.span(b.find.as(gtk.Editable).getText()), .next = true });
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
    page: *Page,
    dock: *gtk.Widget = undefined,
    panel: *gtk.Revealer = undefined,
    agent: *gtk.ToggleButton = undefined,
    access: *gtk.Label = undefined,
    options: [modes.len]*gtk.Button = undefined,
    checks: [modes.len]*gtk.Widget = undefined,
    decision: *gtk.Box = undefined,
    summary: *gtk.Label = undefined,
    approve: *gtk.Button = undefined,
    transfer: *gtk.Box = undefined,
    filename: *gtk.Label = undefined,
    save: *gtk.Button = undefined,
    canvas: *gtk.Overlay = undefined,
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
    fn attachAgent(b: *Browser) void {
        // Reveal inside the overlay so the tab and menu share a width,
        // clipping radius and shadow without resizing Chromium's viewport.
        const dock = gtk.Box.new(.vertical, 0);
        b.dock = dock.as(gtk.Widget);
        agentStyle(b.dock.getDisplay());
        b.dock.addCssClass("agent-dock");
        b.dock.setHalign(.start);
        b.dock.setValign(.end);
        b.dock.setSizeRequest(276, -1);
        b.dock.setOverflow(.hidden);
        b.canvas.addOverlay(b.dock);
        const focus = gtk.EventControllerFocus.new();
        _ = gtk.EventControllerFocus.signals.leave.connect(focus, *Browser, &leaveAgent, b, .{});
        b.dock.addController(focus.as(gtk.EventController));
        b.panel = gtk.Revealer.new();
        b.panel.setTransitionType(.slide_up);
        dock.append(b.panel.as(gtk.Widget));
        b.agent = gtk.ToggleButton.new();
        b.agent.as(gtk.Widget).addCssClass("agent-tab");
        _ = gtk.ToggleButton.signals.toggled.connect(b.agent, *Browser, &toggleAgent, b, .{});
        dock.append(b.agent.as(gtk.Widget));
        const current = gtk.Box.new(.horizontal, 6);
        const icon = gtk.DrawingArea.new();
        icon.setContentWidth(18);
        icon.setContentHeight(18);
        icon.as(gtk.Widget).setValign(.center);
        icon.setDrawFunc(&drawAgent, null, null);
        current.append(icon.as(gtk.Widget));
        current.append(gtk.Label.new("Agent ·").as(gtk.Widget));
        b.access = gtk.Label.new(null);
        b.access.setXalign(0);
        b.access.as(gtk.Widget).setHexpand(1);
        current.append(b.access.as(gtk.Widget));
        const arrow = gtk.Image.newFromIconName("pan-up-symbolic").as(gtk.Widget);
        arrow.addCssClass("chevron");
        current.append(arrow);
        b.agent.as(gtk.Button).setChild(current.as(gtk.Widget));

        const list = gtk.Box.new(.vertical, 2);
        list.as(gtk.Widget).addCssClass("agent-options");
        b.panel.setChild(list.as(gtk.Widget));
        const header = gtk.Box.new(.horizontal, 10);
        header.as(gtk.Widget).setMarginTop(6);
        header.as(gtk.Widget).setMarginBottom(8);
        header.as(gtk.Widget).setMarginStart(10);
        header.as(gtk.Widget).setMarginEnd(10);
        const title_label = gtk.Label.new("Agent access · This pane");
        title_label.as(gtk.Widget).addCssClass("heading");
        header.append(title_label.as(gtk.Widget));
        list.append(header.as(gtk.Widget));
        for (modes, 0..) |mode, i| {
            const btn = gtk.Button.new();
            btn.as(gtk.Widget).addCssClass("flat");
            const row = gtk.Box.new(.horizontal, 10);
            row.append(gtk.Image.newFromIconName(mode.icon).as(gtk.Widget));
            const name = gtk.Label.new(mode.name);
            name.setXalign(0);
            name.as(gtk.Widget).setHexpand(1);
            row.append(name.as(gtk.Widget));
            b.checks[i] = gtk.Image.newFromIconName("object-select-symbolic").as(gtk.Widget);
            row.append(b.checks[i]);
            btn.setChild(row.as(gtk.Widget));
            _ = gtk.Button.signals.clicked.connect(btn, *Browser, &selectAccess, b, .{});
            list.append(btn.as(gtk.Widget));
            b.options[i] = btn;
        }
    }
    pub fn retire(b: *Browser) void {
        if (b.retired) return;
        b.retired = true;
        // The browser page and its grant belong to the block, not this view.
        b.page.owner = null;
        b.canvas.setChild(null);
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
        return if (b.page.failed) "Browser closed" else if (b.page.inspector) "Chromium DevTools" else if (b.page.title.len != 0) b.page.title.ptr else "Browser";
    }
    fn syncAgent(b: *Browser) void {
        const reason: ?[*:0]const u8 = if (b.page.failed) "Restart Chromium first" else if (!b.page.shareable) "Agent access unavailable in this view" else if (b.page.mirrored) "Leave the Kitty view first" else null;
        const access: Page.Access = if (b.page.failed) .private else b.page.access;
        const mode = modes[@backingInt(access)];
        if (access == .private) b.access.as(gtk.Widget).removeCssClass("accent") else b.access.as(gtk.Widget).addCssClass("accent");
        b.access.setText(mode.name);
        var buf: [4097]u8 = undefined;
        const tip = std.fmt.bufPrintSentinel(&buf, "Agent access: {s}", .{mode.name}, 0) catch unreachable;
        b.agent.as(gtk.Widget).setTooltipText(reason);
        b.agent.as(gtk.Widget).as(gtk.Accessible).updateProperty(.label, tip.ptr, @as(c_int, -1));
        for (std.enums.values(Page.Access), b.options, b.checks) |option, btn, check| {
            const row = btn.as(gtk.Widget);
            row.setSensitive(@intFromBool(option == .private or reason == null));
            row.setTooltipText(if (option == .private) null else reason);
            if (option == access) row.addCssClass("current") else row.removeCssClass("current");
            if (option == access and option != .private) row.addCssClass("accent") else row.removeCssClass("accent");
            check.setOpacity(if (option == access) 1 else 0);
        }
        b.decision.as(gtk.Widget).setVisible(@intFromBool(access == .observe and b.page.decision_id.len != 0 and b.page.summary.len != 0));
        b.summary.setText(b.page.summary.ptr);
    }
    pub fn sync(b: *Browser) void {
        b.back.as(gtk.Widget).setSensitive(@intFromBool(b.page.back));
        b.next.as(gtk.Widget).setSensitive(@intFromBool(b.page.forward));
        const loading = b.page.loading;
        const blank = b.page.failed or (b.page.blank and !b.page.inspector);
        b.syncAgent();
        b.transfer.as(gtk.Widget).setVisible(@intFromBool(b.page.download.len != 0 and !b.page.failed));
        if (b.page.download.len != 0) {
            var buf: [1024]u8 = undefined;
            const label = std.fmt.bufPrintSentinel(&buf, "{s} · {d} KiB", .{ b.page.download, @divTrunc(b.page.received_bytes, 1024) }, 0) catch b.page.download;
            b.filename.setText(label.ptr);
            b.save.as(gtk.Widget).setSensitive(@intFromBool(b.page.ready and !b.page.mirrored));
        }
        if (b.page.failed) {
            const start: *adw.StatusPage = @ptrCast(b.start);
            start.setTitle("Chromium stopped");
            start.setDescription("Press Ctrl+R to restart Chromium or Ctrl+Shift+U for the terminal. Check that Chromium is installed on this computer.");
            b.address.as(gtk.Widget).setSensitive(0);
        }
        syncExternal(b.address, b);
        if (b.page.mirrored) b.agent.as(gtk.Widget).addCssClass("accent") else b.agent.as(gtk.Widget).removeCssClass("accent");
        b.start.setVisible(@intFromBool(blank));
        b.reload.as(gtk.Widget).setSensitive(@intFromBool(!blank or loading or b.page.failed));
        b.reload.setIconName(if (loading) "process-stop-symbolic" else "view-refresh-symbolic");
        b.reload.as(gtk.Widget).setTooltipText(if (loading) "Stop loading" else "Reload (Ctrl+R)");
        if (!b.editing() and !std.mem.eql(u8, std.mem.span(b.address.as(gtk.Editable).getText()), b.page.url)) b.address.as(gtk.Editable).setText(b.page.url.ptr);
        b.term.updateTitle();
    }
    fn editing(b: *Browser) bool {
        const root = b.root.getRoot() orelse return false;
        const f = root.getFocus() orelse return false;
        return f.isAncestor(b.address.as(gtk.Widget)) != 0;
    }
    pub fn toggle(b: *Browser) void {
        const show = !b.page.active;
        // The terminal process owns the PTY. Never inject a command into a
        // page, shell or Lynx session to switch display modes.
        b.page.switchView(show);
        b.root.setVisible(@intFromBool(show));
        if (show) {
            _ = b.focusTarget().grabFocus();
        } else {
            if (!b.page.shareable) b.term.server.notifyMessage("This page isn't available to Kitty. The terminal may join a different Renux window.");
            b.term.widget().queueDraw();
            _ = b.term.widget().grabFocus();
        }
        b.term.updateTitle();
    }
    pub fn focusTarget(b: *Browser) *gtk.Widget {
        if (b.page.failed) return b.reload.as(gtk.Widget);
        return if (b.page.blank and !b.page.inspector) b.address.as(gtk.Widget) else b.view;
    }
    fn retry(b: *Browser) void {
        const info = b.term.server.blockInfo(b.term.block_id) orelse return;
        if (info.web_view != b.page.root) return;
        const fresh = Page.create(b.term.block_id) orelse return b.term.server.notifyMessage("Could not restart Chromium");
        const old = b.page;
        _ = fresh.root.as(gobject.Object).refSink();
        old.owner = null;
        info.web_view = fresh.root;
        b.page = fresh;
        fresh.owner = b;
        b.view = fresh.root.getFirstChild().?;
        b.canvas.setChild(fresh.root);
        old.root.as(gobject.Object).unref();
        const start: *adw.StatusPage = @ptrCast(b.start);
        start.setTitle("Browser");
        start.setDescription(start_hint);
        b.address.as(gtk.Widget).setSensitive(1);
        b.sync();
        b.location();
    }
    fn canOpenExternal(b: *Browser) bool {
        // The address field can contain uncommitted edits or a Rex suggestion.
        return !b.page.blank and !b.page.failed and !b.page.loading and completeAddress(b.page.url) and
            std.mem.eql(u8, std.mem.span(b.address.as(gtk.Editable).getText()), b.page.url);
    }
    // A desktop handoff is a local keyboard action, never a Rex method. Leave
    // routing, profile selection and the process lifetime entirely to Chromium.
    fn openChromium(b: *Browser) void {
        var buf: [4097]u8 = undefined;
        const url = if (b.editing())
            address(&buf, std.mem.span(b.address.as(gtk.Editable).getText())) orelse return b.term.server.notifyMessage("Enter a web address or start a DuckDuckGo search with ?")
        else if (b.canOpenExternal())
            b.page.url
        else
            return b.term.server.notifyMessage("Enter an address with Ctrl+L first");
        for ([_][:0]const u8{ "chromium", "chromium-browser" }) |program| {
            if (@import("../../util/proc.zig").start(&.{ program, url })) return;
        }
        b.term.server.notifyMessage("Could not start the system Chromium browser");
    }
    fn openExternal(b: *Browser) void {
        const url = b.page.url;
        const launcher = gtk.UriLauncher.new(url.ptr);
        defer launcher.unref();
        launcher.launch(@ptrCast(@alignCast(b.root.getRoot())), null, null, null);
    }
    pub fn openUrl(b: *Browser, input: []const u8) void {
        if (b.retired) return;
        var buf: [4097]u8 = undefined;
        const url = address(&buf, input) orelse return b.term.server.notifyMessage("Enter a web address or start a DuckDuckGo search with ?");
        _ = b.view.grabFocus();
        b.page.send(.{ .op = "navigate", .url = url });
        b.address.as(gtk.Editable).setText(url.ptr);
    }
    pub fn findResult(b: *Browser, text: []const u8, matched: bool) void {
        if (!std.mem.eql(u8, text, std.mem.span(b.find.as(gtk.Editable).getText()))) return;
        if (matched or text.len == 0) b.find.as(gtk.Widget).removeCssClass("error") else b.find.as(gtk.Widget).addCssClass("error");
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
        b.page.zoom(if (step > 0) 1 else if (step < 0) -1 else 0);
    }
    pub fn key(b: *Browser, keyval: c_uint, mods: u4) bool {
        const k = gdk.keyvalToLower(keyval);
        if (b.term.copy_mode != null) return false;
        if (mods == keys.ctrl | keys.shift and k == 'u') {
            b.toggle();
            return true;
        }
        if (!b.visible()) return false;
        // The asynchronous clipboard bridge can be cancelled after Chromium
        // deletes a selection. Don't send a destructive cut it cannot commit.
        if (b.view.hasFocus() != 0 and ((mods == keys.ctrl and k == 'x') or
            (mods == keys.shift and (k == gdk.KEY_Delete or k == gdk.KEY_KP_Delete))))
        {
            b.term.server.notifyMessage("Cut is unavailable here. Copy the text before deleting it.");
            return true;
        }
        if (mods == 0 and k == gdk.KEY_Escape and b.agent.getActive() != 0) {
            b.agent.setActive(0);
            _ = b.agent.as(gtk.Widget).grabFocus();
            return true;
        }
        if (mods == keys.ctrl | keys.shift and (k == gdk.KEY_Return or k == gdk.KEY_KP_Enter)) {
            b.openChromium();
            return true;
        }
        if (b.page.failed) {
            if (mods == keys.ctrl and k == 'r') b.retry() else return false;
            return true;
        }
        if (mods == 0 and k == gdk.KEY_F12) {
            b.view.as(gobject.Object).setData("renux-inspector", if (b.page.inspector) null else @ptrFromInt(1));
            b.page.send(.{ .op = "inspector" });
            _ = b.view.grabFocus();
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
            'r' => b.page.send(.{ .op = "reload" }),
            'f' => b.searching(true),
            '0' => b.zoom(0),
            '=', '+' => b.zoom(1),
            '-' => b.zoom(-1),
            else => return false,
        } else if (mods == keys.alt and k == gdk.KEY_Left) {
            backward(b.back, b);
        } else if (mods == keys.alt and k == gdk.KEY_Right) {
            forward(b.next, b);
        } else if (mods == keys.shift and k == gdk.KEY_Return and b.find.as(gtk.Widget).getVisible() != 0) {
            b.page.send(.{ .op = "find", .text = std.mem.span(b.find.as(gtk.Editable).getText()), .next = true, .backward = true });
        } else if (mods == 0 and k == gdk.KEY_Escape and (b.editing() or b.find.as(gtk.Widget).getVisible() != 0)) {
            b.searching(false);
            b.sync();
        } else return false;
        return true;
    }
};

fn completeAddress(url: []const u8) bool {
    return webLink(url) and !std.mem.endsWith(u8, url, "/…");
}

test "desktop handoff accepts complete public and local web addresses" {
    for ([_][]const u8{ "https://en.wikipedia.org/wiki/Time#History", "http://localhost:8080/demo", "https://127.0.0.1", "http://[::1]:3000/" }) |url| try std.testing.expect(completeAddress(url));
    for ([_][]const u8{ "", "file://localhost/path", "http://localhost@evil.test", "https://localhost/…", "http://localhost:", "https://[::1]:/path" }) |url| try std.testing.expect(!completeAddress(url));
}

fn address(buf: *[4097]u8, input: []const u8) ?[:0]const u8 {
    const s = std.mem.trim(u8, input, " \t\r\n");
    if (s.len == 0 or s.len > 4096) return null;
    if (s[0] == '?') {
        const glib = @import("glib");
        const query = std.mem.trim(u8, s[1..], " ");
        if (query.len == 0) return null;
        const z = std.fmt.bufPrintSentinel(buf, "{s}", .{query}, 0) catch return null;
        const escaped = glib.Uri.escapeString(z.ptr, null, 0);
        defer glib.free(escaped);
        return std.fmt.bufPrintSentinel(buf, "https://duckduckgo.com/?q={s}", .{escaped}, 0) catch null;
    }
    const host = s[0 .. std.mem.indexOfAny(u8, s, ":/?#") orelse s.len];
    const local = std.ascii.eqlIgnoreCase(host, "localhost") or std.mem.eql(u8, host, "127.0.0.1") or std.mem.startsWith(u8, s, "[::1]");
    const prefix: []const u8 = if (std.mem.indexOf(u8, s, "://") != null) "" else if (local) "http://" else "https://";
    const url = std.fmt.bufPrintSentinel(buf, "{s}{s}", .{ prefix, s }, 0) catch return null;
    return if (completeAddress(url)) url else null;
}

test "browser accepts web addresses and local development ports, never executable schemes" {
    var buf: [4097]u8 = undefined;
    try std.testing.expectEqualStrings("http://localhost:8080/demo", address(&buf, "localhost:8080/demo").?);
    try std.testing.expectEqualStrings("https://example.com", address(&buf, "example.com").?);
    try std.testing.expectEqualStrings("https://duckduckgo.com/?q=red%20%26%20blue", address(&buf, "?red & blue").?);
    for ([_][]const u8{ "file:///etc/passwd", "javascript:alert(1)", "https://user:pass@example.org", "https://example.org/…", "https://example.org:", "", "data:text/plain,x" }) |s| try std.testing.expect(address(&buf, s) == null);
}
