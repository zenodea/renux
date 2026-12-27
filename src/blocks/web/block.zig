//! Native browser controls. The Chromium surface and tabs live with the Rex block.
const std = @import("std");
const gtk = @import("gtk");
const adw = @import("adw");
const gdk = @import("gdk");
const gobject = @import("gobject");
const keys = @import("../../terminal/keys.zig");
const TermView = @import("../../terminal/termview.zig").TermView;
const Page = @import("page.zig").Page;
const webLink = @import("../web_link.zig").valid;
const gpa = std.heap.c_allocator;
const start_hint = "Press Ctrl+L to enter a web address or search the web.";

pub fn attach(body: *gtk.Overlay, tv: *TermView) void {
    if (!tv.server.supportsBrowser()) return;
    const info = tv.server.blockInfo(tv.block_id) orelse return;
    const session = if (keptPage(info)) |w| Page.fromWidget(w) else Page.create(tv.block_id, false) orelse {
        tv.server.notifyMessage("Could not load the Chromium pane. Check the Renux installation and Python 3.");
        return;
    };
    if (keptPage(info) == null) {
        _ = session.root.as(gobject.Object).refSink();
        keepPage(info, session.root);
    }
    if (session.owner != null or session.root.getParent() != null) return;
    const b = gpa.create(Browser) catch return;
    const box = gtk.Box.new(.vertical, 0);
    const bar = gtk.Box.new(.horizontal, 2);
    b.* = .{ .term = tv, .root = box.as(gtk.Widget), .bar = bar.as(gtk.Widget), .view = session.root.getFirstChild().?, .page = session, .address = gtk.Entry.new(), .find = gtk.Entry.new() };
    session.owner = b;
    tv.view = .{ .web = b };
    _ = b.root.as(gobject.Object).refSink();
    browserStyle(b.root.getDisplay());
    b.root.addCssClass("background");
    _ = gtk.Widget.signals.unmap.connect(b.root, *Browser, &unmapped, b, .{});
    b.bar.addCssClass("toolbar");
    b.bar.addCssClass("browser-toolbar");
    b.back = b.button(bar, "go-previous-symbolic", "Back (Alt+Left)", &backward);
    b.next = b.button(bar, "go-next-symbolic", "Forward (Alt+Right)", &forward);
    b.reload = b.button(bar, "view-refresh-symbolic", "Reload (Ctrl+R)", &refresh);
    inline for (.{ b.address, b.find }, .{ "Address or search", "Find on page" }) |entry, hint| {
        entry.setPlaceholderText(hint);
        entry.as(gtk.Widget).setHexpand(1);
        entry.as(gtk.Editable).setWidthChars(4);
        entry.as(gtk.Widget).as(gtk.Accessible).updateProperty(.label, @as([*:0]const u8, hint), @as(c_int, -1));
        bar.append(entry.as(gtk.Widget));
    }
    b.address.setInputPurpose(.url);
    // Keep one excess character so an overlong paste fails validation rather
    // than handing off a silently truncated address.
    b.address.setMaxLength(4097);
    b.address.setIconFromIconName(.secondary, "adw-external-link-symbolic");
    b.address.setIconTooltipText(.secondary, "Open in default browser · Ctrl+Shift+Enter for Chromium");
    _ = gtk.Entry.signals.icon_release.connect(b.address, *Browser, &external, b, .{});
    _ = gtk.Editable.signals.changed.connect(b.address, *Browser, &addressChanged, b, .{});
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
    _ = gtk.Entry.signals.activate.connect(b.find, *Browser, &search, b, .{});
    b.find.setMaxLength(4096);
    b.viewport.attach(b, bar);
    b.devtools = gtk.ToggleButton.new();
    b.devtools.as(gtk.Button).setIconName("utilities-terminal-symbolic");
    const tools = b.devtools.as(gtk.Widget);
    tools.setTooltipText("Toggle DevTools (F12) · Shared with attached terminals");
    tools.as(gtk.Accessible).updateProperty(.label, @as([*:0]const u8, "Developer Tools"), @as(c_int, -1));
    tools.setFocusOnClick(0);
    _ = gtk.Button.signals.clicked.connect(b.devtools.as(gtk.Button), *Browser, &Browser.devtoolsClicked, b, .{});
    bar.append(tools);
    box.append(b.bar);
    b.transfer = gtk.Box.new(.horizontal, 4);
    b.transfer.as(gtk.Widget).addCssClass("toolbar");
    b.filename = gtk.Label.new(null);
    b.filename.setEllipsize(.middle);
    b.filename.as(gtk.Widget).setHexpand(1);
    b.filename.setXalign(0);
    b.transfer.append(b.filename.as(gtk.Widget));
    b.save = gtk.Button.newWithLabel("Save");
    b.save.as(gtk.Widget).setTooltipText("Save to Downloads");
    b.save.as(gtk.Accessible).updateProperty(.label, @as([*:0]const u8, "Save to Downloads"), @as(c_int, -1));
    _ = gtk.Button.signals.clicked.connect(b.save, *Browser, &saveDownload, b, .{});
    b.transfer.append(b.save.as(gtk.Widget));
    b.discard = b.button(b.transfer, "window-close-symbolic", "Discard download", &discardDownload);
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
    b.start.addCssClass("background");
    page.addOverlay(b.start);
    // Draw over both page surfaces so a repaint can't erase the toolbar shadow.
    const shadow = gtk.Box.new(.vertical, 0).as(gtk.Widget);
    shadow.addCssClass("browser-shadow");
    shadow.setValign(.start);
    shadow.setCanTarget(0);
    page.addOverlay(shadow);
    b.attachAgent();
    box.append(page.as(gtk.Widget));
    body.addOverlay(b.root);
    const click = gtk.GestureClick.new();
    click.as(gtk.EventController).setPropagationPhase(.capture);
    _ = gtk.GestureClick.signals.pressed.connect(click, *Browser, &clicked, b, .{});
    b.root.addController(click.as(gtk.EventController));
    b.sync();
    b.takeLink();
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
    if (b.retired) return;
    b.page.send(.{ .op = "back" });
}
fn forward(_: *gtk.Button, b: *Browser) callconv(.c) void {
    if (b.retired) return;
    b.page.send(.{ .op = "forward" });
}
fn refresh(_: *gtk.Button, b: *Browser) callconv(.c) void {
    if (b.retired) return;
    if (b.page.stopped) return b.retry();
    if (b.page.loading) b.page.send(.{ .op = "stop" }) else b.page.send(.{ .op = "reload" });
}
fn closeTab(b: *Browser) void {
    const id = b.page.active orelse return;
    b.page.send(.{ .op = "closeTab", .id = id, .tabId = id });
}

