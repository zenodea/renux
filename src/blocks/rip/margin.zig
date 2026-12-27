//! Pending comments beside the passages they belong to, in rip's own conversation
//! and in the chat. A wide pane has room for them next to the text; a narrow one
//! opens the comment being written under its passage and keeps the rest above the prompt.
const std = @import("std");
const gtk = @import("gtk");
const icons = @import("../../icons/icons.zig");
const gdk = @import("gdk");
const adw = @import("adw");
const glib = @import("glib");
const gobject = @import("gobject");
const json = @import("../../util/json.zig");
const TermView = @import("../../terminal/termview.zig").TermView;
const Agent = @import("block.zig").Agent;
const passages = @import("../markdown/passages.zig");
const caret = @import("../markdown/caret.zig");
const reading = @import("reading.zig");
const fold = @import("fold.zig");
const scrolling = @import("../shared/scroll.zig");
const smooth = @import("smooth.zig");
const posts = @import("posts.zig");

const gpa = std.heap.c_allocator;
const Widget = gtk.Widget;
const accents = [_][:0]const u8{ "n1", "n2", "n3", "n4", "n5", "n6" };
const gap = 24;
const min_card = 210;
const pin_size = 22;

/// A passage that a comment wants a place for.
pub const Wanted = struct { number: usize, text: []const u8, key: u64, at: ?*Widget, byte: c_int };

const Card = struct {
    root: *gtk.Box,
    /// Moves to its new height when the text field comes or goes.
    grows: *Widget,
    badge: *gtk.Label,
    text: *gtk.Label,
    /// Holds the prompt's text field while this comment is being written.
    field: *gtk.Box,
    edit: *gtk.Button,
    remove: *gtk.Button,
    save: *gtk.Button,
    discard: *gtk.Button,
    /// Has the card as it was last drawn, also when something in it has changed since.
    live: *gtk.WidgetPaintable,

    fn init(tv: *TermView) Card {
        const root = gtk.Box.new(.vertical, 0);
        root.as(Widget).addCssClass("rip-note");
        const content = gtk.Box.new(.vertical, 4);
        const grows = smooth.new(content.as(Widget), .top);
        root.append(grows);
        const head = gtk.Box.new(.horizontal, 2);
        content.append(head.as(Widget));
        const badge = gtk.Label.new("");
        badge.as(Widget).addCssClass("rip-badge");
        badge.as(Widget).setValign(.center);
        head.append(badge.as(Widget));
        const space = gtk.Box.new(.horizontal, 0).as(Widget);
        space.setHexpand(1);
        head.append(space);
        const text = gtk.Label.new("");
        text.as(Widget).addCssClass("rip-note-text");
        text.setXalign(0);
        text.setWrap(1);
        text.setWrapMode(.word_char);
        const field = gtk.Box.new(.vertical, 0);
        field.as(Widget).addCssClass("rip-note-field");
        content.append(text.as(Widget));
        content.append(field.as(Widget));
        return .{
            .root = root,
            .grows = grows,
            .badge = badge,
            .text = text,
            .field = field,
            .edit = reading.button(tv, head, "note-edit", null, "Edit", "Edit comment", 1),
            .save = reading.button(tv, head, "send", null, "Save", "Save comment (Enter)", 0),
            .remove = reading.button(tv, head, "note-remove", null, "Remove", "Remove comment", 1),
            .discard = reading.button(tv, head, "note-discard", null, "Remove", "Delete comment (Ctrl+D)", 0),
            .live = gtk.WidgetPaintable.new(root.as(Widget)),
        };
    }

    /// A picture that goes in place of the card, which has no text field by then.
    fn still(c: Card) ?*Widget {
        const card = c.root.as(Widget);
        if (card.getMapped() == 0) return null;
        const image = c.live.as(gdk.Paintable).getCurrentImage();
        defer image.as(gobject.Object).unref();
        const picture = gtk.Picture.newForPaintable(image);
        picture.setContentFit(.fill);
        const w = picture.as(Widget);
        w.setCanTarget(0);
        w.setSizeRequest(-1, image.getIntrinsicHeight());
        return w;
    }

    fn show(c: Card, number: usize, text: []const u8, writing: bool) void {
        var buf: [16]u8 = undefined;
        c.badge.setText((std.fmt.bufPrintSentinel(&buf, "{d}", .{number}, 0) catch return).ptr);
        accent(c.root.as(Widget), number);
        for ([_]*gtk.Button{ c.edit, c.remove }) |b| {
            b.as(gobject.Object).setData("rip-note", @ptrFromInt(number));
            b.as(Widget).setVisible(@intFromBool(!writing));
        }
        for ([_]*gtk.Button{ c.save, c.discard }) |b| b.as(Widget).setVisible(@intFromBool(writing));
        // The words stay while the field moves back to the prompt.
        if (text.len != 0) if (gpa.dupeSentinel(u8, text, 0)) |z| {
            defer gpa.free(z);
            c.text.setText(z.ptr);
        } else |_| {};
        c.text.as(Widget).setVisible(@intFromBool(!writing));
        c.field.as(Widget).setVisible(@intFromBool(writing));
        if (writing) c.root.as(Widget).addCssClass("writing") else c.root.as(Widget).removeCssClass("writing");
    }
};

