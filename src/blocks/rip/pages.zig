//! A page that the agent published, as a thing to open: a small drawn sheet, its title, and a button.
//! rip keeps the address, which holds the key to every page. A click only says which one.
const std = @import("std");
const gtk = @import("gtk");
const gdk = @import("gdk");
const adw = @import("adw");
const glib = @import("glib");
const cairo = @import("cairo");
const gobject = @import("gobject");
const json = @import("../../util/json.zig");
const draw = @import("../../util/draw.zig");
const icons = @import("../../icons/icons.zig");
const TermView = @import("../../terminal/termview.zig").TermView;
const parts = @import("parts.zig");
const Agent = @import("block.zig").Agent;
const gpa = std.heap.c_allocator;

pub const css = @embedFile("pages.css");

const Kind = enum {
    html,
    document,
    slides,
    dashboard,
    diagram,
    canvas,
    whiteboard,
    graph,
    /// Not known yet, or from a newer rip.
    page,

    fn of(page: json.Value) Kind {
        return std.meta.stringToEnum(Kind, parts.string(page, "kind")) orelse .page;
    }

    fn name(kind: Kind) []const u8 {
        return switch (kind) {
            .html => "Web page",
            .document => "Document",
            .slides => "Slides",
            .dashboard => "Dashboard",
            .diagram => "Diagram",
            .canvas => "Canvas",
            .whiteboard => "Whiteboard",
            .graph => "Graph",
            .page => "Page",
        };
    }
};

/// "Document · version 3"
fn about(buf: []u8, page: json.Value) []const u8 {
    const kind = Kind.of(page).name();
    const update = parts.flag(page, "update");
    const version = parts.number(page, "version");
    return (if (version == 0)
        std.fmt.bufPrint(buf, "{s} · {s}…", .{ kind, if (update) "updating" else "publishing" })
    else
        std.fmt.bufPrint(buf, "{s} · {s}version {d}", .{ kind, if (update) "updated to " else "", version })) catch kind;
}

fn titleOf(page: json.Value) []const u8 {
    const title = parts.string(page, "title");
    return if (title.len != 0) title else "Untitled page";
}

/// The call that publishes a page. While it runs the card has its place and the sheet is blank.
pub fn card(page: json.Value, ctx: ?*anyopaque) *gtk.Widget {
    const box = gtk.Box.new(.vertical, 0);
    const root = box.as(gtk.Widget);
    root.addCssClass("rip-row");
    root.addCssClass("rip-page");
    const done = parts.number(page, "version") != 0;
    const paper = Sheet.new(page, 34, 42, done);
    const button = opener(page, paper.as(gtk.Widget), .card, ctx);
    const open = parts.label("Open", "rip-page-open", false).as(gtk.Widget);
    open.setValign(.center);
    open.setOpacity(if (done) 1 else 0);
    gobject.ext.cast(gtk.Box, button.getChild().?).?.append(open);
    button.as(gtk.Widget).setSensitive(@intFromBool(done));
    box.append(button.as(gtk.Widget));
    root.as(gobject.Object).setData("rip-sheet", paper);
    return root;
}

/// Lets the sheet fill in when `row` took the place of the card that was waiting for it.
pub fn filled(old: *gtk.Widget, row: *gtk.Widget) void {
    const before = sheetOf(old) orelse return;
    const now = sheetOf(row) orelse return;
    if (Sheet.of(before).drawn == 0 and Sheet.of(now).drawn == 1) Sheet.fill(now);
}

fn sheetOf(row: *gtk.Widget) ?*gtk.DrawingArea {
    return @ptrCast(@alignCast(row.as(gobject.Object).getData("rip-sheet") orelse return null));
}

/// A quiet line about a page, such as that it was opened.
pub fn line(text: []const u8) *gtk.Widget {
    const box = gtk.Box.new(.horizontal, 8);
    box.as(gtk.Widget).addCssClass("rip-row");
    box.as(gtk.Widget).addCssClass("rip-page-line");
    box.append(icon());
    box.append(parts.label(text, "rip-page-said", false).as(gtk.Widget));
    return box.as(gtk.Widget);
}

/// The same sheet at the size of an icon.
pub fn icon() *gtk.Widget {
    const w = Sheet.new(null, 12, 15, true).as(gtk.Widget);
    // As wide as the other icons in front of a title.
    w.setMarginStart(2);
    w.setMarginEnd(2);
    return w;
}

