//! rip's dictionary, as a card that comes out from under the prompt like the menus: the terms, the
//! meaning of the chosen one, and lessons that lead to each other. rip has the keys and decides.
//! A press says which row or which link it was, and rip knows what that is.
const std = @import("std");
const gtk = @import("gtk");
const gdk = @import("gdk");
const adw = @import("adw");
const glib = @import("glib");
const pango = @import("pango");
const gobject = @import("gobject");
const json = @import("../../util/json.zig");
const icons = @import("../../icons/icons.zig");
const TermView = @import("../../terminal/termview.zig").TermView;
const scrolling = @import("../shared/scroll.zig");
const media = @import("../markdown/media.zig");
const parts = @import("parts.zig");
const cards = @import("cards.zig");
const row_gap = @import("composer.zig").row_gap;
const Agent = @import("block.zig").Agent;
const Value = json.Value;
const Widget = gtk.Widget;
const gpa = std.heap.c_allocator;

pub const css = @embedFile("vocabulary.css");

/// What scrolls by itself in the card.
const Pane = struct {
    scroll: *gtk.ScrolledWindow,
    motion: scrolling.Motion = .{},

    fn init(child: *Widget) Pane {
        const scroll = gtk.ScrolledWindow.new();
        scroll.setPolicy(.never, .automatic);
        scroll.setChild(child);
        return .{ .scroll = scroll };
    }

    fn jump(p: *Pane, y: f64) void {
        scrolling.cancel(&p.motion, p.scroll);
        p.scroll.getVadjustment().setValue(y);
    }
};

/// Which lesson it is, to tell a step in it from another one.
const Place = struct { depth: usize = 0, term: u64 = 0, state: State = .coming };
const State = enum { coming, failed, there };
const Way = struct { turns: i64 = 0, rows: i64 = 0, pages: i64 = 0 };
const Row = struct { button: *gtk.Button, name: *gtk.Label, dot: *Widget, at: usize = 0 };
const Term = struct { name: []const u8, chat: bool };

