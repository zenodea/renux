//! Reader and comment controls. GTK owns the drag, rip owns every note, range and draft.
const std = @import("std");
const gtk = @import("gtk");
const icons = @import("../../icons/icons.zig");
const gdk = @import("gdk");
const glib = @import("glib");
const gobject = @import("gobject");
const json = @import("../../util/json.zig");
const TermView = @import("../../terminal/termview.zig").TermView;
const Agent = @import("block.zig").Agent;
const passages = @import("../markdown/passages.zig");
const selection = @import("../markdown/selection.zig");
const caret = @import("../markdown/caret.zig");
const fold = @import("fold.zig");
const beside = @import("margin.zig");
const scrolling = @import("../shared/scroll.zig");
const gpa = std.heap.c_allocator;
const eq = std.mem.eql;

pub const css = @embedFile("reading.css");

pub const Reading = struct {
    tv: *TermView,
    root: *gtk.Widget,
    /// Takes the place of the prompt's own buttons, so that the prompt keeps its size.
    bar: *gtk.Widget,
    frame: *gtk.Revealer,
    title: *gtk.Label,
    quote: *gtk.Label,
    select: *gtk.Button,
    /// The word on the button for a comment, which has no room in a thread beside its channel.
    words: *gtk.Widget,
    /// Floats beside the selected text.
    on_selection: *gtk.Widget,
    /// Where the selection ends in the document.
    at: caret.Box = undefined,
    chips: *gtk.Box,
    notes_hash: u64 = 0,
    focus_hash: u64 = 0,
    /// The page whose cursor is on. The chat has several, and one can be left while it is read.
    focus_in: ?*gtk.Widget = null,
    /// Shows the passage once its text has a place on the page.
    laid_out: scrolling.AfterLayout = .{},
    selectable: bool = false,
    /// The keys are for the prompt, in Normal mode. Some of them begin to read.
    normal: bool = false,
    /// No list or editor is open, so a comment may begin.
    free: bool = false,
    /// The page with the selected text. In the chat that can be the other column.
    selected_in: ?*gtk.Widget = null,
    /// A comment for a place that the composer is still on its way to.
    later: ?struct { name: [120]u8, len: usize, arg: usize, destination: u64, until: i64 } = null,
    /// What the last frame showed, for when the pane's width changes.
    shown: struct { notes: bool = false, reading: bool = false } = .{},

    pub fn init(tv: *TermView, compact: *@import("adw").Breakpoint) Reading {
        const outer = gtk.Box.new(.vertical, 0);
        const root = outer.as(gtk.Widget);
        root.addCssClass("rip-reading");
        const tray = gtk.ScrolledWindow.new();
        tray.setPolicy(.automatic, .never);
        tray.as(gtk.Widget).setFocusable(0);
        const chips = gtk.Box.new(.horizontal, 6);
        tray.setChild(chips.as(gtk.Widget));
        outer.append(tray.as(gtk.Widget));
        const bar = gtk.Box.new(.horizontal, 6);
        bar.as(gtk.Widget).addCssClass("rip-reading-bar");
        compact.addSetters(bar.as(gobject.Object), "orientation", @backingInt(gtk.Orientation.vertical), @as(?*anyopaque, null));
        const summary = gtk.Box.new(.horizontal, 6);
        bar.append(summary.as(gtk.Widget));
        const title = gtk.Label.new("");
        title.as(gtk.Widget).addCssClass("heading");
        summary.append(title.as(gtk.Widget));
        const quote = gtk.Label.new("");
        quote.setEllipsize(.end);
        quote.setXalign(0);
        quote.setSingleLineMode(1);
        quote.as(gtk.Widget).setHexpand(1);
        quote.as(gtk.Widget).addCssClass("rip-muted");
        summary.append(quote.as(gtk.Widget));
        const nav = gtk.Box.new(.horizontal, 1);
        bar.append(nav.as(gtk.Widget));
        _ = button(tv, nav, "note-prev", "go-previous-symbolic", null, "Previous passage ([)", 0);
        _ = button(tv, nav, "note-next", "go-next-symbolic", null, "Next passage (])", 0);
        const select = button(tv, nav, "note-select", null, "Select", "Start or end a range (v)", 0);
        _ = button(tv, nav, "note-copy", "edit-copy-symbolic", null, "Copy passage (y)", 0);
        const add = button(tv, nav, "note-comment", null, "Comment", "Comment on this passage (c)", 0);
        const comment_label = gtk.Box.new(.horizontal, 0);
        comment_label.append(icons.image(.comment, 16));
        const caption = gtk.Label.new("Comment");
        caption.as(gtk.Widget).setMarginStart(4);
        const words = gtk.Box.new(.horizontal, 0);
        words.append(caption.as(gtk.Widget));
        comment_label.append(words.as(gtk.Widget));
        add.setChild(comment_label.as(gtk.Widget));
        compact.addSetters(caption.as(gobject.Object), "visible", @as(c_int, 0), @as(?*anyopaque, null));
        _ = button(tv, nav, "note-done", "window-close-symbolic", null, "Return to prompt", 0);
        const on_selection = button(tv, null, "selection", null, "Comment", "Comment on selected message text", 0);
        on_selection.as(gtk.Widget).addCssClass("rip-float");
        on_selection.as(gtk.Widget).setVisible(0);
        return .{
            .tv = tv,
            .root = root,
            .frame = fold.new(root, .slide_up),
            .bar = bar.as(gtk.Widget),
            .title = title,
            .quote = quote,
            .select = select,
            .words = words.as(gtk.Widget),
            .on_selection = on_selection.as(gtk.Widget),
            .chips = chips,
        };
    }

    pub fn deinit(self: *Reading) void {
        self.laid_out.stop();
    }

    pub fn update(self: *Reading, frame: json.Value) void {
        const data = json.get(frame, "reading");
        const mode = json.str(frame, "mode") orelse "";
        const writing = eq(u8, mode, "comment");
        const selecting = eq(u8, mode, "selecting");
        const reading = selecting or eq(u8, mode, "reading");
        const team = json.get(frame, "team");
        const page = json.str(team, "page") orelse "";
        const chat = (json.boolean(team, "editable") orelse false) and (eq(u8, page, "thread") or eq(u8, page, "messages"));
        self.free = !writing and !json.isObject(json.get(frame, "menu")) and !json.isObject(json.get(frame, "vocabulary"));
        self.selectable = self.free and (chat or !json.isObject(team));
        // A count or a command that is only half typed goes on in rip.
        const pending = json.str(frame, "pending") orelse "";
        self.normal = self.selectable and pending.len == 0 and std.ascii.eqlIgnoreCase(json.str(frame, "mode") orelse "", "normal");
        const notes = json.array(data, "notes");
        self.shown = .{ .notes = notes.len != 0, .reading = reading };
        if (notes.len != 0) self.updateNotes(notes);
        const marks = json.array(data, "marks");
        const active = index(data, "active");
        if (reading) {
            self.title.setText(if (selecting) "Selecting" else "Reading");
            self.select.setLabel(if (selecting) "Unselect" else "Select");
            const quote = if (active) |i| if (i < marks.len) json.str(marks[i], "quote") else null else null;
            const z = gpa.dupeSentinel(u8, quote orelse "", 0) catch return;
            defer gpa.free(z);
            self.quote.setText(z.ptr);
        }
        if (self.on_selection.getVisible() != 0) {
            const holder_ = self.holder();
            if (writing) selection.clear(holder_);
            self.selectionChanged(holder_);
        }
        caret.select(Agent.of(self.tv).?.document(), selecting);
        self.paint(marks, active, reading);
        self.updateMargin(notes, marks, if (writing) index(data, "number") else null);
        const r = Agent.of(self.tv).?;
        if (!reading) r.margin.leave();
        if (self.later) |*later| {
            const there = chat and r.team.destination == later.destination;
            if (!there and glib.getMonotonicTime() < later.until) return;
            if (there) r.composer.dispatch(later.name[0..later.len], later.arg);
            self.later = null;
        }
    }

    /// rip begins to read in the middle of its own window, which nobody sees here.
    /// A key that does so goes there with what is in the middle of this one. False
    /// for any other key.
    pub fn begin(self: *Reading, key: u32) bool {
        const r = Agent.of(self.tv).?;
        if (!self.normal or key > 127) return false;
        const char: u8 = @intCast(key);
        if (std.mem.findScalar(u8, if (r.composer.placeholder) "[]{}()hjkl" else "[]{}", char) == null) return false;
        const page = r.document();
        const view = if (r.team.messagesIn(page)) |s| s.view else r.transcript;
        var middle: f64 = 0;
        if (view.translateCoordinates(page, 0, @floatFromInt(@divTrunc(view.getHeight(), 2)), null, &middle) == 0) return false;
        var rows = Rows.of(r, page);
        var nearest: ?Near = null;
        var item: usize = 0;
        while (rows.next()) |row| {
            const near = Near.of(page, row.widget, middle) orelse continue;
            if (nearest) |n| if (n.away <= near.away) continue;
            nearest = near;
            item = row.item;
        }
        const letters = before(page, (nearest orelse return false).widget, middle) orelse return false;
        var name: [40]u8 = undefined;
        // The key goes with the place: on their own, one could overtake the other.
        r.composer.tell(std.fmt.bufPrint(&name, "note-near-{d}-{d}", .{ item, key }) catch return false, letters);
        return true;
    }

    pub fn holder(self: *Reading) *gtk.Widget {
        return self.selected_in orelse Agent.of(self.tv).?.document();
    }

    fn updateMargin(self: *Reading, notes: []const json.Value, marks: []const json.Value, writing: ?usize) void {
        const r = Agent.of(self.tv) orelse return;
        var wanted: std.ArrayList(beside.Wanted) = .empty;
        defer wanted.deinit(gpa);
        var rows = Rows.init(r);
        for (marks, 0..) |mark, i| {
            const number = index(mark, "number") orelse continue;
            // A comment across several messages belongs to the first of them.
            if (number == 0 or for (marks[0..i]) |other| {
                if (index(other, "number") == number) break true;
            } else false) continue;
            const text = for (notes) |note| {
                if (index(note, "number") == number) break json.str(note, "text") orelse "";
            } else if (writing == number) "" else continue;
            rows.i = 0;
            const row = while (rows.next()) |row| {
                if (row.item == index(mark, "item")) break row.widget;
            } else null;
            const at = if (row) |w| passages.anchor(w, number) else null;
            wanted.append(gpa, .{
                .number = number,
                .text = text,
                .key = beside.identity(mark),
                .at = if (at) |a| a.at else row,
                .byte = if (at) |a| @intCast(a.byte) else 0,
            }) catch return;
        }
        r.margin.update(if (rows.team) r.team.destination else std.hash.Wyhash.hash(0, r.watching), wanted.items, writing);
        self.arrange(true);
    }

    /// Comments with room beside the conversation need no bar above the prompt.
    pub fn arrange(self: *Reading, glide: bool) void {
        const r = Agent.of(self.tv) orelse return;
        // Or the bar would open for a page that has room, and close again.
        if (!r.margin.measured()) return r.margin.arrange();
        fold.set(self.frame, self.shown.notes and !r.margin.wide, glide);
        r.margin.arrange();
    }

    /// The message that holds this text, if it can be commented on.
    pub fn message(self: *Reading, w: *gtk.Widget) ?usize {
        var rows = Rows.init(Agent.of(self.tv) orelse return null);
        while (rows.next()) |row| if (w.isAncestor(row.widget) != 0) return row.item;
        return null;
    }

    pub fn selectionChanged(self: *Reading, document: *gtk.Widget) void {
        const r = Agent.of(self.tv) orelse return;
        const selected = selection.selected(document);
        if (self.selected_in != document) {
            if (selected == null) return;
            // One selection at a time, as if both columns were one page.
            const other = self.selected_in;
            self.selected_in = document;
            if (other) |page| selection.clear(page);
        } else if (selected == null) self.selected_in = null;
        // Not over the list of pages, which rip knows nothing about.
        const can = if (r.composer.pages.isOpen()) false else if (document == r.list.as(gtk.Widget)) self.selectable and r.document() == document else if (r.team.messagesIn(document)) |s| if (s.box != null) self.free else self.selectable else false;
        const end = if (can) if (selected) |s| caret.Box.at(document, s.last, @intCast(s.end)) else null else null;
        self.on_selection.setVisible(@intFromBool(end != null));
        self.at = end orelse return;
        self.moved();
    }

    /// The page under the button moved.
    pub fn moved(self: *Reading) void {
        if (self.on_selection.getVisible() != 0) if (self.on_selection.getParent()) |all| all.queueAllocate();
    }

    pub fn place(all: *gtk.Overlay, child: *gtk.Widget, rect: *gdk.Rectangle, self: *Reading) callconv(.c) c_int {
        const r = Agent.of(self.tv) orelse return 0;
        if (child != self.on_selection) return 0;
        const page = self.holder();
        const view = if (r.team.messagesIn(page)) |s| s.view else r.transcript;
        var x: f64 = 0;
        var y: f64 = 0;
        var left: f64 = 0;
        var top: f64 = 0;
        if (page.translateCoordinates(all.as(gtk.Widget), self.at.x, self.at.y, &x, &y) == 0) return 0;
        if (view.translateCoordinates(all.as(gtk.Widget), 0, 0, &left, &top) == 0) return 0;
        var size: gtk.Requisition = undefined;
        child.getPreferredSize(null, &size);
        const w: f64 = @floatFromInt(size.f_width);
        const h: f64 = @floatFromInt(size.f_height);
        const right = left + @as(f64, @floatFromInt(view.getWidth())) - w;
        const bottom = top + @as(f64, @floatFromInt(view.getHeight())) - h;
        // Below the selection, or above it at the end of the page.
        const below = y + self.at.height + 6;
        rect.* = .{
            .f_x = @intFromFloat(std.math.clamp(x - w / 2, left, @max(left, right))),
            .f_y = @intFromFloat(std.math.clamp(if (below <= bottom) below else y - h - 6, top, @max(top, bottom))),
            .f_width = size.f_width,
            .f_height = size.f_height,
        };
        return 1;
    }

    fn updateNotes(self: *Reading, notes: []const json.Value) void {
        var hash = std.hash.Wyhash.init(0);
        for (notes) |note| {
            hash.update(json.str(note, "text") orelse "");
            hash.update(json.str(note, "quote") orelse "");
            const number = index(note, "number") orelse 0;
            hash.update(std.mem.asBytes(&number));
        }
        const key = hash.final();
        if (self.notes_hash == key) return;
        self.notes_hash = key;
        while (self.chips.as(gtk.Widget).getFirstChild()) |child| self.chips.remove(child);
        for (notes) |note| {
            const n = index(note, "number") orelse continue;
            const text = json.str(note, "text") orelse "";
            const quote = json.str(note, "quote") orelse "";
            const title = std.fmt.allocPrintSentinel(gpa, "#{d}  {s}", .{ n, text }, 0) catch continue;
            defer gpa.free(title);
            const tip = std.fmt.allocPrintSentinel(gpa, "Edit comment {d}\n“{s}”\n{s}", .{ n, quote, text }, 0) catch continue;
            defer gpa.free(tip);
            const chip = gtk.Box.new(.horizontal, 0);
            chip.as(gtk.Widget).addCssClass("rip-chip");
            self.chips.append(chip.as(gtk.Widget));
            const edit = button(self.tv, chip, "note-edit", null, title, tip, n);
            if (edit.getChild()) |child| if (gobject.ext.cast(gtk.Label, child)) |label| {
                label.setEllipsize(.end);
                label.setMaxWidthChars(24);
                label.setSingleLineMode(1);
            };
            _ = button(self.tv, chip, "note-remove", "window-close-symbolic", null, "Remove comment", n);
        }
    }

    fn paint(self: *Reading, marks: []const json.Value, active: ?usize, reading: bool) void {
        const r = Agent.of(self.tv) orelse return;
        var rows = Rows.init(r);
        const content = rows.content();
        if (active) |i| {
            if (!rows.team and i < marks.len) {
                if (index(marks[i], "item")) |id| r.showThrough(id);
            }
        }
        var next_focus: u64 = 0;
        var row_marks: std.ArrayList(passages.Mark) = .empty;
        defer row_marks.deinit(gpa);
        while (rows.next()) |row| {
            const id = row.item;
            const widget = row.widget;
            const obj = widget.as(gobject.Object);
            const painted = @intFromPtr(obj.getData("rip-marked"));
            if (marks.len == 0 and painted == 0) continue;
            row_marks.clearRetainingCapacity();
            var hash = std.hash.Wyhash.init(id);
            var target: ?usize = null;
            for (marks, 0..) |entry, i| {
                if (index(entry, "item") != id) continue;
                const mark = passages.Mark{
                    .quote = json.str(entry, "quote") orelse continue,
                    .number = index(entry, "number") orelse continue,
                    .place = .{
                        .occurrence = std.math.cast(u32, index(entry, "occurrence") orelse 1) orelse continue,
                        .occurrences = std.math.cast(u32, index(entry, "occurrences") orelse 1) orelse continue,
                    },
                };
                hash.update(mark.quote);
                hash.update(std.mem.asBytes(&mark.number));
                hash.update(std.mem.asBytes(&mark.place.occurrence));
                hash.update(std.mem.asBytes(&mark.place.occurrences));
                if (active == i) target = row_marks.items.len;
                row_marks.append(gpa, mark) catch return;
            }
            const key: usize = if (row_marks.items.len == 0) 0 else @as(usize, @truncate(hash.final())) | 1;
            if (key != painted) {
                passages.paint(widget, row_marks.items);
                obj.setData("rip-marked", @ptrFromInt(key));
            }
            const i = target orelse continue;
            const offset = index(marks[active.?], "offset") orelse 0;
            next_focus = std.hash.Wyhash.hash(key, std.mem.asBytes(&offset)) | 1;
            if (next_focus == self.focus_hash and painted == key) continue;
            const mark = row_marks.items[i];
            if (cursor(content, widget, mark, offset)) {
                // The exact passage takes precedence over revealing the entire chat row.
                if (rows.team) r.team.reveal = false;
                self.laid_out.run(r.root, *Reading, &reveal, self);
            } else {
                caret.reset(content);
                next_focus = 0;
            }
        }
        const on: ?*gtk.Widget = if (reading and next_focus != 0) content else null;
        if (self.focus_in) |page| if (page != on) caret.show(page, false);
        if (on != null and (self.focus_in != on or next_focus != self.focus_hash)) caret.show(content, true);
        self.focus_in = on;
        self.focus_hash = next_focus;
        if (on != null) if (caret.current(content)) |box| if (passages.Figure.unseen(box.label)) |name| self.quote.setText(name.ptr);
    }

    fn reveal(_: *gdk.FrameClock, self: *Reading) callconv(.c) void {
        self.laid_out.stop();
        const r = Agent.of(self.tv) orelse return;
        if (self.focus_hash != 0 and r.visible()) {
            const rows = Rows.init(r);
            if (caret.current(rows.content())) |box| {
                if (rows.team) {
                    scrolling.reveal(r.team.motion, r.team.scroll, box.top(rows.content()), box.y + box.height + 18);
                } else r.revealMatch(box.label, box.byte);
            }
        }
    }
};