fn addressChanged(_: *gtk.Entry, b: *Browser) callconv(.c) void {
    if (b.retired) return;
    b.edited = true;
    b.syncExternal();
}
fn external(_: *gtk.Entry, pos: gtk.EntryIconPosition, b: *Browser) callconv(.c) void {
    if (pos != .secondary or !b.visible() or !b.canOpenExternal()) return;
    const launcher = gtk.UriLauncher.new(b.page.url.ptr);
    defer launcher.unref();
    launcher.launch(@ptrCast(@alignCast(b.root.getRoot())), null, null, null);
}
fn addressPressed(click: *gtk.GestureClick, count: c_int, x: f64, y: f64, b: *Browser) callconv(.c) void {
    // Claim only the first click. Subsequent clicks position the caret or select a word.
    if (b.retired or count != 1 or b.editing() or b.address.getIconAtPos(@intFromFloat(x), @intFromFloat(y)) >= 0) return;
    _ = click.as(gtk.Gesture).setState(.claimed);
    _ = b.address.as(gtk.Widget).grabFocus();
    b.address.as(gtk.Editable).selectRegion(0, -1);
}
fn restoreAddress(_: *gtk.EventControllerFocus, b: *Browser) callconv(.c) void {
    if (!b.retired) b.setAddress(b.page.url.ptr);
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

fn browserStyle(display: *gdk.Display) void {
    const obj = display.as(gobject.Object);
    if (obj.getData("renux-browser-css") != null) return;
    const css = gtk.CssProvider.new();
    defer css.as(gobject.Object).unref();
    css.loadFromString(
        \\.browser-toolbar, .agent-dock { background: @popover_bg_color; color: @window_fg_color; }
        \\/* Negative spread hides the side edges; 35 - 32 and 39 - 32 mirror the dock's 3px and 7px offsets. */
        \\.browser-shadow { min-height: 48px; box-shadow: inset 0 35px 10px -32px alpha(black, 0.18), inset 0 39px 28px -32px alpha(black, 0.16); }
        \\.agent-dock { border-radius: 0 18px 0 0; box-shadow: 2px -3px 10px alpha(black, 0.18), 6px -7px 28px alpha(black, 0.16); }
        \\.agent-dock button { background: transparent; transform: none; box-shadow: none; transition: background-color 120ms; }
        \\.agent-dock button:hover { background: alpha(@window_fg_color, 0.08); }
        \\.agent-dock button.agent-tab { border-radius: 0; padding: 0 19px; min-height: 48px; }
        \\.agent-dock button.agent-tab:checked { background: transparent; box-shadow: inset 0 1px alpha(@window_fg_color, 0.12); }
        \\.agent-tab.animate .chevron { transition: transform 180ms ease-out; }
        \\.agent-tab:checked .chevron { transform: rotate(180deg); }
        \\.viewport-list { padding: 4px; min-width: 244px; }
        \\.viewport-list button.flat { padding: 0 8px; min-height: 36px; }
        \\.viewport-list button.flat:focus { background: alpha(currentColor, 0.1); }
        \\.viewport-heading { margin: 8px 8px 6px; }
        \\.agent-options { padding: 8px; }
        \\.agent-options button { padding: 0 10px; min-height: 44px; }
        \\.agent-options button.current { background: alpha(currentColor, 0.13); }
    );
    gtk.StyleContext.addProviderForDisplay(display, css.as(gtk.StyleProvider), gtk.STYLE_PROVIDER_PRIORITY_APPLICATION);
    obj.setData("renux-browser-css", css);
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
    const motion = adw.getEnableAnimations(b.dock) != 0;
    if (motion) btn.as(gtk.Widget).addCssClass("animate") else btn.as(gtk.Widget).removeCssClass("animate");
    btn.as(gtk.Accessible).updateState(.expanded, open, @as(c_int, -1));
    b.panel.setTransitionDuration(if (!motion) 0 else if (open != 0) 195 else 155);
    b.panel.setRevealChild(open);
    b.panel.as(gtk.Widget).setCanTarget(open);
    if (open != 0) _ = b.options[0].as(gtk.Widget).grabFocus();
}
fn leaveAgent(_: *gtk.EventControllerFocus, b: *Browser) callconv(.c) void {
    if (!b.retired) b.agent.setActive(0);
}
fn selectAccess(btn: *gtk.Button, b: *Browser) callconv(.c) void {
    if (!b.visible() or !b.page.native() or b.agent.getActive() == 0) return;
    b.agent.setActive(0);
    _ = b.agent.as(gtk.Widget).grabFocus();
    for (std.enums.values(Page.Access), b.options) |mode, option| {
        if (btn != option) continue;
        b.page.send(.{ .op = "agentAccess", .mode = @tagName(mode), .tabId = b.page.active });
    }
}
fn saveDownload(_: *gtk.Button, b: *Browser) callconv(.c) void {
    if (b.retired) return;
    b.page.send(.{ .op = "save", .guid = b.page.guid });
}
fn discardDownload(_: *gtk.Button, b: *Browser) callconv(.c) void {
    if (b.retired) return;
    b.page.send(.{ .op = "discard", .guid = b.page.guid });
}
fn search(_: *gtk.Entry, b: *Browser) callconv(.c) void {
    if (!b.retired) b.findMatch(false);
}
fn newTab(b: *Browser) void {
    // Route typing to GTK immediately, even before Chromium acknowledges the tab.
    b.location();
    b.setAddress("");
    b.opening = true;
    b.page.send(.{ .op = "newTab" });
}

pub const Browser = struct {
    term: *TermView,
    root: *gtk.Widget,
    bar: *gtk.Widget,
    view: *gtk.Widget,
    address: *gtk.Entry,
    devtools: *gtk.ToggleButton = undefined,
    start: *gtk.Widget = undefined,
    find: *gtk.Entry,
    back: *gtk.Button = undefined,
    next: *gtk.Button = undefined,
    reload: *gtk.Button = undefined,
    viewport: @import("viewport.zig").Picker = undefined,
    page: *Page,
    dock: *gtk.Widget = undefined,
    panel: *gtk.Revealer = undefined,
    agent: *gtk.ToggleButton = undefined,
    access: *gtk.Label = undefined,
    options: [modes.len]*gtk.Button = undefined,
    checks: [modes.len]*gtk.Widget = undefined,
    transfer: *gtk.Box = undefined,
    filename: *gtk.Label = undefined,
    save: *gtk.Button = undefined,
    discard: *gtk.Button = undefined,
    canvas: *gtk.Overlay = undefined,
    selected: ?i64 = null,
    opening: bool = false,
    edited: bool = false,
    retired: bool = false,

    fn button(b: *Browser, bar: *gtk.Box, icon: [*:0]const u8, tip: [*:0]const u8, comptime callback: *const fn (*gtk.Button, *Browser) callconv(.c) void) *gtk.Button {
        const btn = gtk.Button.newFromIconName(icon);
        btn.as(gtk.Widget).setTooltipText(tip);
        btn.as(gtk.Widget).as(gtk.Accessible).updateProperty(.label, tip, @as(c_int, -1));
        btn.as(gtk.Widget).setFocusOnClick(0);
        _ = gtk.Button.signals.clicked.connect(btn, *Browser, callback, b, .{});
        bar.append(btn.as(gtk.Widget));
        return btn;
    }
    fn syncActiveTab(b: *Browser) void {
        if (b.selected == b.page.active) return;
        if (b.selected != null) {
            const refocus = b.hasFocus();
            b.agent.setActive(0);
            b.find.as(gtk.Widget).setVisible(0);
            b.address.as(gtk.Widget).setVisible(1);
            b.find.as(gtk.Editable).setText("");
            if (!b.opening or !b.page.blank) b.setAddress(b.shownAddress().ptr);
            if (refocus) _ = b.focusTarget().grabFocus();
            b.opening = false;
        }
        b.selected = b.page.active;
    }
    fn cycle(b: *Browser, reverse: bool) void {
        if (b.page.adjacent(reverse)) |id| b.page.send(.{ .op = "selectTab", .id = id });
    }
    fn attachAgent(b: *Browser) void {
        // Reveal inside the overlay so the tab and menu share a width,
        // clipping radius and shadow without resizing Chromium's viewport.
        const dock = gtk.Box.new(.vertical, 0);
        b.dock = dock.as(gtk.Widget);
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
        b.agent.as(gtk.Accessible).updateState(.expanded, @as(c_int, 0), @as(c_int, -1));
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
        b.retire();
        b.root.as(gobject.Object).unref();
        gpa.destroy(b);
    }
    pub fn visible(b: *Browser) bool {
        return !b.retired and b.root.getMapped() != 0;
    }
    pub fn title(b: *Browser) [*:0]const u8 {
        if (b.page.stopped) return if (b.page.failed) "Browser unavailable" else "Browser closed";
        return if (b.page.title.len != 0) b.page.title.ptr else "Browser";
    }
    fn syncAgent(b: *Browser) void {
        const reason: ?[*:0]const u8 = if (b.page.stopped) "Restart Chromium first" else if (!b.page.native()) "Return to the browser first" else if (!b.page.available and b.page.elsewhere) "Agent access is active in another window" else if (!b.page.available) "Agent access needs a private runtime folder (XDG_RUNTIME_DIR)" else null;
        const access: Page.Access = if (b.page.stopped) .private else b.page.access;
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
            const name = modes[@backingInt(option)].name;
            const label = std.fmt.bufPrintSentinel(&buf, "{s}{s}", .{ name, if (option == access) ", current mode" else "" }, 0) catch unreachable;
            btn.as(gtk.Accessible).updateProperty(.label, label.ptr, @as(c_int, -1));
            if (option == access) row.addCssClass("current") else row.removeCssClass("current");
            if (option == access and option != .private) row.addCssClass("accent") else row.removeCssClass("accent");
            check.setOpacity(if (option == access) 1 else 0);
        }
    }
    pub fn syncViewport(b: *Browser) void {
        // In a fixed-size preview, keep the bottom of the page clear of the Agent tab.
        b.page.root.setMarginBottom(if (b.page.viewport.width != 0 and !b.page.dialog) 48 else 0);
    }
    pub fn sync(b: *Browser) void {
        const running = !b.page.stopped;
        const kitty = running and b.page.kitty;
        const switched = kitty != (b.root.getVisible() == 0);
        const refocus = !running and b.hasFocus();
        const dialog = running and b.page.dialog;
        const blank = !running or (b.page.blank and !b.page.inspecting and !dialog);
        b.bar.setSensitive(@intFromBool(!dialog));
        b.viewport.menu.as(gtk.Widget).setSensitive(@intFromBool(running));
        b.syncViewport();
        b.devtools.setActive(@intFromBool(running and b.page.inspecting));
        b.devtools.as(gtk.Widget).setSensitive(@intFromBool(running and !b.page.inspector_pending));
        b.transfer.as(gtk.Widget).setSensitive(@intFromBool(!dialog));
        b.dock.setVisible(@intFromBool(!dialog));
        const loading = running and b.page.loading;
        b.back.as(gtk.Widget).setSensitive(@intFromBool(running and b.page.back));
        b.next.as(gtk.Widget).setSensitive(@intFromBool(running and b.page.forward));
        if (!b.page.native()) b.agent.setActive(0);
        b.agent.as(gtk.Widget).setSensitive(@intFromBool(running and b.page.native()));
        b.syncActiveTab();
        b.syncAgent();
        const transfer = b.transfer.as(gtk.Widget);
        const had_transfer_focus = b.save.as(gtk.Widget).hasFocus() != 0 or b.discard.as(gtk.Widget).hasFocus() != 0;
        transfer.setVisible(@intFromBool(b.page.download.len != 0 and running));
        if (had_transfer_focus and transfer.getVisible() == 0 and running) _ = b.focusTarget().grabFocus();
        if (b.page.download.len != 0) {
            var buf: [1024]u8 = undefined;
            const label = std.fmt.bufPrintSentinel(&buf, "{s} · {d} KiB", .{ b.page.download, @divTrunc(b.page.received_bytes, 1024) }, 0) catch b.page.download;
            b.filename.setText(label.ptr);
            b.save.as(gtk.Widget).setSensitive(@intFromBool(b.page.ready));
        }
        if (!running) {
            const start: *adw.StatusPage = @ptrCast(b.start);
            start.setTitle(b.title());
            start.setDescription(if (b.page.failed and completeAddress(b.page.url))
                "Chromium stopped. Press Ctrl+R to start a new session with the last address ready. Unsaved edits can’t be restored."
            else if (b.page.failed)
                "Check that Chromium is installed, then press Ctrl+R to retry. The Snap and Flatpak versions don't work here."
            else
                "Press Ctrl+R to start a new session.");
            b.find.as(gtk.Widget).setVisible(0);
            b.address.as(gtk.Widget).setVisible(1);
            b.address.as(gtk.Widget).setSensitive(0);
            b.agent.setActive(0);
        }
        if (running) {
            const start: *adw.StatusPage = @ptrCast(b.start);
            start.setDescription(if (b.page.link.len != 0) "Opening the link…" else start_hint);
        }
        // Keep Chromium sized and focusable, but don't let its white page bleed
        // through the start screen's edge at fractional display scales.
        b.view.setOpacity(if (blank) 0 else 1);
        b.view.as(gtk.Accessible).updateProperty(.label, if (dialog) @as([*:0]const u8, "File chooser") else b.title(), @as(c_int, -1));
        const description: [*:0]const u8 = if (dialog) "Press Escape to cancel." else "Web page. Press F6 for browser controls.";
        b.view.as(gtk.Accessible).updateProperty(.description, description, @as(c_int, -1));
        b.view.as(gtk.Accessible).updateState(.busy, @as(c_int, @intFromBool(loading)), @as(c_int, -1));
        b.start.setVisible(@intFromBool(blank));
        b.reload.as(gtk.Widget).setSensitive(@intFromBool(!running or !blank or loading));
        b.reload.setIconName(if (loading) "process-stop-symbolic" else "view-refresh-symbolic");
        const hint: [*:0]const u8 = if (!running) "Reopen browser (Ctrl+R)" else if (loading) "Stop loading" else "Reload (Ctrl+R)";
        b.reload.as(gtk.Widget).setTooltipText(hint);
        b.reload.as(gtk.Widget).as(gtk.Accessible).updateProperty(.label, hint, @as(c_int, -1));
        if (refocus) _ = b.reload.as(gtk.Widget).grabFocus();
        const field = b.address.as(gtk.Editable);
        const text = std.mem.span(field.getText());
        if ((!b.editing() or (!b.edited and text.len == 0 and !b.opening)) and !std.mem.eql(u8, text, b.shownAddress())) b.setAddress(b.shownAddress().ptr);
        b.syncExternal();
        if (switched) {
            b.root.setVisible(@intFromBool(!kitty));
            const term = b.term.widget();
            if (kitty) term.queueDraw();
            if (b.term.active_pane and term.getMapped() != 0) _ = (if (kitty) term else b.focusTarget()).grabFocus();
        }
        b.term.updateTitle();
    }
    fn hasFocus(b: *Browser) bool {
        if (!b.visible()) return false;
        const root = b.root.getRoot() orelse return false;
        const focus = root.getFocus() orelse return false;
        return focus.isAncestor(b.root) != 0;
    }
    fn editing(b: *Browser) bool {
        const root = b.root.getRoot() orelse return false;
        const f = root.getFocus() orelse return false;
        return f.isAncestor(b.address.as(gtk.Widget)) != 0;
    }
    fn findFocused(b: *Browser) bool {
        const root = b.root.getRoot() orelse return false;
        const f = root.getFocus() orelse return false;
        return f.isAncestor(b.find.as(gtk.Widget)) != 0;
    }
    pub fn focusTarget(b: *Browser) *gtk.Widget {
        if (b.page.stopped) return b.reload.as(gtk.Widget);
        if (b.page.inspecting or b.page.dialog) return b.view;
        if (b.find.as(gtk.Widget).getVisible() != 0) return b.find.as(gtk.Widget);
        return if (b.page.blank and b.page.link.len == 0) b.address.as(gtk.Widget) else b.view;
    }
    fn retry(b: *Browser) void {
        const info = b.term.server.blockInfo(b.term.block_id) orelse return;
        if (keptPage(info) != b.page.root) return;
        const fresh = Page.create(b.term.block_id, true) orelse return b.term.server.notifyMessage("Could not restart Chromium");
        const old = b.page;
        fresh.setViewport(old.viewport);
        _ = fresh.root.as(gobject.Object).refSink();
        old.owner = null;
        keepPage(info, fresh.root);
        b.page = fresh;
        b.opening = false;
        fresh.owner = b;
        b.view = fresh.root.getFirstChild().?;
        b.canvas.setChild(fresh.root);
        defer old.root.as(gobject.Object).unref();
        const start: *adw.StatusPage = @ptrCast(b.start);
        start.setTitle("Browser");
        start.setDescription(start_hint);
        b.address.as(gtk.Widget).setSensitive(1);
        b.sync();
        // Never silently replay a navigation or persist a private URL.
        if (old.failed and completeAddress(old.url)) b.address.as(gtk.Editable).setText(old.url.ptr);
        b.location();
    }
    fn setAddress(b: *Browser, text: [*:0]const u8) void {
        b.address.as(gtk.Editable).setText(text);
        b.edited = false;
    }
    /// The link that is on its way is shown before its page is there.
    fn shownAddress(b: *const Browser) [:0]const u8 {
        return if (b.page.link.len != 0) b.page.link else b.page.url;
    }
    fn canOpenExternal(b: *Browser) bool {
        return !b.page.stopped and !b.opening and !b.page.blank and !b.page.loading and
            std.mem.eql(u8, std.mem.span(b.address.as(gtk.Editable).getText()), b.page.url) and completeAddress(b.page.url);
    }
    fn syncExternal(b: *Browser) void {
        b.address.setIconSensitive(.secondary, @intFromBool(b.canOpenExternal()));
    }
    fn openChromium(b: *Browser) void {
        var buf: [4097]u8 = undefined;
        const url = if (b.editing() and b.edited)
            address(&buf, std.mem.span(b.address.as(gtk.Editable).getText())) orelse return b.term.server.notifyMessage("Enter a complete web address or search words")
        else if (b.canOpenExternal())
            b.page.url
        else
            return b.term.server.notifyMessage("Enter an address with Ctrl+L first");
        for ([_][:0]const u8{ "chromium", "chromium-browser" }) |program| {
            if (@import("../../util/proc.zig").start(&.{ program, url })) return;
        }
        b.term.server.notifyMessage("Could not start the system Chromium browser");
    }
    /// Whether a link may open in here: not where an agent works, as a new tab takes its access away.
    pub fn takesLinks(b: *const Browser) bool {
        return !b.retired and !b.page.stopped and b.page.native() and b.page.access == .private;
    }
    /// Goes to the link that this pane was opened for.
    pub fn takeLink(b: *Browser) void {
        const info = b.term.server.blockInfo(b.term.block_id) orelse return;
        const url = info.web_link orelse return;
        info.web_link = null;
        defer gpa.free(url);
        b.follow(url);
    }
    /// A link from another pane. The keyboard goes with it.
    pub fn openLink(b: *Browser, url: []const u8) void {
        if (b.term.on_focus) |f| f.f(f.ctx, b.term.block_id);
        if (std.mem.eql(u8, b.page.url, url)) _ = b.view.grabFocus() else b.follow(url);
    }
    fn follow(b: *Browser, url: []const u8) void {
        if (b.retired or !completeAddress(url)) return;
        b.page.visit(url);
        b.sync();
        if (b.term.active_pane and b.term.widget().getMapped() != 0) _ = b.view.grabFocus();
    }
    pub fn openUrl(b: *Browser, input: []const u8) void {
        if (b.retired) return;
        var buf: [4097]u8 = undefined;
        const url = address(&buf, input) orelse return b.term.server.notifyMessage("Enter a complete web address or search words");
        _ = b.view.grabFocus();
        b.page.send(.{ .op = "navigate", .url = url });
        b.setAddress(url.ptr);
    }
    fn findMatch(b: *Browser, backward_match: bool) void {
        b.page.send(.{ .op = "find", .text = std.mem.span(b.find.as(gtk.Editable).getText()), .backward = backward_match });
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
            _ = b.focusTarget().grabFocus();
        }
    }
    pub fn zoom(b: *Browser, step: f64) void {
        const direction: i8 = if (step > 0) 1 else if (step < 0) -1 else 0;
        b.page.send(.{ .op = "zoom", .step = direction });
    }
    fn devtoolsClicked(_: *gtk.Button, b: *Browser) callconv(.c) void {
        if (!b.retired) b.toggleInspector();
    }
    fn toggleInspector(b: *Browser) void {
        if (!b.page.kitty) _ = b.view.grabFocus();
        b.page.toggle(.inspector);
    }
    // Tab belongs to the website. F6 leaves it without sending a key to Chromium.
    fn cycleFocus(b: *Browser, reverse: bool) void {
        const focus = (b.root.getRoot() orelse return).getFocus();
        const address_bar = if (b.find.as(gtk.Widget).getVisible() != 0) b.find else b.address;
        const regions = [_]*gtk.Widget{ b.view, address_bar.as(gtk.Widget), b.viewport.menu.as(gtk.Widget), b.devtools.as(gtk.Widget), b.transfer.as(gtk.Widget), b.dock };
        var at: usize = 0;
        if (focus) |f| {
            for (regions, 0..) |region, i| if (f == region or f.isAncestor(region) != 0) {
                at = i;
                break;
            };
        }
        for (0..regions.len) |_| {
            at = (at + (if (reverse) regions.len - 1 else @as(usize, 1))) % regions.len;
            const region = regions[at];
            if (region.getMapped() == 0 or region.isSensitive() == 0) continue;
            if (region == b.view and b.start.getVisible() != 0) continue;
            if (region == b.dock) {
                b.agent.setActive(0);
                if (b.agent.as(gtk.Widget).grabFocus() != 0) return;
            } else if (region == b.transfer.as(gtk.Widget)) {
                if (b.save.as(gtk.Widget).grabFocus() != 0 or b.discard.as(gtk.Widget).grabFocus() != 0) return;
            } else if (region.grabFocus() != 0) return;
        }
    }
    pub fn key(b: *Browser, keyval: c_uint, keycode: c_uint, mods: u4) bool {
        if (b.retired or b.term.copy_mode != null or b.viewport.menu.getActive() != 0) return false;
        // Chromium also closes on the physical W key in non-Latin layouts.
        // Match its Linux fallback (evdev KEY_W + the XKB offset) before forwarding.
        const physical_w = keycode == 17 + 8 and gdk.keyvalToUnicode(keyval) > 0x7f;
        const k = if (physical_w) 'w' else gdk.keyvalToLower(keyval);
        const ctrl_shift = keys.ctrl | keys.shift;
        const cut = (mods == keys.ctrl and k == 'x') or (mods == keys.shift and (k == gdk.KEY_Delete or k == gdk.KEY_KP_Delete));
        // Let the local file chooser handle its own navigation and Escape.
        if (b.page.dialog and !b.page.stopped) return cut;
        if ((mods == ctrl_shift and k == 'u') or (b.page.kitty and mods == keys.ctrl and k == 'q')) {
            b.page.toggle(.kitty);
            return true;
        }
        if ((k == gdk.KEY_F12 and mods == 0) or (mods == ctrl_shift and (k == 'i' or k == 'j'))) {
            if (!b.page.stopped) b.toggleInspector();
            return true;
        }
        if (!b.visible()) return false;
        if (k == gdk.KEY_F6 and (mods == 0 or mods == keys.shift)) {
            b.cycleFocus(mods == keys.shift);
            return true;
        }
        if (k == gdk.KEY_F12) return true;
        if (k == gdk.KEY_F11) {
            b.term.server.notifyMessage("Full screen isn't available here. The page already fills the pane.");
            return true;
        }
        if ((mods == keys.ctrl or mods == ctrl_shift) and k == 'n') {
            b.term.server.notifyMessage("New browser windows aren't available here. Press Ctrl+T for a new tab.");
            return true;
        }
        if (b.page.stopped) {
            if (mods == keys.ctrl and k == 'r') b.retry() else return false;
            return true;
        }
        // The asynchronous clipboard bridge can be cancelled after Chromium
        // deletes a selection. Don't send a destructive cut it cannot commit.
        if (!b.editing() and !b.findFocused() and cut) {
            b.term.server.notifyMessage("Cut is unavailable here. Copy the text before deleting it.");
            return true;
        }
        if (mods == 0 and k == gdk.KEY_Escape and b.agent.getActive() != 0) {
            b.agent.setActive(0);
            _ = b.agent.as(gtk.Widget).grabFocus();
            return true;
        }
        if ((mods == keys.ctrl or mods == ctrl_shift) and (k == gdk.KEY_Tab or k == gdk.KEY_ISO_Left_Tab)) {
            b.cycle(mods == ctrl_shift or k == gdk.KEY_ISO_Left_Tab);
            return true;
        }
        if (mods == ctrl_shift) switch (k) {
            gdk.KEY_Return, gdk.KEY_KP_Enter => b.openChromium(),
            '+' => b.zoom(1),
            'w' => closeTab(b),
            'c' => b.term.server.notifyMessage("Press Ctrl+C to copy, or F12 for Developer Tools."),
            't' => b.term.server.notifyMessage("Closed tabs can't be reopened here."),
            else => return false,
        } else if (mods == keys.ctrl) switch (k) {
            't' => newTab(b),
            'w', gdk.KEY_F4 => closeTab(b),
            gdk.KEY_Page_Up, gdk.KEY_Page_Down => b.cycle(k == gdk.KEY_Page_Up),
            '1'...'9' => {
                const tabs = b.page.tabs.items;
                const index = if (k == '9') tabs.len -| 1 else k - '1';
                if (index < tabs.len) b.page.send(.{ .op = "selectTab", .id = tabs[index] });
            },
            'l', 'k' => b.location(),
            'r' => b.page.send(.{ .op = "reload" }),
            'f' => b.searching(true),
            '0', gdk.KEY_KP_0 => b.zoom(0),
            '=', '+', gdk.KEY_KP_Add => b.zoom(1),
            '-', gdk.KEY_KP_Subtract => b.zoom(-1),
            else => return false,
        } else if (mods == keys.alt and k == gdk.KEY_Left) {
            backward(b.back, b);
        } else if (mods == keys.alt and k == gdk.KEY_Right) {
            forward(b.next, b);
        } else if (mods == keys.alt and k == 'd') {
            b.location();
        } else if (mods == 0 and k == gdk.KEY_F5) {
            b.page.send(.{ .op = "reload" });
        } else if (mods == keys.shift and (k == gdk.KEY_Return or k == gdk.KEY_KP_Enter) and b.find.as(gtk.Widget).getVisible() != 0) {
            b.findMatch(true);
        } else if (mods == 0 and k == gdk.KEY_Escape and (b.editing() or b.find.as(gtk.Widget).getVisible() != 0)) {
            b.searching(false);
            b.setAddress(b.page.url.ptr);
        } else if (mods == 0 and k == gdk.KEY_Escape and b.page.loading) {
            b.page.send(.{ .op = "stop" });
        } else return false;
        return true;
    }
};

