//! Find in one pane: a small bar floating at the top right of the pane's terminal, as in Rex.
//! Each pane has its own, so two panes can be searched side by side for different things.
const std = @import("std");
const glib = @import("glib");
const gtk = @import("gtk");
const icons = @import("../icons/icons.zig");
const Term = @import("../terminal/term.zig").Term;
const TermView = @import("../terminal/termview.zig").TermView;

const gpa = std.heap.c_allocator;
/// How long typing has to pause before its text is searched for.
const typing_ms = 120;
/// How often the open bar looks for matches in what the terminal has printed since.
const refresh_ms = 200;
/// How long one part of a search may take, so that a long history doesn't hold up drawing.
const slice_us = 4000;

pub const FindBar = struct {
    view: *TermView,
    revealer: *gtk.Revealer,
    entry: *gtk.Entry,
    count: *gtk.Label,
    timer: c_uint = 0,
    /// The text was typed since the last search began.
    fresh: bool = false,
    /// The search is for new text, and shows the newest match as soon as there is one.
    picking: bool = false,
    /// The terminal being searched, its `changes` when it last was, and whether that search got
    /// to the end of the history.
    searched: ?*const Term = null,
    seen: u64 = 0,
    complete: bool = false,

    /// Builds the bar for `view`. It frees itself when its widget goes, with the pane.
    pub fn create(view: *TermView) ?*FindBar {
        const f = gpa.create(FindBar) catch return null;
        const row = gtk.Box.new(.horizontal, 2);
        row.as(gtk.Widget).addCssClass("find-bar");
        f.* = .{ .view = view, .revealer = gtk.Revealer.new(), .entry = gtk.Entry.new(), .count = gtk.Label.new("") };
        f.entry.as(gtk.Widget).setHexpand(1);
        f.entry.as(gtk.Editable).setWidthChars(12);
        f.entry.as(gtk.Editable).setMaxWidthChars(18);
        f.entry.setPlaceholderText("Find");
        // A plain field: nothing in it but the text, with no icon or clear button.
        f.entry.setHasFrame(0);
        _ = gtk.Editable.signals.changed.connect(f.entry, *FindBar, &changed, f, .{});
        _ = gtk.Entry.signals.activate.connect(f.entry, *FindBar, &nextSignal, f, .{});
        // Escape closes the bar, and Shift+Return goes back a match.
        const keys = gtk.EventControllerKey.new();
        keys.as(gtk.EventController).setPropagationPhase(.capture);
        _ = gtk.EventControllerKey.signals.key_pressed.connect(keys, *FindBar, &keyed, f, .{});
        f.entry.as(gtk.Widget).addController(keys.as(gtk.EventController));
        f.count.as(gtk.Widget).addCssClass("find-count");
        row.append(f.entry.as(gtk.Widget));
        row.append(f.count.as(gtk.Widget));
        inline for (.{ .{ icons.Kind.up, "Newer match", &prevClicked }, .{ icons.Kind.down, "Older match", &nextClicked }, .{ icons.Kind.close, "Close find", &closeClicked } }) |b| {
            const button = icons.button(b[0], b[1], null);
            _ = gtk.Button.signals.clicked.connect(button, *FindBar, b[2], f, .{});
            row.append(button.as(gtk.Widget));
        }
        f.revealer.setChild(row.as(gtk.Widget));
        f.revealer.setTransitionType(.crossfade);
        f.revealer.setTransitionDuration(120);
        f.revealer.as(gtk.Widget).setHalign(.end);
        f.revealer.as(gtk.Widget).setValign(.start);
        // Closed, it keeps its size and would take the clicks for what is under it.
        f.revealer.as(gtk.Widget).setCanTarget(0);
        _ = gtk.Widget.signals.destroy.connect(f.revealer.as(gtk.Widget), *FindBar, &destroyed, f, .{});
        return f;
    }

    pub fn widget(f: *FindBar) *gtk.Widget {
        return f.revealer.as(gtk.Widget);
    }

    fn destroyed(_: *gtk.Widget, f: *FindBar) callconv(.c) void {
        f.cancel();
        gpa.destroy(f);
    }

    pub fn isOpen(f: *FindBar) bool {
        return f.revealer.getRevealChild() != 0;
    }

    /// Shows the bar and puts the keyboard in it, with what was searched last selected.
    pub fn open(f: *FindBar) void {
        f.revealer.as(gtk.Widget).setCanTarget(1);
        f.revealer.setRevealChild(1);
        _ = f.entry.as(gtk.Widget).grabFocus();
        f.fresh = true;
        f.search();
    }

    /// Hides the bar, clears the pane's matches and gives the pane the keyboard back.
    pub fn close(f: *FindBar) void {
        f.revealer.as(gtk.Widget).setCanTarget(0);
        f.revealer.setRevealChild(0);
        f.stop();
        _ = f.view.widget().grabFocus();
    }

    fn stop(f: *FindBar) void {
        f.cancel();
        f.fresh = false;
        f.searched = null;
        f.count.setText("");
        if (f.view.term()) |t| t.endFind();
        // Copy mode shows a copy of the terminal, which has a search of its own.
        if (f.view.server.streams.get(f.view.block_id)) |st| if (st.term) |t| t.endFind();
        f.view.widget().queueDraw();
    }

    /// Searches the pane for the bar's text, a part at a time, and then for as long as the bar
    /// is open looks through what the terminal prints.
    fn search(f: *FindBar) void {
        const text = std.mem.span(f.entry.as(gtk.Editable).getText());
        if (text.len == 0) return f.stop();
        f.searchIn(refresh_ms);
        const t = f.view.term() orelse return;
        // A reconnect and copy mode each bring another terminal.
        if (f.fresh or f.searched != t or !t.finding()) {
            if (!t.find(text)) return;
            f.searched = t;
            f.complete = false;
            f.picking = f.fresh;
            f.fresh = false;
            f.view.widget().queueDraw();
        } else if (f.complete and f.seen == t.changes) return;
        f.seen = t.changes;
        f.complete = t.findMore(slice_us);
        // Picking a match scrolls the terminal to it; the pane follows.
        if (f.picking and t.findStep(true) != null) {
            f.picking = false;
            f.view.followViewport();
            f.view.widget().queueDraw();
        }
        if (f.complete) f.picking = false else f.searchIn(0);
        f.showCount(t);
    }

    fn searchIn(f: *FindBar, ms: c_uint) void {
        f.cancel();
        f.timer = if (ms == 0) glib.idleAdd(&searchDue, f) else glib.timeoutAdd(ms, &searchDue, f);
    }

    fn searchDue(data: ?*anyopaque) callconv(.c) c_int {
        const f: *FindBar = @ptrCast(@alignCast(data.?));
        f.timer = 0;
        f.search();
        return 0;
    }

    fn cancel(f: *FindBar) void {
        if (f.timer != 0) _ = glib.Source.remove(f.timer);
        f.timer = 0;
    }

    /// Types `text` into the bar, for scripts, and searches for it at once.
    pub fn type_(f: *FindBar, text: [:0]const u8) void {
        f.entry.as(gtk.Editable).setText(text.ptr);
        if (f.isOpen()) f.search();
    }

    pub fn step(f: *FindBar, older: bool) void {
        if (!f.isOpen()) return;
        // Return can come before the pause that starts the search.
        if (f.fresh) f.search();
        const t = f.view.term() orelse return;
        if (!t.finding()) return;
        if (t.findStep(older) != null) f.view.followViewport();
        f.showCount(t);
        f.view.widget().queueDraw();
    }

    fn showCount(f: *FindBar, t: *Term) void {
        var buf: [48]u8 = undefined;
        const index = if (t.findIndex()) |i| i + 1 else 0;
        const text = std.fmt.bufPrintSentinel(&buf, "{d}/{d}", .{ index, t.findTotal() }, 0) catch "";
        f.count.setText(text.ptr);
    }

    fn changed(entry: *gtk.Entry, f: *FindBar) callconv(.c) void {
        if (!f.isOpen()) return;
        f.fresh = true;
        if (entry.as(gtk.Editable).getText()[0] == 0) f.stop() else f.searchIn(typing_ms);
    }
    fn nextSignal(_: *gtk.Entry, f: *FindBar) callconv(.c) void {
        f.step(true);
    }
    fn keyed(_: *gtk.EventControllerKey, keyval: c_uint, _: c_uint, state: @import("gdk").ModifierType, f: *FindBar) callconv(.c) c_int {
        if (keyval == 0xff1b) { // Escape
            f.close();
            return 1;
        }
        if ((keyval == 0xff0d or keyval == 0xff8d) and state.shift_mask) { // Shift+Return
            f.step(false);
            return 1;
        }
        return 0;
    }
    fn nextClicked(_: *gtk.Button, f: *FindBar) callconv(.c) void {
        f.step(true);
    }
    fn prevClicked(_: *gtk.Button, f: *FindBar) callconv(.c) void {
        f.step(false);
    }
    fn closeClicked(_: *gtk.Button, f: *FindBar) callconv(.c) void {
        f.close();
    }
};