// Chat projects a contiguous window. The transcript can have gaps and unloaded rows.
const Rows = struct {
    r: *Agent,
    page: *gtk.Widget,
    team: bool,
    i: usize = 0,

    fn init(r: *Agent) Rows {
        return .of(r, r.document());
    }

    fn of(r: *Agent, page: *gtk.Widget) Rows {
        return .{ .r = r, .page = page, .team = page != r.list.as(gtk.Widget) };
    }

    fn content(self: Rows) *gtk.Widget {
        return self.page;
    }

    fn next(self: *Rows) ?struct { item: usize, widget: *gtk.Widget } {
        if (self.team) {
            const source = self.r.team.messagesIn(self.page) orelse return null;
            if (self.i >= source.rows.len) return null;
            defer self.i += 1;
            return .{ .item = source.first + self.i, .widget = source.rows[self.i].widget };
        }
        while (self.i < self.r.rows.items.len) {
            const row = self.r.rows.items[self.i];
            self.i += 1;
            return .{ .item = row.item orelse continue, .widget = row.widget orelse continue };
        }
        return null;
    }
};

/// How far a message is from the middle of the page.
const Near = struct {
    widget: *gtk.Widget,
    away: f64,

    fn of(page: *gtk.Widget, w: *gtk.Widget, middle: f64) ?Near {
        var y: f64 = 0;
        if (w.getMapped() == 0 or w.translateCoordinates(page, 0, 0, null, &y) == 0) return null;
        const end = y + @as(f64, @floatFromInt(w.getHeight()));
        return .{ .widget = w, .away = @max(0, y - middle, middle - end) };
    }
};

