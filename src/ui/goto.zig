//! Go to Anything, like Rex's: one search over every session, tab, pane and recent folder on
//! every host. Also the folder browser behind Go to Directory and Insert Path.
const std = @import("std");
const gtk = @import("gtk");
const adw = @import("adw");
const gobject = @import("gobject");
const glib = @import("glib");
const app_mod = @import("../app/app.zig");
const settings = @import("../settings/settings.zig");
const programs = @import("../icons/programs.zig");
const Server = @import("../rex/server.zig").Server;
const filterdialog = @import("filterdialog.zig");

const gpa = std.heap.c_allocator;
const App = app_mod.App;
const Host = app_mod.Host;

const Kind = enum { session, tab, pane, folder, detached };

const Item = struct {
    kind: Kind,
    /// The host it is on; a recent folder belongs to none.
    host: ?*Host,
    session_id: []u8,
    window_id: []u8,
    block_id: []u8,
    /// What the search matches against.
    haystack: []u8,
    /// A recent folder's path, as typed into the shell.
    path: []u8,
    row: *gtk.ListBoxRow = undefined,
};

/// The open Go to Anything dialog; there is only ever one.
var current: ?*Anything = null;
/// Counts the dialogs opened, so a late answer finds the one that asked and no other.
var opened: usize = 0;

/// The folder browsers that are open, so one whose server goes away can close.
var browsers: std.ArrayList(*Browser) = .empty;

/// A host is about to be removed: nothing open here may reach for it or its server again.
pub fn hostRemoved(server: *Server) void {
    if (current) |g| _ = g.dialog.close();
    // From the end, since a browser may leave the list as soon as it is closed.
    var i = browsers.items.len;
    while (i > 0) {
        i -= 1;
        const b = browsers.items[i];
        if (b.server != server) continue;
        b.gone = true;
        _ = b.dialog.close();
    }
}

const Anything = struct {
    app: *App,
    dialog: *adw.Dialog,
    entry: *gtk.SearchEntry,
    list: *gtk.ListBox,
    serial: usize,
    items: std.ArrayList(Item) = .empty,

    fn deinit(g: *Anything) void {
        for (g.items.items) |it| {
            gpa.free(it.session_id);
            gpa.free(it.window_id);
            gpa.free(it.block_id);
            gpa.free(it.haystack);
            gpa.free(it.path);
        }
        g.items.deinit(gpa);
        gpa.destroy(g);
    }

    fn add(g: *Anything, kind: Kind, h: ?*Host, sid: []const u8, wid: []const u8, bid: []const u8, title: []const u8, detail: []const u8) void {
        const hay = filterdialog.searchText(gpa, &.{ title, detail, @tagName(kind) }) catch return;
        const line = gtk.Box.new(.horizontal, 10);
        const text = gtk.Box.new(.vertical, 1);
        text.as(gtk.Widget).setHexpand(1);
        const tz = gpa.dupeSentinel(u8, title, 0) catch return;
        defer gpa.free(tz);
        const t = gtk.Label.new(tz.ptr);
        t.setXalign(0);
        t.setEllipsize(.end);
        text.append(t.as(gtk.Widget));
        if (detail.len > 0) {
            const dz = gpa.dupeSentinel(u8, detail, 0) catch return;
            defer gpa.free(dz);
            const d = gtk.Label.new(dz.ptr);
            d.setXalign(0);
            d.setEllipsize(.end);
            d.as(gtk.Widget).addCssClass("goto-detail");
            text.append(d.as(gtk.Widget));
        }
        line.append(text.as(gtk.Widget));
        const chip = gtk.Label.new(switch (kind) {
            .session => "Session",
            .tab => "Tab",
            .pane => "Pane",
            .folder => "Folder",
            .detached => "Detached",
        });
        chip.as(gtk.Widget).addCssClass("goto-kind");
        chip.as(gtk.Widget).setValign(.center);
        line.append(chip.as(gtk.Widget));
        const row = gtk.ListBoxRow.new();
        row.as(gtk.Widget).addCssClass("goto-row");
        row.setChild(line.as(gtk.Widget));
        g.list.append(row.as(gtk.Widget));
        g.items.append(gpa, .{
            .kind = kind,
            .host = h,
            .session_id = gpa.dupe(u8, sid) catch return,
            .window_id = gpa.dupe(u8, wid) catch return,
            .block_id = gpa.dupe(u8, bid) catch return,
            .haystack = hay,
            .path = gpa.dupe(u8, if (kind == .folder) title else "") catch return,
            .row = row,
        }) catch return;
    }

    fn refilter(g: *Anything) void {
        filterdialog.filter(g.list, g.items.items, filterdialog.query(g.entry));
    }

    fn pick(g: *Anything, row: *gtk.ListBoxRow) void {
        const it = for (g.items.items) |*i| {
            if (i.row == row) break i;
        } else return;
        const a = g.app;
        if (it.kind == .folder) {
            a.changeDirectory(it.path);
        } else if (it.host) |h| {
            // The host may have been removed since the list was made.
            if (std.mem.indexOfScalar(*Host, a.hosts.items, h) != null) switch (it.kind) {
                .session => a.openSession(h, it.session_id),
                .tab => a.openWindow(h, it.session_id, it.window_id),
                .pane => a.jumpTo(h, it.session_id, it.window_id, it.block_id),
                .detached => a.placeDetached(h, it.session_id, it.block_id),
                .folder => {},
            };
        }
        _ = g.dialog.close();
    }
};

