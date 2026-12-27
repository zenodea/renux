//! A second view, not a second agent. The real editor always receives keyboard,
//! clipboard and drop input. It can reclaim the pane on any frame.
const std = @import("std");
const gtk = @import("gtk");
const gdk = @import("gdk");
const adw = @import("adw");
const glib = @import("glib");
const gobject = @import("gobject");
const control = @import("../../rex/control.zig");
const json = @import("../../util/json.zig");
const settings = @import("../../settings/settings.zig");
const termview = @import("../../terminal/termview.zig");
const TermView = termview.TermView;
const keys = @import("../../terminal/keys.zig");
const scrolling = @import("../shared/scroll.zig");
const SoftEnd = @import("../shared/soft.zig").SoftEnd;
const zooming = @import("../shared/zoom.zig");
const Search = @import("../markdown/search.zig").Search;
const passages = @import("../markdown/passages.zig");
const selection = @import("../markdown/selection.zig");
const caret = @import("../markdown/caret.zig");
const terminal_cursor = @import("cursor.zig");
const assets = @import("../markdown/media.zig");
const protocol = @import("protocol.zig");
const cards = @import("cards.zig");
const fold = @import("fold.zig");
const smooth = @import("smooth.zig");
const grave = @import("grave.zig");
const grouping = @import("steps.zig");
const input_area = @import("composer.zig");
const links = @import("links.zig");
const terms = @import("terms.zig");
const Theme = @import("theme.zig").Theme;
const pages = @import("pages.zig");
const vocabulary = @import("vocabulary.zig");
const gpa = std.heap.c_allocator;

const team_view = @import("team.zig");
const reader = @import("reading.zig");
const beside = @import("margin.zig");

pub const css = @embedFile("style.css") ++ cards.css ++ pages.css ++ vocabulary.css ++ input_area.css ++ team_view.css ++ reader.css;

/// Puts the pane's text in the terminals' font, after that or its features changed.
pub fn useFont() void {
    const Shared = struct {
        var provider: ?*gtk.CssProvider = null;
        var last: u64 = 0;
    };
    const font = termview.font orelse return;
    var buf: [2048]u8 = undefined;
    var w = std.Io.Writer.fixed(&buf);
    writeFont(&w, std.mem.span(font.of(.regular).getFamily() orelse ""), settings.current.ligatures, settings.current.font_features) catch return;
    const text = w.buffered();
    const now = std.hash.Wyhash.hash(1, text);
    if (now == Shared.last) return;
    const provider = Shared.provider orelse blk: {
        const p = gtk.CssProvider.new();
        gtk.StyleContext.addProviderForDisplay(gdk.Display.getDefault() orelse return, p.as(gtk.StyleProvider), gtk.STYLE_PROVIDER_PRIORITY_USER + 1);
        Shared.provider = p;
        break :blk p;
    };
    Shared.last = now;
    provider.loadFromString(@ptrCast(text.ptr));
}

fn writeFont(w: *std.Io.Writer, families: []const u8, ligatures: bool, features: []const u8) !void {
    try w.writeAll(comptime text: {
        var all: []const u8 = ".rip-view";
        for (.{ ".renux-markdown", ".md-source", ".rip-row", ".rip-detail", ".rip-output", ".rip-command", ".rip-diff" }) |part| all = all ++ ", .rip-view " ++ part;
        break :text all ++ " { font-family: ";
    });
    var names = std.mem.splitScalar(u8, families, ',');
    while (names.next()) |family| {
        const plain = std.mem.trim(u8, family, " ");
        if (plain.len == 0 or std.mem.findAny(u8, plain, "\"\\\n") != null) continue;
        try w.print("\"{s}\", ", .{plain});
    }
    try w.writeAll("monospace; font-feature-settings: ");
    if (!ligatures) try w.writeAll("\"liga\" 0, \"clig\" 0, \"calt\" 0, \"dlig\" 0, ");
    // As HarfBuzz reads them: "ss01", "+ss01", "-calt", "cv01=2" or "cv01 2".
    var parts = std.mem.splitScalar(u8, features, ',');
    while (parts.next()) |part| {
        const one = std.mem.trim(u8, part, " \"");
        const signed = one.len > 0 and (one[0] == '+' or one[0] == '-');
        const tag = if (signed) one[1..] else one;
        if (tag.len < 4) continue;
        for (tag[0..4]) |c| {
            if (!std.ascii.isAlphanumeric(c)) break;
        } else {
            const value = std.fmt.parseInt(u16, std.mem.trim(u8, tag[4..], " =\""), 10) catch 1;
            try w.print("\"{s}\" {d}, ", .{ tag[0..4], if (one[0] == '-') 0 else value });
        }
    }
    try w.writeAll("\"kern\" 1; }\x00");
}

test "the pane's text gets the terminals' font and its features" {
    var buf: [2048]u8 = undefined;
    var w = std.Io.Writer.fixed(&buf);
    try writeFont(&w, "Berkeley Mono, Bad\"Name", true, "ss01, -calt,cv01=2, x");
    try std.testing.expect(std.mem.endsWith(u8, w.buffered(), " { font-family: \"Berkeley Mono\", monospace; font-feature-settings: \"ss01\" 1, \"calt\" 0, \"cv01\" 2, \"kern\" 1; }\x00"));
}