/// The letters of a message that stand before the middle of the page, without the spaces.
fn before(page: *gtk.Widget, message: *gtk.Widget, middle: f64) ?usize {
    var all: passages.Page = .{ .mode = .quoting };
    defer all.arena.deinit();
    all.collect(message, null) catch return null;
    var nearest: ?Near = null;
    var found: ?*gtk.Label = null;
    for (all.items.items) |p| {
        const near = Near.of(page, p.figure orelse p.label.as(gtk.Widget), middle) orelse continue;
        if (nearest == null or near.away < nearest.?.away) {
            nearest = near;
            found = p.label;
        }
    }
    const label = found orelse return null;
    var byte: c_int = 0;
    var trailing: c_int = 0;
    var x: f64 = 0;
    _ = label.as(gtk.Widget).translateCoordinates(page, 0, 0, &x, null);
    if (label.as(gtk.Widget).getMapped() != 0) _ = passages.layoutIndex(page, label, x, middle, &byte, &trailing);
    var letters: usize = 0;
    for (all.items.items) |p| for (p.text, 0..) |b, i| {
        if (p.label == label and p.byte(i) >= byte) return letters;
        letters += @intFromBool(!std.ascii.isWhitespace(b));
    };
    return letters;
}

fn index(data: ?json.Value, name: []const u8) ?usize {
    return std.math.cast(usize, json.int(data, name) orelse return null);
}

