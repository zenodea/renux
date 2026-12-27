//! The chat and the agents, laid out as Slack is: the places on the left, the
//! open one in the middle and a thread beside it. A narrow pane shows one of
//! them at a time. GTK owns the viewports; rip owns the destination, the
//! selection, the editor, the drafts and the confirmation. An agent's work
//! reuses the transcript.
const std = @import("std");
const gtk = @import("gtk");
const glib = @import("glib");
const gdk = @import("gdk");
const gobject = @import("gobject");
const adw = @import("adw");
const TermView = @import("../../terminal/termview.zig").TermView;
const json = @import("../../util/json.zig");
const passages = @import("../markdown/passages.zig");
const selection = @import("../markdown/selection.zig");
const media_limit = @import("../markdown/media.zig").max_images;
const scrolling = @import("../shared/scroll.zig");
const SoftEnd = @import("../shared/soft.zig").SoftEnd;
const parts = @import("parts.zig");
const theme = @import("theme.zig");
const posts = @import("posts.zig");
const Sidebar = @import("sidebar.zig").Sidebar;
const composer = @import("composer.zig");
const gpa = std.heap.c_allocator;
const Value = json.Value;
const Widget = gtk.Widget;
const label = parts.label;
const Columns = @import("columns.zig").Columns;
const Agent = @import("block.zig").Agent;
const line = parts.line;
const append = parts.append;
const number = parts.number;
const string = parts.string;
const flag = parts.flag;
const eql = parts.eql;
pub const css = @embedFile("team.css");

const Page = enum { agents, watch, places, channel, direct, messages, thread };

/// What the reader was looking at: this row, so far below the top of the page.
const Anchor = struct { key: u64, y: f64 };

/// A list of messages with its own scroll position. The team's own fields of
/// the same names are the column that the composer writes to; the other one
/// changes places with it, as a whole, when a thread opens or closes.
const Column = struct {
    view: *Widget,
    scroll: *gtk.ScrolledWindow,
    content: *gtk.Box,
    before: *gtk.Box,
    list: *gtk.Box,
    after: *gtk.Box,
    /// Goes along when the columns change places, for a flick knows only its own.
    motion: *scrolling.Motion = undefined,
    page: ?Page = null,
    destination: u64 = 0,
    rows: std.ArrayList(parts.Row) = .empty,
    limits: u64 = 0,
    selected: ?u64 = null,
    first: usize = 0,
    follow: bool = false,
    reveal: bool = false,
    /// The next growth is a new message: glide to it instead of jumping.
    glide: bool = false,
    /// Messages came or went. The page needs its place again, even at the same height.
    settling: bool = false,
    /// A comment opened at the end of the page. Go back there once it closes.
    returning: bool = false,
    anchor: ?Anchor = null,
    /// The height of the content and of the page that the anchor belongs to.
    upper: f64 = 0,
    height: f64 = 0,

    fn new(tv: *TermView) Column {
        const content = gtk.Box.new(.vertical, 4);
        content.as(Widget).addCssClass("team-list");
        const scroll = gtk.ScrolledWindow.new();
        scroll.setPolicy(.never, .automatic);
        scroll.as(Widget).setFocusable(0);
        scroll.setChild(content.as(Widget));
        // The reading caret is drawn over the content viewport, not the navigation bars.
        const overlay = gtk.Overlay.new();
        overlay.as(Widget).setVexpand(1);
        overlay.as(Widget).addCssClass("team-page");
        overlay.setChild(SoftEnd.new(scroll));
        const before = parts.stack(content, 3);
        const list = parts.stack(content, 4);
        const after = parts.stack(content, 3);
        content.as(gobject.Object).setData("rip-column", tv);
        selection.watch(content.as(Widget), content, &Team.selectionChanged);
        @import("terms.zig").watch(content.as(Widget), tv);
        @import("../markdown/caret.zig").attach(content.as(Widget), scroll);
        @import("../markdown/caret.zig").belongs(content.as(Widget), tv);
        _ = overlay.as(gobject.Object).refSink();
        return .{ .view = overlay.as(Widget), .scroll = scroll, .content = content, .before = before, .list = list, .after = after };
    }
};

/// The message box of a column that doesn't have the composer, which it looks like.
/// A click moves the composer there.
const Idle = struct {
    /// As high as the composer was, so that the messages above it don't move.
    root: *Widget,
    button: *gtk.Button,
    text: *gtk.Label,
    draft: *Widget,
    tools: composer.Look,

    fn new(tv: *TermView) Idle {
        const b = parts.action(tv, "", 0);
        const w = b.as(Widget);
        w.addCssClass("rip-prompt");
        w.addCssClass("team-idle");
        const look = composer.Look.new(b);
        const text = label("", "team-idle-text", false);
        text.as(Widget).setHexpand(1);
        look.line.append(text.as(Widget));
        const draft = label("Draft", "team-draft", false).as(Widget);
        look.line.append(draft);
        for ([_]*Widget{ text.as(Widget), draft }) |l| l.setValign(.start);
        w.setVexpand(1);
        const root = gtk.Box.new(.vertical, 4);
        root.as(Widget).addCssClass("rip-composer");
        // The line that says who is typing.
        root.append(label(" ", "rip-activity", false).as(Widget));
        root.append(w);
        root.as(Widget).setVexpand(0);
        return .{ .root = root.as(Widget), .button = b, .text = text, .draft = draft, .tools = look };
    }

    fn set(self: Idle, name: []const u8, arg: usize, title: []const u8, draft: bool) void {
        var buf: [300]u8 = undefined;
        parts.retarget(self.button, name, arg);
        parts.setLabel(self.text, std.fmt.bufPrint(&buf, "Message {s}", .{title[0..@min(title.len, 256)]}) catch "Message");
        self.draft.setVisible(@intFromBool(draft));
    }

    fn show(self: Idle, on: bool) void {
        self.root.setVisible(@intFromBool(on));
    }
};