pub const Vocabulary = struct {
    tv: *TermView,
    reveal: *gtk.Revealer,
    heading: *Widget,
    back: *gtk.Button,
    title: *gtk.Label,
    legend: *Widget,
    count: *gtk.Label,
    /// Holds the list, a lesson or the word that there is nothing yet, all at the same height.
    body: *Widget,
    /// The most that `body` may take in this pane.
    limit: c_int = std.math.maxInt(c_int),
    nothing: *gtk.Label,
    browse: *Widget,
    known: std.heap.ArenaAllocator = .init(gpa),
    entries: []const Term = &.{},
    /// Only the terms in view have one, so that a long dictionary is as quick as a short one.
    rows: std.ArrayList(Row) = .empty,
    list: *gtk.Box,
    selected: usize = 0,
    /// Which of all terms the first row is.
    first: usize = 0,
    query: u64 = 0,
    name: *gtk.Label,
    meaning: *gtk.Label,
    explain: *gtk.Button,
    lesson: *Widget,
    page: *gtk.Box,
    links: std.ArrayList(*gtk.Label) = .empty,
    place: Place = .{},
    way: Way = .{},
    focus: ?usize = null,
    /// How far each lesson on the way here was read.
    read: [24]f64 = @splat(0),
    terms: Pane,
    about: Pane,
    text: Pane,
    preparing: c_uint = 0,
    laid_out: scrolling.AfterLayout = .{},
    /// What to bring into view after that.
    next: struct { row: enum { stay, jump, glide } = .stay, link: bool = false, at: ?f64 = null, moved: isize = 0 } = .{},

    pub fn create(tv: *TermView) *Vocabulary {
        const popup = gtk.Box.new(.vertical, 6);
        popup.as(Widget).addCssClass("rip-menu");
        popup.as(Widget).addCssClass("rip-vocab");
        const heading = gtk.Box.new(.horizontal, 8);
        heading.as(Widget).addCssClass("rip-vocab-head");
        popup.append(heading.as(Widget));
        const back = gtk.Button.newFromIconName("go-previous-symbolic");
        back.as(Widget).addCssClass("icon-button");
        back.as(Widget).setValign(.center);
        heading.append(plain(back));
        const title = parts.label("", "heading", false);
        title.as(Widget).setHexpand(1);
        heading.append(title.as(Widget));
        const legend = gtk.Box.new(.horizontal, 6);
        legend.append(dot());
        legend.append(parts.label("This conversation", "rip-secondary", false).as(Widget));
        heading.append(legend.as(Widget));
        const count = parts.label("", "rip-secondary", false);
        count.setXalign(1);
        heading.append(count.as(Widget));
        const close = parts.iconButton(.close, "Close (Esc)");
        heading.append(plain(close));

        const list = gtk.Box.new(.vertical, 0);
        const about = gtk.Box.new(.vertical, 6);
        about.as(Widget).addCssClass("rip-vocab-about");
        const name = parts.label("", "rip-vocab-name", false);
        about.append(name.as(Widget));
        const meaning = parts.label("", "rip-vocab-text", true);
        meaning.setYalign(0);
        const long = Pane.init(meaning.as(Widget));
        long.scroll.as(Widget).setVexpand(1);
        about.append(long.scroll.as(Widget));
        const explain = pill("Explain", "Explain it in a short lesson (Enter)");
        about.append(explain.as(Widget));
        const page = gtk.Box.new(.vertical, 12);
        page.as(Widget).addCssClass("rip-vocab-page");

        const text = Pane.init(page.as(Widget));
        const v = gpa.create(Vocabulary) catch unreachable;
        const browse = gtk.Box.new(.horizontal, 0);
        const body = gtk.Box.new(.vertical, 0);
        const nothing = parts.label("When rip uses an unfamiliar term in an answer, it keeps the meaning here for you.", "rip-vocab-nothing", true);
        v.* = .{
            .tv = tv,
            .reveal = gtk.Revealer.new(),
            .heading = heading.as(Widget),
            .back = back,
            .title = title,
            .legend = legend.as(Widget),
            .count = count,
            .body = body.as(Widget),
            .nothing = nothing,
            .browse = browse.as(Widget),
            .list = list,
            .name = name,
            .meaning = meaning,
            .explain = explain,
            .lesson = text.scroll.as(Widget),
            .page = page,
            .terms = .init(list.as(Widget)),
            .about = long,
            .text = text,
        };
        browse.append(v.terms.scroll.as(Widget));
        browse.append(about.as(Widget));
        body.append(browse.as(Widget));
        body.append(v.lesson);
        body.append(nothing.as(Widget));
        layout(v.browse, Beside);
        for ([_]*Widget{ v.body, list.as(Widget) }) |w| w.as(gobject.Object).setData("rip-vocab", v);
        layout(v.body, Same);
        layout(list.as(Widget), Rows);
        _ = gtk.Adjustment.signals.value_changed.connect(v.terms.scroll.getVadjustment(), *Vocabulary, &scrolled, v, .{});
        popup.append(v.body);
        v.follow(meaning);

        v.reveal.setTransitionType(.slide_up);
        v.reveal.setChild(popup.as(Widget));
        v.reveal.as(Widget).setValign(.end);
        v.reveal.as(Widget).setCanTarget(0);
        const moved = gtk.EventControllerScroll.new(.{ .vertical = true });
        moved.as(gtk.EventController).setPropagationPhase(.capture);
        _ = gtk.EventControllerScroll.signals.scroll.connect(moved, *Vocabulary, &movedByHand, v, .{});
        v.lesson.addController(moved.as(gtk.EventController));
        _ = gtk.Button.signals.clicked.connect(back, *Vocabulary, &backClicked, v, .{});
        _ = gtk.Button.signals.clicked.connect(close, *Vocabulary, &closeClicked, v, .{});
        _ = gtk.Button.signals.clicked.connect(explain, *Vocabulary, &explainClicked, v, .{});
        return v;
    }

    /// Once the pane is there.
    pub fn wire(v: *Vocabulary, rip: anytype) void {
        scrolling.contain(v.reveal.as(Widget));
        for ([_]*Pane{ &v.terms, &v.about, &v.text }) |pane| scrolling.attachPart(rip, pane.scroll, &pane.motion);
        v.preparing = glib.timeoutAdd(50, &prepare, v);
    }

    /// The first look at a text takes longer than a frame. This does it while nothing moves, a
    /// little at a time.
    fn prepare(data: ?*anyopaque) callconv(.c) c_int {
        const v: *Vocabulary = @ptrCast(@alignCast(data.?));
        if (v.rows.items.len < 16) {
            v.addRow() catch {};
            _ = v.pitch();
            return 1;
        }
        _ = high(v.heading);
        _ = high(v.browse.getLastChild().?);
        v.preparing = 0;
        return 0;
    }

    pub fn destroy(v: *Vocabulary) void {
        if (v.preparing != 0) _ = glib.Source.remove(v.preparing);
        v.laid_out.stop();
        for ([_]*Pane{ &v.terms, &v.about, &v.text }) |pane| scrolling.cancel(&pane.motion, pane.scroll);
        v.rows.deinit(gpa);
        v.known.deinit();
        v.links.deinit(gpa);
        gpa.destroy(v);
    }

    /// The card may be as high as `room`. In a low pane its own parts get less, and scroll.
    pub fn fit(v: *Vocabulary, room: c_int) void {
        const limit = @max(1, room - high(v.heading) - 36);
        if (v.limit == limit) return;
        v.limit = limit;
        v.body.queueResize();
    }

    /// Null when the dictionary is closed. It then leaves as it was.
    pub fn update(v: *Vocabulary, words: ?Value) void {
        const was = v.reveal.getRevealChild() != 0;
        if (words) |live| {
            const lesson = json.get(live, "lesson");
            const known = parts.number(live, "known") != 0;
            if (known) v.showList(live, was);
            const place: Place = if (lesson) |page| .{
                .depth = parts.number(page, "depth"),
                .term = std.hash.Wyhash.hash(0, parts.string(page, "term")),
                .state = std.meta.stringToEnum(State, parts.string(page, "state")) orelse .coming,
            } else .{};
            const turned = !std.meta.eql(place, v.place);
            if (lesson) |page| v.showLesson(page, place, turned);
            parts.setLabel(v.title, if (lesson) |page| parts.string(page, "term") else "Vocabulary");
            v.place = place;
            show(v.back, lesson != null);
            show(v.count, lesson == null and known);
            if (lesson != null or !known) show(v.legend, false);
            show(v.nothing, !known and lesson == null);
            show(v.browse, known and lesson == null);
            show(v.lesson, lesson != null);
            if (turned and was) fade(if (lesson != null) v.lesson else v.browse);
            if (v.next.row != .stay or v.next.link or v.next.at != null) v.laid_out.run(v.body, *Vocabulary, &settle, v);
        }
        const open = words != null;
        if (was == open) return;
        // The first look at these texts takes longer than a frame. After it the card slides evenly.
        if (open) for ([_]*Widget{ v.heading, v.list.as(Widget), v.browse.getLastChild().? }) |piece| {
            _ = high(piece);
        };
        const w = v.reveal.as(Widget);
        const motion = v.heading.getRoot() != null and w.getMapped() != 0 and adw.getEnableAnimations(w) != 0;
        // As long as the menus take.
        v.reveal.setTransitionDuration(if (!motion) 0 else if (open) 150 else 100);
        w.setCanTarget(@intFromBool(open));
        v.reveal.setRevealChild(@intFromBool(open));
    }

    fn showList(v: *Vocabulary, live: Value, was: bool) void {
        const terms = json.array(live, "rows");
        var buf: [96]u8 = undefined;
        const total = parts.number(live, "total");
        const selected = parts.number(live, "selected");
        const first = parts.number(live, "first");
        // As wide as it will get, so that the words beside it stay while the choice moves.
        const widest = std.fmt.count("{d} / {d}", .{ total, total });
        v.count.setWidthChars(@intCast(widest));
        parts.setLabel(v.count, if (terms.len == 0) "No matches" else std.fmt.bufPrint(&buf, "{d} / {d}", .{ first + selected + 1, total }) catch "");
        var changed = terms.len != v.entries.len;
        var chat = false;
        for (terms, 0..) |term, i| {
            const here = parts.flag(term, "chat");
            chat = chat or here;
            changed = changed or here != v.entries[i].chat or !parts.eql(v.entries[i].name, parts.string(term, "term"));
        }
        if (changed) v.remember(terms);
        show(v.legend, chat);
        const query = std.hash.Wyhash.hash(0, parts.string(live, "query"));
        if (!was or changed or query != v.query) v.next.row = .jump else if (selected != v.selected) v.next.row = .glide;
        // Other terms took the rows, but what one sees stays where it is.
        if (was and query == v.query) v.next.moved += @as(isize, @intCast(v.first)) - @as(isize, @intCast(first));
        v.query = query;
        v.selected = selected;
        v.first = first;
        v.fill();
        const chosen: ?Value = if (selected < terms.len) terms[selected] else null;
        if (chosen) |term| parts.setLabel(v.name, parts.string(term, "term"));
        show(v.name, chosen != null);
        if (chosen != null) v.say(v.meaning, json.get(live, "meaning"), focused(live)) else v.meaning.setText("No term or meaning has these words.");
        parts.style(v.meaning.as(Widget), "rip-secondary", chosen == null);
        v.explain.as(Widget).setOpacity(if (chosen == null) 0 else 1);
        v.explain.as(Widget).setSensitive(@intFromBool(chosen != null));
    }

    fn remember(v: *Vocabulary, terms: []const Value) void {
        v.entries = &.{};
        _ = v.known.reset(.retain_capacity);
        v.list.as(Widget).queueResize();
        const all = v.known.allocator().alloc(Term, terms.len) catch return;
        for (all, terms) |*to, term| to.* = .{ .name = v.known.allocator().dupe(u8, parts.string(term, "term")) catch return, .chat = parts.flag(term, "chat") };
        v.entries = all;
    }

    /// From one term to the next.
    fn pitch(v: *Vocabulary) c_int {
        return if (v.rows.items.len == 0) 1 else high(v.rows.items[0].button.as(Widget)) + row_gap;
    }

    fn fill(v: *Vocabulary) void {
        if (v.rows.items.len == 0) v.addRow() catch return;
        const step = v.pitch();
        while (@as(c_int, @intCast(v.rows.items.len)) * step < tall * lineOf(v.body) + 2 * step) v.addRow() catch break;
        const n = v.rows.items.len;
        const top: usize = @intFromFloat(@max(0, v.terms.scroll.getVadjustment().getValue()) / @as(f64, @floatFromInt(step)));
        for (v.rows.items, 0..) |*row, i| {
            // Each row takes every n-th term, so that it keeps its own while that is in view.
            const at = top + (i + n - top % n) % n;
            const w = row.button.as(Widget);
            // Not hidden, as one of them tells the height of all.
            w.setChildVisible(@intFromBool(at < v.entries.len));
            if (row.at != at) w.queueResize();
            row.at = at;
            if (at >= v.entries.len) continue;
            parts.setLabel(row.name, v.entries[at].name);
            show(row.dot, v.entries[at].chat);
            parts.style(w, "picked", at == v.selected);
        }
    }

    fn scrolled(_: *gtk.Adjustment, v: *Vocabulary) callconv(.c) void {
        v.fill();
    }

    fn addRow(v: *Vocabulary) !void {
        const button = gtk.Button.new();
        const w = plain(button);
        w.addCssClass("rip-term");
        const line = gtk.Box.new(.horizontal, 8);
        const name = parts.label("", "rip-term-name", false);
        name.as(Widget).setHexpand(1);
        line.append(name.as(Widget));
        const mark = dot();
        line.append(mark);
        button.setChild(line.as(Widget));
        try v.rows.append(gpa, .{ .button = button, .name = name, .dot = mark });
        v.list.append(w);
        _ = gtk.Button.signals.clicked.connect(button, *Vocabulary, &rowClicked, v, .{});
    }

    fn showLesson(v: *Vocabulary, page: Value, place: Place, turned: bool) void {
        const focus = focused(page);
        const steps = json.get(page, "way");
        const way: Way = .{ .turns = json.int(steps, "turns") orelse 0, .rows = json.int(steps, "rows") orelse 0, .pages = json.int(steps, "pages") orelse 0 };
        if (turned) {
            const depth = @min(place.depth, v.read.len - 1);
            const before = @min(v.place.depth, v.read.len - 1);
            // One came back to it, or it is a new one.
            v.read[before] = v.text.scroll.getVadjustment().getValue();
            if (before <= depth) v.read[depth] = 0;
            v.next.at = v.read[depth];
            v.build(page, place.state, focus);
            var buf: [160]u8 = undefined;
            const tip = if (place.depth > 1) "Back to the lesson before (Esc)" else "Back to the list (Esc)";
            parts.hint(v.back.as(Widget), (std.fmt.bufPrintSentinel(&buf, "{s}", .{tip}, 0) catch return).ptr);
        } else {
            if (focus != v.focus) v.build(page, place.state, focus);
            v.go(way, parts.flag(steps, "end"));
            if (focus != null and focus != v.focus) v.next.link = true;
        }
        v.way = way;
        v.focus = focus;
    }

    /// The keys went this far since the last frame.
    fn go(v: *Vocabulary, way: Way, end: bool) void {
        const adj = v.text.scroll.getVadjustment();
        const same = way.turns == v.way.turns;
        if (!same) scrolling.to(&v.text.motion, v.text.scroll, if (end) adj.getUpper() else 0);
        const row: f64 = @floatFromInt(high(v.name.as(Widget)));
        const rows = way.rows - if (same) v.way.rows else 0;
        const pages = way.pages - if (same) v.way.pages else 0;
        const distance = @as(f64, @floatFromInt(rows)) * row * 1.5 + @as(f64, @floatFromInt(pages)) * @max(row, adj.getPageSize() - 2 * row);
        if (distance != 0) scrolling.by(&v.text.motion, v.text.scroll, distance);
    }

    fn build(v: *Vocabulary, page: Value, state: State, focus: ?usize) void {
        v.links.clearRetainingCapacity();
        parts.clear(v.page);
        if (state != .there) v.page.append(parts.label(parts.string(page, "meaning"), "rip-vocab-text", true).as(Widget));
        switch (state) {
            .coming => {
                const wait = parts.label("Explaining…", "rip-secondary", false).as(Widget);
                if (adw.getEnableAnimations(v.lesson) != 0) wait.addCssClass("rip-vocab-coming");
                v.page.append(wait);
            },
            .failed => {
                const why = gtk.Box.new(.vertical, 3);
                why.append(parts.label("There is no explanation yet.", "rip-vocab-text", true).as(Widget));
                why.append(parts.label(parts.string(page, "why"), "rip-secondary", true).as(Widget));
                v.page.append(why.as(Widget));
                const again = pill("Try again", "Ask for it again (Enter)");
                _ = gtk.Button.signals.clicked.connect(again, *Vocabulary, &againClicked, v, .{});
                v.page.append(again.as(Widget));
            },
            .there => {
                const names = [_][]const u8{ "What it is", "Why it matters", "How it works", "Example" };
                const texts = json.array(page, "parts");
                for (names[0..@min(names.len, texts.len)], texts[0..@min(names.len, texts.len)]) |name, text| v.part(name).append(v.prose(text, focus, "rip-vocab-text"));
                if (json.get(page, "figure")) |figure| v.picture(figure, focus);
                v.related(json.array(page, "related"), focus);
                if (!parts.flag(page, "saved")) v.page.append(parts.label("This explanation could not be saved.", "rip-secondary", true).as(Widget));
            },
        }
    }

    /// A quiet name, and beside it or below it what belongs to it.
    fn part(v: *Vocabulary, name: []const u8) *gtk.Box {
        const pair = gtk.Box.new(.horizontal, 0);
        const quiet = parts.label(name, "rip-vocab-part", false);
        quiet.setYalign(0);
        pair.append(quiet.as(Widget));
        const box = parts.stack(pair, 8);
        box.setBaselineChild(0);
        layout(pair.as(Widget), Named);
        v.page.append(pair.as(Widget));
        return box;
    }

    fn picture(v: *Vocabulary, figure: Value, focus: ?usize) void {
        const box = v.part("");
        const alt = json.get(figure, "alt");
        const words = gpa.dupeSentinel(u8, parts.string(alt, "text"), 0) catch return;
        defer gpa.free(words);
        // It is drawn at double density.
        media.limitWidth(box.as(Widget), 560);
        if (cards.thumbnail(parts.string(figure, "png"), words.ptr)) |shown| {
            shown.setHalign(.start);
            box.append(shown);
        } else if (words.len != 0) box.append(v.prose(alt, focus, "rip-vocab-text"));
        const caption = json.get(figure, "caption");
        if (parts.string(caption, "text").len != 0) box.append(v.prose(caption, focus, "rip-secondary"));
    }

    fn related(v: *Vocabulary, terms: []const Value, focus: ?usize) void {
        if (terms.len == 0) return;
        var text: std.ArrayList(u8) = .empty;
        defer text.deinit(gpa);
        for (terms, 0..) |term, i| {
            if (i != 0) text.appendSlice(gpa, " · ") catch return;
            const target = parts.number(term, "target");
            link(&text, parts.string(term, "term"), target, v.aim(focus)) catch return;
        }
        const l = parts.label("", "rip-vocab-text", true);
        markup(l, &text) catch return;
        v.follow(l);
        v.links.append(gpa, l) catch {};
        v.part("Related").append(l.as(Widget));
    }

    fn prose(v: *Vocabulary, text: ?Value, focus: ?usize, class: [:0]const u8) *Widget {
        const l = parts.label("", class, true);
        v.say(l, text, focus);
        v.follow(l);
        v.links.append(gpa, l) catch {};
        return l.as(Widget);
    }

    /// A text whose terms lead to their own lessons.
    fn say(v: *Vocabulary, l: *gtk.Label, text: ?Value, focus: ?usize) void {
        var out: std.ArrayList(u8) = .empty;
        defer out.deinit(gpa);
        write(&out, text, v.aim(focus)) catch return;
        markup(l, &out) catch return;
    }

    fn aim(v: *Vocabulary, focus: ?usize) ?Chosen {
        var color: gdk.RGBA = undefined;
        if (v.body.getStyleContext().lookupColor("accent_bg_color", &color) == 0) v.body.getColor(&color);
        return .{ .target = focus orelse return null, .color = color };
    }

    fn follow(v: *Vocabulary, l: *gtk.Label) void {
        _ = gtk.Label.signals.activate_link.connect(l, *Vocabulary, &linkClicked, v, .{});
    }

    /// Everything has its new place, and nothing of it was drawn yet.
    fn settle(_: *gdk.FrameClock, v: *Vocabulary) callconv(.c) void {
        v.laid_out.stop();
        const next = v.next;
        v.next = .{};
        if (next.at) |y| if (v.lesson.getVisible() != 0) v.text.jump(y);
        if (next.link) v.showLink();
        if (next.row == .stay or v.browse.getVisible() == 0 or v.selected >= v.entries.len) return;
        // With the terms before and after it, as the edge fades.
        const step: f64 = @floatFromInt(v.pitch());
        const top = (@as(f64, @floatFromInt(v.selected)) - 1) * step;
        if (next.row == .glide) return scrolling.reveal(&v.terms.motion, v.terms.scroll, top, top + 3 * step);
        const adj = v.terms.scroll.getVadjustment();
        v.terms.jump(adj.getValue() + @as(f64, @floatFromInt(next.moved)) * step);
        scrolling.keep(v.terms.scroll, top, top + 3 * step);
    }

    fn showLink(v: *Vocabulary) void {
        const focus = v.focus orelse return;
        var buf: [32]u8 = undefined;
        const wanted = std.fmt.bufPrint(&buf, "<a href=\"{d}\">", .{focus}) catch return;
        for (v.links.items) |l| {
            const source = std.mem.span(l.getLabel());
            const at = std.mem.indexOf(u8, source, wanted) orelse continue;
            var box: pango.Rectangle = undefined;
            l.getLayout().indexToPos(@intCast(shownBytes(source[0..at])), &box);
            var y: f64 = 0;
            if (l.as(Widget).translateCoordinates(v.page.as(Widget), 0, 0, null, &y) == 0) return;
            const top = y + @as(f64, @floatFromInt(@divTrunc(box.f_y, pango.SCALE)));
            const height: f64 = @floatFromInt(@divTrunc(box.f_height, pango.SCALE));
            return scrolling.reveal(&v.text.motion, v.text.scroll, top - height, top + 2 * height);
        }
    }

    fn press(v: *Vocabulary, name: []const u8, arg: usize) void {
        _ = v.tv.widget().grabFocus();
        const rip = Agent.of(v.tv) orelse return;
        if (v.reveal.getRevealChild() != 0) rip.composer.dispatch(name, arg);
    }

    fn rowClicked(button: *gtk.Button, v: *Vocabulary) callconv(.c) void {
        for (v.rows.items) |row| if (row.button == button) return v.press("vocab-pick", row.at);
    }
    fn linkClicked(_: *gtk.Label, target: [*:0]u8, v: *Vocabulary) callconv(.c) c_int {
        if (std.fmt.parseInt(usize, std.mem.span(target), 10)) |at| v.press("vocab-link", at) else |_| {}
        return 1;
    }
    fn explainClicked(_: *gtk.Button, v: *Vocabulary) callconv(.c) void {
        v.press("vocab-explain", 0);
    }
    fn againClicked(_: *gtk.Button, v: *Vocabulary) callconv(.c) void {
        v.press("vocab-retry", 0);
    }
    fn backClicked(_: *gtk.Button, v: *Vocabulary) callconv(.c) void {
        v.press("vocab-back", 0);
    }
    fn closeClicked(_: *gtk.Button, v: *Vocabulary) callconv(.c) void {
        v.press("close", 0);
    }

    /// As in the terminal, Enter then no longer follows a link that may be out of view.
    fn movedByHand(_: *gtk.EventControllerScroll, _: f64, _: f64, v: *Vocabulary) callconv(.c) c_int {
        if (v.focus != null) if (Agent.of(v.tv)) |rip| rip.composer.dispatch("vocab-rest", 0);
        return 0;
    }
};

