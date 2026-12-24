//! The small client actions that don't need space in the window's action router.
const std = @import("std");
const gtk = @import("gtk");
const adw = @import("adw");
const App = @import("app.zig").App;
const Host = @import("app.zig").Host;
const settings = @import("../settings/settings.zig");
const filterdialog = @import("../ui/filterdialog.zig");
const paths = @import("../terminal/paths.zig");
const gpa = std.heap.c_allocator;

pub fn perform(a: *App, action: []const u8) bool {
    const eql = std.mem.eql;
    if (eql(u8, action, "client.quick_look")) {
        quickLook(a);
    } else if (eql(u8, action, "session.refresh")) {
        (a.server orelse return false).refreshSessions();
    } else if (eql(u8, action, "client.host.switch")) {
        switchHost(a);
    } else if (eql(u8, action, "client.host.remove")) {
        removeHost(a);
    } else if (eql(u8, action, "client.tab.mute")) {
        const h = a.current orelse return false;
        const w = a.shownTab() orelse return false;
        if (h.muted_tabs.fetchRemove(w.window_id)) |old| {
            gpa.free(old.key);
            a.toast("Tab unmuted");
        } else {
            const id = gpa.dupe(u8, w.window_id) catch return false;
            h.muted_tabs.put(gpa, id, {}) catch {
                gpa.free(id);
                return false;
            };
            a.toast("Tab muted");
        }
        a.updateBadge();
    } else return false;
    return true;
}

pub fn muted(h: *Host, block: []const u8) bool {
    var views = h.server.views.valueIterator();
    while (views.next()) |v| if (v.*.windowOf(block)) |w| return h.muted_tabs.contains(w.id);
    return false;
}

test "muting one tab only silences blocks placed in that tab" {
    const t = std.testing.allocator;
    const parsed = try std.json.parseFromSlice(std.json.Value, t,
        \\{"session_id":"s","windows":[{"window_id":"w1","layers":[{"layer_id":"l1","blocks":[{"block_id":"b1"}]}]},{"window_id":"w2","layers":[{"layer_id":"l2","blocks":[{"block_id":"b2"}]}]}]}
    , .{});
    defer parsed.deinit();
    const v = (try @import("../rex/view.zig").parse(parsed.value)).?;
    defer v.destroy();
    var server: @import("../rex/server.zig").Server = .{ .url = &.{}, .client_label = &.{} };
    defer server.views.deinit(t);
    try server.views.put(t, "s", v);
    var host: Host = .{ .app = undefined, .label = &.{}, .server = &server, .workspace = undefined, .page = undefined, .shot = undefined };
    defer host.muted_tabs.deinit(t);
    try host.muted_tabs.put(t, "w1", {});
    try std.testing.expect(muted(&host, "b1"));
    try std.testing.expect(!muted(&host, "b2"));
    try std.testing.expect(!muted(&host, "closed"));
}

const HostChoice = @import("app.zig").HostRef;