pub const Team = struct {
    tv: *TermView,
    /// The head of the open page and, unless it is an agent's work, its messages.
    root: *Widget,
    head: *gtk.Box,
    /// Back, or the places in a narrow pane.
    nav: *gtk.Button,
    title: *gtk.Label,
    about: *gtk.Label,
    tools: *gtk.Box,
    /// The buttons of the composer's header that also belong to a team page.
    slot: *gtk.Box,
    tabs: *gtk.Box,
    offers: *gtk.Box,
    choices: *gtk.ScrolledWindow,
    note: *gtk.Label,
    notice: *gtk.ScrolledWindow,
    sidebar: Sidebar,
    /// The channel beside its open thread.
    left: *gtk.Box,
    left_title: *gtk.Label,
    left_about: *gtk.Label,
    left_idle: Idle,
    idle: Idle,

    view: *Widget,
    scroll: *gtk.ScrolledWindow,
    content: *gtk.Box,
    before: *gtk.Box,
    list: *gtk.Box,
    after: *gtk.Box,
    motion: *scrolling.Motion = undefined,
    page: ?Page = null,
    destination: u64 = 0,
    rows: std.ArrayList(parts.Row) = .empty,
    limits: u64 = 0,
    selected: ?u64 = null,
    first: usize = 0,
    follow: bool = false,
    reveal: bool = false,
    glide: bool = false,
    settling: bool = false,
    returning: bool = false,
    anchor: ?Anchor = null,
    upper: f64 = 0,
    height: f64 = 0,
    beside: Column,
    motions: [2]scrolling.Motion = .{ .{}, .{} },
    retired: bool = false,

    header: u64 = 0,
    suggestions: u64 = 0,
    offer: ?*Widget = null,
    laid_out: scrolling.AfterLayout = .{},
    tick: c_uint = 0,
    wired: bool = false,

    columns: Columns = undefined,
    clamp: ?*adw.Clamp = null,
    /// The column with the clamp in it and the comment cards around it.
    around: ?*Widget = null,
    box: ?*gtk.Box = null,
    bin: ?*adw.BreakpointBin = null,
    medium: ?*adw.Breakpoint = null,
    /// The style of rip's own page in a narrow pane.
    compact: ?*adw.Breakpoint = null,
    snug: ?*adw.Breakpoint = null,
    roomy: bool = false,
    /// Room for the places beside the page, and for a thread beside its channel.
    wide: bool = true,
    split: bool = true,
    /// rip sends the sidebar. An older one shows its places as a page of buttons.
    modern: bool = false,
    is_open: bool = false,
    has_beside: bool = false,
    beside_shown: bool = false,
    fade: ?*adw.Animation = null,
    /// What an empty composer says, as "Message #main".
    prompt: [300:0]u8 = @splat(0),
    /// This frame shows the same page as the one before it.
    steady: bool = false,
    /// The dictionary is open, and filtered in the prompt. The places have a prompt then too.
    searching: bool = false,

    pub fn init(tv: *TermView) Team {
        const root = gtk.Box.new(.vertical, 0);
        const w = root.as(Widget);
        w.setVisible(0);
        w.addCssClass("rip-team");
        const column = Column.new(tv);
        const head = parts.stack(root, 0);
        head.as(Widget).addCssClass("team-head");
        const bar = gtk.Box.new(.horizontal, 8);
        bar.as(Widget).addCssClass("team-bar");
        head.append(bar.as(Widget));
        const nav = parts.action(tv, "close", 0);
        nav.as(Widget).addCssClass("team-icon");
        nav.as(Widget).setValign(.center);
        bar.append(nav.as(Widget));
        const title, const about = titles(bar);
        const tools = gtk.Box.new(.horizontal, 6);
        tools.as(Widget).setValign(.center);
        bar.append(tools.as(Widget));
        const slot = gtk.Box.new(.horizontal, 0);
        slot.as(Widget).setHexpand(0);
        slot.as(Widget).setValign(.center);
        bar.append(slot.as(Widget));
        const tabs = gtk.Box.new(.horizontal, 18);
        tabs.as(Widget).addCssClass("team-tabs");
        head.append(tabs.as(Widget));
        root.append(column.view);
        const offers = gtk.Box.new(.vertical, 3);
        const choices = viewport(root, offers.as(Widget), 116);
        choices.as(Widget).addCssClass("team-choices");
        const note = label("", "team-note", true);
        const notice = viewport(root, note.as(Widget), 72);

        const left = gtk.Box.new(.vertical, 0);
        left.as(Widget).addCssClass("team-left");
        left.as(Widget).setHexpand(1);
        left.as(Widget).setVisible(0);
        const left_head = parts.stack(left, 0);
        left_head.as(Widget).addCssClass("team-head");
        const left_bar = gtk.Box.new(.horizontal, 8);
        left_bar.as(Widget).addCssClass("team-bar");
        left_head.append(left_bar.as(Widget));
        const left_title, const left_about = titles(left_bar);
        const beside = Column.new(tv);
        left.append(beside.view);
        const left_idle = Idle.new(tv);
        left.append(left_idle.root);
        const idle = Idle.new(tv);
        idle.show(false);
        return .{
            .tv = tv, .root = w, .head = head, .nav = nav, .title = title, .about = about, .tools = tools, .slot = slot, .tabs = tabs,
            .offers = offers, .choices = choices, .note = note, .notice = notice, .sidebar = Sidebar.init(tv),
            .left = left, .left_title = left_title, .left_about = left_about, .left_idle = left_idle, .idle = idle,
            .view = column.view, .scroll = column.scroll, .content = column.content, .before = column.before, .list = column.list, .after = column.after,
            .beside = beside,
        };
    }

    /// Puts the columns around the one that rip's own conversation is in.
    pub fn install(self: *Team, outer: *gtk.Overlay, clamp: *adw.Clamp, around: *Widget, box: *gtk.Box, compact: *adw.Breakpoint, snug: *adw.Breakpoint, prompt: *Widget) void {
        self.wired = true;
        self.compact = compact;
        self.snug = snug;
        self.clamp = clamp;
        self.around = around;
        self.box = box;
        self.columns.init(self.sidebar.root, self.left.as(Widget), around);
        const opacity = adw.PropertyAnimationTarget.new(around.as(gobject.Object), "opacity");
        const fade = adw.TimedAnimation.new(around, 0, 1, 140, opacity.as(adw.AnimationTarget));
        fade.setEasing(.ease_out_quad);
        self.fade = fade.as(adw.Animation);
        const bin = adw.BreakpointBin.new();
        bin.as(Widget).setSizeRequest(1, 1);
        bin.as(Widget).setVexpand(1);
        bin.setChild(self.columns.box);
        // The last one that fits wins.
        const medium = adw.Breakpoint.new(adw.BreakpointCondition.parse("max-width: 1079sp"));
        bin.addBreakpoint(medium);
        bin.addBreakpoint(adw.Breakpoint.new(adw.BreakpointCondition.parse("max-width: 759sp")));
        self.bin = bin;
        self.medium = medium;
        _ = gobject.Object.signals.notify.connect(bin, *Team, &resizedPane, self, .{ .detail = "current-breakpoint" });
        outer.setChild(bin.as(Widget));
        box.insertChildAfter(self.idle.root, prompt);
        // As low as the prompt is in a low or narrow pane.
        for ([_]Idle{ self.idle, self.left_idle }) |idle| compact.addSetters(idle.tools.line.as(gobject.Object), "height-request", @as(c_int, 24), @as(?*anyopaque, null));
        const r = Agent.of(self.tv).?;
        self.motion = &self.motions[0];
        self.beside.motion = &self.motions[1];
        for ([_]*gtk.ScrolledWindow{ gobject.ext.cast(gtk.ScrolledWindow, self.sidebar.root).?, self.choices }) |scroll| scrolling.attachPart(r, scroll, null);
        for ([_]*gtk.ScrolledWindow{ self.scroll, self.beside.scroll }, [_]*scrolling.Motion{ self.motion, self.beside.motion }) |scroll, motion| {
            scrolling.attachPart(r, scroll, motion);
            _ = gtk.Adjustment.signals.changed.connect(scroll.getVadjustment(), *Team, &resized, self, .{});
            _ = gtk.Adjustment.signals.value_changed.connect(scroll.getVadjustment(), *Team, &scrolled, self, .{});
        }
        _ = gtk.Adjustment.signals.changed.connect(self.choices.getVadjustment(), *Team, &resized, self, .{});
    }

    fn selectionChanged(data: ?*anyopaque) void {
        const content: *gtk.Box = @ptrCast(@alignCast(data.?));
        const tv: *TermView = @ptrCast(@alignCast(content.as(gobject.Object).getData("rip-column").?));
        const r = Agent.of(tv) orelse return;
        if (!r.retired and r.document() != r.list.as(Widget)) r.reading.selectionChanged(content.as(Widget));
    }

    /// The messages on this page, and where a comment on them is written.
    pub const Source = struct {
        view: *Widget,
        rows: []const parts.Row,
        first: usize,
        destination: u64,
        /// The box that moves the composer there first.
        box: ?*gtk.Button = null,
    };

    pub fn messagesIn(self: *Team, document: *Widget) ?Source {
        if (document == self.content.as(Widget)) {
            const preview = self.page == .places and self.idle.root.getVisible() != 0;
            if (!preview and self.page != .messages and self.page != .thread) return null;
            return .{ .view = self.view, .rows = self.rows.items, .first = self.first, .destination = self.destination, .box = if (preview) self.idle.button else null };
        }
        if (document != self.beside.content.as(Widget) or !self.isBeside()) return null;
        return .{ .view = self.beside.view, .rows = self.beside.rows.items, .first = self.beside.first, .destination = self.beside.destination, .box = self.left_idle.button };
    }

    pub fn deinit(self: *Team) void {
        if (self.wired) self.columns.deinit();
        self.wired = false;
        self.retired = true;
        if (self.tick != 0) self.root.removeTickCallback(self.tick);
        self.laid_out.stop();
        if (self.fade) |fade| fade.as(gobject.Object).unref();
        self.rows.deinit(gpa);
        self.beside.rows.deinit(gpa);
        self.sidebar.deinit();
        self.view.as(gobject.Object).unref();
        self.beside.view.as(gobject.Object).unref();
    }

    /// With `scroll` and `motion`, what a scroll beside the messages needs to move them.
    pub fn zoom(self: *Team, steps: f64) void {
        Agent.of(self.tv).?.zoom(steps);
    }

    /// Where the row of this button is in rip's list now.
    pub fn place(self: *Team, button: *Widget) ?usize {
        for ([_][]const parts.Row{ self.rows.items, self.beside.rows.items }) |rows|
            for (rows) |row| if (row.widget == button or button.isAncestor(row.widget) != 0) return row.at;
        return self.sidebar.place(button);
    }

    /// The server won't move an already selected task. The viewport can still
    /// be many replies below it after a manual scroll.
    pub fn pressed(self: *Team, name: []const u8) void {
        if (eql(name, "first") and self.first == 0 and self.rows.items.len > 0 and self.selected == self.rows.items[0].key)
            scrolling.by(self.motion, self.scroll, -self.scroll.getVadjustment().getUpper());
        if (eql(name, "latest")) self.follow = true;
    }

    fn isBeside(self: *Team) bool {
        return self.left.as(Widget).getVisible() != 0;
    }

    fn swap(self: *Team) void {
        inline for (comptime std.meta.fieldNames(Column)) |name| std.mem.swap(@FieldType(Column, name), &@field(self, name), &@field(self.beside, name));
    }

    /// The messages keep their widgets and their place on the screen when they
    /// move from under the composer to the column beside it, and back.
    fn exchange(self: *Team) void {
        scrolling.cancel(self.motion, self.scroll);
        scrolling.cancel(self.beside.motion, self.beside.scroll);
        const root = gobject.ext.cast(gtk.Box, self.root).?;
        root.remove(self.view);
        self.left.remove(self.beside.view);
        self.swap();
        root.insertChildAfter(self.view, self.head.as(Widget));
        self.left.insertChildAfter(self.beside.view, self.left.as(Widget).getFirstChild());
    }

    pub fn update(self: *Team, frame: Value) void {
        const data = json.get(frame, "team");
        const page = std.meta.stringToEnum(Page, string(data, "page")) orelse std.meta.stringToEnum(Page, string(data, "kind"));
        self.root.setVisible(@intFromBool(page != null));
        const p = page orelse {
            self.steady = !self.is_open;
            if (self.is_open) self.close();
            return;
        };
        const r = Agent.of(self.tv).?;
        const team = data.?;
        const side = json.get(frame, "sidebar");
        const modern = json.isObject(side);
        const next = json.get(frame, "beside");
        const beside: ?Value = if (json.isObject(next)) next else null;
        if (!self.is_open or self.modern != modern) {
            // The places are to the left of everything, so rip's own header has no part in it.
            const header = r.composer.header;
            const box = self.box.?;
            const inside = header.getParent() == self.slot.as(Widget);
            if (modern != inside) {
                _ = header.as(gobject.Object).ref();
                defer header.as(gobject.Object).unref();
                if (modern) {
                    box.remove(header);
                    self.slot.append(header);
                } else {
                    self.slot.remove(header);
                    box.insertChildAfter(header, null);
                }
            }
            r.composer.chat.as(Widget).setVisible(@intFromBool(!modern));
        }
        self.modern = modern;
        self.is_open = true;
        self.has_beside = p == .thread and beside != null;
        self.view.setVisible(@intFromBool(p != .watch));
        self.root.setVexpand(@intFromBool(p != .watch));

        // Among the places, the page is a preview of the one that is picked.
        const preview = p == .places and modern;
        const source = if (preview) beside orelse Value{ .null = {} } else team;
        const project = string(team, "project");
        const want = target(project, p, source);
        const other = if (self.has_beside) target(project, .messages, beside.?) else 0;
        const opening = other != 0 and self.destination == other and want != other;
        if (postsOf(self.page orelse .agents) and !self.isBeside() and r.composer.frame.as(Widget).getHeight() > 60) {
            for ([_]Idle{ self.idle, self.left_idle }) |idle| idle.root.setSizeRequest(-1, r.composer.frame.as(Widget).getHeight());
        }
        const returning = !opening and self.destination != want and self.beside.destination == want;
        if (opening or returning) self.exchange();
        const changed = self.page != p or self.destination != want;
        const searching = json.isObject(json.get(frame, "vocabulary"));
        self.steady = !changed and searching == self.searching;
        self.searching = searching;

        for ([_]Idle{ self.idle, self.left_idle }) |idle| idle.tools.set(json.get(team, "tools"));
        self.sidebar.update(side orelse .{ .null = {} });
        self.navigation(team, side, beside, p);
        const note = string(team, "note");
        // The question is next to its own buttons.
        const asks = for (json.array(side, "agents")) |agent| {
            if (flag(agent, "closing")) break true;
        } else false;
        self.notice.as(Widget).setVisible(@intFromBool(note.len > 0 and !asks));
        parts.setLabel(self.note, note);
        self.updateOffers(team, p, changed);
        if (p != .watch) self.fill(source, p, want, if (returning) .resized else .main);
        self.page = p;
        if (self.has_beside) {
            self.swap();
            self.fill(beside.?, .messages, other, if (opening) .resized else .beside);
            self.page = .messages;
            self.swap();
        }
        self.arrange();
        // A changed selection can replace a row without changing the list
        // height. Wait for its allocation even when the adjustment is silent.
        if (self.tick == 0 and (self.settling or self.beside.settling or self.offer != null)) self.tick = self.root.addTickCallback(&allocated, self, null);
    }

    fn close(self: *Team) void {
        self.is_open = false;
        self.has_beside = false;
        self.idle.show(false);
        const r = Agent.of(self.tv).?;
        const header = r.composer.header;
        if (header.getParent() == self.slot.as(Widget)) {
            _ = header.as(gobject.Object).ref();
            defer header.as(gobject.Object).unref();
            self.slot.remove(header);
            self.box.?.insertChildAfter(header, null);
            r.composer.chat.as(Widget).setVisible(1);
        }
        for (0..2) |_| {
            _ = parts.sync(self.list, &self.rows, &.{}, self);
            self.page = null;
            self.destination = 0;
            self.follow = false;
            self.selected = null;
            self.anchor = null;
            self.swap();
        }
        self.arrange();
    }

    fn resizedPane(_: *adw.BreakpointBin, _: *gobject.ParamSpec, self: *Team) callconv(.c) void {
        if (!self.wired) return;
        const now = self.bin.?.getCurrentBreakpoint();
        self.wide = now == null or now == self.medium;
        self.split = now == null;
        self.arrange();
    }

    /// Which columns have a place, for the page that is open and the room there is.
    fn arrange(self: *Team) void {
        const team = self.is_open and self.modern;
        const places = team and self.page == .places and !self.searching;
        const only_places = places and !self.wide;
        const beside = team and self.has_beside and self.split;
        const side = self.sidebar.root;
        side.setVisible(@intFromBool(team and (self.wide or places)));
        self.left.as(Widget).setVisible(@intFromBool(beside));
        const clamp = self.clamp.?;
        const around = self.around.?;
        around.setVisible(@intFromBool(!only_places));
        if (Agent.of(self.tv)) |r| r.reading.words.setVisible(@intFromBool(!beside));
        // It comes and goes a frame late. The thread's column does without it,
        // so that nothing shifts when a thread opens or closes.
        const roomy = team and self.split;
        if (self.roomy != roomy) {
            self.roomy = roomy;
            self.compact.?.setCondition(adw.BreakpointCondition.parse(if (roomy) "max-height: 420sp" else "max-width: 510sp or max-height: 420sp"));
            self.snug.?.setCondition(adw.BreakpointCondition.parse(if (roomy) "max-width: 1px" else "max-width: 860sp"));
        }
        const width: c_int = if (team) 100000 else 930;
        clamp.setMaximumSize(width);
        clamp.setTighteningThreshold(if (team) width else 740);
        parts.style(clamp.as(Widget), "team-main", team);
        parts.style(clamp.as(Widget), "team-near", team and !self.wide);

        if (self.beside_shown != beside) {
            self.beside_shown = beside;
            // Fades in, over the end of the channel's lines. No style does this: with another class
            // on the column, GTK would work out the style of everything in it again.
            if (beside) self.fade.?.play() else self.fade.?.skip();
        }

        // Back from a thread to its channel, or to the places when they have no room.
        // Beside its channel, a thread closes from there too: the buttons at the
        // other end belong to the pane, and stay under the pointer where they were.
        const thread = self.page == .thread and self.has_beside;
        const asking = self.page == .channel or self.page == .direct;
        const legacy_top = !self.modern and (self.page == .places or self.page == .agents);
        const show = if (!self.modern) !legacy_top else thread or asking or !self.wide;
        self.nav.as(Widget).setVisible(@intFromBool(show));
        if (!self.modern) {
            parts.retarget(self.nav, "close", 0);
            self.nav.setIconName("go-previous-symbolic");
            parts.hint(self.nav.as(Widget), if (self.page == .watch) "Back to agents" else if (self.page == .thread) "Back to chat" else "Back to channels");
        } else if (thread or asking) {
            parts.retarget(self.nav, if (thread) "close-thread" else "close", 0);
            self.nav.setIconName(if (beside) "window-close-symbolic" else "go-previous-symbolic");
            parts.hint(self.nav.as(Widget), if (beside) "Close the thread" else if (thread) "Back to the channel" else "Back");
        } else {
            const project = self.sidebar.channels.rows.items.len > 0;
            parts.retarget(self.nav, if (project) "places" else "back", 0);
            self.nav.setIconName(if (project) "open-menu-symbolic" else "go-previous-symbolic");
            parts.hint(self.nav.as(Widget), if (project) "Channels and agents" else "Return to rip");
        }
    }

    /// The agent whose messages or work are open.
    fn agentOf(side: ?Value) ?Value {
        for (json.array(side, "agents")) |agent| if (flag(agent, "selected")) return agent;
        return null;
    }

    /// The head of the page. Only what a press can change makes new buttons.
    fn navigation(self: *Team, team: Value, side: ?Value, beside: ?Value, p: Page) void {
        const agent = agentOf(side);
        const thread = p == .thread and beside != null;
        const preview = p == .places and beside != null;
        const project = string(side, "title");
        const title = if (thread) "Thread" else if (agent != null and p != .agents) string(agent, "title") else if (preview) string(beside, "title") else if (p == .direct and self.modern) "New message" else string(team, "title");
        parts.setLabel(self.title, title);
        theme.person(self.title.as(Widget), if (agent != null and !thread and p != .agents) title else "");
        var buf: [600]u8 = undefined;
        const total = number(team, "total");
        const about = if (thread) string(beside, "title") else if (p == .agents)
            (if (!self.modern) (std.fmt.bufPrint(&buf, "{d} {s}", .{ total, if (total == 1) @as([]const u8, "agent") else "agents" }) catch "") else project)
        else if (agent != null and flag(agent, "lead"))
            (std.fmt.bufPrint(&buf, "Leads this project · {s}", .{string(agent, "state")}) catch "")
        else if (agent != null) string(agent, "about")
        else if (preview) string(beside, "about") else if (p == .watch) string(team, "detail") else string(team, "about");
        parts.setLabel(self.about, about);
        Agent.of(self.tv).?.theme.members(self.about);
        @memset(&self.prompt, 0);
        _ = std.fmt.bufPrint(&self.prompt, "{s}{s}", if (thread) .{ "Reply…", "" } else .{ "Message ", title[0..@min(title.len, 256)] }) catch {};
        if (thread) {
            parts.setLabel(self.left_title, string(beside, "title"));
            parts.setLabel(self.left_about, string(beside, "about"));
            Agent.of(self.tv).?.theme.members(self.left_about);
            self.left_idle.set("close-thread", 0, string(beside, "title"), flag(beside, "draft"));
        }
        const worker = agent != null and !flag(agent, "lead") and (p == .watch or (p == .thread and !thread));
        const at = number(agent, "at");
        if (preview) {
            for (json.array(side, "places")) |place_row| if (flag(place_row, "selected")) self.idle.set("place", number(place_row, "at"), title, flag(beside, "draft"));
        } else if (p == .watch and worker) self.idle.set("message", at, title, flag(agent, "draft"));
        self.idle.show(self.modern and !self.searching and ((preview and !flag(team, "old")) or (p == .watch and worker and flag(agent, "message"))));

        const state = string(json.get(team, "task"), "state");
        const review = p == .thread and !flag(team, "old") and eql(state, "blocked") and number(team, "first") > 0;
        var hash = std.hash.Wyhash.init(3);
        hash.update(std.mem.asBytes(&[_]usize{ @intFromBool(worker), at, @intFromBool(p == .watch), @intFromBool(flag(agent, "stoppable")), @intFromBool(flag(agent, "closing")), @intFromBool(flag(agent, "message")), @intFromBool(flag(team, "old")), @intFromBool(review) }));
        hash.update(string(agent, "name"));
        const now = hash.final();
        if (now == self.header) return;
        self.header = now;
        parts.clear(self.tools);
        parts.clear(self.tabs);
        self.tabs.as(Widget).setVisible(@intFromBool(worker));
        if (flag(team, "old")) self.tools.append(label("Read only", "team-pill", false).as(Widget));
        // A pending choice may be attached to a root hundreds of replies above
        // the current viewport. Keep it reachable.
        if (review) self.tool("Decision", "first", 0, "Go to the question that waits for you", "asks");
        if (!worker) return;
        if (flag(agent, "closing")) {
            const question = label("Remove this agent? Its checkout, branch and workers go with it.", "team-question", true);
            question.as(Widget).setHexpand(1);
            self.tabs.append(question.as(Widget));
            const answers = gtk.Box.new(.horizontal, 6);
            answers.as(Widget).setValign(.center);
            answers.append(self.control("Keep", "keep", at, "Keep the agent", ""));
            answers.append(self.control("Remove", "confirm", at, "Remove the agent for good", "team-danger"));
            self.tabs.append(answers.as(Widget));
            return;
        }
        // What stops, resumes or removes an agent is in the list of all agents.
        if (flag(agent, "message")) self.tab("Messages", "message", at, p != .watch);
        self.tab("Activity", "activity", at, p == .watch);
    }

    fn tool(self: *Team, text: [*:0]const u8, name: []const u8, arg: usize, tip: [*:0]const u8, class: [*:0]const u8) void {
        self.tools.append(self.control(text, name, arg, tip, class));
    }

    /// The line over the composer says who is typing here.
    pub fn keepsLine(self: *Team) bool {
        return self.is_open and self.modern and self.page != null and (postsOf(self.page.?) or self.searching);
    }

    /// What the empty composer under this page says.
    pub fn placeholder(self: *Team) [:0]const u8 {
        return std.mem.span(@as([*:0]const u8, &self.prompt));
    }

    fn control(self: *Team, text: [*:0]const u8, name: []const u8, arg: usize, tip: [*:0]const u8, class: [*:0]const u8) *Widget {
        const b = parts.action(self.tv, name, arg);
        b.setLabel(text);
        b.as(Widget).addCssClass("team-control");
        if (std.mem.span(class).len > 0) b.as(Widget).addCssClass(class);
        parts.hint(b.as(Widget), tip);
        return b.as(Widget);
    }

    fn tab(self: *Team, text: [*:0]const u8, name: []const u8, arg: usize, on: bool) void {
        const b = parts.action(self.tv, if (on) "" else name, arg);
        b.setLabel(text);
        b.as(Widget).addCssClass("team-tab");
        parts.style(b.as(Widget), "active", on);
        self.tabs.append(b.as(Widget));
    }

    /// The rows of the column that is swapped in. `resized`: it was on the
    /// screen already, and a thread beside it opens or closes now.
    fn fill(self: *Team, data: Value, p: Page, want: u64, side: enum { main, beside, resized }) void {
        const changed = self.destination != want or (self.page != p and !(postsOf(p) and self.page != null and postsOf(self.page.?)));
        if (changed) _ = parts.sync(self.list, &self.rows, &.{}, self);
        self.destination = want;
        const rows = json.array(data, "rows");
        const n = @min(64, rows.len);
        const first = number(data, "first");
        var hash = std.hash.Wyhash.init(5);
        hash.update(std.mem.asBytes(&[_]usize{ @backingInt(p), n, first, number(data, "total"), number(data, "unread"), number(data, "profiles"), @intFromBool(flag(data, "old")), @intFromBool(flag(data, "blocked")), @intFromBool(flag(data, "more")), @intFromBool(self.modern) }));
        const limits = hash.final();
        if (changed or limits != self.limits) {
            self.limits = limits;
            self.edges(data, p, n);
        }
        const was = self.rows.items.len;
        const last = if (was > 0) self.rows.items[was - 1].key else 0;
        const made = parts.sync(self.list, &self.rows, rows[0..n], self);
        if (made > 0 or was != n) self.settling = true;
        // Something was said while this is on the screen.
        if (!changed and made > 0 and was > 0 and n > 0 and self.rows.items[n - 1].key != last and self.content.as(Widget).getMapped() != 0) {
            self.glide = true;
            if (adw.getEnableAnimations(self.root) != 0) self.rows.items[n - 1].widget.addCssClass("rip-new");
        }
        var selected: ?u64 = null;
        for (rows[0..n], self.rows.items) |row, shown| if (flag(row, "selected")) {
            selected = shown.key;
        };
        if (changed) {
            self.anchor = null;
            self.returning = false;
            self.follow = selected == null and (postsOf(p) or (p == .places and self.modern));
            self.reveal = true;
        } else if (side == .main and self.selected != selected) {
            self.reveal = selected != null;
            if (selected != null) self.follow = false;
        } else if (side == .resized or (side == .beside and self.selected != selected)) {
            // The message whose thread opened stays under the pointer.
            if (selected) |key_of| if (self.anchorAt(key_of)) |anchor| {
                self.anchor = anchor;
                self.follow = false;
            };
        }
        self.selected = selected;
        self.first = first;
        if (self.reveal) self.settling = true;
    }

    fn edges(self: *Team, data: Value, p: Page, count: usize) void {
        parts.clear(self.before);
        parts.clear(self.after);
        const first = number(data, "first");
        const total = number(data, "total");
        const old = flag(data, "old");
        switch (p) {
            .watch => {},
            .agents => if (total == 0) {
                append(self.before, "No subagents are running.", "team-empty");
                if (count > 0) append(self.before, "Available profiles", "team-section-name");
                if (number(data, "profiles") > count) append(self.after, "More profiles in the terminal", "rip-muted");
            } else {
                if (first != 0) self.more(self.before, "Previous agents", "worker", first - 1);
                if (first +| count < total) self.more(self.after, "More agents", "worker", first +| count);
            },
            .places => if (self.modern) self.edges(data, .messages, count) else {
                if (!old) {
                    const tools = line(self.before);
                    self.more(tools, "New channel", "channel", 0);
                    self.more(tools, "Message agent", "direct", 0);
                    if (flag(data, "blocked")) self.more(self.before, "Review a blocked task", "blocked", 0);
                    if (number(data, "unread") > 0) self.more(self.before, "Open unread messages", "unread", 0);
                }
                if (first > 0) self.more(self.before, "Earlier conversations", "earlier", 0);
                if (flag(data, "more")) self.more(self.after, "More conversations", "later", 0);
            },
            .channel => append(self.before, "Enter a name followed by the agents to invite, for example: design @main @reviewer", "team-empty"),
            .direct => append(self.before, "Choose an agent or enter their name.", "team-empty"),
            .messages, .thread => {
                if (count == 0) append(self.before, "No messages yet.", "team-empty");
                // They move the column that the composer writes to. The other one opens first.
                if (self.list.as(Widget).isAncestor(self.root) == 0 or self.page == .places) return;
                if (first > 0) {
                    if (p == .thread) self.more(self.before, "First message", "first", 0);
                    self.more(self.before, "Earlier messages", "earlier", 0);
                }
                if (first +| count < total) {
                    self.more(self.after, "Newer messages", "later", 0);
                    self.more(self.after, "Jump to latest", "latest", 0);
                }
            },
        }
    }

    fn more(self: *Team, parent: *gtk.Box, text: [*:0]const u8, name: []const u8, arg: usize) void {
        const b = parts.action(self.tv, name, arg);
        b.setLabel(text);
        b.as(Widget).addCssClass("team-quiet");
        b.as(Widget).setHalign(.center);
        parent.append(b.as(Widget));
    }

    pub fn key(_: *Team, row: Value) u64 {
        const kind = string(row, "kind");
        var hash = std.hash.Wyhash.hash(number(row, "seq"), kind);
        // A message has a number of its own. Whatever has none is told apart by its name.
        if (!eql(kind, "post")) hash = std.hash.Wyhash.hash(std.hash.Wyhash.hash(hash, string(row, "title")), string(row, "destination"));
        return hash;
    }

    pub fn make(self: *Team, row: Value) *Widget {
        const kind = string(row, "kind");
        if (eql(kind, "post")) {
            var syntax: usize = 4;
            var media: usize = media_limit;
            return posts.render(self.tv, row, &syntax, &media);
        }
        if (eql(kind, "worker")) return self.workerCard(row);
        const box = gtk.Box.new(.vertical, 5);
        const title = string(row, "title");
        var buf: [128]u8 = undefined;
        if (eql(kind, "place")) {
            const button = parts.action(self.tv, "place", null);
            button.as(Widget).addCssClass("team-row");
            button.setChild(box.as(Widget));
            const bar = line(box);
            const name = label(title, "rip-title", false);
            name.as(Widget).setHexpand(1);
            bar.append(name.as(Widget));
            if (flag(row, "draft")) append(bar, "Draft", "team-draft");
            const blocked = number(row, "blocked");
            if (blocked > 0) append(bar, std.fmt.bufPrint(&buf, "{d} blocked", .{blocked}) catch "", "team-note");
            const unread = number(row, "unread");
            if (unread > 0) append(bar, std.fmt.bufPrint(&buf, "{d} new", .{unread}) catch "", "team-link");
            if (json.str(row, "preview")) |preview| box.append(label(preview, "rip-muted", false).as(Widget));
            return button.as(Widget);
        }
        if (eql(kind, "profile")) {
            box.as(Widget).addCssClass("team-worker");
            append(box, title, "rip-title");
            append(box, string(row, "text"), "rip-muted");
        } else append(box, title, "team-section-name");
        return box.as(Widget);
    }

    fn workerCard(self: *Team, row: Value) *Widget {
        const box = gtk.Box.new(.horizontal, 12);
        box.as(Widget).addCssClass("team-worker");
        const title = string(row, "title");
        box.append(parts.face(title, "team-face-post"));
        const info = parts.stack(box, 2);
        info.as(Widget).setHexpand(1);
        const heading = line(info);
        heading.append(parts.person(title, "team-name"));
        append(heading, string(row, "status"), if (flag(row, "running")) "team-going" else "team-time");
        append(info, string(row, "text"), "team-purpose");
        // In place of a line, so that a press never moves the agents below.
        if (flag(row, "closing")) append(info, "Its checkout, branch and workers go with it.", "team-question") else append(info, string(row, "detail"), "team-time");
        append(info, string(row, "cut"), "team-note");
        const buttons = gtk.Box.new(.horizontal, 6);
        buttons.as(Widget).setMarginTop(6);
        info.append(buttons.as(Widget));
        const Button = struct { [*:0]const u8, []const u8, [*:0]const u8 };
        const list: []const Button = if (flag(row, "closing")) &.{ .{ "Keep agent", "worker", "" }, .{ "Remove it", "confirm", "team-danger" } } else if (flag(row, "stoppable"))
            &.{ .{ "Activity", "watch", "" }, .{ "Message", "message", "" }, .{ "Stop", "halt", "team-danger" }, .{ "Remove…", "remove", "" } }
        else
            &.{ .{ "Activity", "watch", "" }, .{ "Message", "message", "" }, .{ "Resume", "continue", "" }, .{ "Remove…", "remove", "" } };
        for (list) |b| {
            if (eql(b[1], "message") and !flag(row, "message")) continue;
            const button = parts.action(self.tv, b[1], null);
            button.setLabel(b[0]);
            button.as(Widget).addCssClass("team-control");
            if (std.mem.span(b[2]).len > 0) button.as(Widget).addCssClass(b[2]);
            buttons.append(button.as(Widget));
        }
        return box.as(Widget);
    }

    fn updateOffers(self: *Team, team: Value, page: Page, changed: bool) void {
        // They come out from under the prompt. An older rip only lists them here.
        const offers = if (json.isObject(json.get(team, "menu"))) &.{} else json.array(team, "offers");
        const source = std.json.Stringify.valueAlloc(gpa, offers, .{}) catch return;
        defer gpa.free(source);
        const hash = std.hash.Wyhash.hash(7, source);
        if (!changed and self.suggestions == hash) return;
        self.suggestions = hash;
        self.offer = null;
        parts.clear(self.offers);
        self.choices.as(Widget).setVisible(@intFromBool(offers.len != 0));
        self.choices.setMaxContentHeight(if (page == .direct) 300 else 116);
        for (offers[0..@min(offers.len, 9)]) |offer| {
            const button = parts.action(self.tv, "offer", number(offer, "at"));
            button.setChild(label(string(offer, "title"), "rip-title", false).as(Widget));
            const w = button.as(Widget);
            if (flag(offer, "selected")) {
                w.addCssClass("team-selected");
                self.offer = w;
            }
            self.offers.append(w);
        }
    }

    fn allocated(_: *Widget, _: *gdk.FrameClock, data: ?*anyopaque) callconv(.c) c_int {
        const self: *Team = @ptrCast(@alignCast(data.?));
        self.tick = 0;
        resized(self.scroll.getVadjustment(), self);
        return 0;
    }

    fn resized(_: *gtk.Adjustment, self: *Team) callconv(.c) void {
        if (self.wired) self.laid_out.run(self.root, *Team, &settle, self);
    }

    fn scrolled(adj: *gtk.Adjustment, self: *Team) callconv(.c) void {
        if (!self.wired) return;
        const other = adj != self.scroll.getVadjustment();
        if (other) self.swap();
        defer if (other) self.swap();
        // GTK moves the page itself while it lays out something shorter. That is not the reader.
        if (adj.getUpper() != self.upper or adj.getPageSize() != self.height) return;
        self.hold(!other);
    }

    fn settle(_: *gdk.FrameClock, self: *Team) callconv(.c) void {
        self.laid_out.stop();
        if (self.root.getMapped() == 0 or self.tick != 0) return;
        if (self.offer) |w| revealChild(self.choices, self.offers, w);
        self.put(true);
        if (self.left.as(Widget).getMapped() == 0) return;
        self.swap();
        self.put(false);
        self.swap();
    }

    /// The page after its messages changed or got another width: at the newest
    /// message, or with the same message where it was. `composing`: the prompt is under it.
    fn put(self: *Team, composing: bool) void {
        const motion = self.motion;
        const adj = self.scroll.getVadjustment();
        self.upper = adj.getUpper();
        self.height = adj.getPageSize();
        const glide = self.glide or motion.tick != 0;
        self.glide = false;
        self.settling = false;
        const r = Agent.of(self.tv).?;
        const writing = if (r.margin.growing()) |w| (if (w.isAncestor(self.content.as(Widget)) != 0) w else null) else null;
        if (writing) |w| {
            // As in rip's own conversation: the page only moves once the comment reaches the end of it.
            const returning = self.follow or self.returning;
            if (self.top(w)) |y| scrolling.keep(self.scroll, y, y + @as(f64, @floatFromInt(w.getHeight())) + 12);
            self.reveal = false;
            self.hold(composing);
            self.returning = returning;
            return;
        }
        const back = self.returning;
        if (back) self.follow = true;
        self.returning = false;
        if (self.follow) {
            // From where the messages are on the screen. The oldest one may have made room for the new one.
            if (glide and motion.tick == 0) if (self.anchor) |anchor| if (self.rowTop(anchor.key)) |y| {
                adj.setValue(y - anchor.y);
                self.follow = true;
            };
            const end = if (composing) r.finalEnd(adj) else r.pageEnd(adj);
            r.toEnd(motion, self.scroll, end, glide or back);
        } else if (self.anchor) |anchor| {
            if (self.rowTop(anchor.key)) |y| {
                const value = y - anchor.y;
                if (motion.tick == 0 and @abs(value - adj.getValue()) >= 1) adj.setValue(value);
            }
        }
        if (self.reveal and !self.follow) {
            if (self.selected) |key_of| {
                for (self.rows.items) |row| if (row.key == key_of) revealChild(self.scroll, self.content, row.widget);
            } else if (self.anchor == null) adj.setValue(0);
        }
        self.reveal = false;
        self.hold(composing);
    }

    /// Remembers what is on the screen, for when the messages change.
    fn hold(self: *Team, composing: bool) void {
        const motion = self.motion;
        const adj = self.scroll.getVadjustment();
        const value = adj.getValue();
        const r = Agent.of(self.tv).?;
        const end = if (composing) @min(r.pageEnd(adj), r.finalEnd(adj)) else r.pageEnd(adj);
        defer if (composing) r.moved() else r.reading.moved();
        self.returning = false;
        const messages = if (self.page) |p| postsOf(p) or (p == .places and self.modern) else false;
        // On its own way to the end, the page still follows it.
        const gliding = self.follow and motion.tick != 0 and value == motion.last and motion.target >= end - 3;
        self.follow = messages and (gliding or end - value < 3);
        SoftEnd.follow(self.scroll, self.follow);
        self.anchor = null;
        for (self.rows.items) |row| {
            const y = self.top(row.widget) orelse return;
            if (y + @as(f64, @floatFromInt(row.widget.getHeight())) <= value) continue;
            self.anchor = .{ .key = row.key, .y = y - value };
            return;
        }
    }

    fn top(self: *Team, w: *Widget) ?f64 {
        var y: f64 = 0;
        return if (w.translateCoordinates(self.content.as(Widget), 0, 0, null, &y) == 0) null else y;
    }

    fn rowTop(self: *Team, key_of: u64) ?f64 {
        for (self.rows.items) |row| if (row.key == key_of) return self.top(row.widget);
        return null;
    }

    /// Where this row is on the screen now, unless it is outside.
    fn anchorAt(self: *Team, key_of: u64) ?Anchor {
        const y = (self.rowTop(key_of) orelse return null) - self.scroll.getVadjustment().getValue();
        return if (y > -40 and y < self.height) .{ .key = key_of, .y = y } else null;
    }
};

