//! First-use setup, never a prerequisite for launching Renux or connecting to a remote host.
const std = @import("std");
const adw = @import("adw");
const gtk = @import("gtk");
const gobject = @import("gobject");
const gio = @import("gio");
const glib = @import("glib");
const Server = @import("../rex/server.zig").Server;
const Kind = @import("../blocks/catalog.zig").Kind;
const have = @import("../app/manage.zig").have;
const gpa = std.heap.c_allocator;

const Missing = enum {
    chromium,
    python,
    nvim,
    yazi,
    lazygit,

    fn hint(m: Missing) [:0]const u8 {
        return switch (m) {
            .chromium => "Install Chromium",
            .python => "Install Python",
            .nvim => "Install Neovim",
            .yazi => "Install Yazi",
            .lazygit => "Install Lazygit",
        };
    }

    fn instructions(m: Missing) [:0]const u8 {
        return switch (m) {
            .chromium => blk: {
                const id = glib.getOsInfo("ID") orelse break :blk chromium_default;
                defer glib.free(id);
                break :blk chromiumInstructions(std.mem.span(id));
            },
            .python => "Install Python 3.11 or newer so Renux can start the local browser helper. Then check again.",
            .nvim => "Install Neovim with your package manager and make sure nvim is on your PATH.",
            .yazi => "Install Yazi with your package manager and make sure yazi is on your PATH.",
            .lazygit => "Install Lazygit and Git with your package manager, then check again.",
        };
    }
};

const chromium_default = "Install native Chromium with your package manager. Renux looks for chromium or chromium-browser on your PATH.";
fn chromiumInstructions(id: []const u8) [:0]const u8 {
    if (std.mem.eql(u8, id, "arch") or std.mem.eql(u8, id, "endeavouros") or std.mem.eql(u8, id, "manjaro"))
        return "Install Chromium in a terminal, then check again.\n\nsudo pacman -S --needed chromium";
    if (std.mem.eql(u8, id, "fedora")) return "Install Chromium in a terminal, then check again.\n\nsudo dnf install chromium";
    if (std.mem.eql(u8, id, "debian")) return "Install Chromium in a terminal, then check again.\n\nsudo apt install chromium";
    return chromium_default;
}

fn missing(s: *Server, kind: Kind) ?Missing {
    if (kind == .web) {
        if (!have("chromium") and !have("chromium-browser")) return .chromium;
        if (!have("python3")) return .python;
    }
    // A configured Rex plugin may find a program via its own PATH.
    if (s.hasCreator(kind)) return null;
    return switch (kind) {
        .nvim => if (!have("nvim")) .nvim else null,
        .yazi => if (!have("yazi")) .yazi else null,
        .lazygit => if (!have("lazygit") or !have("git")) .lazygit else null,
        else => null,
    };
}

pub fn hint(s: *Server, kind: Kind) ?[:0]const u8 {
    if (!s.localBlocks()) return null;
    if (missing(s, kind)) |m| return m.hint();
    if (kind.info().plugin_only and !s.hasCreator(kind)) return "Set up";
    return null;
}

// Use this installation's helper, not a script from PATH or a source checkout.
// On Nix, retain a stable profile path only if it points at this same build.
fn helperPath(buf: *[std.c.PATH_MAX]u8) ?[:0]const u8 {
    var dir: [std.c.PATH_MAX]u8 = undefined;
    const n = std.process.executableDirPath(@import("../main.zig").io, &dir) catch return null;
    const suffix = "/share/renux/rex_blocks/setup_native.py";
    const prefix = std.fs.path.dirname(dir[0..n]) orelse return null;
    const script = std.fmt.bufPrintSentinel(buf, "{s}" ++ suffix, .{prefix}, 0) catch return null;
    if (!std.mem.startsWith(u8, prefix, "/nix/store/")) return script;
    var user: [std.c.PATH_MAX]u8 = undefined;
    const profile = std.fmt.bufPrintSentinel(&user, "{s}/.nix-profile" ++ suffix, .{glib.getHomeDir()}, 0) catch return script;
    for ([_][:0]const u8{ "/run/current-system/sw" ++ suffix, profile }) |path| {
        var resolved: [std.c.PATH_MAX]u8 = undefined;
        const real = std.c.realpath(path.ptr, &resolved) orelse continue;
        if (std.mem.eql(u8, std.mem.span(real), script)) return std.fmt.bufPrintSentinel(buf, "{s}", .{path}, 0) catch null;
    }
    return script;
}