const Entry = struct {
    key: u64,
    number: usize,
    at: gobject.WeakRef,
    byte: c_int,
    card: Card,
    pin: *gtk.Button,
    seen: bool = true,
    /// How far the card sits from its own line, to leave room for its neighbours.
    shift: f64 = 0,
    target: f64 = 0,
    placed: bool = false,
    y: f64 = 0,
    /// Where its number would be, if no other were there.
    level: ?f64 = null,
    height: c_int = 0,
    /// The height once it has stopped growing. Its neighbours go straight to where that leaves them.
    full: c_int = 0,
    rect: gdk.Rectangle = .{ .f_x = 0, .f_y = 0, .f_width = 0, .f_height = 0 },

    /// The passage's first line, or null while it isn't on the page.
    fn line(e: *Entry, layer: *Widget) ?struct { y: f64, height: f64 } {
        const obj = e.at.get() orelse return null;
        defer obj.unref();
        const w = gobject.ext.cast(Widget, obj) orelse return null;
        if (w.getMapped() == 0) return null;
        if (gobject.ext.cast(gtk.Label, obj)) |l| {
            const box = caret.Box.at(layer, l, e.byte) orelse return null;
            return .{ .y = box.y, .height = box.height };
        }
        var y: f64 = 0;
        if (w.translateCoordinates(layer, 0, 0, null, &y) == 0) return null;
        return .{ .y = y, .height = pin_size };
    }

    fn above(_: void, a: *Entry, b: *Entry) bool {
        return if (a.y != b.y) a.y < b.y else a.number < b.number;
    }

    fn pinAbove(_: void, a: *Entry, b: *Entry) bool {
        const one, const other = .{ a.level orelse 1e9, b.level orelse 1e9 };
        return if (one != other) one < other else a.number < b.number;
    }
};

/// The text that is open, and the room for its numbers and cards.
const Page = struct {
    /// What is in view of it.
    view: *Widget,
    scroll: *gtk.ScrolledWindow,
    text: *Widget,
    /// How far into it the side for the numbers goes, and where its text ends. Messages are
    /// no wider than is good to read, and begin a little inside it: the numbers stand left of that.
    inset: c_int,
    end: c_int,

    fn of(r: *Agent) Page {
        const text = r.document();
        if (text == r.list.as(Widget)) return .{ .view = r.transcript, .scroll = r.scroll, .text = text, .inset = 0, .end = r.transcript.getWidth() };
        const view = r.team.view;
        return .{ .view = view, .scroll = r.team.scroll, .text = text, .inset = 12, .end = @min(view.getWidth(), posts.width) };
    }
};

