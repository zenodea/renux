//! A file or a folder on its way from a pane's machine to this computer's Downloads folder.
//! A line at the foot of the window, one for each download, says how far it has got and can stop
//! it; a message says where it went, and shows it there.
const std = @import("std");
const gtk = @import("gtk");
const adw = @import("adw");
const gio = @import("gio");
const glib = @import("glib");
const gobject = @import("gobject");
const fetch = @import("../rex/fetch.zig");
const Server = @import("../rex/server.zig").Server;

const gpa = std.heap.c_allocator;

/// Brings `path`, as the pane names it, to the Downloads folder.
pub fn start(widget: *gtk.Widget, server: *Server, session_id: []const u8, block_id: []const u8, path: []const u8) void {
    const ancestor = widget.getAncestor(adw.ToastOverlay.getGObjectType()) orelse return server.notifyMessage("Couldn't show the download's progress");
    const toasts: *adw.ToastOverlay = @ptrCast(@alignCast(ancestor));
    const lines = linesIn(toasts) orelse return server.notifyMessage("Couldn't show the download's progress");
    const into = downloads() orelse return server.notifyMessage("Couldn't find this computer's Downloads folder");
    defer gpa.free(into);
    const name = gpa.dupe(u8, std.fs.path.basename(std.mem.trimEnd(u8, path, "/"))) catch return server.notifyMessage("Couldn't start the download");
    const p = gpa.create(Progress) catch {
        gpa.free(name);
        return server.notifyMessage("Couldn't start the download");
    };
    p.* = .{ .overlay = toasts, .name = name };
    p.transfer = fetch.Fetch.start(server, session_id, block_id, path, into, .{ .ctx = p, .progress = Progress.changed, .finished = Progress.finished }) catch |err| {
        gpa.free(p.name);
        gpa.destroy(p);
        return server.notifyMessage(switch (err) {
            error.Offline => "Connect to this host before downloading from it",
            else => "Couldn't start the download",
        });
    };
    _ = p.overlay.as(gobject.Object).ref();
    p.line = gtk.Box.new(.horizontal, 10);
    // Kept until the download ends, even if the window goes first.
    _ = p.line.as(gobject.Object).refSink();
    p.line.as(gtk.Widget).addCssClass("download-line");
    p.line.as(gtk.Widget).setHalign(.center);
    p.label = gtk.Label.new("");
    p.label.setEllipsize(.middle);
    p.label.setMaxWidthChars(70);
    p.line.append(p.label.as(gtk.Widget));
    const cancel = gtk.Button.newWithLabel("Cancel");
    cancel.as(gtk.Widget).addCssClass("pill");
    // A click leaves the keyboard in the pane.
    cancel.as(gtk.Widget).setFocusOnClick(0);
    _ = gtk.Button.signals.clicked.connect(cancel, *Progress, &Progress.cancelled, p, .{});
    p.line.append(cancel.as(gtk.Widget));
    p.say(0, 0);
    lines.append(p.line.as(gtk.Widget));
}

/// Where a window lists its downloads under way: over its panes, above where messages show, so
/// neither one hides the other. Made the first time it is asked for.
fn linesIn(toasts: *adw.ToastOverlay) ?*gtk.Box {
    const over = gobject.ext.cast(gtk.Overlay, toasts.getChild() orelse return null) orelse return null;
    if (over.as(gobject.Object).getData("renux-downloads")) |lines| return @ptrCast(@alignCast(lines));
    const lines = gtk.Box.new(.vertical, 6);
    lines.as(gtk.Widget).setHalign(.center);
    lines.as(gtk.Widget).setValign(.end);
    lines.as(gtk.Widget).setMarginBottom(80);
    over.addOverlay(lines.as(gtk.Widget));
    over.as(gobject.Object).setData("renux-downloads", lines);
    return lines;
}

/// This computer's Downloads folder, made if it isn't there.
fn downloads() ?[]u8 {
    const path = if (glib.getUserSpecialDir(.directory_download)) |known|
        gpa.dupeSentinel(u8, std.mem.span(known), 0) catch return null
    else
        std.fmt.allocPrintSentinel(gpa, "{s}/Downloads", .{std.mem.span(glib.getHomeDir())}, 0) catch return null;
    if (glib.mkdirWithParents(path.ptr, 0o755) != 0) {
        gpa.free(path);
        return null;
    }
    return path;
}

