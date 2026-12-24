//! Short local commands, such as `tailscale status`, run without holding up the window: the
//! command runs beside the main loop and its answer arrives there later. Main thread only.
const std = @import("std");
const glib = @import("glib");
const gio = @import("gio");
const gobject = @import("gobject");

const gpa = std.heap.c_allocator;

/// Renux asks Git about folders nobody told it to look in, and a checkout's own settings can
/// name programs for Git to run. These win over the checkout's, also for the Git that `gh` runs.
/// Content filters have no such switch: `board_git.zig` checks for those itself.
const git_config = [_][2][:0]const u8{
    .{ "core.fsmonitor", "false" },
    .{ "core.hooksPath", "/dev/null" },
    // Writing the index back would run a hook.
    .{ "diff.autoRefreshIndex", "false" },
    // Names outside plain ASCII come quoted, whatever the person's own setting.
    .{ "core.quotePath", "true" },
};

/// A command that hasn't answered by now is stuck, and is ended.
const patience_ms = 10_000;
const max_args = 12;

/// Hears what the command printed, or null if it failed or ran out of time. The text lives only
/// for the call.
pub const Done = *const fn (ctx: ?*anyopaque, output: ?[]const u8) void;

const Job = struct {
    ctx: ?*anyopaque,
    /// Null once `cancel` was asked for.
    done: ?Done,
    proc: *gio.Subprocess,
    /// The command's process group, or 0 if it ended before its ID could be read.
    group: std.c.pid_t,
    /// Ends the read of its output, even while something it started still holds the pipe.
    reading: *gio.Cancellable,
    timer: c_uint = 0,
};

/// The commands that haven't answered yet, for `cancel`.
var jobs: std.ArrayList(*Job) = .empty;

/// A launcher whose commands don't inherit the Rex terminal Renux may itself have been started
/// from, so `rex` and others talk to this computer's own server rather than that terminal's.
fn launcher(flags: gio.SubprocessFlags) *gio.SubprocessLauncher {
    const l = gio.SubprocessLauncher.new(flags);
    inline for (.{ "REX_SERVER", "REX_SESSION", "REX_BLOCK" }) |name| l.unsetenv(name);
    return l;
}

/// Runs in the new process just before the command does. A session of its own makes the command
/// and whatever it starts one group, to end together, and gives it no terminal to ask questions on.
fn ownSession(_: ?*anyopaque) callconv(.c) void {
    _ = std.c.setsid();
}

fn spawn(argv: []const [:0]const u8, flags: gio.SubprocessFlags, repo: ?[:0]const u8) ?*gio.Subprocess {
    if (argv.len == 0) return null;
    if (argv.len > max_args) {
        std.log.err("{s} was given {d} arguments, but Renux passes at most {d}", .{ argv[0], argv.len, max_args });
        return null;
    }
    var args: [max_args + 1]?[*:0]const u8 = @splat(null);
    for (argv, 0..) |a, i| args[i] = a.ptr;
    const l = launcher(flags);
    defer l.as(gobject.Object).unref();
    // Only a command that is waited for is ever ended.
    if (flags.stdout_pipe) l.setChildSetup(&ownSession, null, null);
    if (repo) |path| {
        // Ask about the pane's checkout, not the one Renux was launched from.
        l.setCwd(path.ptr);
        inline for (.{ "GIT_DIR", "GIT_WORK_TREE", "GIT_COMMON_DIR", "GH_REPO" }) |name| l.unsetenv(name);
        // After any settings the user passes the same way.
        var n = if (l.getenv("GIT_CONFIG_COUNT")) |v| std.fmt.parseInt(usize, std.mem.span(v), 10) catch 0 else 0;
        var buf: [48]u8 = undefined;
        for (git_config) |c| {
            l.setenv((std.fmt.bufPrintSentinel(&buf, "GIT_CONFIG_KEY_{d}", .{n}, 0) catch return null).ptr, c[0].ptr, 1);
            l.setenv((std.fmt.bufPrintSentinel(&buf, "GIT_CONFIG_VALUE_{d}", .{n}, 0) catch return null).ptr, c[1].ptr, 1);
            n += 1;
        }
        l.setenv("GIT_CONFIG_COUNT", (std.fmt.bufPrintSentinel(&buf, "{d}", .{n}, 0) catch return null).ptr, 1);
        // No transport at all: a partial clone would fetch what it lacks, over a command it names.
        l.setenv("GIT_ALLOW_PROTOCOL", "", 1);
        l.setenv("GH_PROMPT_DISABLED", "1", 1);
        l.setenv("GH_NO_UPDATE_NOTIFIER", "1", 1);
    }
    var err: ?*glib.Error = null;
    const proc = l.spawnv(@ptrCast(&args), &err);
    if (err) |e| e.free();
    return proc;
}