pub const Margin = struct {
    tv: *TermView,
    /// Whose comments these are: a channel, a thread or a conversation.
    source: u64 = 0,
    /// Set until the room beside a text that just opened is known.
    laid_out: scrolling.AfterLayout = .{},
    /// Wraps the whole column, so its layers can use the empty sides.
    gutter: *gtk.Overlay,
    cards: *Widget,
    pins: *Widget,
    entries: std.ArrayList(*Entry) = .empty,
    writing: ?usize = null,
    /// Cards of removed comments, fading out.
    leaving: std.ArrayList(struct { card: *Widget, rect: gdk.Rectangle }) = .empty,
    gone: c_uint = 0,
    /// Cards fit beside the conversation.
    wide: bool = false,
    changed: c_uint = 0,
    /// Cards glide when comments change, but stay glued to the page while it scrolls.
    ease: bool = false,
    tick: c_uint = 0,
    frame_us: i64 = 0,
    /// Offers a comment on the passage under the pointer.
    plus: *gtk.Button,
    hover: ?struct { x: f64, y: f64, top: f64, line: f64, height: f64 } = null,
    /// The comment being written in a narrow pane, under its passage.
    below: *gtk.Revealer,
    editor: Card,

    pub fn init(tv: *TermView, column: *Widget) Margin {
        const gutter = gtk.Overlay.new();
        gutter.setChild(column);
        gutter.as(Widget).setVexpand(1);
        const cards = side(&placeCards);
        const pins = side(&placePins);
        gutter.addOverlay(cards);
        gutter.addOverlay(pins);
        const plus = gtk.Button.new();
        plus.setChild(icons.image(.comment, 16));
        const w = plus.as(Widget);
        w.as(gtk.Accessible).updateProperty(.label, "Comment on this passage", @as(c_int, -1));
        w.addCssClass("flat");
        w.addCssClass("rip-plus-note");
        w.setFocusOnClick(0);
        w.setCursorFromName("pointer");
        w.setVisible(0);
        w.setParent(pins);
        const editor = Card.init(tv);
        // It makes way for a picture of itself while it folds.
        _ = editor.root.as(gobject.Object).refSink();
        const below = fold.new(editor.root.as(Widget), .slide_down);
        // Survives the message it stands in being drawn again.
        _ = below.as(gobject.Object).refSink();
        below.as(Widget).addCssClass("md-review");
        below.as(Widget).addCssClass("rip-below");
        return .{ .tv = tv, .gutter = gutter, .cards = cards, .pins = pins, .plus = plus, .below = below, .editor = editor };
    }

    /// `self` has reached its final address.
    pub fn wire(self: *Margin) void {
        for ([_]*Widget{ self.cards, self.pins }) |w| w.as(gobject.Object).setData("rip-margin", self);
        _ = gtk.Overlay.signals.get_child_position.connect(self.gutter, *Margin, &place, self, .{});
        _ = gtk.Button.signals.clicked.connect(self.plus, *Margin, &comment, self, .{});
        const motion = gtk.EventControllerMotion.new();
        _ = gtk.EventControllerMotion.signals.motion.connect(motion, *Margin, &moved, self, .{});
        _ = gtk.EventControllerMotion.signals.leave.connect(motion, *Margin, &left, self, .{});
        self.gutter.as(Widget).addController(motion.as(gtk.EventController));
        // The cards stand over the empty side of the messages, which would scroll them there.
        for ([_]*Widget{ self.cards, self.pins }) |w| scrolling.attachAround(&Agent.of(self.tv).?.team, w);
    }

    pub fn deinit(self: *Margin) void {
        self.stop();
        self.leaving.deinit(gpa);
        for ([_]*Widget{ self.cards, self.pins }) |w| w.as(gobject.Object).setData("rip-margin", null);
        for (self.entries.items) |e| free(e);
        self.entries.deinit(gpa);
        self.below.as(gobject.Object).unref();
        self.editor.live.as(gobject.Object).unref();
        self.editor.root.as(gobject.Object).unref();
    }

    pub fn stop(self: *Margin) void {
        if (self.tick != 0) self.gutter.as(Widget).removeTickCallback(self.tick);
        self.tick = 0;
        if (self.changed != 0) _ = glib.Source.remove(self.changed);
        self.changed = 0;
        self.laid_out.stop();
        self.clear();
    }

    /// Fades a removed comment's card out where it was, under its neighbours that close the gap.
    fn fade(self: *Margin, e: *Entry) void {
        if (!e.placed or adw.getEnableAnimations(self.cards) == 0) return;
        const w = e.card.still() orelse return;
        _ = w.as(gobject.Object).ref();
        w.insertBefore(self.cards, self.cards.getFirstChild());
        w.getSizeRequest(null, &e.rect.f_height);
        self.leaving.append(gpa, .{ .card = w, .rect = e.rect }) catch {
            w.unparent();
            return w.as(gobject.Object).unref();
        };
        w.addCssClass("rip-gone");
        if (self.gone != 0) _ = glib.Source.remove(self.gone);
        self.gone = glib.timeoutAdd(150, &faded, self);
    }

    fn faded(data: ?*anyopaque) callconv(.c) c_int {
        const self: *Margin = @ptrCast(@alignCast(data.?));
        self.gone = 0;
        self.clear();
        self.cards.setVisible(@intFromBool(self.wide and self.entries.items.len != 0));
        return 0;
    }

    fn clear(self: *Margin) void {
        if (self.gone != 0) _ = glib.Source.remove(self.gone);
        self.gone = 0;
        for (self.leaving.items) |l| {
            l.card.unparent();
            l.card.as(gobject.Object).unref();
        }
        self.leaving.clearRetainingCapacity();
    }

    fn free(e: *Entry) void {
        e.at.clear();
        e.card.live.as(gobject.Object).unref();
        e.card.root.as(Widget).unparent();
        e.pin.as(Widget).unparent();
        gpa.destroy(e);
    }

    /// Show these comments. A card is followed by its passage, not its number,
    /// so removing one comment doesn't make the others trade places.
    pub fn update(self: *Margin, source: u64, wanted: []const Wanted, writing: ?usize) void {
        const moved_on = self.source != source;
        if (moved_on) self.leaveSource(source);
        self.writing = writing;
        for (self.entries.items) |e| e.seen = false;
        for (wanted) |w| {
            const e = for (self.entries.items) |e| {
                if (!e.seen and e.key == w.key) break e;
            } else self.add(w.key, !moved_on) orelse continue;
            e.seen = true;
            e.at.set(if (w.at) |at| at.as(gobject.Object) else null);
            e.byte = w.byte;
            e.number = w.number;
            e.card.show(w.number, w.text, writing == w.number);
            var buf: [16]u8 = undefined;
            e.pin.setLabel((std.fmt.bufPrintSentinel(&buf, "{d}", .{w.number}, 0) catch continue).ptr);
            accent(e.pin.as(Widget), w.number);
            e.pin.as(gobject.Object).setData("rip-note", @ptrFromInt(w.number));
        }
        var i: usize = 0;
        while (i < self.entries.items.len) {
            if (self.entries.items[i].seen) {
                i += 1;
                continue;
            }
            const e = self.entries.orderedRemove(i);
            self.fade(e);
            // Take the prompt's text field back before its card goes.
            if (e.card.field.as(Widget).getFirstChild() != null) if (Agent.of(self.tv)) |r| r.composer.lend(null);
            free(e);
        }
        self.ease = true;
        self.arrange();
    }

    /// Another text is open. Its cards are there with it, and those of the last one are gone.
    fn leaveSource(self: *Margin, source: u64) void {
        self.source = source;
        if (Agent.of(self.tv)) |r| r.composer.lend(null);
        fold.set(self.below, false, false);
        for (self.entries.items) |e| free(e);
        self.entries.clearRetainingCapacity();
        self.clear();
        self.leave();
        self.gutter.as(Widget).queueAllocate();
        self.laid_out.run(self.gutter.as(Widget), *Margin, &opened, self);
    }

    fn opened(_: *gdk.FrameClock, self: *Margin) callconv(.c) void {
        self.laid_out.stop();
        if (Agent.of(self.tv)) |r| r.reading.arrange(false);
    }

    /// Whether it is decided where the comments go.
    pub fn measured(self: *Margin) bool {
        return self.laid_out.clock == null;
    }

    fn add(self: *Margin, key: u64, appear: bool) ?*Entry {
        const e = gpa.create(Entry) catch return null;
        const pin = reading.button(self.tv, null, "note-edit", null, "", "Edit this comment", 1);
        e.* = .{ .key = key, .number = 0, .at = undefined, .byte = 0, .card = .init(self.tv), .pin = pin };
        e.at.init(null);
        self.entries.append(gpa, e) catch {
            gpa.destroy(e);
            return null;
        };
        pin.as(Widget).removeCssClass("flat");
        pin.as(Widget).addCssClass("rip-badge");
        pin.as(Widget).setParent(self.pins);
        e.card.root.as(Widget).setParent(self.cards);
        if (appear and adw.getEnableAnimations(self.cards) != 0) e.card.root.as(Widget).addCssClass("rip-new");
        return e;
    }

    /// Put the text field where the comment is, and the cards where they fit.
    pub fn arrange(self: *Margin) void {
        const r = Agent.of(self.tv) orelse return;
        self.cards.setVisible(@intFromBool(self.wide and (self.entries.items.len != 0 or self.leaving.items.len != 0)));
        const open = self.current();
        const closes = self.below.getRevealChild() != 0 and (open == null or self.wide);
        const last = if (closes) self.editor.still() else null;
        if (open) |e| {
            if (self.wide) r.composer.lend(e.card.field) else self.openBelow(e);
        } else r.composer.lend(null);
        if (closes) {
            if (last) |w| {
                // As in reading.css.
                w.setMarginTop(12);
                w.setMarginBottom(4);
                self.below.setChild(w);
            }
            fold.set(self.below, false, true);
        }
        self.queue();
    }

    fn current(self: *Margin) ?*Entry {
        const n = self.writing orelse return null;
        for (self.entries.items) |e| if (e.number == n) return e;
        return null;
    }

    fn openBelow(self: *Margin, e: *Entry) void {
        const r = Agent.of(self.tv).?;
        const obj = e.at.get() orelse return r.composer.lend(null);
        defer obj.unref();
        var after = gobject.ext.cast(Widget, obj) orelse return;
        const root = r.document();
        // Insert after the block, never inside a table cell, list marker or code panel.
        const parent = while (after.getParent()) |p| : (after = p) {
            if (p == root or p.hasCssClass("rip-passage") != 0 or p.hasCssClass("renux-markdown") != 0 or p.hasCssClass("md-list-item") != 0) break p;
        } else return r.composer.lend(null);
        const w = self.below.as(Widget);
        // The message it was open in is drawn again. That is no reason to open it once more.
        const again = self.below.getRevealChild() != 0 and w.getParent() == null;
        if (w.getPrevSibling() != after) {
            if (w.getParent()) |old| gobject.ext.cast(gtk.Box, old).?.remove(w);
            fold.set(self.below, false, false);
            var box = gobject.ext.cast(gtk.Box, parent) orelse return r.composer.lend(null);
            // Between two blocks, a closed comment would still leave the box's
            // space. Sharing one box with its passage, it takes none.
            if (parent != root and parent.hasCssClass("rip-passage") == 0) box = share(box, after);
            box.insertChildAfter(w, after);
        }
        if (self.below.getChild() != self.editor.root.as(Widget)) self.below.setChild(self.editor.root.as(Widget));
        self.editor.show(e.number, std.mem.span(e.card.text.getText()), true);
        r.composer.lend(self.editor.field);
        fold.set(self.below, true, !again);
    }

    /// The space a comment that is folding away still takes.
    pub fn closing(self: *Margin) f64 {
        const w = self.below.as(Widget);
        return if (self.below.getRevealChild() == 0 and w.getMapped() != 0) @floatFromInt(w.getHeight()) else 0;
    }

    /// The card that must stay in view while it opens or its text grows.
    pub fn growing(self: *Margin) ?*Widget {
        const w = self.below.as(Widget);
        return if (self.writing != null and !self.wide and w.getMapped() != 0) w else null;
    }

    pub fn queue(self: *Margin) void {
        if (self.cards.getVisible() != 0) self.cards.queueAllocate();
        self.pins.queueAllocate();
    }

    /// The page moved under the pointer.
    pub fn scrolled(self: *Margin) void {
        self.leave();
        self.queue();
    }

    fn place(overlay: *gtk.Overlay, child: *Widget, rect: *gdk.Rectangle, self: *Margin) callconv(.c) c_int {
        const r = Agent.of(self.tv) orelse return 0;
        const page = Page.of(r);
        const all = overlay.as(Widget).getWidth();
        var x: f64 = 0;
        var y: f64 = 0;
        const on_page = page.view.getVisible() != 0 and page.view.translateCoordinates(overlay.as(Widget), 0, 0, &x, &y) != 0;
        const start: c_int = @as(c_int, @intFromFloat(x)) + page.inset;
        const end = start - page.inset + page.end;
        rect.* = .{ .f_x = 0, .f_y = @intFromFloat(y), .f_width = 0, .f_height = if (on_page) page.view.getHeight() else 0 };
        // In the chat the messages' scroll bar is at the far side of the cards.
        const free_width = @max(0, all - end - @as(c_int, if (page.inset > 0) 14 else 0));
        const wide = on_page and free_width >= gap + min_card + 16;
        if (wide != self.wide) {
            self.wide = wide;
            if (self.changed == 0) self.changed = glib.idleAdd(&resized, self);
        }
        if (child == self.pins) {
            rect.f_width = start;
        } else {
            rect.f_x = end;
            rect.f_width = free_width;
            // There is room beside the prompt too, for a comment on the last line.
            if (page.inset == 0) rect.f_height = overlay.as(Widget).getHeight() - rect.f_y;
        }
        return 1;
    }

    fn resized(data: ?*anyopaque) callconv(.c) c_int {
        const self: *Margin = @ptrCast(@alignCast(data.?));
        self.changed = 0;
        if (Agent.of(self.tv)) |r| r.reading.arrange(true);
        return 0;
    }

    fn placeCards(w: *Widget, width: c_int, height: c_int, _: c_int) callconv(.c) void {
        const self: *Margin = @ptrCast(@alignCast(w.as(gobject.Object).getData("rip-margin") orelse return));
        const items = self.entries.items;
        const card_width = @min(320, width - gap - 16);
        for (items) |e| {
            const root = e.card.root.as(Widget);
            const line = if (card_width >= min_card) e.line(w) else null;
            root.setChildVisible(@intFromBool(line != null));
            // Its number sits level with the passage's first line.
            e.y = if (line) |l| l.y + l.height / 2 - 22 else -1e6;
            var min: c_int = 0;
            if (line != null) root.measure(.vertical, card_width, &min, &e.height, null, null);
            e.full = e.height + smooth.left(e.card.grows);
        }
        std.mem.sort(*Entry, items, {}, Entry.above);
        // The comment being written keeps its place and its neighbours make room.
        const fixed = for (items, 0..) |e, i| {
            if (self.writing == e.number) break i;
        } else 0;
        for (items[fixed..], fixed..) |e, i| {
            var top = e.y;
            if (i != fixed) {
                const before = items[i - 1];
                top = @max(top, before.y + before.target + @as(f64, @floatFromInt(before.full)) + 10);
            }
            e.target = top - e.y;
        }
        var i = fixed;
        while (i > 0) {
            i -= 1;
            const e = items[i];
            const h: f64 = @floatFromInt(e.full);
            e.target = @min(0, items[i + 1].y + items[i + 1].target - h - 10 - e.y);
        }
        // A card that would run off the end of the text stands a little higher, wherever
        // the page is scrolled to. So it never moves against its passage.
        const page = Page.of(Agent.of(self.tv).?);
        const adj = page.scroll.getVadjustment();
        var limit = @as(f64, @floatFromInt(height)) - 8 + adj.getUpper() - adj.getPageSize() - adj.getValue();
        i = if (self.current() != null) @min(fixed + 1, items.len) else items.len;
        while (i > 0) {
            i -= 1;
            const e = items[i];
            const h: f64 = @floatFromInt(e.full);
            e.target -= @max(0, e.y + e.target + h - limit);
            limit = @min(limit, e.y + e.target - 10);
        }
        const ease = self.ease and adw.getEnableAnimations(w) != 0;
        var moving = false;
        for (items) |e| {
            if (!ease or !e.placed) e.shift = e.target;
            if (e.shift != e.target) moving = true;
            e.placed = e.y > -1e5;
            if (!e.placed) continue;
            // It goes out of sight together with its number, at the end of the page.
            const seen = std.math.clamp((@as(f64, @floatFromInt(page.view.getHeight())) - e.y - 22) / 16, 0, 1);
            const root = e.card.root.as(Widget);
            if (root.getOpacity() != seen) root.setOpacity(seen);
            root.setCanTarget(@intFromBool(seen > 0));
            const top: c_int = @intFromFloat(@round(e.y + e.shift));
            e.rect = .{ .f_x = gap, .f_y = top, .f_width = card_width, .f_height = e.height };
            root.sizeAllocate(&e.rect, -1);
        }
        for (self.leaving.items) |*l| {
            var min: c_int = 0;
            l.card.measure(.vertical, l.rect.f_width, &min, null, null, null);
            l.card.sizeAllocate(&l.rect, -1);
        }
        if (!moving) {
            self.ease = false;
        } else if (self.tick == 0) {
            self.frame_us = w.getFrameClock().?.getFrameTime();
            self.tick = self.gutter.as(Widget).addTickCallback(&frame, self, null);
        }
    }

    fn frame(_: *Widget, clock: *gdk.FrameClock, data: ?*anyopaque) callconv(.c) c_int {
        const self: *Margin = @ptrCast(@alignCast(data.?));
        const now = clock.getFrameTime();
        // In step with a card that grows or shrinks beside them, see smooth.zig.
        const left_over = @exp2(-@as(f64, @floatFromInt(now - self.frame_us)) / 26_000);
        self.frame_us = now;
        var moving = false;
        for (self.entries.items) |e| {
            const rest = (e.target - e.shift) * left_over;
            e.shift = if (@abs(rest) < 0.5) e.target else e.target - rest;
            if (e.shift != e.target) moving = true;
        }
        self.cards.queueAllocate();
        if (!moving) self.tick = 0;
        return @intFromBool(moving);
    }

    fn placePins(w: *Widget, width: c_int, _: c_int, _: c_int) callconv(.c) void {
        const self: *Margin = @ptrCast(@alignCast(w.as(gobject.Object).getData("rip-margin") orelse return));
        const x = width - pin_size - 10;
        var taken = false;
        const items = self.entries.items;
        for (items) |e| {
            e.level = null;
            const l = (if (x >= 2) e.line(w) else null) orelse continue;
            e.level = l.y + (l.height - pin_size) / 2;
            if (!self.wide) e.y = l.y;
            if (self.hover) |h| if (self.pageY(w, h.top)) |top| {
                if (l.y + l.height > top and l.y < top + h.height) taken = true;
            };
        }
        std.mem.sort(*Entry, items, {}, Entry.pinAbove);
        var free_from: f64 = -1e6;
        for (items) |e| {
            e.pin.as(Widget).setChildVisible(@intFromBool(e.level != null));
            // Two can start on one line, and lines of code are lower than a number is high.
            const top = @max(e.level orelse continue, free_from);
            allocate(e.pin.as(Widget), x, top, pin_size);
            free_from = top + pin_size + 2;
        }
        const plus = self.plus.as(Widget);
        const top = if (self.hover) |h| self.pageY(w, h.top) else null;
        plus.setChildVisible(@intFromBool(top != null and !taken and x >= 2));
        if (plus.getChildVisible() != 0) allocate(plus, x - 2, top.? + (self.hover.?.line - 26) / 2, 26);
    }

    fn pageY(self: *Margin, w: *Widget, y: f64) ?f64 {
        const r = Agent.of(self.tv) orelse return null;
        var out: f64 = 0;
        return if (r.document().translateCoordinates(w, 0, y, null, &out) != 0) out else null;
    }

    fn moved(_: *gtk.EventControllerMotion, x: f64, y: f64, self: *Margin) callconv(.c) void {
        const r = Agent.of(self.tv) orelse return;
        const page = Page.of(r);
        const list = page.text;
        var lx: f64 = 0;
        var ly: f64 = 0;
        var sy: f64 = 0;
        const over = r.reading.selectable and r.reading.shown.reading and page.view.getMapped() != 0 and
            self.gutter.as(Widget).translateCoordinates(list, x, y, &lx, &ly) != 0 and
            self.gutter.as(Widget).translateCoordinates(page.view, x, y, null, &sy) != 0 and
            sy >= 0 and sy < @as(f64, @floatFromInt(page.view.getHeight())) and
            lx > -44 and lx < @as(f64, @floatFromInt(page.end));
        if (!over) return self.leave();
        // From the side, look for the text that starts nearest to it.
        const text: f64 = @floatFromInt(if (page.inset > 0) posts.indent - 8 else 0);
        const label, const at = for ([_]f64{ lx, text + 6, text + 34, text + 64 }) |px| {
            if (px >= 0) if (passages.pickedPassage(list, px, ly)) |l| break .{ l, px };
        } else return;
        if (r.reading.message(label.as(Widget)) == null) return self.leave();
        const box = caret.Box.at(list, label, 0) orelse return;
        if (self.hover) |h| if (h.top == box.y) return;
        self.hover = .{ .x = at, .y = ly, .top = box.y, .line = if (box.figure) pin_size else box.height, .height = if (box.figure) box.height else @floatFromInt(label.as(Widget).getHeight()) };
        self.plus.as(Widget).setVisible(1);
        self.pins.queueAllocate();
    }

    fn left(_: *gtk.EventControllerMotion, self: *Margin) callconv(.c) void {
        self.leave();
    }

    /// The button for a whole passage is for reading. Anywhere else, select the words.
    pub fn leave(self: *Margin) void {
        if (self.hover == null) return;
        self.hover = null;
        self.plus.as(Widget).setVisible(0);
    }

    fn comment(_: *gtk.Button, self: *Margin) callconv(.c) void {
        const r = Agent.of(self.tv) orelse return;
        const h = self.hover orelse return;
        _ = self.tv.widget().grabFocus();
        const label = passages.pickedPassage(r.document(), h.x, h.y) orelse return;
        const text = std.mem.span(label.getText());
        self.leave();
        reading.comment(self.tv, r.document(), .{ .label = label, .last = label, .start = 0, .end = @intCast(text.len), .quote = text, .context = "" });
    }
};