/// Opens Go to Anything over every host's sessions, tabs and panes, and recent folders.
pub fn openAnything(a: *App) void {
    if (current) |g| _ = g.dialog.close();
    const g = gpa.create(Anything) catch return;
    const parts = filterdialog.build("Go to Anything", "Sessions, tabs, panes and folders", 560, 460, "goto");
    const dialog = parts.dialog;
    const entry = parts.entry;
    const list = parts.list;
    opened += 1;
    g.* = .{ .app = a, .dialog = dialog, .entry = entry, .list = list, .serial = opened };
    current = g;

    var tbuf: [256]u8 = undefined;
    var wbuf: [256]u8 = undefined;
    var dbuf: [256]u8 = undefined;
    for (a.hosts.items) |h| {
        const s = h.server;
        for (s.sessions.items) |session| {
            const label = if (session.label.len > 0) session.label else session.id;
            g.add(.session, h, session.id, "", "", label, h.label);
            const v = s.sessionView(session.id) orelse continue;
            for (v.windows) |*w| {
                const wt = app_mod.windowLabel(h, &wbuf, w, v);
                g.add(.tab, h, session.id, w.id, "", wt, label);
                for (w.layers) |l| for (l.blocks) |b| {
                    const info = s.blockInfo(b.id);
                    // The app that reported, such as claude, says more than the shell it runs in.
                    const prog = if (info) |i| ((if (i.has_status) i.status_app else null) orelse i.program) else null;
                    const title = programs.displayTitle(&tbuf, prog, if (info) |i| i.folder else null);
                    const detail = std.fmt.bufPrint(&dbuf, "{s} · {s}", .{ label, wt }) catch label;
                    g.add(.pane, h, session.id, w.id, b.id, title, detail);
                };
            }
        }
    }
    // Panes running outside any window arrive from each session a moment later.
    for (a.hosts.items) |h| for (h.server.sessions.items) |session| {
        h.server.listDetached(session.id, @ptrFromInt(g.serial), gotDetached);
    };
    if (settings.current.recent_paths_shown) for (settings.current.recent_paths.items) |p| {
        // Older versions could save an empty one.
        if (p.len > 0) g.add(.folder, null, "", "", "", p, "Change to this folder in the focused pane");
    };
    const Handlers = struct {
        fn changed(_: *gtk.SearchEntry, gg: *Anything) callconv(.c) void {
            gg.refilter();
        }
        fn activate(_: *gtk.SearchEntry, gg: *Anything) callconv(.c) void {
            if (gg.list.getSelectedRow()) |r| gg.pick(r);
        }
        fn rowActivated(_: *gtk.ListBox, row: *gtk.ListBoxRow, gg: *Anything) callconv(.c) void {
            gg.pick(row);
        }
        fn closed(_: *adw.Dialog, gg: *Anything) callconv(.c) void {
            if (current == gg) current = null;
            gg.deinit();
        }
    };
    filterdialog.onQuery(entry, *Anything, &Handlers.changed, g);
    _ = gtk.SearchEntry.signals.activate.connect(entry, *Anything, &Handlers.activate, g, .{});
    _ = gtk.ListBox.signals.row_activated.connect(list, *Anything, &Handlers.rowActivated, g, .{});
    _ = adw.Dialog.signals.closed.connect(dialog, *Anything, &Handlers.closed, g, .{});
    g.refilter();
    dialog.present(a.window.as(gtk.Widget));
    _ = entry.as(gtk.Widget).grabFocus();
}

