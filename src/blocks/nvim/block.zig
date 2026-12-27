//! The terminal owns keyboard input, IME, clipboard paste and Rex bindings. A second
//! UI on the same editor supplies redraws and accepts grid-relative pointer events.
const std = @import("std");
const gtk = @import("gtk");
const glib = @import("glib");
const gobject = @import("gobject");
const control = @import("../../rex/control.zig");
const Server = @import("../../rex/server.zig").Server;
const json = @import("../../util/json.zig");
const TermView = @import("../../terminal/termview.zig").TermView;
const input = @import("input.zig");
const scrolling = @import("scroll.zig");
const Event = input.Event;
const Model = @import("grid.zig").Model;
const Paint = @import("renderer.zig").Paint;
const Chrome = @import("chrome.zig").Chrome;
const gpa = std.heap.c_allocator;

pub fn attach(body: *gtk.Overlay, tv: *TermView) void {
    const e = gpa.create(Editor) catch return;
    const area = @import("renderer.zig").Canvas.new();
    const root = area.as(gtk.Widget);
    e.* = .{ .term = tv, .root = root };
    _ = std.fmt.bufPrint(&e.client, "{x:0>8}{x:0>8}", .{ glib.randomInt(), glib.randomInt() }) catch unreachable;
    tv.editor = e;
    tv.view = .{ .nvim = e };
    root.as(gtk.Accessible).updateProperty(.label, @as([*:0]const u8, "Neovim editor"), @as(c_int, -1));
    root.addCssClass("renux-nvim");
    root.setVisible(0);
    body.addOverlay(root);
    // The terminal and overlay are siblings, released in unspecified order.
    _ = root.as(gobject.Object).ref();
    e.paint.init(area, &e.model, tv);
    input.attach(e);
    scrolling.attach(e);
    _ = gtk.Widget.signals.map.connect(tv.widget(), *Editor, &Editor.mapped, e, .{});
    _ = gtk.Widget.signals.unmap.connect(tv.widget(), *Editor, &Editor.unmapped, e, .{});
    if (tv.widget().getMapped() != 0) e.schedule(1);
}

const Size = struct { cols: usize, rows: usize, composed_rows: usize };
// After this many failures in a row, say why the terminal is showing.
const max_failures = 3;
const max_timeouts = 4;
// Another window can turn the graphical view back on. Focus checks at once.
const terminal_poll_ms = 5000;

/// Where the polling of the host stands. One poll is in flight at a time.
const Link = enum {
    /// Nothing was asked since the last detach, so the host holds no view for this client.
    detached,
    /// The last poll was answered. The host may hold a view, which a suspended view must give up.
    attached,
    /// A poll is in flight.
    polling,
    /// A poll is in flight for a view that was suspended since. Its reply is dropped.
    abandoned,

    fn inFlight(l: Link) bool {
        return l == .polling or l == .abandoned;
    }

    /// The reply to the poll in flight arrived.
    fn answered(l: Link) Link {
        return if (l == .abandoned) .detached else .attached;
    }

    /// The view stopped listening. A poll still in flight will be answered, and dropped.
    fn suspended(l: Link) Link {
        return if (l.inFlight()) .abandoned else .detached;
    }
};

/// A pane that is leaving retires its view, which then asks and draws nothing more. A destroyed
/// one is dead, and freed once the replies still in flight are in.
const Life = enum { live, retired, dead };