/// The sheet, the title and what it is, in a button that opens the page.
fn opener(page: json.Value, paper: *gtk.Widget, place: enum { card, row }, ctx: ?*anyopaque) *gtk.Button {
    const button = gtk.Button.new();
    const w = plain(button);
    const row = gtk.Box.new(.horizontal, 12);
    row.append(paper);
    // A row says what it is at its end, as the rows of the menus do.
    const words = if (place == .row) gtk.Box.new(.horizontal, 12) else gtk.Box.new(.vertical, 1);
    words.as(gtk.Widget).setValign(.center);
    words.as(gtk.Widget).setHexpand(1);
    const title = parts.label(titleOf(page), "rip-title", false);
    title.setMaxWidthChars(80);
    title.as(gtk.Widget).setHexpand(@intFromBool(place == .row));
    words.append(title.as(gtk.Widget));
    var buf: [128]u8 = undefined;
    const kind = about(&buf, page);
    words.append(parts.label(kind, "rip-muted", false).as(gtk.Widget));
    row.append(words.as(gtk.Widget));
    button.setChild(row.as(gtk.Widget));
    if (std.fmt.allocPrintSentinel(gpa, "Open {s}, {s}", .{ titleOf(page), kind }, 0)) |spoken| {
        defer gpa.free(spoken);
        w.as(gtk.Accessible).updateProperty(.label, spoken.ptr, @as(c_int, -1));
    } else |_| {}
    const id = parts.string(page, "id");
    var name: [64]u8 = undefined;
    if (id.len != 0) if (std.fmt.bufPrint(&name, "page-{s}", .{id})) |event| Press.attach(button, @ptrCast(@alignCast(ctx.?)), event) else |_| {};
    return button;
}

/// Like the buttons of the team pages. But this names a page, not a place that may have moved, so it
/// holds whatever the prompt shows by now.
const Press = struct {
    tv: *TermView,
    name: [64]u8 = undefined,
    len: usize,

    fn attach(button: *gtk.Button, tv: *TermView, name: []const u8) void {
        const press: *Press = @ptrCast(@alignCast(glib.malloc(@sizeOf(Press))));
        press.* = .{ .tv = tv, .len = name.len };
        @memcpy(press.name[0..name.len], name);
        button.as(gobject.Object).setDataFull("rip-press", press, &glib.free);
        _ = gtk.Button.signals.clicked.connect(button, *Press, &clicked, press, .{});
    }

    fn clicked(b: *gtk.Button, press: *Press) callconv(.c) void {
        const rip = Agent.of(press.tv) orelse return;
        rip.composer.pressed = null;
        rip.composer.dispatch(press.name[0..press.len], 0);
        if (b.as(gtk.Widget).isAncestor(rip.composer.pages.reveal.as(gtk.Widget)) != 0) _ = rip.composer.pages.close();
    }
};