const Picker = struct {
    app: *App,
    parts: filterdialog.Parts,
    of: enum { hosts, sessions, tabs, links },
    /// The pane being moved, or whose links these are. For a pane being moved, its session too.
    block: ?[]u8 = null,
    session: ?[]u8 = null,
    items: std.ArrayList(Item) = .empty,

    const Item = struct {
        row: *gtk.ListBoxRow,
        haystack: []u8,
        host: ?HostChoice,
        /// The link, or the id of the session or tab.
        url: ?[:0]u8,
        cell: [2]u16,
    };

    fn create(a: *App, of: @FieldType(Picker, "of"), title: [:0]const u8, placeholder: [:0]const u8) ?*Picker {
        const p = gpa.create(Picker) catch return null;
        p.* = .{ .app = a, .of = of, .parts = filterdialog.build(title, placeholder, 560, 460, "goto") };
        filterdialog.onQuery(p.parts.entry, *Picker, &changed, p);
        _ = gtk.SearchEntry.signals.activate.connect(p.parts.entry, *Picker, &enter, p, .{});
        _ = gtk.SearchEntry.signals.stop_search.connect(p.parts.entry, *Picker, &stop, p, .{});
        _ = gtk.ListBox.signals.row_activated.connect(p.parts.list, *Picker, &activated, p, .{});
        _ = adw.Dialog.signals.closed.connect(p.parts.dialog, *Picker, &closed, p, .{});
        return p;
    }

    fn add(p: *Picker, title: []const u8, detail: []const u8, kind: [:0]const u8, host: ?HostChoice, url: ?[:0]const u8, cell: [2]u16) void {
        const hay = filterdialog.searchText(gpa, &.{ title, detail, kind }) catch return;
        const target = if (url) |u| gpa.dupeSentinel(u8, u, 0) catch {
            gpa.free(hay);
            return;
        } else null;
        p.items.ensureUnusedCapacity(gpa, 1) catch {
            gpa.free(hay);
            if (target) |u| gpa.free(u);
            return;
        };
        // Go to Anything's row, including its spacing, ellipsis, detail and kind chip.
        const line = gtk.Box.new(.horizontal, 10);
        const text = gtk.Box.new(.vertical, 1);
        text.as(gtk.Widget).setHexpand(1);
        const tz = gpa.dupeSentinel(u8, title, 0) catch {
            gpa.free(hay);
            if (target) |u| gpa.free(u);
            return;
        };
        defer gpa.free(tz);
        const dz = gpa.dupeSentinel(u8, detail, 0) catch {
            gpa.free(hay);
            if (target) |u| gpa.free(u);
            return;
        };
        defer gpa.free(dz);
        const name = gtk.Label.new(tz.ptr);
        name.setXalign(0);
        name.setEllipsize(.end);
        text.append(name.as(gtk.Widget));
        const sub = gtk.Label.new(dz.ptr);
        sub.setXalign(0);
        sub.setEllipsize(.end);
        sub.as(gtk.Widget).addCssClass("goto-detail");
        text.append(sub.as(gtk.Widget));
        line.append(text.as(gtk.Widget));
        const chip = gtk.Label.new(kind.ptr);
        chip.as(gtk.Widget).addCssClass("goto-kind");
        chip.as(gtk.Widget).setValign(.center);
        line.append(chip.as(gtk.Widget));
        const row = gtk.ListBoxRow.new();
        row.as(gtk.Widget).addCssClass("goto-row");
        row.setChild(line.as(gtk.Widget));
        p.parts.list.append(row.as(gtk.Widget));
        p.items.appendAssumeCapacity(.{ .row = row, .haystack = hay, .host = host, .url = target, .cell = cell });
    }

    fn present(p: *Picker) void {
        p.filter();
        p.parts.dialog.present(p.app.window.as(gtk.Widget));
        _ = p.parts.entry.as(gtk.Widget).grabFocus();
    }

    fn filter(p: *Picker) void {
        filterdialog.filter(p.parts.list, p.items.items, filterdialog.query(p.parts.entry));
    }

    fn pick(p: *Picker, row: *gtk.ListBoxRow) void {
        for (p.items.items) |it| if (it.row == row) {
            if (it.host) |choice| if (p.app.liveHost(choice)) |h| p.open(h, it);
            _ = p.parts.dialog.close();
            return;
        };
    }

    fn open(p: *Picker, h: *Host, it: Item) void {
        switch (p.of) {
            .hosts => {
                p.app.selectHost(h);
                p.app.rebuildSidebar();
            },
            .sessions => p.app.openSession(h, it.url.?),
            .tabs => {
                const v = h.server.sessionView(p.session.?) orelse return;
                const w = v.window(it.url.?) orelse return;
                _ = p.app.moveBlockToTab(h.server, p.session.?, p.block.?, w);
            },
            .links => if (h.workspace.paneOf(p.block.?)) |pane| pane.term.previewLink(it.url.?, it.cell),
        }
    }

    fn changed(_: *gtk.SearchEntry, p: *Picker) callconv(.c) void {
        p.filter();
    }
    fn enter(_: *gtk.SearchEntry, p: *Picker) callconv(.c) void {
        if (p.parts.list.getSelectedRow()) |r| p.pick(r);
    }
    fn activated(_: *gtk.ListBox, row: *gtk.ListBoxRow, p: *Picker) callconv(.c) void {
        p.pick(row);
    }
    fn stop(_: *gtk.SearchEntry, p: *Picker) callconv(.c) void {
        _ = p.parts.dialog.close();
    }
    fn closed(_: *adw.Dialog, p: *Picker) callconv(.c) void {
        for (p.items.items) |it| {
            gpa.free(it.haystack);
            if (it.url) |u| gpa.free(u);
        }
        p.items.deinit(gpa);
        if (p.block) |b| gpa.free(b);
        if (p.session) |s| gpa.free(s);
        gpa.destroy(p);
    }
};