/// An agent's work is no wider than rip's own conversation, in whatever room its page has.
pub fn middle(conversation: *Widget) *Widget {
    const clamp = adw.Clamp.new();
    clamp.setMaximumSize(894);
    clamp.setTighteningThreshold(894);
    clamp.setChild(conversation);
    return clamp.as(Widget);
}

fn postsOf(p: Page) bool {
    return p == .messages or p == .thread;
}

/// Which place the rows are from. A preview has the name of the place itself.
fn target(project: []const u8, p: Page, data: Value) u64 {
    const name = string(data, "destination");
    return std.hash.Wyhash.hash(std.hash.Wyhash.hash(0, project), if (name.len > 0) name else @tagName(p));
}

fn titles(bar: *gtk.Box) struct { *gtk.Label, *gtk.Label } {
    const title = label("", "team-title", false);
    title.as(Widget).addCssClass("rip-name");
    const about = label("", "team-about", false);
    about.as(Widget).setHexpand(1);
    about.setMaxWidthChars(1);
    bar.append(title.as(Widget));
    bar.append(about.as(Widget));
    return .{ title, about };
}

fn revealChild(scroll: *gtk.ScrolledWindow, content: *gtk.Box, child: *Widget) void {
    var y: f64 = 0;
    if (child.translateCoordinates(content.as(Widget), 0, 0, null, &y) == 0) return;
    const adj = scroll.getVadjustment();
    adj.clampPage(y, y + @min(adj.getPageSize(), @as(f64, @floatFromInt(child.getHeight()))));
}

fn viewport(parent: *gtk.Box, child: *Widget, maximum: c_int) *gtk.ScrolledWindow {
    const scroll = gtk.ScrolledWindow.new();
    scroll.setPolicy(.never, .automatic);
    scroll.as(Widget).setFocusable(0);
    scroll.setPropagateNaturalHeight(1);
    scroll.setMaxContentHeight(maximum);
    scroll.setChild(child);
    parent.append(scroll.as(Widget));
    return scroll;
}