/// The pages of this conversation, behind a small button in the prompt. They open as a card like the menus.
pub const Chip = struct {
    button: *gtk.Button,
    count: *gtk.Label,
    /// The card. The composer gives it its place, see `Composer.place`.
    reveal: *gtk.Revealer,
    list: *List,

    const List = struct {
        /// Null once the pane is on its way out.
        tv: ?*TermView,
        /// As rip sent them.
        source: []u8 = &.{},
        button: *gtk.Button,
        reveal: *gtk.Revealer,
        rows: *gtk.Box,
        scroll: *gtk.ScrolledWindow,

        fn isOpen(list: *List) bool {
            return list.reveal.getRevealChild() != 0;
        }

        fn set(list: *List, open: bool) void {
            const w = list.reveal.as(gtk.Widget);
            if (open) list.fill();
            const motion = w.getMapped() != 0 and adw.getEnableAnimations(w) != 0;
            // As long as the menus take.
            list.reveal.setTransitionDuration(if (!motion) 0 else if (open) 150 else 100);
            w.setCanTarget(@intFromBool(open));
            list.reveal.setRevealChild(@intFromBool(open));
            parts.style(list.button.as(gtk.Widget), "rip-on", open);
            const tv = list.tv orelse return;
            const rip = Agent.of(tv) orelse return;
            parts.style(rip.composer.root, "under-menu", open or rip.composer.menu != .none);
            rip.reading.selectionChanged(rip.reading.holder());
        }

        fn fill(list: *List) void {
            const tv = list.tv orelse return;
            parts.clear(list.rows);
            const parsed = std.json.parseFromSlice(json.Value, gpa, list.source, .{}) catch return;
            defer parsed.deinit();
            for (parsed.value.array.items) |page| list.rows.append(opener(page, Sheet.new(page, 24, 30, true).as(gtk.Widget), .row, tv).as(gtk.Widget));
            // Whole rows, as in the menus.
            const first = list.rows.as(gtk.Widget).getFirstChild() orelse return;
            var height: c_int = 0;
            first.measure(.vertical, -1, null, &height, null, null);
            list.scroll.setMaxContentHeight(height * 6 + 5 * @import("composer.zig").row_gap);
        }
    };

    /// The button goes at the end of `parent`, and is only seen once there is a page.
    pub fn init(parent: *gtk.Box, tv: *TermView) Chip {
        const button = gtk.Button.new();
        const w = plain(button);
        w.addCssClass("rip-pages");
        w.setVisible(0);
        const face = gtk.Box.new(.horizontal, 5);
        face.append(icon());
        const count = gtk.Label.new("");
        face.append(count.as(gtk.Widget));
        button.setChild(face.as(gtk.Widget));
        parent.append(w);

        const popup = gtk.Box.new(.vertical, 2);
        popup.as(gtk.Widget).addCssClass("rip-menu");
        popup.as(gtk.Widget).addCssClass("rip-pages-list");
        const heading = gtk.Box.new(.horizontal, 6);
        const title = parts.label("Pages", "heading", false).as(gtk.Widget);
        title.setHexpand(1);
        heading.append(title);
        const gallery = gtk.Button.newWithLabel("Open the gallery");
        plain(gallery).addCssClass("rip-pages-all");
        Press.attach(gallery, tv, "pages");
        heading.append(gallery.as(gtk.Widget));
        const leave = parts.iconButton(.close, "Close the list (Esc)");
        heading.append(plain(leave));
        popup.append(heading.as(gtk.Widget));
        const rows = gtk.Box.new(.vertical, @import("composer.zig").row_gap);
        const scroll = gtk.ScrolledWindow.new();
        scroll.setPolicy(.never, .automatic);
        scroll.setPropagateNaturalHeight(1);
        scroll.setChild(rows.as(gtk.Widget));
        popup.append(scroll.as(gtk.Widget));
        const reveal = gtk.Revealer.new();
        reveal.setTransitionType(.slide_up);
        reveal.setChild(popup.as(gtk.Widget));
        reveal.as(gtk.Widget).setValign(.end);
        reveal.as(gtk.Widget).setCanTarget(0);

        const list = gpa.create(List) catch unreachable;
        list.* = .{ .tv = tv, .button = button, .reveal = reveal, .rows = rows, .scroll = scroll };
        _ = gtk.Button.signals.clicked.connect(button, *List, &toggled, list, .{});
        _ = gtk.Button.signals.clicked.connect(leave, *List, &left, list, .{});
        return .{ .button = button, .count = count, .reveal = reveal, .list = list };
    }

    pub fn deinit(self: *Chip) void {
        self.list.tv = null;
        gpa.free(self.list.source);
        gpa.destroy(self.list);
    }

    /// True if rip named the pages, so that nothing else has to count them.
    pub fn update(self: *Chip, frame: ?json.Value) bool {
        const pages = json.array(frame, "pages");
        self.button.as(gtk.Widget).setVisible(@intFromBool(pages.len != 0));
        if (pages.len == 0) {
            _ = self.close();
            return false;
        }
        const source = std.json.Stringify.valueAlloc(gpa, json.get(frame, "pages").?, .{}) catch return true;
        if (parts.eql(source, self.list.source)) {
            gpa.free(source);
            return true;
        }
        gpa.free(self.list.source);
        self.list.source = source;
        if (self.isOpen()) self.list.fill();
        var buf: [64]u8 = undefined;
        parts.setLabel(self.count, std.fmt.bufPrint(&buf, "{d}", .{pages.len}) catch "");
        const tip = std.fmt.bufPrintSentinel(&buf, "{d} page{s} from this conversation", .{ pages.len, if (pages.len == 1) "" else "s" }, 0) catch return true;
        parts.hint(self.button.as(gtk.Widget), tip.ptr);
        return true;
    }

    pub fn isOpen(self: *Chip) bool {
        return self.list.isOpen();
    }

    /// False if it was closed already.
    pub fn close(self: *Chip) bool {
        if (!self.isOpen()) return false;
        self.list.set(false);
        return true;
    }

    /// A press anywhere else in the pane closes the list, and still does what it does there.
    pub fn watch(self: *Chip, pane: *gtk.Widget) void {
        const press = gtk.GestureClick.new();
        press.as(gtk.GestureSingle).setButton(0);
        press.as(gtk.EventController).setPropagationPhase(.capture);
        _ = gtk.GestureClick.signals.pressed.connect(press, *List, &elsewhere, self.list, .{});
        pane.addController(press.as(gtk.EventController));
        // Reached with Tab, the list has the keyboard.
        const keys = gtk.EventControllerKey.new();
        _ = gtk.EventControllerKey.signals.key_pressed.connect(keys, *List, &key, self.list, .{});
        self.reveal.as(gtk.Widget).addController(keys.as(gtk.EventController));
    }

    fn elsewhere(press: *gtk.GestureClick, _: c_int, x: f64, y: f64, list: *List) callconv(.c) void {
        if (!list.isOpen()) return;
        const pane = press.as(gtk.EventController).getWidget() orelse return;
        if (pane.pick(x, y, .{})) |at| for ([_]*gtk.Widget{ list.reveal.as(gtk.Widget), list.button.as(gtk.Widget) }) |own| {
            if (at == own or at.isAncestor(own) != 0) return;
        };
        list.set(false);
    }

    fn key(_: *gtk.EventControllerKey, pressed: c_uint, _: c_uint, _: gdk.ModifierType, list: *List) callconv(.c) c_int {
        if (pressed != gdk.KEY_Escape or !list.isOpen()) return 0;
        list.set(false);
        if (list.tv) |tv| _ = tv.widget().grabFocus();
        return 1;
    }

    fn toggled(_: *gtk.Button, list: *List) callconv(.c) void {
        list.set(!list.isOpen());
    }

    fn left(_: *gtk.Button, list: *List) callconv(.c) void {
        list.set(false);
    }
};