pub fn attach(body: *gtk.Overlay, tv: *TermView) void {
    const r = gpa.create(Agent) catch return;
    const outer = gtk.Box.new(.vertical, 0);
    const root = outer.as(gtk.Widget);
    root.setVisible(0);
    root.addCssClass("renux-document");
    root.addCssClass("rip-view");
    root.setOverflow(.hidden);
    root.as(gtk.Accessible).updateProperty(.label, @as([*:0]const u8, "rip conversation"), @as(c_int, -1));
    const clamp = adw.Clamp.new();
    clamp.setMaximumSize(930);
    clamp.setTighteningThreshold(740);
    clamp.as(gtk.Widget).addCssClass("md-content");
    const box = gtk.Box.new(.vertical, 0);
    const column = box.as(gtk.Widget);
    column.setMarginStart(18);
    column.setMarginEnd(18);
    const bin = adw.BreakpointBin.new();
    bin.as(gtk.Widget).setSizeRequest(1, 1);
    bin.as(gtk.Widget).setVexpand(1);
    bin.setChild(column);
    clamp.setChild(bin.as(gtk.Widget));
    const margin = beside.Margin.init(tv, clamp.as(gtk.Widget));
    const compact = adw.Breakpoint.new(adw.BreakpointCondition.parse("max-width: 510sp or max-height: 420sp"));
    compact.addSetters(box.as(gobject.Object), "margin-start", @as(c_int, 6), box.as(gobject.Object), "margin-end", @as(c_int, 6), @as(?*anyopaque, null));
    // Room for the prompt's buttons, but not for every word beside them.
    const snug = adw.Breakpoint.new(adw.BreakpointCondition.parse("max-width: 860sp"));
    const composer = input_area.Composer.init(tv, compact, snug);
    const reading = reader.Reading.init(tv, compact);
    // The last one that fits wins.
    bin.addBreakpoint(snug);
    bin.addBreakpoint(compact);
    box.append(composer.header);
    const search = Search.create(tv, box);
    const scroll = gtk.ScrolledWindow.new();
    scroll.setPolicy(.never, .automatic);
    scroll.as(gtk.Widget).setVexpand(1);
    const list = gtk.Box.new(.vertical, 12);
    const content = list.as(gtk.Widget);
    content.setMarginTop(16);
    content.setMarginBottom(12);
    const older = gtk.Button.newWithLabel("Earlier messages");
    older.as(gtk.Widget).setHalign(.center);
    older.as(gtk.Widget).addCssClass("flat");
    older.as(gtk.Widget).setFocusOnClick(0);
    list.append(older.as(gtk.Widget));
    scroll.setChild(team_view.middle(content));
    const transcript = gtk.Overlay.new();
    transcript.setChild(SoftEnd.new(scroll));
    transcript.as(gtk.Widget).setVexpand(1);
    const latest = gtk.Button.newFromIconName("go-down-symbolic");
    const down = latest.as(gtk.Widget);
    down.setHalign(.center);
    down.setValign(.end);
    down.setMarginBottom(8);
    down.setVisible(0);
    down.addCssClass("circular");
    down.addCssClass("osd");
    down.setFocusOnClick(0);
    @import("parts.zig").hint(down, "Jump to the latest message");
    transcript.addOverlay(down);
    const space = gtk.Box.new(.vertical, 0).as(gtk.Widget);
    space.setVisible(0);
    const stage = gtk.Overlay.new();
    r.* = .{
        .term = tv, .root = root, .list = list, .scroll = scroll, .transcript = transcript.as(gtk.Widget), .search = search,
        .older = older, .latest = down, .empty = grave.new(stage), .space = space,
        .composer = composer, .team = team_view.Team.init(tv), .reading = reading, .margin = margin, .theme = .init(tv, root),
    };
    _ = std.fmt.bufPrint(&r.client, "{x:0>8}{x:0>8}", .{ glib.randomInt(), glib.randomInt() }) catch unreachable;
    tv.view = .{ .rip = r };
    const page = gtk.Box.new(.vertical, 0);
    page.append(r.team.root);
    page.append(r.transcript);
    page.append(r.reading.frame.as(gtk.Widget));
    page.append(r.composer.room.as(gtk.Widget));
    _ = r.composer.foot.addChild(r.reading.bar);
    stage.setChild(page.as(gtk.Widget));
    stage.addOverlay(r.composer.reveal.as(gtk.Widget));
    stage.addOverlay(r.composer.pages.reveal.as(gtk.Widget));
    stage.addOverlay(r.composer.vocabulary.reveal.as(gtk.Widget));
    r.composer.pages.watch(r.root);
    // Over all columns, as the text can be in any of them.
    const columns = gtk.Overlay.new();
    columns.addOverlay(r.reading.on_selection);
    _ = gtk.Overlay.signals.get_child_position.connect(columns, *reader.Reading, &reader.Reading.place, &r.reading, .{});
    outer.append(columns.as(gtk.Widget));
    _ = gtk.Overlay.signals.get_child_position.connect(stage, *input_area.Composer, &input_area.Composer.place, &r.composer, .{});
    box.append(stage.as(gtk.Widget));
    box.append(r.composer.frame.as(gtk.Widget));
    box.append(space);
    r.team.install(columns, clamp, r.margin.gutter.as(gtk.Widget), box, compact, snug, r.composer.frame.as(gtk.Widget));
    r.margin.wire();
    scrolling.attach(r);
    scrolling.attachAround(r, root);
    zooming.restore(root, tv.zoom);
    caret.attach(content, scroll);
    caret.belongs(content, tv);
    search.load(content);
    selection.watch(content, r, &Agent.selectionChanged);
    terms.watch(content, tv);
    _ = gtk.Button.signals.clicked.connect(older, *Agent, &Agent.showEarlier, r, .{});
    _ = gtk.Button.signals.clicked.connect(latest, *Agent, &Agent.showLatest, r, .{});
    _ = gtk.Adjustment.signals.changed.connect(scroll.getVadjustment(), *Agent, &Agent.resized, r, .{});
    _ = gtk.Adjustment.signals.value_changed.connect(scroll.getVadjustment(), *Agent, &Agent.scrolled, r, .{});
    const click = gtk.GestureClick.new();
    click.as(gtk.GestureSingle).setButton(0);
    click.as(gtk.EventController).setPropagationPhase(.capture);
    _ = gtk.GestureClick.signals.pressed.connect(click, *Agent, &Agent.focus, r, .{});
    root.addController(click.as(gtk.EventController));
    tv.acceptDrops(root);
    body.addOverlay(root);
    // Sibling widgets may be disposed in either order.
    _ = root.as(gobject.Object).ref();
    _ = gtk.Widget.signals.map.connect(tv.widget(), *Agent, &Agent.mapped, r, .{});
    _ = gtk.Widget.signals.unmap.connect(tv.widget(), *Agent, &Agent.unmapped, r, .{});
    // A rip that has run for a while answers at once.
    r.heard = tv.term() != null;
    if (tv.widget().getMapped() != 0) r.startSoon();
    r.wake();
}

const page_size = 80;
/// How long after its first output rip may take to show its view, and how long in all.
const start_grace = 700;
const start_limit = 3000;
const Scroll = enum { pageUp, pageDown, halfPageUp, halfPageDown, lineUp, lineDown, previousPrompt, nextPrompt, top, bottom };
const Binding = struct { name: keys.Name, action: Scroll };
const Row = struct {
    source: []u8,
    widget: ?*gtk.Widget = null,
    thought: bool,
    running: bool,
    item: ?usize,
    /// Set if it may fold into a line with its neighbours, and the line it is in.
    step: ?grouping.Step = null,
    line: ?*gtk.Widget = null,
};