pub fn button(tv: *TermView, parent: ?*gtk.Box, comptime action: []const u8, icon: ?[:0]const u8, text: ?[:0]const u8, tip: [:0]const u8, number: usize) *gtk.Button {
    const b = if (icon) |name| gtk.Button.newFromIconName(name.ptr) else gtk.Button.newWithLabel(text.?.ptr);
    const w = b.as(gtk.Widget);
    w.addCssClass("flat");
    w.setFocusOnClick(0);
    w.setCursorFromName("pointer");
    if (icon != null) w.as(gtk.Accessible).updateProperty(.label, tip.ptr, @as(c_int, -1));
    if (number != 0) b.as(gobject.Object).setData("rip-note", @ptrFromInt(number));
    const Hook = struct {
        fn clicked(sender: *gtk.Button, term: *TermView) callconv(.c) void {
            const r = Agent.of(term) orelse return;
            if (comptime eq(u8, action, "selection")) {
                const page = r.reading.holder();
                return comment(term, page, selection.selected(page) orelse return r.reading.selectionChanged(page));
            }
            r.composer.dispatch(action, @intFromPtr(sender.as(gobject.Object).getData("rip-note")));
        }
    };
    _ = gtk.Button.signals.clicked.connect(b, *TermView, &Hook.clicked, tv, .{});
    if (parent) |box| box.append(w);
    return b;
}