/// Runs a command and tells `done` what it printed, once, later. False if it couldn't be
/// started at all, such as when the program isn't installed; `done` isn't called then. Otherwise
/// it always is, within `patience_ms`, unless `cancel` comes first.
pub fn run(argv: []const [:0]const u8, ctx: ?*anyopaque, done: Done) bool {
    return runInRepo(null, argv, ctx, done);
}

/// Like `run`, with Git and GitHub CLI looking at a particular local folder.
pub fn runInRepo(repo: ?[:0]const u8, argv: []const [:0]const u8, ctx: ?*anyopaque, done: Done) bool {
    jobs.ensureUnusedCapacity(gpa, 1) catch return false;
    const job = gpa.create(Job) catch return false;
    const proc = spawn(argv, .{ .stdout_pipe = true, .stderr_silence = true }, repo) orelse {
        gpa.destroy(job);
        return false;
    };
    const pid = if (proc.getIdentifier()) |id| std.fmt.parseInt(std.c.pid_t, std.mem.span(id), 10) catch 0 else 0;
    job.* = .{ .ctx = ctx, .done = done, .proc = proc, .group = pid, .reading = gio.Cancellable.new() };
    jobs.appendAssumeCapacity(job);
    job.timer = glib.timeoutAdd(patience_ms, &stuck, job);
    proc.communicateUtf8Async(null, job.reading, &finished, job);
    return true;
}

/// Drops the answers still owed to `ctx`, which is about to be freed: `done` isn't called for
/// them. The commands themselves run on, to their end or their time limit.
pub fn cancel(ctx: *anyopaque) void {
    for (jobs.items) |job| if (job.ctx == ctx) {
        job.done = null;
    };
}

/// Starts a command and leaves it to run, for ones that outlive the click that started them.
pub fn start(argv: []const [:0]const u8) bool {
    const proc = spawn(argv, .{ .stdout_silence = true, .stderr_silence = true }, null) orelse return false;
    proc.as(gobject.Object).unref();
    return true;
}

fn stuck(data: ?*anyopaque) callconv(.c) c_int {
    const job: *Job = @ptrCast(@alignCast(data.?));
    job.timer = 0;
    // The whole group, since the command may be waiting for one it started, as gh does for git.
    if (job.group > 1) _ = std.c.kill(-job.group, std.posix.SIG.KILL) else job.proc.forceExit();
    // A process that left the group can still hold the output open. This makes the read finish
    // regardless, which answers `done`.
    job.reading.cancel();
    return 0;
}

fn finished(_: ?*gobject.Object, result: *gio.AsyncResult, data: ?*anyopaque) callconv(.c) void {
    const job: *Job = @ptrCast(@alignCast(data.?));
    if (std.mem.indexOfScalar(*Job, jobs.items, job)) |i| _ = jobs.swapRemove(i);
    defer {
        if (job.timer != 0) _ = glib.Source.remove(job.timer);
        job.reading.as(gobject.Object).unref();
        job.proc.as(gobject.Object).unref();
        gpa.destroy(job);
    }
    var out: ?[*:0]u8 = null;
    var err: ?*glib.Error = null;
    const ok = job.proc.communicateUtf8Finish(result, @ptrCast(&out), null, &err) != 0;
    if (err) |e| e.free();
    defer if (out) |o| glib.free(o);
    const done = job.done orelse return;
    done(job.ctx, if (ok) if (out) |o| std.mem.span(o) else "" else null);
}