/// The link that Enter follows, on a background in the color of the theme.
const Chosen = struct { target: usize, color: gdk.RGBA };

fn focused(value: Value) ?usize {
    return if (json.int(value, "focus")) |at| std.math.cast(usize, at) else null;
}

fn show(widget: anytype, there: bool) void {
    const w = if (@TypeOf(widget) == *Widget) widget else widget.as(Widget);
    if ((w.getVisible() != 0) != there) w.setVisible(@intFromBool(there));
}

/// A new content comes softly. The two classes do the same, and changing between them starts it over.
fn fade(w: *Widget) void {
    const again = w.hasCssClass("rip-turn-a") != 0;
    parts.style(w, "rip-turn-a", !again);
    parts.style(w, "rip-turn-b", again);
}

fn dot() *Widget {
    const w = gtk.Box.new(.horizontal, 0).as(Widget);
    w.addCssClass("rip-vocab-dot");
    w.setValign(.center);
    return w;
}

fn pill(text: [:0]const u8, tip: [:0]const u8) *gtk.Button {
    const b = gtk.Button.newWithLabel(text.ptr);
    const w = plain(b);
    w.addCssClass("rip-vocab-pill");
    w.as(gtk.Accessible).updateProperty(.label, tip.ptr, @as(c_int, -1));
    w.setHalign(.start);
    return b;
}