const Ready = *const fn (*gtk.Widget, Kind) void;
const busy = "renux-block-setup";

/// Return true if the choice needs a check or user action before creation.
pub fn prepare(root: *gtk.Widget, s: *Server, kind: Kind, ready: Ready) bool {
    if (root.as(gobject.Object).getData(busy) != null) return true;
    if (hint(s, kind) == null) return false;
    const setup = Setup.start(root, s, .{ .kind = kind, .ready = ready }) orelse return true;
    setup.check();
    return true;
}

/// Only offer during the first welcome. A dismissal doesn't hide the picker entries.
pub fn welcome(root: *gtk.Widget, s: *Server) void {
    if (!s.supportsBrowser() or s.state != .online or s.hasCreator(.web) or s.hasCreator(.markdown)) return;
    const setup = Setup.start(root, s, null) orelse return;
    setup.check();
}

const Setup = struct {
    parent: gobject.WeakRef = undefined,
    server: *Server,
    url: [:0]u8,
    choice: ?Choice,
    enabling: bool = false,

    const Choice = struct { kind: Kind, ready: Ready };

    fn start(parent: *gtk.Widget, s: *Server, choice: ?Choice) ?*Setup {
        const object = parent.as(gobject.Object);
        if (object.getData(busy) != null) return null;
        const job = gpa.create(Setup) catch return null;
        const url = gpa.dupeSentinel(u8, s.url, 0) catch {
            gpa.destroy(job);
            return null;
        };
        job.* = .{ .server = s, .url = url, .choice = choice };
        job.parent.init(object);
        object.setData(busy, job);
        return job;
    }

    fn free(job: *Setup) void {
        if (job.parent.get()) |obj| {
            obj.setData(busy, null);
            obj.unref();
        }
        job.parent.clear();
        gpa.free(job.url);
        gpa.destroy(job);
    }

    fn root(job: *Setup) ?*gtk.Widget {
        const s = job.server;
        if (!s.isLive() or s.state != .online or !s.localBlocks() or !std.mem.eql(u8, s.url, job.url)) return null;
        const obj = job.parent.get() orelse return null;
        defer obj.unref();
        const widget: *gtk.Widget = @ptrCast(@alignCast(obj));
        return if (widget.getMapped() != 0) widget else null;
    }

    fn check(job: *Setup) void {
        if (job.root() == null) return job.free();
        if (job.choice) |c| {
            if (missing(job.server, c.kind)) |m| return job.ask(m.hint(), m.instructions(), "Check Again", "check");
            if (!c.kind.info().plugin_only or job.server.hasCreator(c.kind)) return job.open();
        }
        job.run();
    }

    fn ask(job: *Setup, title: [:0]const u8, body: [:0]const u8, action: [:0]const u8, id: [:0]const u8) void {
        const widget = job.root() orelse return job.free();
        const dialog = adw.AlertDialog.new(title.ptr, body.ptr);
        dialog.setBodyUseMarkup(0);
        dialog.as(gtk.Widget).addCssClass("close-session-confirmation");
        const consent = std.mem.eql(u8, id, "enable");
        dialog.addResponse("cancel", if (consent) "Not Now" else if (action.len == 0) "Close" else "Cancel");
        if (job.choice) |c| if (!c.kind.info().plugin_only and action.len > 0) dialog.addResponse("terminal", "Open Anyway");
        if (action.len > 0) {
            dialog.addResponse(id.ptr, action.ptr);
            dialog.setResponseAppearance(id.ptr, .suggested);
        }
        dialog.setCloseResponse("cancel");
        dialog.setDefaultResponse(if (consent or action.len == 0) "cancel" else id.ptr);
        _ = adw.AlertDialog.signals.response.connect(dialog, *Setup, &answered, job, .{});
        dialog.as(adw.Dialog).present(widget);
    }

    fn answered(_: *adw.AlertDialog, response: [*:0]const u8, job: *Setup) callconv(.c) void {
        if (job.root() == null) return job.free();
        const id = std.mem.span(response);
        if (std.mem.eql(u8, id, "check")) return job.check();
        if (std.mem.eql(u8, id, "terminal")) return job.open();
        if (!std.mem.eql(u8, id, "enable")) return job.free();
        job.enabling = true;
        job.run();
    }

    fn run(job: *Setup) void {
        var buf: [std.c.PATH_MAX]u8 = undefined;
        const path = helperPath(&buf) orelse return job.failed(null);
        const command = [_:null]?[*:0]const u8{ "python3", "-IB", path.ptr, "--server", job.url.ptr, if (job.enabling) "--enable" else "--check" };
        const launcher = gio.SubprocessLauncher.new(.{ .stdout_pipe = true, .stderr_silence = true });
        defer launcher.as(gobject.Object).unref();
        inline for (.{ "REX_SERVER", "REX_SESSION", "REX_BLOCK" }) |name| launcher.unsetenv(name);
        const proc = launcher.spawnv(@ptrCast(&command), null) orelse return job.failed(null);
        // The helper bounds individual Rex calls. Let it finish or roll back even
        // when the picker closes, without retaining its widget or original pane.
        proc.communicateUtf8Async(null, null, &finished, job);
        proc.as(gobject.Object).unref();
    }

    fn finished(source: ?*gobject.Object, result: *gio.AsyncResult, data: ?*anyopaque) callconv(.c) void {
        const job: *Setup = @ptrCast(@alignCast(data.?));
        const proc: *gio.Subprocess = @ptrCast(@alignCast(source.?));
        var output: ?[*:0]u8 = null;
        defer if (output) |o| glib.free(o);
        if (proc.communicateUtf8Finish(result, @ptrCast(&output), null, null) == 0 or proc.getIfExited() == 0) return job.failed(null);
        if (job.root() == null) return job.free();
        switch (proc.getExitStatus()) {
            0 => job.open(),
            2 => if (!job.enabling and output != null and output.?[0] != 0)
                job.ask("Enable native blocks?", "To open " ++ (if (@import("build_options").chromium) "Browser and Markdown" else "Markdown") ++ " here, Renux needs to add its plugin to your local Rex configuration. It will back up any existing file and reload the configuration for all clients.\n\nClients with block access can see unsaved work.", "Enable", "enable")
            else
                job.failed(null),
            else => job.failed(output),
        }
    }

    fn failed(job: *Setup, output: ?[*:0]const u8) void {
        if (job.choice == null and !job.enabling) return job.free();
        const text = if (output) |o| std.mem.trim(u8, std.mem.span(o), " \r\n\t") else "";
        var buf: [512]u8 = undefined;
        const message = std.fmt.bufPrintSentinel(&buf, "{s}", .{text}, 0) catch "";
        job.ask("Couldn’t enable native blocks", if (message.len != 0) message else "Check that Renux is installed with its helpers and Python 3.11 or newer.", "", "");
    }

    fn open(job: *Setup) void {
        defer job.free();
        const widget = job.root() orelse return;
        job.server.recheckCreators();
        if (job.choice) |c| c.ready(widget, c.kind) else if (job.enabling) job.server.notifyMessage("Native blocks enabled");
    }
};