fn switchHost(a: *App) void {
    const p = Picker.create(a, .hosts, "Switch Host", "Find a host") orelse return;
    for (a.hosts.items) |h| p.add(h.label, h.server.url, "Host", App.refHost(h), null, .{ 0, 0 });
    p.present();
}

/// Every host's sessions, each opened on the host it is on.
pub fn switchSession(a: *App) void {
    const p = Picker.create(a, .sessions, "Switch Session", "Find a session") orelse return;
    for (a.hosts.items) |h| for (h.server.sessions.items) |session| {
        const id = gpa.dupeSentinel(u8, session.id, 0) catch continue;
        defer gpa.free(id);
        p.add(if (session.label.len > 0) session.label else session.id, h.label, "Session", App.refHost(h), id, .{ 0, 0 });
    };
    p.present();
}

/// Asks which tab the focused pane moves to. The answer moves that pane to that tab, whatever
/// has the keyboard by then and whichever tabs have come or gone.
pub fn pickTab(a: *App) bool {
    const t = a.target() orelse return false;
    const h = a.current orelse return false;
    const v = t[0].sessionView(t[1]) orelse return false;
    const own = v.windowOf(t[2]);
    if (v.windows.len < 2) {
        a.toast("This session has no other tab");
        return true;
    }
    const p = Picker.create(a, .tabs, "Move Pane to Tab", "Find a tab") orelse return false;
    p.block = gpa.dupe(u8, t[2]) catch null;
    p.session = gpa.dupe(u8, t[1]) catch null;
    if (p.block != null and p.session != null) for (v.windows, 1..) |*w, n| {
        if (w == own) continue;
        const id = gpa.dupeSentinel(u8, w.id, 0) catch continue;
        defer gpa.free(id);
        var buf: [256]u8 = undefined;
        var place: [32]u8 = undefined;
        p.add(App.rowTitle(h, &buf, w, v), std.fmt.bufPrint(&place, "Tab {d}", .{n}) catch "", "Tab", App.refHost(h), id, .{ 0, 0 });
    };
    p.present();
    return true;
}

fn removeHost(a: *App) void {
    const h = a.current orelse return;
    const Ctx = struct {
        app: *App,
        host: HostChoice,
        fn answered(_: *adw.AlertDialog, response: [*:0]const u8, c: *@This()) callconv(.c) void {
            defer gpa.destroy(c);
            if (!std.mem.eql(u8, std.mem.span(response), "remove")) return;
            const host = c.app.liveHost(c.host) orelse return;
            for (settings.current.hosts.items, 0..) |saved, n| if (std.mem.eql(u8, saved.url, host.server.url)) {
                settings.removeHost(n);
                break;
            };
            c.app.removeHost(host);
        }
    };
    const c = gpa.create(Ctx) catch return;
    c.* = .{ .app = a, .host = App.refHost(h) };
    var buf: [512]u8 = undefined;
    const title = std.fmt.bufPrintSentinel(&buf, "Remove {s}?", .{h.label}, 0) catch "Remove host?";
    const d = adw.AlertDialog.new(title.ptr, "Disconnect and forget this host in Renux. Its sessions keep running on the server.");
    d.addResponse("cancel", "Cancel");
    d.addResponse("remove", "Remove Host");
    d.setResponseAppearance("remove", .destructive);
    d.setDefaultResponse("cancel");
    d.setCloseResponse("cancel");
    _ = adw.AlertDialog.signals.response.connect(d, *Ctx, &Ctx.answered, c, .{});
    d.as(adw.Dialog).present(a.window.as(gtk.Widget));
}

fn quickLook(a: *App) void {
    const h = a.current orelse return;
    const tv = h.workspace.focusedView() orelse return;
    const targets = tv.screenLinks() catch return;
    defer {
        for (targets) |t| gpa.free(t.url);
        gpa.free(targets);
    }
    if (targets.len == 0) return a.toast("No file paths or web links on this pane's screen");
    const block = gpa.dupe(u8, tv.block_id) catch return;
    const p = Picker.create(a, .links, "Quick Look", "Files and links on this screen") orelse {
        gpa.free(block);
        return;
    };
    p.block = block;
    for (targets) |t| {
        const file = std.mem.startsWith(u8, t.url, paths.prefix);
        const path = if (file) t.url[paths.prefix.len..] else t.url;
        const title = if (file) std.fs.path.basename(path) else path;
        p.add(title, if (file) path else "Open in your browser", if (file) "File" else "Link", App.refHost(h), t.url, t.cell);
    }
    p.present();
}