// A range can begin and end in different GTK labels. Match within the message,
// then convert the normalized byte offset back to the label's original UTF-8.
fn cursor(content: *gtk.Widget, widget: *gtk.Widget, mark: passages.Mark, offset: usize) bool {
    if (mark.quote.len == 0) return false;
    var page: passages.Page = .{ .mode = .matching };
    defer page.arena.deinit();
    page.collect(widget, null) catch return false;
    var pos: usize = 0;
    var count: usize = 0;
    var at: ?usize = null;
    while (std.mem.findPos(u8, page.joined.items, pos, mark.quote)) |i| {
        count += 1;
        if (count == 1 or count == mark.place.occurrence) at = i;
        pos = i + 1;
    }
    if (count != 1 and count != mark.place.occurrences) return false;
    const byte = (at orelse return false) + @min(offset, mark.quote.len - 1);
    for (page.items.items) |p| {
        if (byte < p.offset or byte > p.offset + p.text.len) continue;
        var i = byte - p.offset;
        while (i != 0 and i < p.text.len and p.text[i] & 0xc0 == 0x80) i -= 1;
        const source: usize = if (p.offsets) |map| map[i] else i;
        return caret.point(content, p.label, @intCast(source)) != null;
    }
    return false;
}

// Match the screen's byte stream, not Markdown's space-normalized quotes:
// "ab" and "a b" are two possible locations for the same drag.
fn compactPlace(widget: *gtk.Widget, s: passages.Selection, length: usize, checksum: usize) ?struct { at: usize, count: usize } {
    var page: passages.Page = .{ .mode = .quoting };
    defer page.arena.deinit();
    page.collect(widget, null) catch return null;
    const a = page.arena.allocator();
    var compact: std.ArrayList(u8) = .empty;
    var start: ?usize = null;
    for (page.items.items) |p| {
        if (compact.items.len +| p.text.len > 4 * 1024 * 1024) return null;
        compact.ensureUnusedCapacity(a, p.text.len) catch return null;
        for (p.text, 0..) |b, i| {
            if (start == null and p.label == s.label and p.byte(i) >= s.start) start = compact.items.len;
            if (!std.ascii.isWhitespace(b)) compact.appendAssumeCapacity(b);
        }
    }
    const target = start orelse return null;
    var factor: usize = 1;
    var hash: usize = 0;
    var at: usize = 0;
    var count: usize = 0;
    for (compact.items, 0..) |b, i| {
        hash = hash *% 257 +% b;
        if (i < length) factor *%= 257 else hash -%= factor *% compact.items[i - length];
        if (i + 1 >= length and hash == checksum) {
            count += 1;
            if (i + 1 - length == target) at = count;
        }
    }
    return if (at != 0) .{ .at = at, .count = count } else null;
}