fn share(parent: *gtk.Box, passage: *Widget) *gtk.Box {
    const box = gtk.Box.new(.vertical, 0);
    box.as(Widget).addCssClass("rip-passage");
    parent.insertChildAfter(box.as(Widget), passage);
    _ = passage.as(gobject.Object).ref();
    defer passage.as(gobject.Object).unref();
    parent.remove(passage);
    box.append(passage);
    return box;
}

fn side(place: *const fn (*Widget, c_int, c_int, c_int) callconv(.c) void) *Widget {
    const w = gtk.Box.new(.vertical, 0).as(Widget);
    w.setLayoutManager(gtk.CustomLayout.new(null, &measure, place).as(gtk.LayoutManager));
    w.setOverflow(.hidden);
    return w;
}

fn measure(_: *Widget, _: gtk.Orientation, _: c_int, min: *c_int, nat: *c_int, mb: *c_int, nb: *c_int) callconv(.c) void {
    min.* = 0;
    nat.* = 0;
    mb.* = -1;
    nb.* = -1;
}

fn allocate(w: *Widget, x: c_int, y: f64, size: c_int) void {
    var min: c_int = 0;
    var nat: c_int = 0;
    w.measure(.horizontal, -1, &min, &nat, null, null);
    const width = @max(size, min);
    w.measure(.vertical, width, &min, &nat, null, null);
    w.sizeAllocate(&.{ .f_x = x, .f_y = @intFromFloat(@round(y)), .f_width = width, .f_height = @max(size, min) }, -1);
}

fn accent(w: *Widget, number: usize) void {
    for (accents) |class| w.removeCssClass(class.ptr);
    w.addCssClass(accents[(number -| 1) % accents.len].ptr);
}

/// Identifies a passage between frames while its comment's number may change.
pub fn identity(mark: json.Value) u64 {
    var hash = std.hash.Wyhash.init(0);
    const item = json.int(mark, "item") orelse 0;
    const occurrence = json.int(mark, "occurrence") orelse 1;
    hash.update(std.mem.asBytes(&item));
    hash.update(std.mem.asBytes(&occurrence));
    hash.update(json.str(mark, "quote") orelse "");
    return hash.final();
}