pub const Editor = struct {
    term: *TermView,
    root: *gtk.Widget,
    paint: Paint = .{},
    model: Model = Model.init(gpa),
    replacement: ?Model = null,
    chrome: Chrome = Chrome.init(gpa),
    title: []const u8 = "",
    client: [16]u8 = undefined,
    life: Life = .live,
    link: Link = .detached,
    // The host shows the terminal view, by this window's toggle or another's.
    terminal_only: bool = false,
    // Ask for the graphical view in the next poll. A reply in flight can still say terminal.
    enable: bool = false,
    copy_generation: u64 = 0,
    seq: i64 = 0,
    // A selection copy is in flight. It has its own reply, whatever the poll does.
    copying: bool = false,
    timer: c_uint = 0,
    poll_ms: c_uint = 1,
    // Woken since the last poll went out: the next one goes at once, and more wakes change nothing.
    urgent: bool = false,
    failures: u8 = 0,
    timeouts: u8 = 0,
    queue: input.Queue = .{},
    button: ?[]const u8 = null,
    hover: ?@import("renderer.zig").Hit = null,
    x: f64 = 0,
    y: f64 = 0,
    wheel: [2]f64 = .{ 0, 0 },
    zoom_rest: f64 = 0,
    coast_tick: c_uint = 0,
    coast_us: i64 = 0,
    coast_speed: f64 = 0,
    coast_hit: Event = .{},
    trackpad: bool = false,

    pub fn visible(e: *Editor) bool {
        return e.root.getVisible() != 0;
    }

    pub fn size(e: *Editor, width: c_int, height: c_int) Size {
        const fit = e.paint.size(@max(width, 0), @max(height, 0));
        const cols: usize = @min(fit.cols, input.max_cols);
        const limit = @min(input.max_rows, input.max_cells / @max(cols, 1));
        return .{
            .cols = cols,
            .rows = @min(fit.rows -| (e.chrome.top_rows + e.chrome.bottom_rows), limit),
            .composed_rows = @min(fit.rows, limit),
        };
    }

    fn refit(e: *Editor) void {
        const w = e.term.widget();
        e.term.resized(w.getWidth(), w.getHeight());
        w.queueDraw();
    }

    pub fn pageMessages(e: *Editor, delta: i32) bool {
        if (e.chrome.page_size == 0 or !e.model.flushed or !e.visible()) return false;
        e.chrome.page(&e.model, delta) catch return false;
        e.paint.changed();
        return true;
    }

    pub fn zoom(e: *Editor, delta: f64) void {
        if (e.paint.zoom(delta)) {
            e.refit();
            e.wake();
        }
    }

    pub fn focusChanged(e: *Editor, active: bool) void {
        e.root.queueDraw();
        if (!active) return scrolling.stopCoast(e);
        if (e.terminal_only or e.failures >= max_failures) e.schedule(1) else e.wake();
    }

    fn mapped(_: *gtk.Widget, e: *Editor) callconv(.c) void {
        e.schedule(1);
    }

    fn unmapped(_: *gtk.Widget, e: *Editor) callconv(.c) void {
        // Detach so a terminal client gets its prompts back. Keep the last frame
        // and PTY dimensions for remapping instead of flashing the fallback TUI.
        if (e.life == .live) e.suspendView(false);
    }

    pub fn toggle(e: *Editor) void {
        if (e.failures >= max_failures or e.terminal_only) {
            e.terminal_only = false;
            e.enable = true;
            e.failures = 0;
            e.schedule(1);
        } else {
            e.terminal_only = true;
            e.enable = false;
            e.stop(true);
            e.schedule(terminal_poll_ms);
        }
    }

    fn cancelQueued(e: *Editor) void {
        const skipped = e.queue.held.items.len != 0;
        e.queue.reset();
        if (skipped and e.life == .live) e.term.server.notifyMessage("Nvim didn't confirm the pointer input. Skipped the following input to avoid editing the wrong text.");
    }

    fn resetInput(e: *Editor) void {
        scrolling.stopCoast(e);
        e.root.setCursor(null);
        e.wheel = .{ 0, 0 };
        e.cancelQueued();
        e.button = null;
        e.hover = null;
        e.paint.selection = null;
    }

    fn suspendView(e: *Editor, switch_block: bool) void {
        e.resetInput();
        if (e.replacement) |*model| model.deinit();
        e.replacement = null;
        if (e.timer != 0) _ = glib.Source.remove(e.timer);
        e.timer = 0;
        if (e.link == .attached or e.link == .polling or switch_block) {
            if (e.term.server.control) |c| c.fire("block.method", .{
                .session_id = e.term.session_id,
                .block_id = e.term.block_id,
                .method = "gui",
                .args = .{ .client = &e.client, .seq = e.seq, .cols = 80, .rows = 24, .events = &[_]Event{}, .detach = true, .mode = if (switch_block) "terminal" else "auto" },
            });
        }
        e.link = e.link.suspended();
        e.urgent = false;
        e.poll_ms = 1;
        e.seq = 0;
    }

    fn stop(e: *Editor, switch_block: bool) void {
        e.suspendView(switch_block);
        if (e.title.len != 0) {
            gpa.free(e.title);
            e.title = "";
            if (e.life == .live) e.term.updateLiveTitle();
        }
        if (e.visible() and e.life == .live) {
            if (e.term.term()) |t| t.invalidateFrame();
            e.root.setVisible(0);
            e.refit();
        }
    }

    pub fn retire(e: *Editor) void {
        if (e.life != .live) return;
        e.life = .retired;
        e.stop(false);
    }

    pub fn destroy(e: *Editor) void {
        e.retire();
        e.life = .dead;
        e.paint.deinit();
        e.root.as(gobject.Object).unref();
        e.chrome.deinit();
        e.model.deinit();
        if (!e.link.inFlight() and !e.copying) gpa.destroy(e);
    }

    fn schedule(e: *Editor, delay: c_uint) void {
        if (e.life != .live or e.link.inFlight() or e.term.widget().getMapped() == 0) return;
        if (e.timer != 0) _ = glib.Source.remove(e.timer);
        e.timer = glib.timeoutAdd(delay, &poll, e);
    }

    pub fn wake(e: *Editor) void {
        if (e.life != .live or e.terminal_only or e.failures != 0 or e.urgent) return;
        e.poll_ms = 1;
        e.urgent = true;
        e.schedule(1);
    }

    fn poll(ctx: ?*anyopaque) callconv(.c) c_int {
        const e: *Editor = @ptrCast(@alignCast(ctx.?));
        e.timer = 0;
        e.fetch();
        return 0;
    }

    fn fetch(e: *Editor) void {
        e.urgent = false;
        const c = e.term.server.control orelse {
            e.cancelQueued();
            if (e.seq == 0 and e.visible()) e.stop(false);
            e.failures = 0;
            return e.schedule(500);
        };
        const w = e.term.widget();
        if (w.getWidth() <= 0 or w.getHeight() <= 0 or e.term.copy_mode != null) {
            e.cancelQueued();
            return e.schedule(if (e.term.copy_mode != null) 200 else 100);
        }
        // An oversized guifont or scale can temporarily fit no cells. Keep
        // polling so the command that resets it can reach the renderer.
        const fit = e.size(w.getWidth(), w.getHeight());
        const events = e.queue.batch();
        e.link = .polling;
        const mode: []const u8 = if (e.enable) "graphical" else "auto";
        e.enable = false;
        const cols = @max(2, fit.cols);
        const rows = @max(2, fit.rows);
        c.callTimeout("block.method", .{
            .session_id = e.term.session_id,
            .block_id = e.term.block_id,
            .method = "gui",
            .args = .{
                .client = &e.client,
                .seq = e.seq,
                .cols = cols,
                .rows = rows,
                // Only the host knows before UI attach whether Nvim draws its own command line.
                .composed_rows = if (!e.visible() and fit.composed_rows > rows) fit.composed_rows else rows,
                .events = events,
                .mode = mode,
            },
        }, 2500, control.Callback.of(Editor, e, received));
    }

    /// Only this view falls back to the terminal, and it keeps trying. Other windows showing
    /// the same editor are not affected.
    fn failed(e: *Editor, reason: []const u8) void {
        std.log.warn("graphical Nvim view: {s}", .{reason});
        e.failures +|= 1;
        // Give an established view one quick reconnect before showing the TUI.
        if (e.failures == 1 and e.visible()) {
            e.suspendView(false);
            return e.schedule(50);
        }
        if (e.failures == max_failures) {
            var buf: [512]u8 = undefined;
            e.term.server.notifyMessage(std.fmt.bufPrint(&buf, "{s}. Using the terminal view. Renux will keep trying the graphical one.", .{std.mem.trimEnd(u8, reason, ". ")}) catch
                "Couldn't show the graphical Nvim view. Using the terminal view. Renux will keep trying.");
        }
        e.stop(false);
        e.schedule(retryDelay(e.failures));
    }

    fn invalid(e: *Editor, event: []const u8, err: anyerror) void {
        var buf: [128]u8 = undefined;
        e.failed(std.fmt.bufPrint(&buf, "Nvim sent a redraw Renux can't use ({s}: {s})", .{ event, @errorName(err) }) catch "Nvim sent a redraw Renux can't use");
    }

    fn retryDelay(failures: u8) c_uint {
        return @min(30_000, @as(c_uint, 500) << @min(failures -| 2, 6));
    }

    test "failed views retry less and less often" {
        for ([_]c_uint{ 500, 500, 1000, 2000, 4000, 8000, 16000, 30000, 30000 }, 1..) |expected, failures|
            try std.testing.expectEqual(expected, retryDelay(@intCast(failures)));
        try std.testing.expectEqual(30000, retryDelay(255));
    }

    // Keys, pointer input, PTY output and focus wake us even during a long idle interval.
    fn nextPoll(previous: c_uint, active: bool, redraw: bool, urgent: bool) c_uint {
        if (urgent) return 1;
        if (redraw) return 8;
        const cap: c_uint = if (active) 250 else 1000;
        return std.math.clamp(previous * 2, 8, cap);
    }

    test "empty polls back off until input or a redraw" {
        var delay: c_uint = 1;
        for ([_]c_uint{ 8, 16, 32, 64, 128, 250, 250 }) |expected| {
            delay = nextPoll(delay, true, false, false);
            try std.testing.expectEqual(expected, delay);
        }
        try std.testing.expectEqual(1000, nextPoll(1000, false, false, false));
        try std.testing.expectEqual(8, nextPoll(1000, false, true, false));
        try std.testing.expectEqual(1, nextPoll(1000, false, false, true));
        try std.testing.expectEqual(1, nextPoll(8, true, true, true));
    }

    fn received(e: *Editor, result: control.Result) void {
        const abandoned = e.link == .abandoned;
        e.link = e.link.answered();
        if (e.life == .dead) {
            if (!e.copying) gpa.destroy(e);
            return;
        }
        if (abandoned) return e.schedule(1);
        if (result == .err) {
            if (e.terminal_only) return e.schedule(terminal_poll_ms);
            // A busy host is not a broken view. Keep the last frame and ask again, from the
            // start: the late reply is lost, and it may have held part of a redraw.
            if (e.visible() and e.timeouts < max_timeouts and std.mem.eql(u8, result.err.code, "timeout")) {
                e.timeouts += 1;
                e.cancelQueued();
                e.seq = 0;
                return e.schedule(500);
            }
            return e.failed(result.err.message);
        }
        e.timeouts = 0;
        if (json.boolean(result.ok, "terminal") orelse false) {
            if (!e.terminal_only and e.visible()) e.term.server.notifyMessage("Another window switched this Nvim to the terminal view");
            // A host showing the terminal holds no views.
            e.link = .detached;
            e.terminal_only = true;
            e.failures = 0;
            e.stop(false);
            // The toggle may have been used while this reply was on its way.
            return e.schedule(if (e.enable) 1 else terminal_poll_ms);
        }
        e.terminal_only = false;
        if (e.term.copy_mode != null) {
            e.stop(false);
            return e.schedule(200);
        }
        const malformed = "The Rex host sent an invalid Nvim reply";
        const seq = json.int(result.ok, "seq") orelse return e.failed(malformed);
        if (seq == 1) {
            // A fresh attachment's initial grid can span several replies. Don't
            // replace the displayed model until we have its first complete frame.
            e.resetInput();
            if (e.replacement) |*model| model.deinit();
            e.replacement = Model.init(gpa);
            e.replacement.?.font_changed = true;
            e.chrome.deinit();
            e.chrome = Chrome.init(gpa);
            // With a composed grid Neovim already drew tabs, messages and the
            // command line. Don't overlay them or reserve a second footer.
            if (json.boolean(result.ok, "composed") orelse false) e.chrome.bottom_rows = 0;
        } else if (seq <= 1 or seq - 1 != e.seq) return e.failed(malformed);
        e.seq = seq;
        e.paint.popup_info = json.boolean(result.ok, "popup_info") orelse true;
        if (e.paint.configure(json.get(result.ok, "prefs")) and e.replacement == null) {
            e.paint.fontChanged();
            e.refit();
        }
        const redraw = json.get(result.ok, "redraw") orelse return e.failed(malformed);
        if (redraw != .array) return e.failed(malformed);
        const changed = redraw.array.items.len != 0;
        var partial = false;
        if (changed) {
            const model = if (e.replacement) |*fresh| fresh else &e.model;
            const flush = model.apply(redraw) catch |err| return e.invalid(@tagName(model.event), err);
            if (e.chrome.bottom_rows != 0) e.chrome.apply(redraw, model, flush) catch |err| return e.invalid("messages", err);
            if (flush and model.grid(1) != null) {
                if (e.replacement) |fresh| {
                    e.model.deinit();
                    e.model = fresh;
                    e.replacement = null;
                }
                if (!e.visible() or e.paint.top_rows != e.chrome.top_rows or e.model.font_changed) {
                    if (e.model.font_changed) {
                        e.paint.fontChanged();
                        e.model.font_changed = false;
                    }
                    e.paint.top_rows = e.chrome.top_rows;
                    e.root.setVisible(1);
                    e.refit();
                }
                e.failures = 0;
                if (!e.model.mousehide) e.root.setCursor(null);
                e.paint.layoutChanged(json.array(result.ok, "windows"));
                e.paint.changed();
            }
            partial = !flush;
        }
        if (json.str(result.ok, "title")) |title| {
            if (title.len <= 224 and !std.mem.eql(u8, title, e.title) and std.mem.indexOfScalar(u8, title, 0) == null) {
                if (gpa.dupe(u8, title)) |copy| {
                    gpa.free(e.title);
                    e.title = copy;
                    e.term.updateLiveTitle();
                } else |_| {}
            }
        }
        // The host wrote this batch to Neovim on the same attachment, which is all a reply
        // says: Neovim may not have read it yet. Send the queued input to this pane, not
        // through current bindings.
        const tv = e.term;
        for (e.queue.ready()) |item| switch (item) {
            .key => |key| tv.server.sendKey(tv.session_id, tv.block_id, key),
            .paste => |paste| if (paste) |text| tv.server.paste(tv.session_id, tv.block_id, text),
        };
        e.queue.finish();
        // Drain a frame split across replies without waiting a full frame between chunks.
        e.poll_ms = nextPoll(e.poll_ms, e.term.active_pane, changed, partial or e.urgent or e.queue.count != 0);
        e.schedule(e.poll_ms);
    }

    /// Copy from Neovim's Visual region, not a stale selection in the covered terminal.
    pub fn copySelection(e: *Editor) void {
        if (e.life != .live or input.copyLocal(e, false) or e.copying) return;
        const c = e.term.server.control orelse return;
        Server.clipboardChanged();
        e.copy_generation = Server.clipboardGeneration();
        e.copying = true;
        c.call("block.method", .{ .session_id = e.term.session_id, .block_id = e.term.block_id, .method = "selection", .args = struct {}{} }, control.Callback.of(Editor, e, copied));
    }

    fn copied(e: *Editor, result: control.Result) void {
        e.copying = false;
        if (e.life == .dead) {
            if (!e.link.inFlight()) gpa.destroy(e);
            return;
        }
        if (e.life != .live or !e.visible() or e.copy_generation != Server.clipboardGeneration()) return;
        if (result == .err) return e.term.server.notifyMessage(result.err.message);
        if (!(json.boolean(result.ok, "active") orelse false)) return;
        var text: std.ArrayList(u8) = .empty;
        defer text.deinit(gpa);
        for (json.array(result.ok, "lines"), 0..) |line, i| {
            if (line != .string or line.string.len > 32768 -| text.items.len) return;
            if (i != 0) text.append(gpa, '\n') catch return;
            text.appendSlice(gpa, line.string) catch return;
        }
        if (text.items.len == 0) return;
        text.append(gpa, 0) catch return;
        e.term.widget().getClipboard().setText(@ptrCast(text.items.ptr));
    }

    pub const typing = input.typing;
    pub const openDropped = input.openDropped;
};