/// A button without a frame that leaves the keyboard with the prompt.
fn plain(button: *gtk.Button) *Widget {
    const w = button.as(Widget);
    w.addCssClass("flat");
    w.setFocusOnClick(0);
    w.setCursorFromName("pointer");
    return w;
}

fn high(w: *Widget) c_int {
    var height: c_int = 0;
    w.measure(.vertical, -1, null, &height, null, null);
    return height;
}

/// The size of the letters decides what is wide, as the user can zoom.
fn lineOf(w: *Widget) c_int {
    var metrics = w.getPangoContext().getMetrics(null, null);
    defer metrics.unref();
    return @divTrunc(metrics.getAscent() + metrics.getDescent(), pango.SCALE);
}

fn isWide(w: *Widget, width: c_int) bool {
    return width >= 32 * lineOf(w);
}

fn layout(w: *Widget, comptime Kind: type) void {
    const Fn = struct {
        fn mode(_: *Widget) callconv(.c) gtk.SizeRequestMode {
            return .height_for_width;
        }
        fn measure(box: *Widget, axis: gtk.Orientation, size: c_int, min: *c_int, natural: *c_int, min_line: *c_int, natural_line: *c_int) callconv(.c) void {
            min.* = 0;
            natural.* = if (axis == .horizontal) 32 * lineOf(box) else Kind.height(box, if (size < 0) 32 * lineOf(box) else size);
            if (axis == .vertical and Kind.whole) min.* = natural.*;
            min_line.* = -1;
            natural_line.* = -1;
        }
        fn allocate(box: *Widget, width: c_int, height: c_int, _: c_int) callconv(.c) void {
            Kind.allocate(box, width, height);
        }
    };
    w.setLayoutManager(gtk.CustomLayout.new(&Fn.mode, &Fn.measure, &Fn.allocate).as(gtk.LayoutManager));
}