fn gotDetached(ctx: *anyopaque, session_id: []const u8, ids: []const []const u8, labels: []const []const u8) void {
    // The dialog may have closed, or another opened, while the answer was on its way.
    const g = current orelse return;
    if (g.serial != @intFromPtr(ctx)) return;
    var found: ?*Host = null;
    for (g.app.hosts.items) |x| for (x.server.sessions.items) |session| if (std.mem.eql(u8, session.id, session_id)) {
        found = x;
    };
    const h = found orelse return;
    var label: []const u8 = session_id;
    for (h.server.sessions.items) |session| if (std.mem.eql(u8, session.id, session_id) and session.label.len > 0) {
        label = session.label;
    };
    for (ids, labels) |id, l| g.add(.detached, h, session_id, "", id, l, label);
    g.refilter();
}

// The folder browser.

pub const BrowseMode = enum { cd, insert };

const Browser = struct {
    const Entry = struct { name: []u8, haystack: []u8, file: bool, row: *gtk.ListBoxRow };

    app: *App,
    mode: BrowseMode,
    server: *Server,
    session_id: []u8,
    block_id: []u8,
    dialog: *adw.Dialog,
    path_label: *gtk.Label,
    /// Says why a folder can't be shown, or that not all of it is; hidden otherwise.
    note: *gtk.Label,
    /// Takes the folder shown.
    here: *gtk.Button,
    entry: *gtk.SearchEntry,
    list: *gtk.ListBox,
    path: std.ArrayList(u8) = .empty,
    /// The rows of the list, in its order.
    entries: std.ArrayList(Entry) = .empty,
    /// `path` is a folder Rex could read, so it can be taken.
    readable: bool = false,
    /// Rex left out some of what is in the folder, so it is also asked for what is typed.
    truncated: bool = false,
    closed: bool = false,
    /// The server went away; the dialog is closing and must not use it again.
    gone: bool = false,
    /// Listings still on their way; the browser is freed once it's closed and none are left.
    waiting: u32 = 0,

    fn freeEntries(b: *Browser) void {
        for (b.entries.items) |e| {
            gpa.free(e.name);
            gpa.free(e.haystack);
        }
        b.entries.clearRetainingCapacity();
    }

    fn deinit(b: *Browser) void {
        b.freeEntries();
        b.entries.deinit(gpa);
        b.path.deinit(gpa);
        gpa.free(b.session_id);
        gpa.free(b.block_id);
        gpa.destroy(b);
    }

    fn go(b: *Browser, path: []const u8) void {
        if (b.gone) return;
        b.waiting += 1;
        b.server.listDir(b.session_id, b.block_id, path, b.mode == .insert, .{ .ctx = b, .done = listed });
    }

    /// Asks a folder too big to come whole for the names that start with what is typed.
    fn search(b: *Browser) void {
        const q = filterdialog.query(b.entry);
        if (b.gone or !b.truncated or q.len == 0) return;
        b.waiting += 1;
        b.server.findInDir(b.session_id, b.block_id, b.path.items, q, b.mode == .insert, .{ .ctx = b, .done = found });
    }

    /// Counts a listing as arrived. False when the browser is closed, and may be freed.
    fn arrived(b: *Browser) bool {
        b.waiting -|= 1;
        if (!b.closed) return true;
        if (b.waiting == 0) b.deinit();
        return false;
    }

    fn listed(ctx: *anyopaque, path: []const u8, names: []const []const u8, files: []const bool, status: Server.DirStatus, truncated: bool) void {
        const b: *Browser = @ptrCast(@alignCast(ctx));
        if (!b.arrived()) return;
        // With no answer, the folder shown before stays.
        if (status == .failed or path.len == 0) return b.say(noteFor(.failed, false));
        const pz = gpa.dupeSentinel(u8, path, 0) catch return;
        defer gpa.free(pz);
        b.path.ensureTotalCapacity(gpa, path.len) catch return;
        b.path.clearRetainingCapacity();
        b.path.appendSliceAssumeCapacity(path);
        b.path_label.setText(pz.ptr);
        b.readable = status == .ok;
        b.here.as(gtk.Widget).setSensitive(@intFromBool(b.readable));
        b.truncated = truncated;
        b.say(noteFor(status, truncated));
        b.freeEntries();
        b.list.removeAll();
        b.entry.as(gtk.Editable).setText("");
        // ".." goes up a level.
        if (!std.mem.eql(u8, path, "/")) b.addRow("..", false);
        for (names, files) |n, f| b.addRow(n, f);
        b.refilter();
    }

    /// The answer to `search`, added to what is listed already.
    fn found(ctx: *anyopaque, path: []const u8, names: []const []const u8, files: []const bool, status: Server.DirStatus, _: bool) void {
        const b: *Browser = @ptrCast(@alignCast(ctx));
        if (!b.arrived()) return;
        // The browser may have moved to another folder meanwhile.
        if (status != .ok or !std.mem.eql(u8, path, b.path.items)) return;
        const had = b.entries.items.len;
        for (names, files) |n, f| b.addRow(n, f);
        if (b.entries.items.len != had) b.refilter();
    }

    fn say(b: *Browser, text: [:0]const u8) void {
        b.note.setText(text.ptr);
        b.note.as(gtk.Widget).setVisible(@intFromBool(text.len > 0));
    }

    /// Adds a row in its place: folders first, then files, each in name order. A name that is
    /// there already is left alone.
    fn addRow(b: *Browser, name: []const u8, file: bool) void {
        var at = b.entries.items.len;
        for (b.entries.items, 0..) |e, i| {
            if (std.mem.eql(u8, e.name, name)) return;
            if (at == b.entries.items.len and goesBefore(name, file, e)) at = i;
        }
        b.entries.ensureUnusedCapacity(gpa, 1) catch return;
        const z = std.fmt.allocPrintSentinel(gpa, "{s}{s}", .{ name, if (file) "" else "/" }, 0) catch return;
        defer gpa.free(z);
        const own = gpa.dupe(u8, name) catch return;
        const haystack = filterdialog.fold(gpa, name) catch return gpa.free(own);
        const label = gtk.Label.new(z.ptr);
        label.setXalign(0);
        label.setEllipsize(.middle);
        if (file) label.as(gtk.Widget).addCssClass("goto-detail");
        const row = gtk.ListBoxRow.new();
        row.setChild(label.as(gtk.Widget));
        b.list.insert(row.as(gtk.Widget), @intCast(at));
        b.entries.insertAssumeCapacity(at, .{ .name = own, .haystack = haystack, .file = file, .row = row });
    }

    /// Whether a new entry's row goes above that of `e`. Nothing goes above "..".
    fn goesBefore(name: []const u8, file: bool, e: Entry) bool {
        if (std.mem.eql(u8, e.name, "..")) return false;
        if (file != e.file) return !file;
        return std.ascii.lessThanIgnoreCase(name, e.name);
    }

    fn child(b: *Browser, name: []const u8) ![]u8 {
        if (std.mem.eql(u8, name, "..")) {
            const cut = std.mem.lastIndexOfScalar(u8, b.path.items, '/') orelse 0;
            return gpa.dupe(u8, if (cut == 0) "/" else b.path.items[0..cut]);
        }
        const sep: []const u8 = if (std.mem.endsWith(u8, b.path.items, "/")) "" else "/";
        return std.fmt.allocPrint(gpa, "{s}{s}{s}", .{ b.path.items, sep, name });
    }

    fn rowPicked(b: *Browser, row: *gtk.ListBoxRow) void {
        const e = for (b.entries.items) |e| {
            if (e.row == row) break e;
        } else return;
        const target = b.child(e.name) catch return;
        defer gpa.free(target);
        if (e.file) return b.finish(target);
        b.go(target);
    }

    /// Takes the folder shown, unless there is none that could be read.
    fn takeHere(b: *Browser) void {
        if (b.readable) b.finish(b.path.items);
    }

    /// Changes to the folder, or types the path, then closes.
    fn finish(b: *Browser, path: []const u8) void {
        if (!b.gone) b.app.usePath(b.server, b.session_id, b.block_id, path, b.mode == .insert);
        _ = b.dialog.close();
    }

    fn refilter(b: *Browser) void {
        const q = filterdialog.query(b.entry);
        const typed = filterdialog.fold(gpa, q) catch return;
        defer gpa.free(typed);
        var best: ?*gtk.ListBoxRow = null;
        var best_rank: usize = std.math.maxInt(usize);
        for (b.entries.items) |e| {
            const up = std.mem.eql(u8, e.name, "..");
            // Hidden folders stay out of the way until a filter starts with a dot.
            const hidden = e.name.len > 1 and e.name[0] == '.' and !up and !std.mem.startsWith(u8, q, ".");
            const match: ?usize = if (hidden) null else filterdialog.rank(e.haystack, typed);
            e.row.as(gtk.Widget).setVisible(@intFromBool(match != null));
            const how_well = match orelse continue;
            if (up or how_well >= best_rank) continue;
            best = e.row;
            best_rank = how_well;
        }
        // With nothing to match, nothing stays selected for Enter to take.
        if (best) |r| b.list.selectRow(r) else b.list.unselectAll();
    }
};