const Progress = struct {
    overlay: *adw.ToastOverlay,
    /// What the window shows of it while it is under way, with a Cancel of its own.
    line: *gtk.Box = undefined,
    label: *gtk.Label = undefined,
    transfer: *fetch.Fetch = undefined,
    /// What was asked for, by the last part of its path.
    name: []u8,

    fn changed(ctx: *anyopaque, files: u32, bytes: u64) void {
        const p: *Progress = @ptrCast(@alignCast(ctx));
        p.say(files, bytes);
    }

    fn say(p: *Progress, files: u32, bytes: u64) void {
        var buf: [600]u8 = undefined;
        var amount: [96]u8 = undefined;
        var whole: [32]u8 = undefined;
        const t = p.transfer;
        const text: [:0]const u8 = (if (bytes == 0 and files == 0)
            std.fmt.bufPrintSentinel(&buf, "Downloading {s}…", .{p.name}, 0)
        else if (t.total > 0)
            std.fmt.bufPrintSentinel(&buf, "Downloading {s} · {s} of {s}", .{ p.name, sizeText(&amount, bytes), sizeText(&whole, t.total) }, 0)
        else
            std.fmt.bufPrintSentinel(&buf, "Downloading {s} · {s}", .{ p.name, amountText(&amount, t.folder, files, bytes) }, 0)) catch "Downloading…";
        p.label.setText(text.ptr);
    }

    fn cancelled(_: *gtk.Button, p: *Progress) callconv(.c) void {
        p.transfer.cancel();
    }

    fn finished(ctx: *anyopaque, outcome: fetch.Outcome, message: []const u8) void {
        const p: *Progress = @ptrCast(@alignCast(ctx));
        const t = p.transfer;
        // Its button has nothing left to stop. A window that is gone has let go of the line.
        if (p.line.as(gtk.Widget).getParent()) |lines| @as(*gtk.Box, @ptrCast(@alignCast(lines))).remove(p.line.as(gtk.Widget));
        p.line.as(gobject.Object).unref();

        var buf: MessageBuf = undefined;
        var amount: [96]u8 = undefined;
        var left: [48]u8 = undefined;
        const left_out = if (t.skipped == 0) "" else std.fmt.bufPrint(&left, " · {d} left out", .{t.skipped}) catch "";
        // Under the name it has here, which is numbered when the name was taken.
        const made = if (t.to) |to| std.fs.path.basename(to) else p.name;
        const kept = t.count > 0 and t.to != null;
        const text: [:0]const u8 = switch (outcome) {
            .done => std.fmt.bufPrintSentinel(&buf, "Downloaded {s} to Downloads · {s}{s}", .{ made, amountText(&amount, t.folder, t.count, t.bytes), left_out }, 0),
            .cancelled => if (kept and t.folder)
                std.fmt.bufPrintSentinel(&buf, "Download cancelled · {s} of {s} kept", .{ amountText(&amount, true, t.count, t.bytes), made }, 0)
            else
                std.fmt.bufPrintSentinel(&buf, "Download of {s} cancelled", .{p.name}, 0),
            .failed => resultText(&buf, p.name, "", message),
        } catch switch (outcome) {
            .done => "Download finished",
            .cancelled => "Download cancelled",
            .failed => "Download failed",
        };
        const toast = adw.Toast.new(text.ptr);
        toast.setUseMarkup(0);
        toast.setTimeout(8);
        if (kept) if (glib.strndup(t.to.?.ptr, t.to.?.len)) |path| {
            toast.as(gobject.Object).setDataFull("renux-path", path, &glib.free);
            toast.setButtonLabel("Show");
            _ = adw.Toast.signals.button_clicked.connect(toast, *adw.ToastOverlay, &show, p.overlay, .{});
        };
        p.overlay.addToast(toast);
        p.overlay.as(gobject.Object).unref();
        gpa.free(p.name);
        gpa.destroy(p);
    }

    /// Opens the folder a download went to, with the download picked out in it.
    fn show(toast: *adw.Toast, overlay: *adw.ToastOverlay) callconv(.c) void {
        const path: [*:0]const u8 = @ptrCast(toast.as(gobject.Object).getData("renux-path") orelse return);
        const file = gio.File.newForPath(path);
        defer file.unref();
        const launcher = gtk.FileLauncher.new(file);
        defer launcher.unref();
        _ = overlay.as(gobject.Object).ref();
        launcher.openContainingFolder(windowOf(overlay), null, &shown, overlay);
    }

    fn shown(source: ?*gobject.Object, result: *gio.AsyncResult, data: ?*anyopaque) callconv(.c) void {
        const overlay: *adw.ToastOverlay = @ptrCast(@alignCast(data.?));
        defer overlay.as(gobject.Object).unref();
        const launcher: *gtk.FileLauncher = @ptrCast(source.?);
        if (launcher.openContainingFolderFinish(result, null) != 0) return;
        // No file manager here can pick a file out, as on a Mac: open the folder by itself.
        const file = launcher.getFile() orelse return;
        const folder = file.getParent() orelse return;
        defer folder.unref();
        const plain = gtk.FileLauncher.new(folder);
        defer plain.unref();
        _ = overlay.as(gobject.Object).ref();
        plain.launch(windowOf(overlay), null, &folderShown, overlay);
    }

    fn folderShown(source: ?*gobject.Object, result: *gio.AsyncResult, data: ?*anyopaque) callconv(.c) void {
        const overlay: *adw.ToastOverlay = @ptrCast(@alignCast(data.?));
        defer overlay.as(gobject.Object).unref();
        const launcher: *gtk.FileLauncher = @ptrCast(source.?);
        if (launcher.launchFinish(result, null) != 0 or windowOf(overlay) == null) return;
        overlay.addToast(adw.Toast.new("Couldn't open the Downloads folder"));
    }

    fn windowOf(overlay: *adw.ToastOverlay) ?*gtk.Window {
        return if (overlay.as(gtk.Widget).getRoot()) |root| @ptrCast(@alignCast(root)) else null;
    }
};