fn completeAddress(url: []const u8) bool {
    return webLink(url) and !std.mem.endsWith(u8, url, "/…");
}

fn searchAddress(buf: *[4097]u8, words: []const u8) ?[:0]const u8 {
    const glib = @import("glib");
    const query = std.mem.trim(u8, words, " ");
    if (query.len == 0) return null;
    const z = std.fmt.bufPrintSentinel(buf, "{s}", .{query}, 0) catch return null;
    const escaped = glib.Uri.escapeString(z.ptr, null, 0);
    defer glib.free(escaped);
    return std.fmt.bufPrintSentinel(buf, "https://duckduckgo.com/?q={s}", .{escaped}, 0) catch null;
}

/// Hosts on this computer or a private network, which rarely have a certificate.
fn localHost(host: []const u8) bool {
    if (std.mem.indexOfScalar(u8, host, '.') == null) return true;
    for ([_][]const u8{ ".localhost", ".local" }) |suffix| if (std.ascii.endsWithIgnoreCase(host, suffix)) return true;
    var ip: [4]u8 = undefined;
    var parts = std.mem.splitScalar(u8, host, '.');
    for (&ip) |*part| part.* = std.fmt.parseInt(u8, parts.next() orelse return false, 10) catch return false;
    if (parts.next() != null) return false;
    return switch (ip[0]) {
        0, 10, 127 => true,
        169 => ip[1] == 254,
        172 => ip[1] >= 16 and ip[1] <= 31,
        192 => ip[1] == 168,
        else => false,
    };
}