fn put(w: *Widget, x: c_int, y: c_int, width: c_int, height: c_int) void {
    // GTK wants every child measured before it gets its size.
    w.measure(.horizontal, -1, null, null, null, null);
    w.sizeAllocate(&.{ .f_x = x, .f_y = y, .f_width = @max(1, width), .f_height = @max(1, height) }, -1);
}

/// Text heights of the card's body: enough to read a lesson without much scrolling.
const tall = 36;

fn ownerOf(w: *Widget) *Vocabulary {
    return @ptrCast(@alignCast(w.as(gobject.Object).getData("rip-vocab").?));
}

/// One height for the list and for every lesson, so that the card stays as it came.
const Same = struct {
    const whole = false;

    fn height(w: *Widget, width: c_int) c_int {
        const v = ownerOf(w);
        if (v.nothing.as(Widget).getVisible() != 0) {
            var all: c_int = 0;
            v.nothing.as(Widget).measure(.vertical, width, null, &all, null, null);
            return @min(all, v.limit);
        }
        return @min(tall * lineOf(w), v.limit);
    }

    fn allocate(w: *Widget, width: c_int, height_: c_int) void {
        var child = w.getFirstChild();
        while (child) |c| : (child = c.getNextSibling()) if (c.getVisible() != 0) put(c, 0, 0, width, height_);
    }
};