/// Room for a message about a transfer.
pub const MessageBuf = [900]u8;

/// `name: message` for how a transfer ended, with `more` after the name. Both are cut where they
/// are too long, and only a message's first line shows.
pub fn resultText(buf: *MessageBuf, name: []const u8, more: []const u8, message: []const u8) error{NoSpaceLeft}![:0]const u8 {
    const whole = std.mem.trim(u8, message, " \r\n\t");
    const line = whole[0 .. std.mem.indexOfAny(u8, whole, "\r\n") orelse whole.len];
    const n = clip(name, 255);
    const m = clip(line, 500);
    return std.fmt.bufPrintSentinel(buf, "{s}{s}{s}: {s}{s}", .{ n, if (n.len < name.len) "…" else "", more, m, if (m.len < whole.len) "…" else "" }, 0);
}

/// At most `max` bytes of `text`, cut between characters.
pub fn clip(text: []const u8, max: usize) []const u8 {
    if (text.len <= max) return text;
    var end = max;
    while (end > 0 and text[end] & 0xc0 == 0x80) end -= 1;
    return text[0..end];
}

/// How much has come: `12 files · 3.4 MB` for a folder, the size alone for a file.
fn amountText(buf: []u8, folder: bool, files: u32, bytes: u64) []const u8 {
    var size: [32]u8 = undefined;
    const s = sizeText(&size, bytes);
    if (!folder) return std.fmt.bufPrint(buf, "{s}", .{s}) catch "";
    return std.fmt.bufPrint(buf, "{d} {s} · {s}", .{ files, if (files == 1) "file" else "files", s }) catch "";
}

pub fn sizeText(buf: []u8, bytes: u64) [:0]const u8 {
    const n: f64 = @floatFromInt(bytes);
    return (if (bytes < 1024)
        std.fmt.bufPrintSentinel(buf, "{d} B", .{bytes}, 0)
    else if (bytes < 1024 * 1024)
        std.fmt.bufPrintSentinel(buf, "{d:.1} KB", .{n / 1024}, 0)
    else if (bytes < 1024 * 1024 * 1024)
        std.fmt.bufPrintSentinel(buf, "{d:.1} MB", .{n / (1024 * 1024)}, 0)
    else
        std.fmt.bufPrintSentinel(buf, "{d:.2} GB", .{n / (1024 * 1024 * 1024)}, 0)) catch "";
}

test "how much of a download has come" {
    var buf: [96]u8 = undefined;
    try std.testing.expectEqualStrings("1 file · 12 B", amountText(&buf, true, 1, 12));
    try std.testing.expectEqualStrings("42 files · 3.0 MB", amountText(&buf, true, 42, 3 * 1024 * 1024));
    try std.testing.expectEqualStrings("1.50 GB", amountText(&buf, false, 1, 3 * 512 * 1024 * 1024));
}

test "a failure says so however long its reason is" {
    var buf: MessageBuf = undefined;
    try std.testing.expectEqualStrings("a.txt and 2 more: disk full", try resultText(&buf, "a.txt", " and 2 more", "disk full\n"));
    try std.testing.expectEqualStrings("a.txt: panic…", try resultText(&buf, "a.txt", "", "panic\n  at line 1"));
    const letters: [2000][2]u8 = @splat("é".*);
    const long = std.mem.asBytes(&letters);
    const text = try resultText(&buf, long, "", long);
    try std.testing.expect(std.unicode.utf8ValidateSlice(text));
    try std.testing.expect(std.mem.indexOf(u8, text, "…: é") != null);
}