fn address(buf: *[4097]u8, input: []const u8) ?[:0]const u8 {
    if (input.len > 4096) return null;
    const s = std.mem.trim(u8, input, " \t\r\n");
    if (s.len == 0) return null;
    if (s[0] == '?') return searchAddress(buf, s[1..]);
    const complete = std.mem.indexOf(u8, s, "://") != null;
    const host = s[0 .. std.mem.indexOfAny(u8, s, ":/?#") orelse s.len];
    // Several words, or one that names neither a site nor a port or path.
    const words = std.mem.indexOfAny(u8, s, " \t") != null or
        (std.mem.indexOfAny(u8, s, ":/") == null and std.mem.indexOfScalar(u8, host, '.') == null and !std.ascii.eqlIgnoreCase(host, "localhost"));
    if (!complete and words) return searchAddress(buf, s);
    const local = if (s[0] == '[') std.mem.startsWith(u8, s, "[::1]") else localHost(host);
    const prefix: []const u8 = if (complete) "" else if (local) "http://" else "https://";
    const url = std.fmt.bufPrintSentinel(buf, "{s}{s}", .{ prefix, s }, 0) catch return null;
    return if (completeAddress(url)) url else null;
}

test "browser accepts web addresses and local development ports, never executable schemes" {
    var buf: [4097]u8 = undefined;
    var long: [4097]u8 = @splat('a');
    @memcpy(long[0..20], "https://example.org/");
    try std.testing.expect(address(&buf, &long) == null);
    try std.testing.expectEqualStrings("http://localhost:8080/demo", address(&buf, "localhost:8080/demo").?);
    try std.testing.expectEqualStrings("https://example.com", address(&buf, "example.com").?);
    try std.testing.expectEqualStrings("https://duckduckgo.com/?q=red%20%26%20blue", address(&buf, "?red & blue").?);
    for ([_][2][]const u8{
        .{ "rust lifetimes", "https://duckduckgo.com/?q=rust%20lifetimes" },
        .{ "zig", "https://duckduckgo.com/?q=zig" },
        .{ "localhost", "http://localhost" },
        .{ "devbox:3000", "http://devbox:3000" },
        .{ "192.168.1.20:5173", "http://192.168.1.20:5173" },
        .{ "0.0.0.0:8000/x", "http://0.0.0.0:8000/x" },
        .{ "172.31.0.2:80", "http://172.31.0.2:80" },
        .{ "172.32.0.2:80", "https://172.32.0.2:80" },
        .{ "printer.local", "http://printer.local" },
        .{ "[::1]:3000", "http://[::1]:3000" },
        .{ "8.8.8.8", "https://8.8.8.8" },
    }) |case| try std.testing.expectEqualStrings(case[1], address(&buf, case[0]).?);
    for ([_][]const u8{ "file:///etc/passwd", "javascript:alert(1)", "https://user:pass@example.org", "https://example.org/…", "https://example.org:", "", "data:text/plain,x" }) |s| try std.testing.expect(address(&buf, s) == null);
}

const BlockInfo = @import("../../rex/server.zig").BlockInfo;

/// The page lives with the Rex block, not with a pane's card, which comes and goes.
pub fn keptPage(info: *const BlockInfo) ?*gtk.Widget {
    const kept = info.kept orelse return null;
    return if (kept.release == &releasePage) @ptrCast(@alignCast(kept.ptr)) else null;
}

fn keepPage(info: *BlockInfo, root: *gtk.Widget) void {
    info.kept = .{ .ptr = root, .release = &releasePage, .with_view = true, .opened = &linkCame };
}

fn releasePage(ptr: *anyopaque, _: bool) void {
    const root: *gtk.Widget = @ptrCast(@alignCast(ptr));
    root.as(gobject.Object).unref();
}

/// The link that the pane was opened for came after its page was there.
fn linkCame(ptr: *anyopaque) void {
    if (Page.fromWidget(@ptrCast(@alignCast(ptr))).owner) |b| b.takeLink();
}