/// All terms one below the other, though only some have a row now.
const Rows = struct {
    const whole = true;

    fn height(w: *Widget, _: c_int) c_int {
        const v = ownerOf(w);
        return @as(c_int, @intCast(v.entries.len)) * v.pitch();
    }

    fn allocate(w: *Widget, width: c_int, _: c_int) void {
        const v = ownerOf(w);
        const step = v.pitch();
        for (v.rows.items) |row| if (row.at < v.entries.len) put(row.button.as(Widget), 0, @as(c_int, @intCast(row.at)) * step, width, step - row_gap);
    }
};

/// The terms, and beside them what the chosen one means. In a narrow pane that is below them.
const Beside = struct {
    const whole = false;
    const gap = 10;

    fn height(_: *Widget, _: c_int) c_int {
        return 1;
    }

    fn allocate(w: *Widget, width: c_int, height_: c_int) void {
        const list = w.getFirstChild().?;
        const about = list.getNextSibling().?;
        const line = lineOf(w);
        if (isWide(w, width)) {
            const left = @min(@divTrunc(width * 38, 100), 17 * line);
            put(list, 0, 0, left, height_);
            return put(about, left + gap, 0, width - left - gap, height_);
        }
        const below = @min(12 * line, @divTrunc(height_, 2));
        put(list, 0, 0, width, height_ - below - gap);
        put(about, 0, height_ - below, width, below);
    }
};