/// A button without a frame that leaves the keyboard with the prompt.
fn plain(button: *gtk.Button) *gtk.Widget {
    const w = button.as(gtk.Widget);
    w.addCssClass("flat");
    w.setFocusOnClick(0);
    w.setCursorFromName("pointer");
    return w;
}

/// A sheet of paper with a folded corner and a hint of what is on it, in the widget's own color.
const Sheet = struct {
    kind: Kind,
    /// How much of what is on it can be seen, from 0 to 1.
    drawn: f64,
    start: i64 = 0,

    fn new(page: ?json.Value, width: c_int, height: c_int, drawn: bool) *gtk.DrawingArea {
        const area = gtk.DrawingArea.new();
        const w = area.as(gtk.Widget);
        w.addCssClass("rip-sheet");
        w.setValign(.center);
        w.setCanTarget(0);
        area.setContentWidth(width);
        area.setContentHeight(height);
        const sheet: *Sheet = @ptrCast(@alignCast(glib.malloc(@sizeOf(Sheet))));
        sheet.* = .{ .kind = if (page) |p| Kind.of(p) else .page, .drawn = if (drawn) 1 else 0 };
        const tint = parts.number(page, "tint");
        const colors = [_][:0]const u8{ "n1", "n2", "n3", "n4", "n5", "n6" };
        if (tint >= 1 and tint <= colors.len) w.addCssClass(colors[tint - 1]);
        area.as(gobject.Object).setData("rip-drawing", sheet);
        area.setDrawFunc(&paint, sheet, &glib.free);
        return area;
    }

    fn of(area: *gtk.DrawingArea) *Sheet {
        return @ptrCast(@alignCast(area.as(gobject.Object).getData("rip-drawing").?));
    }

    fn fill(area: *gtk.DrawingArea) void {
        const w = area.as(gtk.Widget);
        if (adw.getEnableAnimations(w) == 0) return;
        of(area).drawn = 0;
        _ = w.addTickCallback(&step, null, null);
    }

    fn step(w: *gtk.Widget, clock: *gdk.FrameClock, _: ?*anyopaque) callconv(.c) c_int {
        const sheet = of(gobject.ext.cast(gtk.DrawingArea, w).?);
        if (sheet.start == 0) sheet.start = clock.getFrameTime();
        const left = 1 - std.math.clamp(@as(f64, @floatFromInt(clock.getFrameTime() - sheet.start)) / 200000.0, 0, 1);
        sheet.drawn = 1 - left * left;
        w.queueDraw();
        return @intFromBool(left != 0);
    }

    fn paint(area: *gtk.DrawingArea, cr: *cairo.Context, width: c_int, height: c_int, data: ?*anyopaque) callconv(.c) void {
        const sheet: *Sheet = @ptrCast(@alignCast(data.?));
        var color: gdk.RGBA = undefined;
        area.as(gtk.Widget).getColor(&color);
        const w: f64 = @floatFromInt(width);
        const h: f64 = @floatFromInt(height);
        const small = w < 20;
        const line_width: f64 = if (small) 1.2 else 1;
        const e = line_width / 2;
        const fold = w * 0.32;
        const r = w * 0.11;
        const pi = std.math.pi;
        cr.setLineWidth(line_width);
        cr.setLineJoin(.round);
        cr.setLineCap(.round);
        cr.newPath();
        cr.arc(e + r, e + r, r, pi, 1.5 * pi);
        cr.lineTo(w - e - fold, e);
        cr.lineTo(w - e, e + fold);
        cr.arc(w - e - r, h - e - r, r, 0, 0.5 * pi);
        cr.arc(e + r, h - e - r, r, 0.5 * pi, pi);
        cr.closePath();
        draw.setRgba(cr, color, if (small) 0 else 0.13);
        cr.fillPreserve();
        draw.setRgba(cr, color, if (small) 1 else 0.6);
        cr.stroke();
        cr.moveTo(w - e - fold, e);
        cr.lineTo(w - e - fold, e + fold);
        cr.lineTo(w - e, e + fold);
        cr.closePath();
        draw.setRgba(cr, color, if (small) 0.5 else 0.3);
        cr.fillPreserve();
        draw.setRgba(cr, color, if (small) 1 else 0.6);
        cr.stroke();
        const side = w * 0.19;
        const top = h * 0.17;
        const pen: Pen = .{ .cr = cr, .color = color, .x = side, .y = top, .w = w - 2 * side, .h = h - top - side, .drawn = sheet.drawn };
        if (small) {
            pen.bar(0, 0.46, 1, 0.12, 0.85);
            pen.bar(0, 0.78, 0.7, 0.12, 0.85);
        } else pen.sketch(sheet.kind);
    }
};