pub fn comment(tv: *TermView, page: *gtk.Widget, selected: passages.Selection) void {
    const r = Agent.of(tv) orelse return;
    var arena = std.heap.ArenaAllocator.init(std.heap.c_allocator);
    defer arena.deinit();
    const picked = selection.quoted(arena.allocator(), page, selected) catch return;
    var rows = Rows.of(r, page);
    var first: ?usize = null;
    var last: ?usize = null;
    var single: ?*gtk.Widget = null;
    while (rows.next()) |row| {
        const widget = row.widget;
        if (picked.label.as(gtk.Widget).isAncestor(widget) != 0) first = row.item;
        if (picked.last.as(gtk.Widget).isAncestor(widget) != 0) {
            last = row.item;
            if (first == last) single = widget;
            break;
        }
    }
    if (first == null or last == null) return tv.server.notifyMessage("Select text from a message to comment");
    // Only a numeric locator travels over the terminal. Wrapping and indentation
    // differ between GTK and rip; both sides skip ASCII whitespace when checking it.
    var checksum: usize = 0;
    var length: usize = 0;
    for (picked.quote) |b| {
        if (std.ascii.isWhitespace(b)) continue;
        checksum = checksum *% 257 +% b;
        length += 1;
    }
    if (length == 0) return;
    const place = if (single) |widget| compactPlace(widget, picked, length, checksum) orelse return tv.server.notifyMessage("Read to this passage with [ and ], then press c to comment") else null;
    var buf: [120]u8 = undefined;
    const name = std.fmt.bufPrint(&buf, "note-quote-{d}-{d}-{d}-{d}-{d}", .{ first.?, last.?, length, if (place) |p| p.at else 1, if (place) |p| p.count else 1 }) catch return;
    if (rows.team) if (r.team.messagesIn(page)) |source| if (source.box) |box| {
        r.reading.later = .{ .name = buf, .len = name.len, .arg = checksum, .destination = source.destination, .until = glib.getMonotonicTime() + 2 * std.time.us_per_s };
        return gobject.signalEmitByName(box.as(gobject.Object), "clicked");
    };
    r.composer.dispatch(name, checksum);
}