/// A part of a lesson after its name, or below it in a narrow pane.
const Named = struct {
    const whole = true;

    fn left(w: *Widget) c_int {
        return 8 * lineOf(w);
    }

    fn natural(w: *Widget, width: c_int) c_int {
        var all: c_int = 0;
        w.measure(.vertical, width, null, &all, null, null);
        return all;
    }

    /// How far down the first line of letters stands, or 0 for a picture.
    fn baseline(w: *Widget, width: c_int) c_int {
        var line: c_int = -1;
        w.measure(.vertical, width, null, null, null, &line);
        return @max(0, line);
    }

    fn height(w: *Widget, width: c_int) c_int {
        const name = w.getFirstChild().?;
        const text = name.getNextSibling().?;
        const title = if (gobject.ext.cast(gtk.Label, name).?.getText()[0] == 0) 0 else high(name) + 2;
        if (isWide(w, width)) return @max(title, natural(text, width - left(w)));
        return title + natural(text, width);
    }

    fn allocate(w: *Widget, width: c_int, height_: c_int) void {
        const name = w.getFirstChild().?;
        const text = name.getNextSibling().?;
        const title = if (gobject.ext.cast(gtk.Label, name).?.getText()[0] == 0) 0 else high(name) + 2;
        if (isWide(w, width)) {
            // The smaller letters of the name stand on the first line of the text.
            const down = @max(0, baseline(text, width - left(w)) - baseline(name, left(w) - 8));
            put(name, 0, down, left(w) - 8, height_ - down);
            return put(text, left(w), 0, width - left(w), height_);
        }
        put(name, 0, 0, width, @max(1, title));
        put(text, 0, title, width, height_ - title);
    }
};