/// Draws on the free part of a sheet, which is 1 wide and 1 high.
const Pen = struct {
    cr: *cairo.Context,
    color: gdk.RGBA,
    x: f64,
    y: f64,
    w: f64,
    h: f64,
    drawn: f64,

    fn sketch(p: Pen, kind: Kind) void {
        switch (kind) {
            .document, .page => {
                p.bar(0, 0, 0.5, 0.1, 1);
                p.bar(0, 0.33, 1, 0.07, 0.6);
                p.bar(0, 0.52, 0.88, 0.07, 0.6);
                p.bar(0, 0.71, 1, 0.07, 0.6);
                p.bar(0, 0.9, 0.55, 0.07, 0.6);
            },
            .html => {
                p.bar(0, 0, 0.4, 0.1, 1);
                p.bar(0, 0.26, 1, 0.38, 0.45);
                p.bar(0, 0.75, 0.9, 0.07, 0.6);
                p.bar(0, 0.92, 0.5, 0.07, 0.6);
            },
            .slides => {
                p.bar(0, 0, 0.45, 0.1, 1);
                p.bar(0, 0.27, 1, 0.45, 0.6);
                for (0..3) |i| p.bar(0.365 * @as(f64, @floatFromInt(i)), 0.84, 0.27, 0.16, 0.4);
            },
            .dashboard => {
                for ([_]f64{ 0.2, 0.36, 0.28, 0.44 }, 0..) |tall, i| p.bar(0.27 * @as(f64, @floatFromInt(i)), 0.62 - tall, 0.19, tall, 0.85);
                p.bar(0, 0.76, 0.44, 0.24, 0.45);
                p.bar(0.56, 0.76, 0.44, 0.24, 0.45);
            },
            .diagram => {
                p.path(&.{ .{ 0.32, 0.3 }, .{ 0.32, 0.5 }, .{ 0.2, 0.5 }, .{ 0.2, 0.76 } });
                p.path(&.{ .{ 0.32, 0.5 }, .{ 0.8, 0.5 }, .{ 0.8, 0.76 } });
                p.bar(0.1, 0.08, 0.44, 0.22, 0.9);
                p.bar(0, 0.76, 0.4, 0.22, 0.6);
                p.bar(0.6, 0.76, 0.4, 0.22, 0.6);
            },
            .canvas => {
                p.bar(0, 0, 0.45, 0.1, 1);
                p.bar(0, 0.28, 0.44, 0.7, 0.6);
                p.bar(0.56, 0.28, 0.44, 0.7, 0.35);
            },
            .whiteboard => {
                p.cr.newPath();
                p.cr.moveTo(p.x, p.y + p.h * 0.3);
                p.cr.curveTo(p.x + p.w * 0.25, p.y - p.h * 0.1, p.x + p.w * 0.35, p.y + p.h * 0.75, p.x + p.w, p.y + p.h * 0.33);
                p.trace();
                p.bar(0, 0.62, 0.4, 0.36, 0.45);
                p.bar(0.56, 0.72, 0.44, 0.26, 0.75);
            },
            .graph => {
                p.path(&.{ .{ 0.22, 0.2 }, .{ 0.84, 0.52 }, .{ 0.28, 0.86 }, .{ 0.22, 0.2 } });
                for ([_][2]f64{ .{ 0.22, 0.2 }, .{ 0.84, 0.52 }, .{ 0.28, 0.86 } }) |at| p.dot(at[0], at[1]);
            },
        }
    }

    /// Grows from the left. What is further down comes a little later.
    fn bar(p: Pen, x: f64, y: f64, w: f64, h: f64, alpha: f64) void {
        const part = std.math.clamp(p.drawn * 1.6 - y * 0.6, 0, 1);
        if (part == 0) return;
        const wide = p.w * w * part;
        const high = p.h * h;
        draw.roundRect(p.cr, p.x + p.w * x, p.y + p.h * y, wide, high, @min(1.6, @min(wide, high) / 2));
        draw.setRgba(p.cr, p.color, alpha);
        p.cr.fill();
    }

    fn dot(p: Pen, x: f64, y: f64) void {
        p.cr.newPath();
        p.cr.arc(p.x + p.w * x, p.y + p.h * y, 2.6, 0, 2 * std.math.pi);
        draw.setRgba(p.cr, p.color, p.drawn);
        p.cr.fill();
    }

    fn path(p: Pen, points: []const [2]f64) void {
        p.cr.newPath();
        for (points) |at| p.cr.lineTo(p.x + p.w * at[0], p.y + p.h * at[1]);
        p.trace();
    }

    fn trace(p: Pen) void {
        draw.setRgba(p.cr, p.color, 0.6 * p.drawn);
        p.cr.stroke();
    }
};

test "rip pages: what stands under a title" {
    const Case = struct { source: []const u8, words: []const u8 };
    for ([_]Case{
        .{ .source =
        \\{"kind":"document","version":1,"update":false}
        , .words = "Document · version 1" },
        .{ .source =
        \\{"kind":"html","version":3,"update":true}
        , .words = "Web page · updated to version 3" },
        .{ .source =
        \\{"kind":"slides","update":false}
        , .words = "Slides · publishing…" },
        .{ .source =
        \\{"kind":"","update":true}
        , .words = "Page · updating…" },
        .{ .source =
        \\{"kind":"hologram","version":2}
        , .words = "Page · version 2" },
    }) |case| {
        const parsed = try std.json.parseFromSlice(json.Value, std.testing.allocator, case.source, .{});
        defer parsed.deinit();
        var buf: [128]u8 = undefined;
        try std.testing.expectEqualStrings(case.words, about(&buf, parsed.value));
        try std.testing.expectEqualStrings("Untitled page", titleOf(parsed.value));
    }
}