pub const Agent = struct {
    term: *TermView,
    root: *gtk.Widget,
    list: *gtk.Box,
    scroll: *gtk.ScrolledWindow,
    motion: scrolling.Motion = .{},
    bindings: [40]Binding = undefined,
    binding_count: usize = 0,
    search: *Search,
    composer: input_area.Composer,
    team: team_view.Team,
    reading: reader.Reading,
    margin: beside.Margin,
    theme: Theme,
    transcript: *gtk.Widget,
    watching: []u8 = &.{},
    space: *gtk.Widget,
    centered: bool = false,
    slide_tick: c_uint = 0,
    slide_from: c_int = 0,
    slide_start: i64 = 0,
    older: *gtk.Button,
    latest: *gtk.Widget,
    /// The picture above an empty conversation's prompt.
    empty: *gtk.Revealer,
    follow: bool = true,
    /// A comment opened at the end of the page. Go back there once it closes.
    returning: bool = false,
    laid_out: scrolling.AfterLayout = .{},
    /// Of the settings that the cursor was last drawn with.
    cursor_state: u64 = 0,
    /// The card the reader just opened or closed, while it is still moving.
    clicked: ?usize = null,
    /// It was the line around that card.
    clicked_line: bool = false,
    busy: bool = false,
    /// The next growth is new text: glide to it instead of jumping.
    glide: bool = false,
    /// Where the page begins in the pane.
    top_edge: f64 = 0,
    preserve_height: ?f64 = null,
    rows: std.ArrayList(Row) = .empty,
    more: bool = false,
    calls: bool = false,
    thoughts: bool = false,
    cache: assets.Cache = .{},
    client: [16]u8 = undefined,
    transfer: protocol.Transfer = .{},
    seq: i64 = 0,
    pending: bool = false,
    stale: bool = false,
    urgent: bool = false,
    eager_until: i64 = 0,
    manual: bool = false,
    retired: bool = false,
    dead: bool = false,
    timer: c_uint = 0,
    delay: c_uint = 1,
    failures: u8 = 0,
    fading: c_uint = 0,
    /// On its way out, to the terminal.
    parting: bool = false,
    /// The pane is new and rip hasn't shown anything yet. It stays blank for a moment, instead of
    /// flashing the terminal, unless rip has something to say there.
    starting: bool = true,
    start_timer: c_uint = 0,
    heard: bool = false,
    asked_at: i64 = 0,

    /// The rip view of a pane, when that is the view it has.
    pub fn of(tv: *const TermView) ?*Agent {
        return switch (tv.view orelse return null) {
            .rip => |r| r,
            else => null,
        };
    }

    pub fn visible(r: *const Agent) bool {
        return !r.dead and r.root.getVisible() != 0 and !r.parting;
    }

    /// Whether the terminal under this can't be seen. While one fades into the other, both are drawn.
    pub fn covers(r: *const Agent) bool {
        return r.starting or r.visible() and r.fading == 0;
    }

    /// The background of the view that is about to come. In a window that lets the desktop shine through,
    /// the pane would be a dark hole without it.
    pub fn drawBlank(r: *Agent, sn: *gtk.Snapshot, pane: *gtk.Widget) void {
        if (!r.starting or r.visible()) return;
        sn.renderBackground(r.root.getStyleContext(), 0, 0, @floatFromInt(pane.getWidth()), @floatFromInt(pane.getHeight()));
    }

    /// The terminal has something to show. If the view doesn't follow soon, it is meant to be read there.
    pub fn hear(r: *Agent) void {
        if (!r.starting or r.heard or r.term.widget().getMapped() == 0) return;
        r.heard = true;
        r.startWithin(start_grace);
    }

    fn startSoon(r: *Agent) void {
        r.startWithin(if (r.heard) start_grace else start_limit);
    }

    fn startWithin(r: *Agent, ms: c_uint) void {
        if (r.start_timer != 0) _ = glib.Source.remove(r.start_timer);
        r.start_timer = glib.timeoutAdd(ms, &startedLate, r);
    }

    fn startedLate(data: ?*anyopaque) callconv(.c) c_int {
        const r: *Agent = @ptrCast(@alignCast(data.?));
        r.start_timer = 0;
        r.started();
        return 0;
    }

    fn started(r: *Agent) void {
        if (r.start_timer != 0) _ = glib.Source.remove(r.start_timer);
        r.start_timer = 0;
        if (!r.starting) return;
        r.starting = false;
        if (r.term.term()) |t| t.invalidateFrame();
        r.term.widget().queueDraw();
    }

    /// Where the pane's one cursor is: in the text being read, or in the box being written in.
    pub fn cursor(r: *Agent, look: *terminal_cursor.Look) ?*gtk.Widget {
        return if (r.reading.shown.reading) caret.shaderCursor(r.document(), look) else r.composer.shaderCursor(look);
    }

    /// A shader over the pane is told of this cursor in the terminal's points, as of its own.
    pub fn lookFor(r: *Agent, look: *terminal_cursor.Look, pane: *gtk.Widget) void {
        if (!r.covers()) return;
        look.cursor_visible = false;
        if (!r.visible()) return;
        var own = look.*;
        const area = r.cursor(&own) orelse return;
        var at: @import("graphene").Point = undefined;
        if (area.computePoint(pane, &.{ .f_x = own.cursor[0], .f_y = own.cursor[1] }, &at) == 0) return;
        own.cursor[0] = at.f_x;
        own.cursor[1] = at.f_y;
        look.* = own;
    }

    pub fn drawCursor(r: *Agent) void {
        r.composer.drawCaret();
        caret.redraw(r.document());
    }

    /// The terminal under this is drawn again when the pane gets the keyboard or loses it, and when
    /// the settings of the cursor change.
    pub fn checkCursor(r: *Agent) void {
        const prefs = &settings.current;
        const focused = r.term.active_pane and r.term.widget().hasFocus() != 0;
        var hash = std.hash.Wyhash.init(@intFromBool(focused));
        std.hash.autoHash(&hash, .{ prefs.cursor_style, prefs.cursor_blink, prefs.inactive_cursor, prefs.cursor_text_color, termview.cursor_accent, termview.theme_bg, @as(u64, @bitCast(@as(f64, prefs.cursor_width))) });
        const now = hash.final();
        if (now == r.cursor_state) return;
        r.cursor_state = now;
        r.drawCursor();
    }

    /// Goes from the terminal to this view, or back, without a hard cut.
    fn fade(r: *Agent, in: bool) void {
        r.endFade();
        const w = r.root;
        if (adw.getEnableAnimations(w) == 0 or r.term.widget().getMapped() == 0) {
            w.setVisible(@intFromBool(in));
            return r.started();
        }
        // The first time only what is on it comes in: its background is there already.
        for ([_][*:0]const u8{ "rip-gone", "rip-shown", "rip-first" }) |class| w.removeCssClass(class);
        w.addCssClass(if (!in) "rip-gone" else if (r.starting) "rip-first" else "rip-shown");
        w.setCanTarget(@intFromBool(in));
        w.setVisible(1);
        r.parting = !in;
        r.fading = glib.timeoutAdd(150, &faded, r);
    }

    fn faded(data: ?*anyopaque) callconv(.c) c_int {
        const r: *Agent = @ptrCast(@alignCast(data.?));
        r.fading = 0;
        r.endFade();
        return 0;
    }

    fn endFade(r: *Agent) void {
        if (r.fading != 0) _ = glib.Source.remove(r.fading);
        r.fading = 0;
        if (r.parting) r.root.setVisible(0);
        r.parting = false;
        // Only now, so that the terminal doesn't show through the view while it fades in.
        if (r.visible()) r.started();
        r.term.widget().queueDraw();
    }

    pub fn zoom(r: *Agent, steps: f64) void {
        zooming.by(r.root, steps);
        r.term.rememberZoom(zooming.size(r.root));
    }

    fn focus(click: *gtk.GestureClick, _: c_int, x: f64, y: f64, r: *Agent) callconv(.c) void {
        const tv = r.term;
        if (!tv.active_pane) if (tv.on_focus) |f| f.f(f.ctx, tv.block_id);
        const hit = r.root.pick(x, y, .{}) orelse r.root;
        if (hit.isAncestor(r.search.bar) != 0) return;
        // A click elsewhere is a way out of a selection, as in other apps. With Shift it extends one.
        const shift = click.as(gtk.EventController).getCurrentEventState().shift_mask;
        if (click.as(gtk.GestureSingle).getCurrentButton() == 1 and !shift and r.reading.on_selection.getVisible() != 0 and r.elsewhere(hit)) selection.clear(r.reading.holder());
        _ = tv.widget().grabFocus();
        switch (click.as(gtk.GestureSingle).getCurrentButton()) {
            1 => r.composer.pressed = r.composer.control,
            2 => tv.pastePrimary(),
            else => {},
        }
    }

    /// Not the selected text itself, nor something to press, nor the prompt: its message may be about the selection.
    fn elsewhere(r: *Agent, hit: *gtk.Widget) bool {
        var at: ?*gtk.Widget = hit;
        while (at) |w| : (at = w.getParent()) {
            if (w == r.root) return true;
            if (w == r.composer.root) return false;
            if (gobject.ext.cast(gtk.Button, w) != null) return false;
            if (gobject.ext.cast(gtk.Label, w)) |l| if (l.getSelectionBounds(null, null) != 0) return false;
        }
        return false;
    }

    fn selectionChanged(data: ?*anyopaque) void {
        const r: *Agent = @ptrCast(@alignCast(data.?));
        if (!r.retired) r.reading.selectionChanged(r.list.as(gtk.Widget));
    }

    pub fn document(r: *Agent) *gtk.Widget {
        return if (r.transcript.getVisible() == 0) r.team.content.as(gtk.Widget) else r.list.as(gtk.Widget);
    }

    pub fn revealMatch(r: *Agent, label: *gtk.Label, byte: c_int) void {
        const root = r.document();
        if (root == r.team.content.as(gtk.Widget)) {
            if (caret.point(root, label, byte)) |box| {
                r.team.follow = false;
                r.team.reveal = false;
                scrolling.reveal(r.team.motion, r.team.scroll, box.top(root), box.y + box.height + 18);
            }
            return;
        }
        var parent = label.as(gtk.Widget).getParent();
        while (parent) |w| : (parent = w.getParent()) {
            if (w == root) break;
            if (cards.expanded(w) == false) cards.expand(w, true);
        }
        // Also puts the caret there, which the next match is counted from.
        const found = caret.point(root, label, byte);
        for (r.rows.items, 0..) |row, i| {
            const w = row.widget orelse continue;
            if (label.as(gtk.Widget).isAncestor(w) == 0 or !cards.moving(w)) continue;
            // Its place is only known once everything around it has opened.
            scrolling.cancel(&r.motion, r.scroll);
            r.clicked = i;
            r.clicked_line = false;
            return;
        }
        if (found) |box|
            scrolling.reveal(&r.motion, r.scroll, box.top(root), box.y + box.height + 18);
    }

    pub fn copy(r: *Agent) bool {
        const picked = selection.selected(r.reading.holder()) orelse return false;
        const z = gpa.dupeSentinel(u8, picked.quote, 0) catch return false;
        defer gpa.free(z);
        r.root.getClipboard().setText(z.ptr);
        selection.clear(r.reading.holder());
        return true;
    }

    pub fn key(r: *Agent, k: c_uint, mods: u4) bool {
        if (mods == keys.ctrl | keys.shift and k == gdk.KEY_F12) {
            r.toggle();
            return true;
        }
        if (!r.visible()) return false;
        if (mods == keys.ctrl and (k == 'c' or k == 'C') and r.copy()) return true;
        if (mods == 0 and k == gdk.KEY_Escape and (r.composer.pages.close() or r.search.close())) return true;
        var buf: [40]u8 = undefined;
        const key_name = keys.rexName(&buf, k, gdk.keyvalToUnicode(k), mods) orelse return false;
        // Typing goes on in the prompt.
        _ = r.composer.pages.close();
        const key_code = keys.parseName(key_name) orelse return false;
        for (r.bindings[0..r.binding_count]) |binding| {
            if (binding.name.mods == key_code.mods and std.mem.eql(u8, binding.name.base(), key_code.base())) {
                r.navigate(binding.action);
                return true;
            }
        }
        return mods & ~@as(u4, keys.shift) == 0 and r.reading.begin(gdk.keyvalToUnicode(k));
    }

    fn scrollKeys(r: *Agent, frame: json.Value) void {
        r.binding_count = 0;
        const bindings = json.get(frame, "scroll") orelse return;
        if (bindings != .object) return;
        var it = bindings.object.iterator();
        while (it.next()) |entry| {
            if (r.binding_count == r.bindings.len) break;
            if (entry.value_ptr.* != .string) continue;
            const action = std.meta.stringToEnum(Scroll, entry.value_ptr.string) orelse continue;
            var name = keys.parseName(entry.key_ptr.*) orelse continue;
            const page: ?[]const u8 = if (std.mem.eql(u8, name.base(), "pageup")) "page_up" else if (std.mem.eql(u8, name.base(), "pagedown")) "page_down" else null;
            if (page) |base| {
                @memcpy(name.base_buf[0..base.len], base);
                name.base_len = base.len;
            }
            r.bindings[r.binding_count] = .{ .name = name, .action = action };
            r.binding_count += 1;
        }
    }

    fn navigate(r: *Agent, action: Scroll) void {
        const team = r.transcript.getVisible() == 0;
        const scroll = if (team) r.team.scroll else r.scroll;
        const adj = scroll.getVadjustment();
        const pos = adj.getValue();
        const page = adj.getPageSize();
        if (action == .pageUp or action == .pageDown) if (r.composer.ask.page(if (action == .pageUp) -0.9 else 0.9)) return;
        const distance = switch (action) {
            .top => -adj.getUpper(),
            .bottom => adj.getUpper(),
            .pageUp => -page * 0.9,
            .pageDown => page * 0.9,
            .halfPageUp => -page * 0.5,
            .halfPageDown => page * 0.5,
            .lineUp => -24 * zooming.size(r.root),
            .lineDown => 24 * zooming.size(r.root),
            .previousPrompt, .nextPrompt => blk: {
                const previous = action == .previousPrompt;
                var target: f64 = if (previous) 0 else adj.getUpper();
                for (r.rows.items) |row| {
                    const w = row.widget orelse continue;
                    if (w.hasCssClass("rip-user") == 0) continue;
                    var y: f64 = 0;
                    if (w.translateCoordinates(r.list.as(gtk.Widget), 0, 0, null, &y) == 0) continue;
                    if (previous and y < pos - 2) target = y;
                    if (!previous and y > pos + 2) {
                        target = y;
                        break;
                    }
                }
                break :blk target - pos;
            },
        };
        scrolling.by(if (team) r.team.motion else &r.motion, scroll, distance);
    }

    fn resized(_: *gtk.Adjustment, r: *Agent) callconv(.c) void {
        // GTK configures the adjustment *during* viewport allocation; changing
        // its value there can leave the child painted at the old offset.
        if (!r.retired) r.laid_out.run(r.root, *Agent, &settle, r);
    }

    fn settle(_: *gdk.FrameClock, r: *Agent) callconv(.c) void {
        r.laid_out.stop();
        const adj = r.scroll.getVadjustment();
        // The search bar covers the top of the page and doesn't push it down.
        var top_edge: f64 = 0;
        if (r.scroll.as(gtk.Widget).translateCoordinates(r.root, 0, 0, null, &top_edge) != 0) {
            const lower = top_edge - r.top_edge;
            r.top_edge = top_edge;
            if (lower != 0 and !r.follow and r.preserve_height == null) scrolling.shift(&r.motion, r.scroll, lower);
        }
        const clicked = r.clicked;
        const glide = r.glide or r.returning or r.motion.tick != 0;
        r.glide = false;
        const writing = r.margin.growing();
        if (r.returning and writing == null) {
            r.follow = true;
            r.returning = false;
        }
        if (r.preserve_height) |previous| {
            r.preserve_height = null;
            adj.setValue(adj.getValue() + adj.getUpper() - previous);
        } else if (r.clickedCard() orelse writing) |w| {
            const returning = writing != null and (r.follow or r.returning);
            // The title stays put and the card grows down. The page only moves
            // once the card reaches the end of it.
            var y: f64 = 0;
            _ = w.translateCoordinates(r.scroll.as(gtk.Widget), 0, 0, null, &y);
            const top = adj.getValue() + y;
            scrolling.keep(r.scroll, top, top + @as(f64, @floatFromInt(w.getHeight())) + 12);
            scrolled(adj, r);
            r.returning = returning;
            // The page goes back to its end by itself. The button for that would cover the comment.
            if (returning) r.latest.setVisible(0);
            if (cards.moving(w)) r.clicked = clicked;
            return;
        } else if (r.follow) r.toEnd(&r.motion, r.scroll, r.finalEnd(adj), glide);
        scrolled(adj, r);
    }

    /// One way only. What closes in the page or below it takes the text down with
    /// it, once it has to. What grows takes it up.
    pub fn toEnd(r: *Agent, motion: *scrolling.Motion, scroll: *gtk.ScrolledWindow, final: f64, glide: bool) void {
        const adj = scroll.getVadjustment();
        const value = adj.getValue();
        if (value > final) {
            scrolling.cancel(motion, scroll);
            adj.setValue(@min(value, adj.getUpper() - adj.getPageSize()));
        } else if (glide) scrolling.to(motion, scroll, final) else adj.setValue(@max(value, r.pageEnd(adj)));
    }

    /// Where the page ends once a closing comment is gone.
    pub fn pageEnd(r: *Agent, adj: *gtk.Adjustment) f64 {
        return adj.getUpper() - adj.getPageSize() - r.margin.closing();
    }

    /// The same once the parts below the page have folded too. Aiming there
    /// from the start keeps the page from turning back on its way.
    pub fn finalEnd(r: *Agent, adj: *gtk.Adjustment) f64 {
        var grown = fold.left(r.composer.frame) + fold.left(r.reading.frame) + fold.left(r.composer.room) + smooth.left(r.composer.room.getChild().?);
        if (r.composer.frame.getRevealChild() != 0) grown += fold.left(r.composer.activity) + smooth.left(r.composer.activity.getChild().?) + smooth.left(r.composer.grows);
        return r.pageEnd(adj) + @as(f64, @floatFromInt(grown));
    }

    fn scrolled(adj: *gtk.Adjustment, r: *Agent) callconv(.c) void {
        const end = @min(r.pageEnd(adj), r.finalEnd(adj));
        // On its own way to the end, the page still follows it.
        const gliding = r.follow and r.motion.tick != 0 and adj.getValue() == r.motion.last and r.motion.target >= end - 3;
        r.follow = gliding or end - adj.getValue() < 3;
        r.latest.setVisible(@intFromBool(!r.follow));
        SoftEnd.follow(r.scroll, r.follow);
        // Any other scroll takes over from a card that is still moving.
        r.clicked = null;
        r.returning = false;
        r.moved();
    }

    /// The text is elsewhere on the screen now, and what stands beside it goes along.
    pub fn moved(r: *Agent) void {
        r.reading.moved();
        r.margin.scrolled();
    }

    fn clickedCard(r: *Agent) ?*gtk.Widget {
        const i = r.clicked orelse return null;
        if (i >= r.rows.items.len) return null;
        return if (r.clicked_line) r.rows.items[i].line else r.rows.items[i].widget;
    }

    fn cardClicked(button: *gtk.Button, r: *Agent) callconv(.c) void {
        for (r.rows.items, 0..) |row, i| {
            const w = row.widget orelse continue;
            if (button.as(gtk.Widget).isAncestor(w) != 0) r.clicked = i;
        }
        r.clicked_line = false;
    }

    fn lineClicked(button: *gtk.Button, r: *Agent) callconv(.c) void {
        for (r.rows.items, 0..) |row, i| if (row.line) |w| {
            if (button.as(gtk.Widget).isAncestor(w) != 0) r.clicked = i;
        };
        r.clicked_line = true;
    }

    fn showLatest(_: *gtk.Button, r: *Agent) callconv(.c) void {
        scrolling.by(&r.motion, r.scroll, r.scroll.getVadjustment().getUpper());
    }

    fn showEarlier(_: *gtk.Button, r: *Agent) callconv(.c) void {
        const end = r.firstShown();
        if (end == 0) return r.toggle();
        r.preserve_height = r.scroll.getVadjustment().getUpper();
        r.prepend(end -| page_size, end);
    }

    pub fn showThrough(r: *Agent, item: usize) void {
        const end = r.firstShown();
        for (r.rows.items[0..end], 0..) |row, i| if (row.item == item) return r.prepend(i, end);
    }

    fn prepend(r: *Agent, start: usize, end: usize) void {
        for (start..end) |i| {
            const row = &r.rows.items[i];
            const parsed = std.json.parseFromSlice(json.Value, gpa, row.source, .{}) catch return r.failed();
            defer parsed.deinit();
            r.render(i, parsed.value, false);
        }
        _ = r.foldSteps();
        r.updateLimit();
        r.search.load(r.list.as(gtk.Widget));
    }

    /// Texts hold some of their colors themselves.
    fn recolor(r: *Agent) !void {
        for (r.rows.items, 0..) |row, i| if (row.widget != null) {
            const parsed = try std.json.parseFromSlice(json.Value, gpa, row.source, .{});
            defer parsed.deinit();
            r.render(i, parsed.value, false);
        };
    }

    fn firstShown(r: *Agent) usize {
        for (r.rows.items, 0..) |row, i| if (row.widget != null) return i;
        return r.rows.items.len;
    }

    fn updateLimit(r: *Agent) void {
        const earlier = r.firstShown() != 0;
        r.older.setLabel(if (earlier) "Show earlier messages" else "Read older history in the terminal");
        r.older.as(gtk.Widget).setVisible(@intFromBool(earlier or r.more));
    }

    // Equal expandable space above and below the welcome prompt. On the first
    // send the transcript takes over the space below without reparenting the
    // composer, so focus and the input method stay with the same editor.
    fn center(r: *Agent, empty: bool) void {
        fold.set(r.empty, empty, true);
        if (r.centered == empty) return;
        const height = r.space.getHeight() + r.composer.shortcuts.getHeight();
        r.centered = empty;
        r.endSlide();
        if (empty) {
            r.space.setVexpand(1);
            r.space.setVisible(1);
            return;
        }
        if (height <= 0 or r.root.getMapped() == 0 or adw.getEnableAnimations(r.root) == 0 or r.team.root.getVisible() != 0) return;
        r.slide_from = @min(height, @divTrunc(r.root.getHeight(), 2));
        r.slide_start = r.root.getFrameClock().?.getFrameTime();
        r.space.setVexpand(0);
        r.space.setSizeRequest(-1, r.slide_from);
        r.space.setVisible(1);
        r.slide_tick = r.root.addTickCallback(&slide, r, null);
    }

    fn slide(_: *gtk.Widget, clock: *gdk.FrameClock, data: ?*anyopaque) callconv(.c) c_int {
        const r: *Agent = @ptrCast(@alignCast(data.?));
        const remaining = 1.0 - std.math.clamp(@as(f64, @floatFromInt(clock.getFrameTime() - r.slide_start)) / 240000.0, 0, 1);
        const pixels: c_int = @intFromFloat(@round(@as(f64, @floatFromInt(r.slide_from)) * remaining * remaining * remaining));
        if (pixels == 0 or r.team.root.getVisible() != 0 or adw.getEnableAnimations(r.root) == 0) {
            r.slide_tick = 0;
            r.endSlide();
            return 0;
        }
        r.space.setSizeRequest(-1, @min(pixels, @divTrunc(r.root.getHeight(), 2)));
        return 1;
    }

    fn endSlide(r: *Agent) void {
        if (r.slide_tick != 0) r.root.removeTickCallback(r.slide_tick);
        r.slide_tick = 0;
        r.space.setVisible(@intFromBool(r.centered));
        r.space.setSizeRequest(-1, -1);
    }

    pub fn media(ctx: ?*anyopaque, kind: []const u8, source: []const u8, alt: []const u8) *gtk.Widget {
        const tv: *TermView = @ptrCast(@alignCast(ctx.?));
        return assets.widget(tv, &Agent.of(tv).?.cache, kind, source, alt);
    }

    fn render(r: *Agent, i: usize, item: json.Value, animate: bool) void {
        const row = &r.rows.items[i];
        const old = row.widget;
        r.cache.len = 0;
        if (old) |w| r.cache.collect(w);
        var budget: usize = assets.max_images;
        const widget = cards.render(item, .{ .box = &terms.box, .same_font = true, .ctx = r.term, .link = &links.link, .accepts_link = &links.accepts, .plain_quotes = true, .media = &media, .media_left = &budget, .code_style = &r.theme.code_style, .syntax = &r.theme.syntax });
        r.theme.paint(widget);
        terms.mark(widget, item, r.theme.accent);
        r.cache.len = 0;
        if (old) |w| {
            // A page that failed was no card that opens, so its error comes closed like the others.
            cards.expand(widget, cards.expanded(w) orelse false);
            pages.filled(w, widget);
            detach(w);
        } else if (animate and adw.getEnableAnimations(r.root) != 0) widget.addCssClass("rip-new");
        if (if (row.thought) r.thoughts else r.calls) cards.expand(widget, true);
        // Not "toggled": rip's own show-all keys keep the page at its end.
        if (cards.toggle(widget)) |b| _ = gtk.Button.signals.clicked.connect(b.as(gtk.Button), *Agent, &cardClicked, r, .{});
        // The history button anchors the first rendered message even when hidden.
        const previous = if (i > 0) r.rows.items[i - 1].line orelse r.rows.items[i - 1].widget else null;
        r.list.insertChildAfter(widget, previous orelse r.older.as(gtk.Widget));
        row.widget = widget;
        row.line = null;
        row.step = grouping.Step.of(item);
    }

    fn detach(w: *gtk.Widget) void {
        if (w.getParent()) |box| gobject.ext.cast(gtk.Box, box).?.remove(w);
    }

    /// Put a widget below another one in this box, wherever it was.
    fn place(box: *gtk.Box, w: *gtk.Widget, above: ?*gtk.Widget) void {
        if (w.getParent() == box.as(gtk.Widget)) {
            if (w.getPrevSibling() != above) box.reorderChildAfter(w, above);
            return;
        }
        _ = w.as(gobject.Object).ref();
        defer w.as(gobject.Object).unref();
        detach(w);
        box.insertChildAfter(w, above);
    }

    /// Gather what the agent did between two messages into one line, and take
    /// out what no longer belongs there. Returns a line that took in a card.
    fn foldSteps(r: *Agent) ?cards.Line {
        const rows = r.rows.items;
        const found = gpa.alloc(?grouping.Step, rows.len) catch return null;
        defer gpa.free(found);
        for (rows, found) |row, *step| {
            step.* = null;
            const w = row.widget orelse continue;
            // A card that the reader has open stays where it is.
            if (row.line == null and !r.calls and cards.expanded(w) == true) continue;
            step.* = row.step;
        }
        var grown: ?cards.Line = null;
        var last: ?*gtk.Widget = null;
        var above = r.older.as(gtk.Widget);
        var i: usize = 0;
        while (i < rows.len) {
            const end = grouping.end(found, i);
            if (end == i) {
                const row = &rows[i];
                i += 1;
                const w = row.widget orelse continue;
                row.line = null;
                place(r.list, w, above);
                above = w;
                continue;
            }
            // An earlier line of these cards stays, open or closed as it is.
            const line: cards.Line = for (rows[i..end]) |row| {
                if (row.line) |w| if (w != last) break .of(w);
            } else blk: {
                const line = cards.Line.new();
                _ = gtk.Button.signals.clicked.connect(cards.toggle(line.root).?.as(gtk.Button), *Agent, &lineClicked, r, .{});
                if (r.opened(found[i..end])) cards.expand(line.root, true);
                break :blk line;
            };
            place(r.list, line.root, above);
            var card: ?*gtk.Widget = null;
            for (rows[i..end]) |*row| {
                if (row.line != line.root) grown = line;
                row.line = line.root;
                place(line.cards, row.widget.?, card);
                card = row.widget;
            }
            const steps = found[i..end];
            const all = grouping.sum(steps);
            // While rip works, the newest group shows its newest step. It
            // keeps its height, so nothing moves until there is text to read.
            const live = r.busy and end == rows.len;
            var title: [256]u8 = undefined;
            var note: [32]u8 = undefined;
            var count: [32]u8 = undefined;
            const number: [:0]const u8 = std.fmt.bufPrintSentinel(&count, "{d} steps", .{steps.len}, 0) catch "";
            line.describe(.{
                .card = if (live) card else if (grouping.only(steps)) |at| rows[i + at].widget else null,
                .title = number,
                .brief = grouping.title(&title, steps),
                .note = if (live) number else grouping.took(&note, steps),
                .added = all.added,
                .removed = all.removed,
                .failed = all.failed,
                .running = live and rows[end - 1].running,
            });
            above = line.root;
            last = line.root;
            i = end;
        }
        // Lines whose cards have all gone.
        var next = r.list.as(gtk.Widget).getFirstChild();
        while (next) |w| {
            next = w.getNextSibling();
            if (w.hasCssClass("rip-steps") != 0 and cards.Line.of(w).cards.as(gtk.Widget).getFirstChild() == null) r.list.remove(w);
        }
        return grown;
    }

    /// Whether rip's own keys show everything in these steps.
    fn opened(r: *const Agent, steps: []const ?grouping.Step) bool {
        return r.calls or r.thoughts and for (steps) |step| {
            if (step) |s| if (s.kind == .thought) break true;
        } else false;
    }

    fn naturalHeight(r: *Agent) c_int {
        var height: c_int = 0;
        const w = r.list.as(gtk.Widget);
        w.measure(.vertical, w.getWidth(), null, &height, null, null);
        return height;
    }

    fn truncate(r: *Agent, keep: usize) void {
        while (r.rows.items.len > keep) {
            const row = r.rows.pop().?;
            if (row.widget) |w| detach(w);
            gpa.free(row.source);
        }
    }

    fn apply(r: *Agent, frame: json.Value) !void {
        if (json.boolean(frame, "terminal") == true or (json.int(frame, "control") orelse 0) <= 0) return r.showTerminal(true);
        const delta = try protocol.Delta.parse(frame, r.rows.items.len);
        const team = json.get(frame, "team");
        const watch = json.str(team, "name") orelse "";
        const show_page = json.str(team, "kind") != null and watch.len == 0;
        const switching = !std.mem.eql(u8, r.watching, watch);
        const page_changed = (r.transcript.getVisible() == 0) != show_page;
        if (page_changed or switching) {
            _ = r.search.close();
            scrolling.cancel(&r.motion, r.scroll);
            scrolling.cancel(r.team.motion, r.team.scroll);
        }
        if (switching) {
            const next = try gpa.dupe(u8, watch);
            gpa.free(r.watching);
            r.watching = next;
            r.follow = true;
            r.preserve_height = null;
            resized(r.scroll.getVadjustment(), r);
        }
        r.transcript.setVisible(@intFromBool(!show_page));
        const recolored = try r.theme.update(frame);
        if (recolored) try r.recolor();
        // A card that has stopped moving no longer holds the page.
        if (r.clickedCard()) |w| if (delta.drop > 0 or !cards.moving(w)) {
            r.clicked = null;
        };
        if (delta.drop > 0) {
            for (r.rows.items[0..delta.drop]) |row| {
                if (row.widget) |w| detach(w);
                gpa.free(row.source);
            }
            r.rows.replaceRangeAssumeCapacity(0, delta.drop, &.{});
        }
        const live = r.visible() and !switching and delta.items.len <= 4;
        const count = delta.skip + delta.items.len;
        const changed = delta.drop != 0 or delta.items.len != 0 or r.rows.items.len != count;
        const busy = json.boolean(frame, "busy") == true;
        const folding = changed or recolored or r.busy != busy;
        // To measure a long page takes a while. Nobody sees it behind a page of the team.
        const eases = live and folding and !show_page;
        const height = if (eases) r.naturalHeight() else 0;
        if (changed) {
            r.glide = live;
            const start = if (delta.skip == 0) count -| page_size else @min(r.firstShown(), count -| page_size);
            try r.rows.ensureTotalCapacity(gpa, count);
            r.truncate(count);
            for (delta.items, delta.skip..) |item, i| {
                const encoded = try std.json.Stringify.valueAlloc(gpa, item, .{});
                const added = i == r.rows.items.len;
                const running = std.mem.eql(u8, json.str(item, "state") orelse "", "running");
                const kind = json.str(item, "kind").?;
                const thought = std.mem.eql(u8, kind, "thought");
                const id = json.str(item, "id") orelse "";
                const drawing = std.mem.eql(u8, kind, "tool") and std.mem.eql(u8, json.str(item, "name") orelse "", "figure");
                const message = drawing or std.mem.eql(u8, kind, "user") or std.mem.eql(u8, kind, "assistant");
                const number = if (message) std.fmt.parseInt(usize, id[0 .. std.mem.indexOfScalar(u8, id, ':') orelse id.len], 10) catch null else null;
                var old: ?*gtk.Widget = null;
                if (!added) {
                    const prev = r.rows.items[i];
                    if (std.mem.eql(u8, encoded, prev.source) and (prev.widget != null or i < start)) {
                        gpa.free(encoded);
                        continue;
                    }
                    if (prev.running and !switching and i >= start) old = prev.widget else if (prev.widget) |w| detach(w);
                    gpa.free(prev.source);
                }
                // What was just sent is shown, wherever the page was.
                if (added and live and std.mem.eql(u8, kind, "user")) r.follow = true;
                const row = Row{ .source = encoded, .widget = old, .thought = thought, .running = running, .item = number };
                if (added) r.rows.appendAssumeCapacity(row) else r.rows.items[i] = row;
                if (i >= start) r.render(i, item, added and r.visible() and delta.items.len <= 4);
            }
        }
        if (folding) {
            r.busy = busy;
            if (r.foldSteps()) |line| if (eases) line.ease(height - r.naturalHeight());
        }
        r.team.update(frame);
        if (changed or page_changed or show_page) r.search.load(r.document());
        const calls = json.boolean(frame, "calls") orelse false;
        const thoughts = json.boolean(frame, "thoughts") orelse false;
        if (r.calls != calls or r.thoughts != thoughts) {
            for (r.rows.items) |row| if (row.widget) |w| {
                if (row.thought and thoughts != r.thoughts) cards.expand(w, thoughts);
                if (!row.thought and calls != r.calls) cards.expand(w, calls);
            };
            r.calls = calls;
            r.thoughts = thoughts;
            var i: usize = 0;
            while (i < r.rows.items.len) {
                const line = r.rows.items[i].line;
                var thought = false;
                while (i < r.rows.items.len and r.rows.items[i].line == line) : (i += 1) thought = thought or r.rows.items[i].thought;
                if (line) |w| cards.expand(w, calls or thoughts and thought);
            }
        }
        r.more = json.boolean(frame, "more") orelse false;
        r.updateLimit();
        r.scrollKeys(frame);
        r.center(count == 0 and !r.more and !show_page and watch.len == 0 and json.boolean(frame, "busy") != true);
        r.composer.update(frame);
        r.reading.update(frame);
        if (!r.visible()) {
            r.fade(true);
            r.term.widget().queueDraw();
        }
    }

    /// `waiting`: rip may still be about to open its view.
    fn showTerminal(r: *Agent, waiting: bool) void {
        r.composer.suspendView();
        if (!r.visible() or r.retired) return if (r.starting and !waiting) r.started();
        _ = r.search.close();
        scrolling.cancel(&r.motion, r.scroll);
        scrolling.cancel(r.team.motion, r.team.scroll);
        r.endSlide();
        r.fade(false);
        if (r.term.term()) |t| t.invalidateFrame();
        r.term.widget().queueDraw();
    }

    pub fn toggle(r: *Agent) void {
        if (r.retired) return;
        r.manual = r.visible();
        r.failures = 0;
        r.pause();
        if (r.manual) r.showTerminal(false) else r.wake();
    }

    fn mapped(_: *gtk.Widget, r: *Agent) callconv(.c) void {
        if (r.starting) r.startSoon();
        r.failures = 0;
        r.wake();
    }

    fn unmapped(_: *gtk.Widget, r: *Agent) callconv(.c) void {
        r.pause();
    }

    fn pause(r: *Agent) void {
        if (r.timer != 0) _ = glib.Source.remove(r.timer);
        r.timer = 0;
        r.laid_out.stop();
        r.margin.stop();
        r.stale = r.pending;
        r.transfer.reset(gpa);
        r.seq = 0;
        r.urgent = false;
        r.composer.suspendView();
        scrolling.cancel(&r.motion, r.scroll);
        scrolling.cancel(r.team.motion, r.team.scroll);
        r.endSlide();
    }

    pub fn retire(r: *Agent) void {
        if (r.retired) return;
        r.retired = true;
        r.pause();
        r.endFade();
        r.started();
    }

    pub fn destroy(r: *Agent) void {
        r.retire();
        r.dead = true;
        r.term.view = null;
        r.truncate(0);
        r.rows.deinit(gpa);
        r.composer.deinit();
        r.reading.deinit();
        r.margin.deinit();
        r.theme.deinit();
        r.team.deinit();
        gpa.free(r.watching);
        r.root.as(gobject.Object).unref();
        r.search.destroy();
        if (!r.pending) gpa.destroy(r);
    }

    pub fn wake(r: *Agent) void {
        if (r.retired or r.manual or r.urgent or r.failures > 0) return;
        if (r.term.widget().getMapped() == 0) return;
        r.urgent = true;
        // The answer to this may not be there yet at the first look. Start the pauses over.
        r.delay = 4;
        r.schedule(1);
    }

    /// Something was pressed here: look often until rip has had time to answer.
    pub fn hurry(r: *Agent) void {
        r.eager_until = glib.getMonotonicTime() + 400_000;
        r.wake();
    }

    fn schedule(r: *Agent, ms: c_uint) void {
        if (r.pending or r.manual or r.retired or r.term.widget().getMapped() == 0) return;
        if (r.timer != 0) _ = glib.Source.remove(r.timer);
        r.timer = glib.timeoutAdd(ms, &poll, r);
    }

    fn poll(data: ?*anyopaque) callconv(.c) c_int {
        const r: *Agent = @ptrCast(@alignCast(data.?));
        r.timer = 0;
        r.urgent = false;
        r.fetch();
        return 0;
    }

    fn fetch(r: *Agent) void {
        r.asked_at = glib.getMonotonicTime();
        const c = r.term.server.control orelse return r.failed();
        if (r.term.copy_mode != null) {
            r.showTerminal(false);
            r.seq = 0;
            r.transfer.reset(gpa);
            return r.schedule(250);
        }
        r.pending = true;
        const part = r.transfer.offset != 0;
        c.callTimeout("block.method", .{
            .session_id = r.term.session_id,
            .block_id = r.term.block_id,
            .method = "gui",
            .args = .{ .client = &r.client, .seq = if (part) r.transfer.seq else r.seq, .offset = r.transfer.offset },
        }, 2500, control.Callback.of(Agent, r, received));
    }

    fn failed(r: *Agent) void {
        r.seq = 0;
        r.transfer.reset(gpa);
        r.failures +|= 1;
        r.urgent = false;
        // While the pane closes, its rip is already gone. Only a server that keeps failing or hangs
        // is worth a word.
        const slow = glib.getMonotonicTime() - r.asked_at > 1_000_000;
        if ((r.failures >= 3 or slow) and !r.closed()) {
            if (r.visible()) r.term.server.notifyMessage("rip live view unavailable. Continuing in the terminal while Renux retries.");
            r.showTerminal(false);
        }
        r.schedule(if (r.failures < 3) 150 else 3000);
    }

    fn closed(r: *Agent) bool {
        const session = r.term.server.sessionView(r.term.session_id) orelse return false;
        return session.windowOf(r.term.block_id) == null;
    }

    fn received(r: *Agent, result: control.Result) void {
        r.pending = false;
        if (r.dead) return gpa.destroy(r);
        if (r.retired) return;
        if (r.stale) {
            r.stale = false;
            return r.schedule(1);
        }
        if (result == .err) return r.failed();
        const response = result.ok orelse return r.failed();
        const seq = json.int(response, "seq") orelse return r.failed();
        if (seq <= 0) return r.failed();
        if (json.get(response, "frame")) |frame| {
            r.transfer.reset(gpa);
            r.apply(frame) catch return r.failed();
        } else if (json.get(response, "data") != null) {
            const complete = r.transfer.accept(gpa, response) catch return r.failed();
            const data = complete orelse return r.schedule(1);
            const parsed = std.json.parseFromSlice(json.Value, gpa, data, .{}) catch return r.failed();
            defer parsed.deinit();
            r.apply(parsed.value) catch return r.failed();
            r.transfer.reset(gpa);
        } else if (r.seq != seq or r.transfer.offset != 0) return r.failed();
        r.failures = 0;
        // Normal PTY activity wakes us immediately. Back off between bursts so
        // an idle terminal, old rip binary or remote pane needs very few calls.
        const ceiling: c_uint = if (glib.getMonotonicTime() < r.eager_until) 12 else if (r.starting) 32 else if (r.visible() and r.term.active_pane) 100 else 1500;
        r.delay = if (r.urgent) 1 else if (r.seq != seq) 16 else @min(ceiling, r.delay * 2);
        // The colors around this pane changed: draw all of it again.
        r.seq = if (r.visible() and r.theme.stale()) 0 else seq;
        r.schedule(r.delay);
    }
};

test {
    _ = protocol;
    _ = cards;
    _ = grouping;
    _ = @import("columns.zig");
    _ = @import("sent.zig");
    _ = @import("status.zig");
    _ = grave;
    _ = links;
    _ = pages;
    _ = vocabulary;
    _ = input_area;
    _ = @import("theme.zig");
}