/// What there is to say about a listing besides what is in it.
fn noteFor(status: Server.DirStatus, truncated: bool) [:0]const u8 {
    return switch (status) {
        .ok => if (truncated) "This folder has more in it than is shown. Type the start of a name to find the rest." else "",
        .missing => "Folder not found",
        .not_dir => "That isn't a folder",
        .denied => "Permission denied: Rex can't read this folder",
        .failed => "Couldn't list that folder. Check the connection to this host and try again.",
    };
}

/// Browses folders from the focused pane's working directory, to change to one or insert a path.
pub fn openBrowser(a: *App, server: *Server, session_id: []const u8, block_id: []const u8, start: []const u8, mode: BrowseMode) void {
    // A browser that isn't in the list would outlive its server.
    browsers.ensureUnusedCapacity(gpa, 1) catch return;
    const b = gpa.create(Browser) catch return;
    const owned_session = gpa.dupe(u8, session_id) catch return gpa.destroy(b);
    const owned_block = gpa.dupe(u8, block_id) catch {
        gpa.free(owned_session);
        return gpa.destroy(b);
    };
    const parts = filterdialog.build(if (mode == .cd) "Go to Directory" else "Insert Path", "Filter; Enter opens the first match, or this folder", 520, 480, "goto");
    const dialog = parts.dialog;
    const entry = parts.entry;
    const list = parts.list;
    const path_label = gtk.Label.new("");
    path_label.setXalign(0);
    path_label.setEllipsize(.start);
    path_label.as(gtk.Widget).addCssClass("goto-path");
    parts.box.prepend(path_label.as(gtk.Widget));
    const note = gtk.Label.new("");
    note.setWrap(1);
    note.setXalign(0);
    note.as(gtk.Widget).addCssClass("goto-detail");
    note.as(gtk.Widget).setMarginStart(4);
    note.as(gtk.Widget).setMarginEnd(4);
    note.as(gtk.Widget).setVisible(0);
    parts.box.insertChildAfter(note.as(gtk.Widget), entry.as(gtk.Widget));
    const here = gtk.Button.newWithLabel(if (mode == .cd) "Open This Folder" else "Insert This Folder");
    here.as(gtk.Widget).addCssClass("suggested-action");
    here.as(gtk.Widget).addCssClass("pill");
    here.as(gtk.Widget).setHalign(.end);
    here.as(gtk.Widget).setSensitive(0);
    parts.box.append(here.as(gtk.Widget));
    b.* = .{
        .app = a,
        .mode = mode,
        .server = server,
        .session_id = owned_session,
        .block_id = owned_block,
        .dialog = dialog,
        .path_label = path_label,
        .note = note,
        .here = here,
        .entry = entry,
        .list = list,
    };
    browsers.appendAssumeCapacity(b);
    const Handlers = struct {
        fn changed(_: *gtk.SearchEntry, bb: *Browser) callconv(.c) void {
            bb.refilter();
            bb.search();
        }
        fn activate(_: *gtk.SearchEntry, bb: *Browser) callconv(.c) void {
            // With nothing typed, Enter takes the folder shown; otherwise the first match.
            if (filterdialog.query(bb.entry).len == 0) return bb.takeHere();
            if (bb.list.getSelectedRow()) |r| bb.rowPicked(r);
        }
        fn rowActivated(_: *gtk.ListBox, row: *gtk.ListBoxRow, bb: *Browser) callconv(.c) void {
            bb.rowPicked(row);
        }
        fn useHere(_: *gtk.Button, bb: *Browser) callconv(.c) void {
            bb.takeHere();
        }
        fn closed(_: *adw.Dialog, bb: *Browser) callconv(.c) void {
            bb.closed = true;
            for (browsers.items, 0..) |x, i| if (x == bb) {
                _ = browsers.swapRemove(i);
                break;
            };
            if (bb.waiting == 0) bb.deinit();
        }
    };
    filterdialog.onQuery(entry, *Browser, &Handlers.changed, b);
    _ = gtk.SearchEntry.signals.activate.connect(entry, *Browser, &Handlers.activate, b, .{});
    _ = gtk.ListBox.signals.row_activated.connect(list, *Browser, &Handlers.rowActivated, b, .{});
    _ = gtk.Button.signals.clicked.connect(here, *Browser, &Handlers.useHere, b, .{});
    _ = adw.Dialog.signals.closed.connect(dialog, *Browser, &Handlers.closed, b, .{});
    b.go(if (start.len > 0) start else "~");
    dialog.present(a.window.as(gtk.Widget));
    _ = entry.as(gtk.Widget).grabFocus();
}