fn markup(l: *gtk.Label, text: *std.ArrayList(u8)) !void {
    if (parts.eql(std.mem.span(l.getLabel()), text.items)) return;
    try text.append(gpa, 0);
    l.setMarkup(@ptrCast(text.items.ptr));
}

/// rip counts in bytes and names a number for each target. Anything else stays an ordinary word.
fn write(out: *std.ArrayList(u8), value: ?Value, focus: ?Chosen) !void {
    const text = parts.string(value, "text");
    var at: usize = 0;
    for (json.array(value, "links")) |place| {
        const start = parts.number(place, "start");
        const end = parts.number(place, "end");
        if (start < at or start >= end or end > text.len or !std.unicode.utf8ValidateSlice(text[start..end])) continue;
        const target = parts.number(place, "target");
        try escape(out, text[at..start]);
        try link(out, text[start..end], target, focus);
        at = end;
    }
    try escape(out, text[at..]);
}

fn link(out: *std.ArrayList(u8), text: []const u8, target: usize, focus: ?Chosen) !void {
    var buf: [64]u8 = undefined;
    const chosen = if (focus) |it| it.target == target else false;
    try out.appendSlice(gpa, try std.fmt.bufPrint(&buf, "<a href=\"{d}\">", .{target}));
    if (chosen) {
        const color = focus.?.color;
        const byte = struct {
            fn of(part: f32) u8 {
                return @intFromFloat(std.math.clamp(part, 0, 1) * 255);
            }
        }.of;
        try out.appendSlice(gpa, try std.fmt.bufPrint(&buf, "<span bgcolor=\"#{x:0>2}{x:0>2}{x:0>2}\" bgalpha=\"35%\">", .{ byte(color.f_red), byte(color.f_green), byte(color.f_blue) }));
    }
    try escape(out, text);
    try out.appendSlice(gpa, if (chosen) "</span></a>" else "</a>");
}

fn escape(out: *std.ArrayList(u8), text: []const u8) !void {
    for (text) |c| switch (c) {
        '&' => try out.appendSlice(gpa, "&amp;"),
        '<' => try out.appendSlice(gpa, "&lt;"),
        '>' => try out.appendSlice(gpa, "&gt;"),
        0 => {},
        else => try out.append(gpa, c),
    };
}

/// How many bytes of the text come before this place in the markup that `write` made.
fn shownBytes(source: []const u8) usize {
    var n: usize = 0;
    var i: usize = 0;
    while (i < source.len) : (i += 1) {
        const end: u8 = switch (source[i]) {
            '<' => '>',
            '&' => ';',
            else => {
                n += 1;
                continue;
            },
        };
        if (end == ';') n += 1;
        i = std.mem.indexOfScalarPos(u8, source, i, end) orelse break;
    }
    return n;
}

test "rip vocabulary: the words that lead somewhere" {
    const Case = struct { source: []const u8, markup: []const u8 };
    for ([_]Case{
        .{ .source =
        \\{"text":"Écluse: a <lock> & key","links":[{"start":12,"end":16,"target":3}]}
        , .markup = "Écluse: a &lt;<a href=\"3\">lock</a>&gt; &amp; key" },
        // Never half a letter, nor one link in another.
        .{ .source =
        \\{"text":"Écluse lock","links":[{"start":1,"end":3,"target":0},{"start":8,"end":12,"target":1},{"start":9,"end":11,"target":2},{"start":11,"end":40,"target":4}]}
        , .markup = "Écluse <a href=\"1\">lock</a>" },
        .{ .source = "{}", .markup = "" },
    }) |case| {
        const parsed = try std.json.parseFromSlice(Value, std.testing.allocator, case.source, .{});
        defer parsed.deinit();
        var out: std.ArrayList(u8) = .empty;
        defer out.deinit(gpa);
        try write(&out, parsed.value, null);
        try std.testing.expectEqualStrings(case.markup, out.items);
    }
    try std.testing.expectEqual("Écluse: a <".len, shownBytes("Écluse: a &lt;"));
    try std.testing.expectEqual("ab & c".len, shownBytes("a<a href=\"1\">b</a> &amp; c"));
}
