//! Neovim owns the cells; GTK owns the type, composition and animation clock.
//! Keep a recording per row, not a second copy of the buffer. Cursor motion
//! and completion selection must not reshape every line of a large split.
const std = @import("std");
const gtk = @import("gtk");
const gsk = @import("gsk");
const graphene = @import("graphene");
const glib = @import("glib");
const adw = @import("adw");
const gdk = @import("gdk");
const gobject = @import("gobject");
const cairo = @import("cairo");
const pango = @import("pango");
const pangocairo = @import("pangocairo");
const grid = @import("grid.zig");
const json = @import("../../util/json.zig");
const images = @import("images.zig");
const split = @import("split.zig");
const termview = @import("../../terminal/termview.zig");
const boxdraw = @import("../../terminal/boxdraw.zig");
const settings = @import("../../settings/settings.zig");
const draw = @import("../../util/draw.zig");
const gpa = std.heap.c_allocator;

pub const Size = struct { cols: usize, rows: usize };
pub const Hit = struct {
    grid: usize = 1,
    row: usize = 0,
    col: usize = 0,
    popup: ?usize = null,
    // Over the tabs, messages or command line, which Neovim doesn't know the place of.
    chrome: bool = false,
};

fn px(n: anytype) f64 {
    return @floatFromInt(n);
}

fn rect(cr: *cairo.Context, color: u32, alpha: f64, x: f64, y: f64, w: f64, h: f64) void {
    const c = draw.channels(color);
    cr.setSourceRgba(c[0], c[1], c[2], alpha);
    cr.rectangle(x, y, w, h);
    cr.fill();
}

// File trees reserve a real space after a single-cell Nerd Font icon. Borrow
// the ink area, not the grid column: hit testing and following text stay put.
fn iconCells(cells: []const grid.Cell, i: usize) ?f64 {
    const glyph = cells[i].text();
    if (glyph.len < 3 or glyph.len > 4 or (std.unicode.utf8ByteSequenceLength(glyph[0]) catch return null) != glyph.len) return null;
    const cp = std.unicode.utf8Decode(glyph) catch return null;
    switch (cp) {
        0xe000...0xe09f, 0xe100...0xf8ff, 0xf0000...0xffffd => {},
        else => return null, // Keep Powerline separators and ordinary glyphs on the grid.
    }
    if (i + 1 == cells.len) return 1;
    const next = cells[i + 1].text();
    if (next.len == 0) return 2;
    return if (std.mem.eql(u8, next, " ")) 1.5 else 1;
}

fn boxCodepoint(text: []const u8) ?u32 {
    if (text.len < 3 or text.len > 4) return null;
    if ((std.unicode.utf8ByteSequenceLength(text[0]) catch return null) != text.len) return null;
    const cp = std.unicode.utf8Decode(text) catch return null;
    return if (boxdraw.handles(cp)) cp else null;
}

// Font glyphs stop at the font's ascent/descent, leaving gaps when line height
// or tracking increases. Use the terminal's full-cell geometry instead.
fn drawBox(cr: *cairo.Context, cp: u32, color: u32, x: f64, y: f64, w: f64, h: f64) void {
    const left = @round(x);
    const right = @round(x + w);
    if (boxdraw.isBlock(cp)) {
        var parts: [6]boxdraw.Part = undefined;
        for (boxdraw.blockParts(cp, &parts)) |part| {
            const x0 = @round(x + w * part.x0);
            const y0 = @round(y + h * part.y0);
            rect(cr, color, part.alpha, x0, y0, @round(x + w * part.x1) - x0, @round(y + h * part.y1) - y0);
        }
        return;
    }
    cr.save();
    defer cr.restore();
    draw.setColor(cr, color);
    cr.translate(0, y);
    var strokes: [8]boxdraw.Rect = undefined;
    if (boxdraw.lineRects(cp, x, 0, w, h, &strokes)) |lines| {
        for (lines) |r| {
            const x0 = if (r.x0 == x) left else r.x0;
            const x1 = if (r.x1 == x + w) right else r.x1;
            cr.rectangle(x0, r.y0, x1 - x0, r.y1 - r.y0);
        }
        cr.fill();
    } else if (boxdraw.roundedPath(cp, x, w, h, .{ left, right })) |path| {
        defer path.unref();
        cr.setLineWidth(boxdraw.lineThickness(h));
        path.toCairo(cr);
        cr.stroke();
    } else boxdraw.draw(cr, cp, x, 0, w, h);
}

fn shadow(cr: *cairo.Context, w: f64, h: f64, fg: u32, radius: f64) void {
    cr.save();
    defer cr.restore();
    // Leave the interior alone, including through winblend/pumblend.
    cr.rectangle(-12, -12, w + 24, h + 28);
    draw.roundRect(cr, 0, 0, w, h, radius);
    cr.setFillRule(.even_odd);
    cr.clip();
    for (1..11) |i| {
        const d = px(i);
        draw.roundRect(cr, -d, -d * 0.5, w + d * 2, h + d * 2, radius + d);
        cr.setSourceRgba(0, 0, 0, 0.065 * (1 - d / 11));
        cr.fill();
    }
    const c = draw.channels(fg);
    cr.setSourceRgba(c[0], c[1], c[2], 0.13);
    draw.roundRect(cr, -1, -1, w + 2, h + 2, radius + 1);
    cr.fill();
}

// Preserve the original scroll rate of 41 per second across advance's eight time constants.
const default_scroll_time: f64 = 8.0 / 41.0;

// Exact critically damped motion in seconds. Preserve velocity when another
// input moves the target mid-frame, but never coast past the destination.
fn advance(offset: *f64, velocity: *f64, seconds: f64, duration: f64) bool {
    // At eight time constants a normal scroll has less than a pixel left.
    // Four left a stuttering tail well past the requested duration.
    const rate = 8 / @max(0.001, duration);
    const d = offset.*;
    if (seconds >= 0.25 or @abs(d) < 0.5) {
        offset.* = 0;
        velocity.* = 0;
        return false;
    }
    const v = std.math.clamp(velocity.* / d, -rate, 0) * d;
    const pull = v + rate * d;
    const decay = @exp(-rate * seconds);
    offset.* = (d + pull * seconds) * decay;
    velocity.* = (v - pull * rate * seconds) * decay;
    return true;
}

fn boundsRect(x: f64, y: f64, w: f64, h: f64) graphene.Rect {
    return .{ .f_origin = .{ .f_x = @floatCast(x), .f_y = @floatCast(y) }, .f_size = .{ .f_width = @floatCast(w), .f_height = @floatCast(h) } };
}

const Row = struct {
    // A blank row can have a valid key without any drawing commands.
    key: ?u64 = null,
    image: ?*cairo.Surface = null,
    node: ?*gsk.RenderNode = null,

    fn clear(r: *Row) void {
        if (r.image) |s| s.destroy();
        if (r.node) |n| n.unref();
        r.* = .{};
    }

    fn show(r: Row, target: anytype, y: f64, w: f64, h: f64) void {
        if (@TypeOf(target) == *gtk.Snapshot) {
            if (r.node) |node| {
                target.save();
                target.translate(&.{ .f_x = 0, .f_y = @floatCast(y) });
                target.appendNode(node);
                target.restore();
            } else if (r.image) |image| {
                // Keep the same bleed as the recording: fractional node bounds
                // must not antialias the hard clip between adjacent highlights.
                const cr = target.appendCairo(&boundsRect(-1, y - 1, w + 2, h + 2));
                defer cr.destroy();
                cr.setSourceSurface(image, 0, y);
                cr.paint();
            }
            return;
        }
        const cr = target;
        if (r.node) |node| {
            cr.save();
            cr.translate(0, y);
            node.draw(cr);
            cr.restore();
            return;
        }
        const image = r.image orelse return;
        cr.setSourceSurface(image, 0, y);
        cr.paint();
    }
};

const Bounds = struct {
    x: f64,
    y: f64,
    w: f64,
    h: f64,
    float_z: ?i32 = null,
    radius: f64 = 0,

    fn contains(b: Bounds, x: f64, y: f64) bool {
        if (x < b.x or x >= b.x + b.w or y < b.y or y >= b.y + b.h) return false;
        if (b.radius == 0) return true;
        const dx = @max(0, b.radius - @min(x - b.x, b.x + b.w - x));
        const dy = @max(0, b.radius - @min(y - b.y, b.y + b.h - y));
        return dx * dx + dy * dy <= b.radius * b.radius;
    }

    fn path(b: Bounds, cr: *cairo.Context) void {
        if (b.radius == 0) return cr.rectangle(b.x, b.y, b.w, b.h);
        draw.roundRect(cr, b.x, b.y, b.w, b.h, b.radius);
    }

    fn clip(b: Bounds, cr: *cairo.Context) void {
        b.path(cr);
        cr.clip();
    }

    // Plugins may compose one window from several grids at the same zindex.
    // Cut peers out separately: a single even-odd path would reopen overlaps.
    fn excludePeers(b: Bounds, cr: *cairo.Context, root: Bounds, peers: []const Bounds) void {
        cr.setFillRule(.even_odd);
        defer cr.setFillRule(.winding);
        for (peers) |peer| {
            if (peer.float_z != b.float_z) continue;
            if (peer.x >= b.x + b.w + 12 or peer.x + peer.w <= b.x - 12 or
                peer.y >= b.y + b.h + 16 or peer.y + peer.h <= b.y - 12) continue;
            cr.rectangle(root.x, root.y, root.w, root.h);
            peer.path(cr);
            cr.clip();
        }
    }
};

const Slide = struct {
    col: i32,
    row: i32,
    x: f64 = 0,
    y: f64 = 3,
    remaining: f64,

    fn move(s: *Slide, p: *const Paint, g: *const grid.Grid) void {
        if (s.col == g.col and s.row == g.row) return;
        // ui2 can park a scratch float thousands of columns off-screen.
        const root = p.model.grid(1) orelse return;
        const on_screen = s.col < root.cols and s.row < root.rows and g.col < root.cols and g.row < root.rows;
        s.x = if (on_screen) s.x + @round(px(s.col) * p.cell_w) - @round(px(g.col) * p.cell_w) else 0;
        s.y = if (on_screen) s.y + px(s.row - g.row) * p.cell_h else 0;
        s.remaining = p.position_time;
        s.col = g.col;
        s.row = g.row;
    }
};

const Layer = struct {
    const Trail = [64]Row;
    slide: ?Slide = null,
    id: u32,
    rows: []Row,
    cols: u32,
    // Keep outgoing row references for wheel steps and half-page jumps.
    trail: Trail = @splat(.{}),
    velocity: f64 = 0,
    pending: i32 = 0,
    dy: f64 = 0,
    top: u32 = 0,
    bot: u32 = 0,
    left: u32 = 0,
    right: u32 = 0,

    fn deinit(l: *Layer) void {
        for (l.rows) |*r| r.clear();
        for (&l.trail) |*r| r.clear();
        gpa.free(l.rows);
    }

    fn queue(l: *Layer, g: *const grid.Grid, far_lines: i32) void {
        if (g.scroll_rows == 0) return;
        if (g.far_jump or l.top != g.scroll_top or l.bot != g.scroll_bot or l.left != g.scroll_left or l.right != g.scroll_right) {
            l.dy = 0;
            l.velocity = 0;
            l.pending = 0;
        }
        l.top = g.scroll_top;
        l.bot = g.scroll_bot;
        l.left = g.scroll_left;
        l.right = g.scroll_right;
        // gg/G and search jumps have no intervening rows to animate. Give
        // them a short directional arrival, not a full screen of unrelated text.
        l.pending +|= if (g.far_jump) std.math.clamp(g.scroll_rows, -far_lines, far_lines) else g.scroll_rows;
    }

    fn shift(l: *Layer, height: f64) void {
        if (l.pending == 0) return;
        defer l.pending = 0;
        const n = @min(@abs(l.pending), l.trail.len, l.bot -| l.top);
        if (n == 0 or l.bot > l.rows.len or l.left >= l.right or l.right > l.cols) {
            l.dy = 0;
            l.velocity = 0;
            return;
        }
        const band = l.rows[l.top..l.bot];
        const up = l.pending > 0;
        const limit = height * px(@min(l.trail.len, band.len));
        const delta = px(n) * height;
        l.dy = std.math.clamp(l.dy + (if (up) delta else -delta), -limit, limit);
        var next: Trail = @splat(.{});
        for (&next, 0..) |*r, i| {
            if (px(i) * height >= @abs(l.dy)) break;
            // Reversing before a step settles consumes the nearest trailing
            // rows instead of putting rows from the opposite edge there.
            const old = if (up != (l.dy > 0))
                (if (i + n < l.trail.len) l.trail[i + n] else break)
            else if (i < n)
                band[if (up) n - i - 1 else band.len - n + i]
            else
                l.trail[i - n];
            if (old.image) |s| r.image = s.reference();
            if (old.node) |node| r.node = node.ref();
        }
        for (&l.trail) |*r| r.clear();
        l.trail = next;
        if (n < band.len and l.left == 0 and l.right == l.cols) std.mem.rotate(Row, band, if (up) n else band.len - n);
    }

    fn inBand(l: *const Layer, row: f64, col: f64) bool {
        return col >= px(l.left) and col < px(l.right) and row >= px(l.top) and row < px(l.bot);
    }

    fn cursorY(l: *const Layer, c: grid.Cursor, h: f64) ?f64 {
        const y = px(c.row) * h;
        if (!l.inBand(px(c.row), px(c.col))) return y;
        const shifted = y + @round(l.dy);
        // Don't paint a cursor or its shader on a pinned winbar or status line.
        if (shifted < px(l.top) * h or shifted + h > px(l.bot) * h) return null;
        return shifted;
    }

    fn show(l: *Layer, p: *const Paint, cr: anytype) void {
        const native = @TypeOf(cr) == *gtk.Snapshot;
        const h = p.cell_h;
        const dy = @round(l.dy);
        const x = @round(px(l.left) * p.cell_w);
        const w = @round(px(l.right) * p.cell_w) - x;
        const y = px(l.top) * h;
        const height = px(l.bot -| l.top) * h;
        if (dy != 0) {
            if (native) cr.pushClip(&boundsRect(x, y, w, height)) else {
                cr.save();
                cr.rectangle(x, y, w, height);
                cr.clip();
            }
            for (l.rows[l.top..l.bot], 0..) |r, i| r.show(cr, y + px(i) * h + dy, w, h);
            for (l.trail, 0..) |r, i| {
                if (px(i) * h >= @abs(dy)) break;
                const edge = if (dy > 0) y - px(i + 1) * h else y + height + px(i) * h;
                r.show(cr, edge + dy, w, h);
            }
            if (native) cr.pop() else {
                cr.restore();
                // Number columns, winbars and status lines outside the scroll
                // rectangle are already up to date. They stay pinned.
                cr.rectangle(0, 0, @round(px(l.cols) * p.cell_w), px(l.rows.len) * h);
                cr.rectangle(x, y, w, height);
                cr.setFillRule(.even_odd);
                cr.clip();
            }
        }
        for (l.rows, 0..) |r, i| {
            if (dy != 0 and l.left == 0 and l.right == l.cols and i >= l.top and i < l.bot) continue;
            r.show(cr, px(i) * h, @round(px(l.cols) * p.cell_w), h);
        }
    }
};

const Menu = struct { x: f64, y: f64, w: f64, h: f64, first: usize, count: usize, word_width: f64, kind_width: f64 };

pub const Canvas = extern struct {
    parent_instance: Parent,
    painter: ?*Paint,
    pub const Parent = gtk.Widget;
    pub const getGObjectType = gobject.ext.defineClass(Canvas, .{ .name = "RenuxNvim", .classInit = &Class.init });
    pub fn new() *Canvas {
        return gobject.ext.newInstance(Canvas, .{});
    }
    pub fn as(self: *Canvas, comptime T: type) *T {
        return gobject.ext.as(T, self);
    }
    pub const Class = extern struct {
        parent_class: Parent.Class,
        pub const Instance = Canvas;
        fn init(class: *Class) callconv(.c) void {
            gtk.Widget.virtual_methods.snapshot.implement(class, &snapshot);
        }
        pub fn as(class: *Class, comptime T: type) *T {
            return gobject.ext.as(T, class);
        }
    };
    fn snapshot(self: *Canvas, sn: *gtk.Snapshot) callconv(.c) void {
        const w = self.as(gtk.Widget);
        if (self.painter) |p| p.paint(sn, w.getWidth(), w.getHeight());
    }
};

pub const Paint = struct {
    area: ?*Canvas = null,
    model: *grid.Model = undefined,
    selection: ?@import("input.zig").Selection = null,
    term: *termview.TermView = undefined,
    look: @import("../../terminal/shader.zig").Look = .{},
    top_rows: u32 = 0,
    pad_x: f64 = 0,
    pad_y: f64 = 0,
    pad_right: f64 = 0,
    pad_bottom: f64 = 0,
    position_time: f64 = 0.15,
    scroll_time: f64 = default_scroll_time,
    far_lines: i32 = 1,
    shadows: bool = true,
    corner_radius: f64 = 0,
    stroke_scale: f64 = 1,
    base_scale: f64 = 1,
    extra: [4]f64 = @splat(0),
    cell_w: f64 = 1,
    cell_h: f64 = 1,
    baseline: f64 = 0,
    underline_width: f64 = 1,
    scale: f64 = 1,
    font: ?termview.Font = null,
    layout: ?*pango.Layout = null,
    layers: std.ArrayList(Layer) = .empty,
    tiles: split.Layout = .{},
    transition: ?split.Motion = null,
    dirty: bool = true,
    placements: u64 = 0,
    popup_info: bool = true,
    icon_font: ?*pango.FontDescription = null,
    tick: c_uint = 0,
    last_us: i64 = 0,
    blink: ?struct { cursor: grid.Cursor, mode: u32, on: bool = true, timer: c_uint = 0 } = null,

    pub fn init(p: *Paint, area: *Canvas, model: *grid.Model, tv: *termview.TermView) void {
        p.term = tv;
        p.area = area;
        p.model = model;
        const context = area.as(gtk.Widget).createPangoContext();
        defer context.as(gobject.Object).unref();
        p.layout = pango.Layout.new(context);
        p.layout.?.setAutoDir(0);
        p.layout.?.setSingleParagraphMode(1);
        p.fontChanged();
        area.painter = p;
    }

    pub fn deinit(p: *Paint) void {
        if (p.area) |a| {
            if (p.tick != 0) a.as(gtk.Widget).removeTickCallback(p.tick);
            a.painter = null;
        }
        p.stopBlink();
        if (p.layout) |l| l.as(gobject.Object).unref();
        if (p.icon_font) |desc| desc.free();
        if (p.font) |*f| f.deinit();
        for (p.layers.items) |*layer| layer.deinit();
        p.layers.deinit(gpa);
        p.stopSplit();
        p.* = .{};
    }

    // Convert Nvim's Family_Name:h14 style to Pango, retaining fallback families.
    fn guiFont(source: ?termview.Font, spec: []const u8, scale: f64, opts: *cairo.FontOptions) struct { font: termview.Font, tracking: f64 } {
        if (spec.len == 0) if (source) |f| return .{ .font = f.scaled(scale), .tracking = 0 };
        var base = if (source) |f| f.scaled(1) else termview.Font.init("Monospace 12");
        defer base.deinit();
        var names: [256:0]u8 = @splat(0);
        var len: usize = 0;
        var point_size: ?f64 = null;
        var tracking: f64 = 0;
        var fonts = std.mem.tokenizeScalar(u8, spec, ',');
        while (fonts.next()) |item| {
            var parts = std.mem.splitScalar(u8, item, ':');
            const family = std.mem.trim(u8, parts.next().?, " ");
            if (len + family.len + 1 > names.len) continue;
            if (len != 0 and family.len != 0) {
                names[len] = ',';
                len += 1;
            }
            var escaped = false;
            for (family) |ch| {
                if (!escaped and ch == '\\') {
                    escaped = true;
                    continue;
                }
                names[len] = if (!escaped and ch == '_') ' ' else ch;
                escaped = false;
                len += 1;
            }
            while (parts.next()) |part| {
                if (part.len == 0) continue;
                if (part[0] == 'h' or part[0] == 'w') {
                    const points = std.fmt.parseFloat(f64, part[1..]) catch continue;
                    if (part[0] == 'h') {
                        if (point_size == null and points >= 4 and points <= 96) point_size = points;
                    } else if (@abs(points) <= 96) tracking = points;
                    continue;
                }
                if (std.mem.eql(u8, part, "b")) base.regular.setWeight(.bold);
                if (std.mem.eql(u8, part, "i")) base.regular.setStyle(.italic);
                if (std.mem.eql(u8, part, "#e-alias")) opts.setAntialias(.none);
                if (std.mem.eql(u8, part, "#e-antialias")) opts.setAntialias(.gray);
                if (std.mem.eql(u8, part, "#e-subpixelantialias")) opts.setAntialias(.subpixel);
                if (std.mem.eql(u8, part, "#h-none")) opts.setHintStyle(.none);
                if (std.mem.eql(u8, part, "#h-slight")) opts.setHintStyle(.slight);
                if (std.mem.eql(u8, part, "#h-normal")) opts.setHintStyle(.medium);
                if (std.mem.eql(u8, part, "#h-full")) opts.setHintStyle(.full);
            }
        }
        if (len > 0) {
            // Leave the pane font and bundled symbols behind explicit fallbacks.
            var buf: [512]u8 = undefined;
            const families = if (base.regular.getFamily()) |rest|
                std.fmt.bufPrintSentinel(&buf, "{s},{s}", .{ names[0..len], std.mem.span(rest) }, 0) catch names[0..len :0]
            else
                names[0..len :0];
            base.regular.setFamily(families.ptr);
        }
        if (point_size) |points| base.regular.setSize(@intFromFloat(@round(points * pango.SCALE)));
        return .{ .font = base.scaled(scale), .tracking = tracking * scale };
    }

    // Optional GUI globals are sampled with the title, not on every key.
    // User zoom is relative to the configured scale and survives status polls.
    pub fn configure(p: *Paint, prefs: ?json.Value) bool {
        p.position_time = std.math.clamp(json.float(prefs, "position_animation_length") orelse 0.15, 0, 2);
        p.scroll_time = std.math.clamp(json.float(prefs, "scroll_animation_length") orelse default_scroll_time, 0, 2);
        p.far_lines = @intCast(std.math.clamp(json.int(prefs, "scroll_animation_far_lines") orelse 1, 0, 64));
        const shadows = json.boolean(prefs, "floating_shadow") orelse true;
        const corner = std.math.clamp(json.float(prefs, "floating_corner_radius") orelse 0, 0, 1);
        const stroke = std.math.clamp(json.float(prefs, "underline_stroke_scale") orelse 1, 0, 8);
        if (shadows != p.shadows or corner != p.corner_radius or stroke != p.stroke_scale) {
            p.shadows = shadows;
            p.corner_radius = corner;
            p.stroke_scale = stroke;
            p.dirty = true;
            if (p.area) |area| area.as(gtk.Widget).queueDraw();
        }
        const scale = std.math.clamp(json.float(prefs, "scale_factor") orelse 1, 0.4, 4);
        var extra: [4]f64 = undefined;
        inline for (.{ "left", "top", "right", "bottom" }, 0..) |edge, i| {
            extra[i] = @round(std.math.clamp(json.float(prefs, "padding_" ++ edge) orelse 0, 0, 64));
        }
        if (scale == p.base_scale and std.meta.eql(extra, p.extra)) return false;
        p.extra = extra;
        p.scale = std.math.clamp(p.scale * scale / p.base_scale, 0.4, 4);
        p.base_scale = scale;
        return true;
    }

    pub fn fontChanged(p: *Paint) void {
        const layout = p.layout orelse return;
        if (p.font) |*f| f.deinit();
        const custom = std.mem.sliceTo(&p.model.guifont, 0);
        const prefs = &settings.current;
        const opts = cairo.FontOptions.create();
        defer opts.destroy();
        opts.setAntialias(if (prefs.font_smoothing) .default else .none);
        const gui = guiFont(p.term.fontOf(), custom, p.scale, opts);
        p.font = gui.font;
        // Prefer the full-width symbols face when installed; the bundled mono
        // face remains the fallback for machines without a Nerd Font.
        if (p.icon_font) |desc| desc.free();
        p.icon_font = p.font.?.regular.copy();
        if (p.icon_font) |desc| if (desc.getFamily()) |family| {
            desc.setWeight(.normal);
            desc.setStyle(.normal);
            var buf: [544]u8 = undefined;
            if (std.fmt.bufPrintSentinel(&buf, "Symbols Nerd Font,{s}", .{std.mem.span(family)}, 0)) |names| desc.setFamily(names.ptr) else |_| {}
        };
        pangocairo.contextSetFontOptions(layout.getContext(), opts);
        layout.contextChanged();
        layout.setFontDescription(p.font.?.regular);
        termview.setTextAttrs(layout, 0);
        layout.setText("MMMMMMMMMMMMMMMMMMMMMMMMMMMMMMMMMMMMMMMM", -1);
        var width: c_int = 0;
        var height: c_int = 0;
        layout.getSize(&width, &height);
        const natural = @ceil(px(height) / pango.SCALE);
        p.underline_width = boxdraw.lineThickness(natural);
        const dpi = pangocairo.contextGetResolution(layout.getContext());
        const advance_px = px(width) / pango.SCALE / 40;
        const spacing = prefs.letter_spacing + gui.tracking * (if (dpi > 0) dpi else 96) / 72;
        p.cell_w = @max(1, advance_px + spacing);
        p.cell_h = @max(1, @round(natural * prefs.line_height));
        p.baseline = px(layout.getBaseline()) / pango.SCALE + @floor((p.cell_h - natural) / 2);
        // The overlay's Pango context can round differently from the terminal's.
        if (p.scale == 1 and custom.len == 0) {
            p.cell_w = p.term.cell_w;
            p.cell_h = p.term.cell_h;
            p.baseline = p.term.baseline;
        }
        const extra = @max(1 - p.cell_h, px(p.model.linespace));
        p.cell_h += extra;
        p.baseline += @floor(extra / 2);
        termview.setTextAttrs(layout, @max(1 - advance_px, spacing));
        for (p.layers.items) |*layer| layer.deinit();
        p.layers.clearRetainingCapacity();
        p.stopSplit();
        p.tiles = .{};
        p.look.cursor_visible = false;
        p.dirty = true;
        if (p.area) |a| a.as(gtk.Widget).queueDraw();
    }

    pub fn zoom(p: *Paint, steps: f64) bool {
        const next = if (steps == 0) p.base_scale else std.math.clamp(p.scale * std.math.pow(f64, 1.1, steps), 0.4, 4);
        if (next == p.scale) return false;
        p.scale = next;
        p.fontChanged();
        return true;
    }

    // In a small split, drop optional padding before it squeezes out the
    // command line. Restore it automatically when the split grows again.
    fn fitPadding(p: *Paint, width: c_int, height: c_int) void {
        const wide = px(width) >= 2 * termview.pad_x + p.extra[0] + p.extra[2] + 4 * p.cell_w;
        const tall = px(height) >= 2 * termview.pad_y + p.extra[1] + p.extra[3] + 4 * p.cell_h;
        p.pad_x = termview.pad_x + if (wide) p.extra[0] else 0;
        p.pad_right = termview.pad_x + if (wide) p.extra[2] else 0;
        p.pad_y = termview.pad_y + if (tall) p.extra[1] else 0;
        p.pad_bottom = termview.pad_y + if (tall) p.extra[3] else 0;
    }

    pub fn size(p: *Paint, width: c_int, height: c_int) Size {
        p.fitPadding(width, height);
        return .{ .cols = @intFromFloat(@max(0, (px(width) - p.pad_x - p.pad_right) / p.cell_w)), .rows = @intFromFloat(@max(0, (px(height) - p.pad_y - p.pad_bottom) / p.cell_h)) };
    }

    fn bounds(p: *const Paint, g: *const grid.Grid) Bounds {
        var b: Bounds = .{
            .x = @round(px(g.col) * p.cell_w),
            .y = (px(g.row) + px(p.top_rows)) * p.cell_h,
            .w = @round(px(g.cols) * p.cell_w),
            .h = px(g.rows) * p.cell_h,
            .float_z = if (g.visible and g.floating) g.zindex else null,
        };
        if (g.floating) b.radius = @min(p.corner_radius * p.cell_h, b.w / 2, b.h / 2);
        if (g.floating) for (p.layers.items) |*l| {
            if (l.id != g.id) continue;
            if (l.slide) |s| {
                b.x += @round(s.x);
                b.y += @round(s.y);
            }
            break;
        };
        return b;
    }

    fn shownMenu(p: *const Paint) ?Menu {
        const w = (p.area orelse return null).as(gtk.Widget);
        return p.menu(px(w.getWidth()) - p.pad_x - p.pad_right, px(w.getHeight()) - p.pad_y - p.pad_bottom);
    }

    // The wheel moves a long completion list, not the selection.
    pub fn scrollMenu(p: *Paint, lines: i32) void {
        const m = p.shownMenu() orelse return;
        const pop = &p.model.popup;
        pop.top = if (lines < 0) m.first -| @abs(lines) else @min(m.first + @abs(lines), pop.items.items.len - m.count);
        p.area.?.as(gtk.Widget).queueDraw();
    }

    pub fn hit(p: *const Paint, widget_x: f64, widget_y: f64) Hit {
        var x = widget_x - p.pad_x;
        var y = widget_y - p.pad_y;
        var result: Hit = .{};
        if (p.shownMenu()) |m| {
            if (x >= m.x and x < m.x + m.w and y >= m.y and y < m.y + m.h)
                result.popup = p.model.popup.offset + m.first + @as(usize, @intFromFloat((y - m.y) / p.cell_h));
        }
        if (p.transition) |m| {
            const pos = m.map(.{ x, y }, true);
            x = pos[0];
            y = pos[1];
        }
        var grids = std.mem.reverseIterator(p.model.grids.items);
        while (grids.next()) |g| {
            if (!g.visible or g.rows == 0 or g.cols == 0) continue;
            const b = p.bounds(&g);
            if (!g.focusable) {
                // Chrome spans the pane, and nothing of Neovim's is below the command line.
                if (g.id >= grid.cmdline_id and y >= b.y and (y < b.y + b.h or g.id == grid.cmdline_id)) result.chrome = true;
                continue;
            }
            if (g.id != 1 and !b.contains(x, y)) continue;
            if (g.floating and !p.bounds(p.model.grid(1) orelse continue).contains(x, y)) continue;
            const col = (x - b.x) / p.cell_w;
            var row = (y - b.y) / p.cell_h;
            for (p.layers.items) |*l| {
                if (l.id == g.id and l.inBand(row, col))
                    row = std.math.clamp(row - @round(l.dy) / p.cell_h, px(l.top), px(l.bot -| 1));
            }
            result.grid = g.id;
            result.row = @intFromFloat(std.math.clamp(row, 0, px(g.rows - 1)));
            result.col = @intFromFloat(std.math.clamp(col, 0, px(g.cols - 1)));
            break;
        }
        return result;
    }

    fn stopSplit(p: *Paint) void {
        if (p.transition) |m| if (m.previous) |s| s.destroy();
        p.transition = null;
    }

    // Capture only on a layout change, before updateLayers releases resized
    // grids. Row recordings contain no cursor and keep their own font refs.
    fn outgoing(p: *Paint, m: split.Motion) ?*cairo.Surface {
        const surface = cairo.Surface.recordingCreate(.color_alpha, &.{ .x = m.lo[0], .y = m.lo[1], .width = m.hi[0] - m.lo[0], .height = m.hi[1] - m.lo[1] });
        const cr = cairo.Context.create(surface);
        defer cr.destroy();
        for (0..p.tiles.len + 1) |i| {
            if (p.tiles.composed and i != 0) break;
            const tile = if (i == 0) split.Tile{ .id = 1, .lo = .{ 0, px(p.top_rows) * p.cell_h }, .hi = .{ px(p.tiles.cols) * p.cell_w, px(p.tiles.rows + p.top_rows) * p.cell_h } } else p.tiles.tiles[i - 1];
            if (tile.hi[0] <= m.lo[0] or tile.lo[0] >= m.hi[0] or tile.hi[1] <= m.lo[1] or tile.lo[1] >= m.hi[1]) continue;
            const layer = for (p.layers.items) |*l| {
                if (l.id == tile.id) break l;
            } else {
                surface.destroy();
                return null;
            };
            cr.save();
            cr.translate(tile.lo[0], tile.lo[1]);
            cr.rectangle(0, 0, tile.hi[0] - tile.lo[0], tile.hi[1] - tile.lo[1]);
            cr.clip();
            cr.setOperator(.clear);
            cr.paint();
            cr.setOperator(.over);
            layer.show(p, cr);
            cr.restore();
        }
        return surface;
    }

    pub fn layoutChanged(p: *Paint, windows: []const std.json.Value) void {
        const next = split.Layout.read(p.model, windows, .{ p.cell_w, p.cell_h }, p.top_rows);
        if (p.tiles.same(&next)) return;
        defer p.tiles = next;
        const w = p.area.?.as(gtk.Widget);
        if (p.position_time == 0 or w.getMapped() == 0 or adw.getEnableAnimations(w) == 0) return p.stopSplit();
        var m = split.Motion.init(&p.tiles, &next) orelse return p.stopSplit();
        m.remaining = p.position_time;
        if (p.transition) |old| m.retarget(old);
        p.stopSplit();
        m.previous = p.outgoing(m) orelse return;
        p.transition = m;
    }

    pub fn changed(p: *Paint) void {
        const w = (p.area orelse return).as(gtk.Widget);
        // An audible bell also reaches the terminal, which flashes by itself.
        if (p.model.visual_bell) p.term.flash();
        p.model.visual_bell = false;
        const motion = w.getMapped() != 0 and adw.getEnableAnimations(w) != 0;
        if (p.updateLayers(motion) and p.tick == 0) {
            // A frame clock can still refer to the last paint before a long idle.
            p.last_us = glib.getMonotonicTime();
            p.tick = w.addTickCallback(&frame, p, null);
        }
        w.queueDraw();
    }

    fn updateLayers(p: *Paint, motion: bool) bool {
        if (p.selection) |s| if (!s.valid(p.model)) {
            p.selection = null;
        };
        p.dirty = true;
        if (!motion) p.stopSplit();
        var moving = p.transition != null;
        var i: usize = 0;
        while (i < p.layers.items.len) {
            const l = &p.layers.items[i];
            const g = p.model.grid(l.id);
            if (g == null or !g.?.visible or g.?.rows != l.rows.len or g.?.cols != l.cols) {
                l.deinit();
                _ = p.layers.swapRemove(i);
                continue;
            }
            if (!motion or !g.?.floating or p.position_time == 0) l.slide = null;
            if (motion and p.scroll_time > 0) l.queue(g.?, p.far_lines) else {
                l.pending = 0;
                l.dy = 0;
                l.velocity = 0;
            }
            moving = moving or l.pending != 0 or l.dy != 0;
            i += 1;
        }
        if (motion and p.position_time > 0) for (p.model.grids.items) |*g| {
            if (!g.visible or !g.floating) continue;
            const l = p.layerFor(g) orelse continue;
            if (l.slide) |*s| s.move(p, g) else l.slide = .{ .col = g.col, .row = g.row, .remaining = p.position_time };
            moving = moving or l.slide.?.x != 0 or l.slide.?.y != 0;
        };
        // Paging messages repaints with no new redraw, which must not queue this scroll again.
        for (p.model.grids.items) |*g| {
            g.scroll_rows = 0;
            g.far_jump = false;
        }
        return moving;
    }

    fn frame(w: *gtk.Widget, clock: *gdk.FrameClock, data: ?*anyopaque) callconv(.c) c_int {
        const p: *Paint = @ptrCast(@alignCast(data.?));
        const now = clock.getFrameTime();
        const motion = adw.getEnableAnimations(w) != 0;
        const seconds = if (motion) px(@max(0, now - p.last_us)) / 1_000_000 else 1;
        p.last_us = @max(p.last_us, now);
        var moving = false;
        var repaint = p.dirty;
        for (p.layers.items) |*l| {
            const before = @round(l.dy);
            if (motion) l.shift(p.cell_h) else l.pending = 0;
            moving = advance(&l.dy, &l.velocity, seconds, p.scroll_time) or moving;
            repaint = repaint or @round(l.dy) != before;
            if (l.slide) |*s| {
                const x = @round(s.x);
                const y = @round(s.y);
                const ratio = if (motion) split.decay(&s.remaining, seconds) else 0;
                s.x *= ratio;
                s.y *= ratio;
                repaint = repaint or @round(s.x) != x or @round(s.y) != y;
                moving = moving or @abs(s.x) >= 0.5 or @abs(s.y) >= 0.5;
            }
        }
        if (p.transition) |*m| {
            const before = @round(m.offset);
            if (motion and m.step(seconds)) {
                repaint = repaint or before != @round(m.offset);
                moving = true;
            } else {
                p.stopSplit();
                repaint = true;
            }
        }
        if (!moving) p.tick = 0;
        // The renderer snaps text to pixels. No need to replay a whole pane
        // when the frame clock advanced but the displayed position didn't.
        if (repaint) w.queueDraw();
        return @intFromBool(moving);
    }

    fn paint(p: *Paint, sn: *gtk.Snapshot, widget_w: c_int, widget_h: c_int) void {
        p.look.cursor_visible = false;
        defer if (!p.look.cursor_visible) p.stopBlink();
        defer if (termview.on_drawn) |drawn| drawn(p.term);
        // Default cells are clear, so what shows behind the text is the pane's own background.
        defer termview.fadeInactive(p.term, sn, termview.theme_bg, px(widget_w), px(widget_h));
        // Leave the default background clear so the Renux pane shows through.
        p.fitPadding(widget_w, widget_h);
        const width = px(widget_w) - p.pad_x - p.pad_right;
        const height = px(widget_h) - p.pad_y - p.pad_bottom;
        if (width <= 0 or height <= 0) return;
        // The terminal under this view keeps the bell's time but isn't drawn.
        const flash = px(p.term.flash_until - glib.getMonotonicTime()) / 180_000;
        if (flash <= 0 and p.snapshotGrid(sn, width, height)) return;
        const cr = sn.appendCairo(&boundsRect(0, 0, px(widget_w), px(widget_h)));
        defer cr.destroy();
        defer if (flash > 0) rect(cr, p.model.defaults.fg, 0.14 * flash, 0, 0, px(widget_w), px(widget_h));
        cr.save();
        defer cr.restore();
        cr.translate(p.pad_x, p.pad_y);
        cr.rectangle(0, 0, width, height);
        cr.clip();
        if (p.transition) |m| {
            const live = cairo.Surface.recordingCreate(.color_alpha, &.{ .x = 0, .y = 0, .width = width, .height = height });
            defer live.destroy();
            const scene = cairo.Context.create(live);
            p.drawScene(scene, width, height);
            scene.destroy();
            m.show(cr, live, width, height);
        } else p.drawScene(cr, width, height);
        if (p.menu(width, height)) |m| {
            p.drawMenu(cr, m);
            if (p.popup_info) p.drawInfo(cr, m, width, height);
        }
    }

    // Let GTK reuse glyphs instead of rasterizing and uploading the entire
    // pane on every scroll tick. Keep the compositor for overlapping grids.
    // Only a composed view has a single grid: with multigrid there are always
    // a window grid and the command line besides grid 1.
    fn snapshotGrid(p: *Paint, sn: *gtk.Snapshot, width: f64, height: f64) bool {
        if (p.transition != null or p.selection != null or p.model.grids.items.len != 1 or p.placements != 0 or p.menu(width, height) != null) return false;
        if (p.term.term()) |t| if (t.hasGraphics()) return false;
        const g = &p.model.grids.items[0];
        if (g.id != 1 or !g.visible or g.rows == 0 or g.cols == 0) return false;
        const layer = p.layerFor(g) orelse return false;
        if ((layer.pending != 0 or layer.dy != 0) and (layer.left != 0 or layer.right != g.cols)) return false;
        const b = p.bounds(g);
        if (b.y >= height) return false;
        sn.save();
        defer sn.restore();
        sn.translate(&.{ .f_x = @floatCast(p.pad_x), .f_y = @floatCast(p.pad_y + b.y) });
        sn.pushClip(&boundsRect(0, 0, @min(width, b.w), @min(height - b.y, b.h)));
        defer sn.pop();
        layer.shift(p.cell_h);
        for (layer.rows, 0..) |*r, i| {
            if (p.dirty or r.key == null) p.record(g, @intCast(i), r, b.w, true);
        }
        layer.show(p, sn);
        p.dirty = false;
        const c = p.model.cursor;
        if (c.grid == g.id and !p.model.busy and c.row < g.rows and c.col < g.cols) {
            const y = layer.cursorY(c, p.cell_h) orelse return true;
            const cr = sn.appendCairo(&boundsRect(0, y, b.w, p.cell_h));
            defer cr.destroy();
            p.cursor(cr, g, b, layer);
        }
        return true;
    }

    fn drawScene(p: *Paint, cr: *cairo.Context, width: f64, height: f64) void {
        images.draw(p, cr, false);
        p.drawGrids(cr, width, height);
        images.draw(p, cr, true);
    }

    fn drawGrids(p: *Paint, cr: *cairo.Context, width: f64, height: f64) void {
        const grids = p.model.grids.items;
        var boxes: [grid.max_grids]Bounds = undefined;
        for (grids, 0..) |*g, i| boxes[i] = p.bounds(g);
        for (grids, 0..) |*g, index| {
            if (!g.visible or g.rows == 0 or g.cols == 0) continue;
            const b = boxes[index];
            const layer = p.layerFor(g) orelse continue;
            if (b.x >= width or b.y >= height or b.x + b.w <= 0 or b.y + b.h <= 0) {
                // A slide can reveal this grid again before the next flush.
                if (p.dirty) for (layer.rows) |*r| r.clear();
                continue;
            }
            cr.save();
            defer cr.restore();
            // Neovim need not erase root-grid separators behind opaque window
            // grids. Our default background is transparent, so mask those cells.
            if (g.id == 1) {
                cr.setFillRule(.even_odd);
                for (grids, boxes[0..grids.len]) |win, box| {
                    if (win.id == 1 or !win.visible or win.floating or win.zindex != 0) continue;
                    cr.rectangle(b.x, b.y, b.w, b.h);
                    cr.rectangle(box.x, box.y, box.w, box.h);
                    cr.clip();
                }
                cr.setFillRule(.winding);
            }
            if (g.floating) {
                const root = p.bounds(p.model.grid(1) orelse continue);
                root.clip(cr);
                b.excludePeers(cr, root, boxes[index + 1 .. grids.len]);
                // A shadow may fall on lower zindices, never on a sibling's border.
                cr.save();
                b.excludePeers(cr, root, boxes[0..index]);
                cr.translate(b.x, b.y);
                if (p.shadows) shadow(cr, b.w, b.h, p.model.highlight(0).fg, b.radius);
                cr.restore();
            }
            b.clip(cr);
            cr.translate(b.x, b.y);
            layer.shift(p.cell_h);
            for (layer.rows, 0..) |*r, i| {
                const row_y = b.y + px(i) * p.cell_h;
                if (row_y >= height + @abs(layer.dy) or row_y + p.cell_h + @abs(layer.dy) <= 0) {
                    if (p.dirty) r.clear();
                    continue;
                }
                if (p.dirty or r.key == null) p.record(g, @intCast(i), r, b.w, false);
            }
            cr.save();
            layer.show(p, cr);
            cr.restore();
            if (p.selection) |s| if (s.id == g.id) {
                const bg = settings.current.selection_bg;
                for (0..g.rows) |row| {
                    const left, const right = s.span(g, row) orelse continue;
                    rect(cr, if (bg != 0) bg else p.model.defaults.fg, 0.35, px(left) * p.cell_w, px(row) * p.cell_h, px(right - left) * p.cell_w, p.cell_h);
                }
            };
            if (p.model.cursor.grid == g.id and !p.model.busy) p.cursor(cr, g, b, layer);
        }
        p.dirty = false;
    }

    fn layerFor(p: *Paint, g: *const grid.Grid) ?*Layer {
        for (p.layers.items) |*l| {
            if (l.id != g.id) continue;
            // A tick may land between grid_resize and flush. Only changed()
            // retires the previous frame's cached geometry and scroll band.
            if (l.rows.len != g.rows or l.cols != g.cols) return null;
            return l;
        }
        const rows = gpa.alloc(Row, g.rows) catch return null;
        @memset(rows, .{});
        p.layers.append(gpa, .{ .id = g.id, .rows = rows, .cols = g.cols }) catch {
            gpa.free(rows);
            return null;
        };
        return &p.layers.items[p.layers.items.len - 1];
    }

    fn record(p: *Paint, g: *const grid.Grid, row: u32, cache: *Row, width: f64, native: bool) void {
        const start = row * g.cols;
        const cells = g.cells[start..][0..g.cols];
        const overlay = g.floating or (g.zindex > 0 and g.id != grid.cmdline_id and g.row >= 0);
        var hash = std.hash.Wyhash.init(@intFromBool(overlay));
        std.hash.autoHash(&hash, p.model.defaults.bg);
        std.hash.autoHash(&hash, @as(u64, @bitCast(p.stroke_scale)));
        var prev: ?u32 = null;
        var has_image = false;
        var simple = native and !overlay;
        for (cells) |*cell| {
            if (prev != cell.hl) {
                const hl = p.model.highlight(cell.hl);
                if (hl.bg != p.model.defaults.bg or hl.reverse or hl.underline != .none or hl.strikethrough) simple = false;
                std.hash.autoHash(&hash, hl);
                prev = cell.hl;
            }
            const text = cell.text();
            if (text.len > 1 or (text.len == 1 and text[0] >= 128)) simple = false;
            if (std.mem.startsWith(u8, text, "\u{10eeee}")) has_image = true;
            std.hash.autoHash(&hash, text.len);
            hash.update(text);
        }
        if (has_image) {
            std.hash.autoHash(&hash, p.placements);
            std.hash.autoHash(&hash, g.row + @as(i32, @intCast(row)));
            std.hash.autoHash(&hash, g.col);
        }
        const key = hash.final();
        if (cache.key == key and !(simple and cache.image != null)) return;
        cache.clear();
        cache.key = key;
        if (simple) {
            const sn = gtk.Snapshot.new();
            sn.pushClip(&boundsRect(0, 0, width, p.cell_h));
            p.recordText(sn, cells, g, row, false);
            sn.pop();
            cache.node = sn.freeToNode();
            return;
        }
        // Bound replay to this row, not the whole pane. Leave a pixel around
        // the hard clip so Cairo's antialiased bounds don't introduce seams.
        const image = cairo.Surface.recordingCreate(.color_alpha, &.{
            .x = -1,
            .y = -1,
            .width = width + 2,
            .height = p.cell_h + 2,
        });
        cache.image = image;
        const cr = cairo.Context.create(image);
        defer cr.destroy();
        cr.setAntialias(.none);
        cr.rectangle(0, 0, width, p.cell_h);
        cr.clip();
        cr.setAntialias(.default);
        // Backgrounds first, so an italic overhang isn't erased by the next run.
        var a: usize = 0;
        while (a < cells.len) {
            var b = a + 1;
            while (b < cells.len and cells[b].hl == cells[a].hl) b += 1;
            const hl = p.model.highlight(cells[a].hl);
            const x = @round(px(a) * p.cell_w);
            const w = @round(px(b) * p.cell_w) - x;
            if (overlay or hl.bg != p.model.defaults.bg or hl.reverse) {
                // A shared edge can fall between device pixels even at integer
                // grid coordinates. Give that pixel to one fill, not two half fills.
                cr.setAntialias(.none);
                rect(cr, hl.bg, 1 - px(hl.blend orelse 0) / 100, x, 0, w, p.cell_h);
                cr.setAntialias(.default);
            }
            if (hl.underline != .none) p.drawUnderline(cr, hl, x, w);
            if (hl.strikethrough) {
                const t = p.strokeWidth();
                rect(cr, hl.fg, 1, x, @floor(p.cell_h * 0.55 - (t - 1) / 2), w, t);
            }
            a = b;
        }
        p.recordText(cr, cells, g, row, has_image);
    }

    fn recordText(p: *Paint, cr: anytype, cells: []const grid.Cell, g: *const grid.Grid, row: u32, has_image: bool) void {
        // Shape single-width ASCII in runs for programming ligatures. A wide
        // cell or grapheme gets its own origin so fallback advances can't
        // displace the remainder of the line.
        var a: usize = 0;
        while (a < cells.len) {
            const text = cells[a].text();
            if (@TypeOf(cr) == *cairo.Context and has_image and std.mem.startsWith(u8, text, "\u{10eeee}")) {
                const first = a;
                while (a < cells.len and std.mem.startsWith(u8, cells[a].text(), "\u{10eeee}")) a += 1;
                images.strip(p, cr, g.row + @as(i32, @intCast(row)), g.col + @as(i32, @intCast(first)), g.col + @as(i32, @intCast(a)), g.col);
                continue;
            }
            if (text.len == 0 or std.mem.eql(u8, text, " ")) {
                a += 1;
                continue;
            }
            var buf: [512]u8 = undefined;
            var b = a;
            while (b < cells.len and b - a < buf.len and cells[b].hl == cells[a].hl) : (b += 1) {
                const t = cells[b].text();
                if (t.len != 1 or t[0] >= 128) break;
                buf[b - a] = t[0];
            }
            const hl = p.model.highlight(cells[a].hl);
            const x = px(a) * p.cell_w;
            if (b == a) {
                if (@TypeOf(cr) != *cairo.Context) unreachable;
                if (boxCodepoint(text)) |cp| {
                    b += 1;
                    if (boxdraw.isHorizontal(cp)) {
                        while (b < cells.len and cells[b].hl == cells[a].hl and std.mem.eql(u8, text, cells[b].text())) b += 1;
                    }
                    drawBox(cr, cp, hl.fg, x, 0, px(b - a) * p.cell_w, p.cell_h);
                    a = b;
                    continue;
                }
                const wide = a + 1 < cells.len and cells[a + 1].text().len == 0;
                if (iconCells(cells, a)) |cols| {
                    p.iconAt(cr, hl, text, x, 0, cols);
                } else p.textAt(cr, hl, text, x, 0, if (wide) 2 * p.cell_w else p.cell_w);
                a += 1;
            } else {
                const run = std.mem.trimEnd(u8, buf[0 .. b - a], " ");
                p.textAt(cr, hl, run, x, 0, px(run.len) * p.cell_w);
                a = b;
            }
        }
    }

    fn strokeWidth(p: *const Paint) f64 {
        return std.math.clamp(@round(p.underline_width * p.stroke_scale), 1, @max(1, @floor(p.cell_h / 3)));
    }

    fn drawUnderline(p: *Paint, cr: *cairo.Context, hl: grid.Highlight, x: f64, w: f64) void {
        const t = p.strokeWidth();
        const y = @max(0, @min(@round(p.baseline) + 2 * t, p.cell_h - 2 * t));
        switch (hl.underline) {
            .none => unreachable,
            .single => rect(cr, hl.sp, 1, x, y, w, t),
            .double => {
                rect(cr, hl.sp, 1, x, @max(0, y - t), w, t);
                rect(cr, hl.sp, 1, x, y + t, w, t);
            },
            .dotted, .dashed => {
                cr.save();
                defer cr.restore();
                draw.setColor(cr, hl.sp);
                cr.setLineWidth(t);
                cr.setDash(&.{if (hl.underline == .dotted) t else 3 * t}, 1, x);
                cr.moveTo(x, y + t / 2);
                cr.lineTo(x + w, y + t / 2);
                cr.stroke();
            },
            .curly => {
                // Pango rounds to whole waves, which can spill into the next run.
                cr.save();
                defer cr.restore();
                cr.rectangle(x, y - t, w, 3 * t);
                cr.clip();
                draw.setColor(cr, hl.sp);
                pangocairo.showErrorUnderline(cr, x, y - t, w, 3 * t);
            },
        }
    }

    fn iconAt(p: *Paint, cr: *cairo.Context, hl: grid.Highlight, text: []const u8, x: f64, y: f64, cols: f64) void {
        const layout = p.layout.?;
        layout.setFontDescription(p.icon_font orelse p.font.?.regular);
        layout.setText(@ptrCast(text.ptr), @intCast(text.len));
        var ink: pango.Rectangle = undefined;
        layout.getExtents(&ink, null);
        if (ink.f_width <= 0 or ink.f_height <= 0) return;
        const extent = @min(cols * p.cell_w, 0.8 * p.cell_h);
        const scale = extent * pango.SCALE / px(@max(ink.f_width, ink.f_height));
        cr.save();
        defer cr.restore();
        cr.translate(x + (extent - scale * px(ink.f_width) / pango.SCALE) / 2, y + (p.cell_h - scale * px(ink.f_height) / pango.SCALE) / 2);
        cr.scale(scale, scale);
        cr.moveTo(-px(ink.f_x) / pango.SCALE, -px(ink.f_y) / pango.SCALE);
        draw.setColor(cr, hl.fg);
        pangocairo.showLayout(cr, layout);
    }

    fn textAt(p: *Paint, cr: anytype, hl: grid.Highlight, text: []const u8, x: f64, y: f64, width: f64) void {
        const layout = p.layout.?;
        const f = p.font.?;
        layout.setFontDescription(if (hl.bold) (if (hl.italic) f.bold_italic else f.bold) else if (hl.italic) f.italic else f.regular);
        layout.setText(@ptrCast(text.ptr), @intCast(text.len));
        var text_width: c_int = 0;
        layout.getSize(&text_width, null);
        const natural = px(text_width) / pango.SCALE;
        cr.save();
        defer cr.restore();
        const top = y + p.baseline - px(layout.getBaseline()) / pango.SCALE;
        if (@TypeOf(cr) == *gtk.Snapshot) {
            cr.translate(&.{ .f_x = @floatCast(x), .f_y = @floatCast(top) });
            if (natural > width + 0.5) cr.scale(@floatCast(width / natural), 1);
            const rgb = draw.channels(hl.fg);
            cr.appendLayout(layout, &.{ .f_red = @floatCast(rgb[0]), .f_green = @floatCast(rgb[1]), .f_blue = @floatCast(rgb[2]), .f_alpha = 1 });
            return;
        }
        cr.translate(x, top);
        if (natural > width + 0.5) cr.scale(width / natural, 1);
        draw.setColor(cr, hl.fg);
        cr.moveTo(0, 0);
        pangocairo.showLayout(cr, layout);
    }

    fn stopBlink(p: *Paint) void {
        if (p.blink) |b| if (b.timer != 0) {
            _ = glib.Source.remove(b.timer);
        };
        p.blink = null;
    }

    fn blinkTick(data: ?*anyopaque) callconv(.c) c_int {
        const p: *Paint = @ptrCast(@alignCast(data.?));
        p.blink.?.timer = 0;
        p.blink.?.on = !p.blink.?.on;
        p.area.?.as(gtk.Widget).queueDraw();
        return 0; // Only another paint of the focused cursor can rearm this.
    }

    fn blinkVisible(p: *Paint, timing: grid.Cursor.Blink) bool {
        const c = p.model.cursor;
        if (p.blink) |b| {
            if (b.mode != p.model.mode or !std.meta.eql(b.cursor, c)) p.stopBlink();
        }
        const delay = if (p.blink) |b| (if (b.on) timing.on else timing.off) else timing.wait;
        if (p.blink == null) p.blink = .{ .mode = p.model.mode, .cursor = c };
        const b = &p.blink.?;
        if (b.timer == 0) b.timer = glib.timeoutAdd(@max(50, delay), &blinkTick, p);
        return b.on;
    }

    fn cursorShape(p: *Paint, focused: bool, x: f64, y: f64, w: f64, h: f64) termview.PaneCursor {
        const c = p.model.cursor;
        const prefs = &settings.current;
        const style: c_int = switch (c.shape) {
            .vertical => 0,
            .block => 1,
            .horizontal => 2,
        };
        const program = focused and prefs.cursor_style == .program;
        // Don't also arm the shared terminal blink timer for a timed Nvim mode.
        var shape: termview.PaneCursor = if (program and prefs.cursor_blink and c.blink != null)
            .{ .box = .{ x, y, w, h }, .style = style, .visible = p.blinkVisible(c.blink.?) }
        else shared: {
            p.stopBlink();
            break :shared termview.PaneCursor.resolve(p.term, style, x, y, w, h);
        };
        if (program and c.shape != .block) {
            const extent = if (c.shape == .vertical) w else h;
            const thickness = if (c.percentage == 0) prefs.cursor_width else @max(1, @round(extent * px(c.percentage) / 100));
            shape.box = if (c.shape == .vertical) .{ x, y, thickness, h } else .{ x, y + h - thickness, w, thickness };
        }
        return shape;
    }

    fn cursor(p: *Paint, cr: *cairo.Context, g: *const grid.Grid, bounds_px: Bounds, layer: *const Layer) void {
        const c = p.model.cursor;
        if (p.term.cursor_suspended or c.row >= g.rows or c.col >= g.cols) return;
        const cell = g.cell(c.row, c.col);
        var hl = p.model.highlight(cell.hl);
        const colors = p.model.cursorColors(termview.cursor_accent);
        const color = colors.bg;
        const wide = c.col + 1 < g.cols and g.cell(c.row, c.col + 1).text().len == 0;
        const x = @round(px(c.col) * p.cell_w);
        const y = layer.cursorY(c, p.cell_h) orelse return;
        const w = @round(if (wide) 2 * p.cell_w else p.cell_w);
        const h = p.cell_h;
        const focused = p.term.active_pane and p.term.widget().hasFocus() != 0;
        const shape = p.cursorShape(focused, x, y, w, h);
        const box = shape.box;
        const pos = [2]f64{ bounds_px.x + box[0], bounds_px.y + box[1] };
        const drawn = if (p.transition) |m| m.map(pos, false) else pos;
        if (p.transition) |m| if (!m.visible(pos, drawn)) return;
        const left = p.pad_x + drawn[0];
        const top = p.pad_y + drawn[1];
        p.look = .{
            .cursor_visible = focused,
            .cursor_color = color,
            .cursor_style = shape.shaderStyle(),
            .cursor = .{ @floatCast(left), @floatCast(top), @floatCast(box[2]), @floatCast(box[3]) },
            .fg = p.model.defaults.fg,
            .bg = p.model.defaults.bg,
        };
        if (p.look.cursor_visible) {
            // The IM context belongs to the covered terminal, not to the drawing area.
            var location: gdk.Rectangle = .{
                .f_x = @intFromFloat(left + x - box[0]),
                .f_y = @intFromFloat(top + y - box[1]),
                .f_width = @intFromFloat(w),
                .f_height = @intFromFloat(h),
            };
            p.term.im.as(gtk.IMContext).setCursorLocation(&location);
            if (p.term.preedit) |text| {
                p.look.cursor_visible = false;
                const layout = p.layout.?;
                layout.setFontDescription(p.font.?.regular);
                layout.setText(text.ptr, @intCast(text.len));
                var advance_px: c_int = 0;
                layout.getPixelSize(&advance_px, null);
                const right = @round(px(g.cols) * p.cell_w);
                const width = @min(right, px(advance_px));
                const start = @min(x, right - width);
                const normal = p.model.defaults;
                rect(cr, normal.bg, 1, start, y, width, h);
                p.textAt(cr, normal, text, start, y, width);
                rect(cr, normal.fg, 1, start, y + h - 1, width, 1);
                return;
            }
        }
        if (!shape.visible) return;
        if (shape.style == 3) {
            draw.setColor(cr, color);
            cr.setLineWidth(1);
            cr.rectangle(x + 0.5, y + 0.5, w - 1, h - 1);
            cr.stroke();
            return;
        }
        rect(cr, color, 1, box[0], box[1], box[2], box[3]);
        if (shape.style == 1 and cell.text().len > 0) {
            hl.fg = if (settings.current.cursor_text_color != 0) settings.current.cursor_text_color else colors.fg;
            if (boxCodepoint(cell.text())) |cp| {
                drawBox(cr, cp, hl.fg, x, y, w, h);
            } else if (iconCells(g.cells[c.row * g.cols ..][0..g.cols], c.col)) |cols| {
                cr.save();
                cr.rectangle(x, y, w, h);
                cr.clip();
                p.iconAt(cr, hl, cell.text(), x, y, cols);
                cr.restore();
            } else p.textAt(cr, hl, cell.text(), x, y, w);
        }
    }

    fn menu(p: *const Paint, width: f64, height: f64) ?Menu {
        const pop = &p.model.popup;
        if (pop.items.items.len == 0 or width < 1 or height < p.cell_h) return null;
        const g = p.model.grid(pop.grid);
        const row = px(pop.row) + px(p.top_rows) + if (g) |win| px(win.row) else 0;
        const anchor = if (g) |win| p.bounds(win) else null;
        const x = if (anchor) |b| b.x else 0;
        const dy = if (anchor) |b| b.y - (px(g.?.row) + px(p.top_rows)) * p.cell_h else 0;
        const below = @floor(height / p.cell_h) - row - 1;
        const above = row;
        const count: usize = @intFromFloat(@min(@floor(height / p.cell_h), px(pop.items.items.len), @max(above, below, 1)));
        const middle = if (pop.selected < 0) 0 else @as(usize, @intCast(pop.selected)) -| count / 2;
        const first = @min(pop.items.items.len - count, pop.top orelse middle);
        const word = pop.word_cols;
        const kind = pop.kind_cols;
        const detail = pop.menu_cols;
        // Fixed columns keep completions steady as the selection scrolls.
        // On a narrow pane, sacrifice metadata before the candidate itself.
        const cols = word + (if (kind == 0) 0 else kind + 2) + (if (detail == 0) 0 else detail + 2) + 2;
        // Allow one cell for the scrollbar and independently rounded columns.
        const w = @min(width, @ceil(px(@max(cols + 1, 16)) * p.cell_w));
        const h = px(count) * p.cell_h;
        const col = if (pop.grid == grid.cmdline_id) pop.cmd_col else pop.col;
        const pos = [2]f64{ x + @round(px(col) * p.cell_w), row * p.cell_h + dy };
        const drawn = if (p.transition) |m| m.map(pos, false) else pos;
        const y = drawn[1] + (if (below >= px(count) or below >= above) p.cell_h else -h);
        return .{
            .x = std.math.clamp(drawn[0] - @round(p.cell_w), 0, width - w),
            .y = std.math.clamp(y, 0, height - h),
            .w = w,
            .h = h,
            .first = first,
            .count = count,
            .word_width = @min(@max(1, w - 2 * p.cell_w), @ceil(px(word) * p.cell_w)),
            .kind_width = @ceil(px(kind) * p.cell_w),
        };
    }

    fn drawInfo(p: *Paint, cr: *cairo.Context, m: Menu, width: f64, height: f64) void {
        const pop = &p.model.popup;
        if (pop.selected < 0) return;
        const info = std.mem.trim(u8, pop.items.items[@intCast(pop.selected)].info, " \n\r\t");
        if (info.len == 0) return;
        const pad = p.cell_w * 0.6;
        const right = width - m.x - m.w;
        const beside = @max(right, m.x) >= 12 * p.cell_w;
        const below = height - m.y - m.h;
        const available = if (beside) @max(right, m.x) else width;
        const max_h = if (beside) height else @max(m.y, below);
        if (max_h < p.cell_h + pad or available < pad * 3) return;
        const layout = p.layout.?;
        layout.setFontDescription(p.font.?.regular);
        layout.setSingleParagraphMode(0);
        defer layout.setSingleParagraphMode(1);
        layout.setWrap(.word_char);
        layout.setWidth(@intFromFloat(@min(60 * p.cell_w, available - 2 * pad) * pango.SCALE));
        defer layout.setWidth(-1);
        layout.setHeight(@intFromFloat((max_h - pad) * pango.SCALE));
        defer layout.setHeight(-1);
        layout.setEllipsize(.end);
        defer layout.setEllipsize(.none);
        var end = @min(info.len, 8192);
        while (end < info.len and info[end] & 0xc0 == 0x80) end -= 1;
        layout.setText(@ptrCast(info.ptr), @intCast(end));
        var iw: c_int = 0;
        var ih: c_int = 0;
        layout.getPixelSize(&iw, &ih);
        const w = @min(available, px(iw) + 2 * pad);
        const h = @min(max_h, px(ih) + pad);
        const x = if (!beside) @min(m.x, width - w) else if (right >= w) m.x + m.w else m.x - w;
        const y = if (beside) @min(m.y, height - h) else if (below >= h) m.y + m.h else m.y - h;
        const hl = p.model.highlight(p.model.pmenu);
        cr.save();
        defer cr.restore();
        rect(cr, hl.bg, 1, x, y, w, h);
        cr.rectangle(x, y, w, h);
        cr.clip();
        cr.moveTo(x + pad, y + pad / 2);
        draw.setColor(cr, hl.fg);
        pangocairo.showLayout(cr, layout);
    }

    fn drawMenu(p: *Paint, cr: *cairo.Context, m: Menu) void {
        cr.save();
        defer cr.restore();
        cr.translate(m.x, m.y);
        const radius = @min(p.corner_radius * p.cell_h, m.w / 2, m.h / 2);
        if (p.shadows) shadow(cr, m.w, m.h, p.model.highlight(0).fg, radius);
        draw.roundRect(cr, 0, 0, m.w, m.h, radius);
        cr.clip();
        const pop = &p.model.popup;
        const layout = p.layout.?;
        layout.setEllipsize(.end);
        defer layout.setEllipsize(.none);
        const right = m.w - p.cell_w;
        defer layout.setWidth(-1);
        for (pop.items.items[m.first..][0..m.count], 0..) |item, i| {
            const selected = pop.selected == @as(i32, @intCast(m.first + i));
            var hl = p.model.highlight(if (selected) p.model.pmenu_sel else p.model.pmenu);
            if (selected and (p.model.pmenu_sel == 0 or p.model.pmenu_sel == p.model.pmenu)) {
                hl = p.model.highlight(p.model.pmenu);
                std.mem.swap(u32, &hl.fg, &hl.bg);
            }
            const y = px(i) * p.cell_h;
            rect(cr, hl.bg, 1 - px(hl.blend orelse p.model.pumblend) / 100, 0, y, m.w, p.cell_h);
            var x = p.cell_w;
            for ([_][]const u8{ item.word, item.kind, item.menu }, [_]f64{ m.word_width, m.kind_width, m.w }) |text, col| {
                if (col == 0) continue;
                const available = @min(col, right - x);
                if (available < 1) break;
                if (text.len > 0) {
                    var end = @min(text.len, 512);
                    while (end < text.len and end != 0 and text[end] & 0xc0 == 0x80) end -= 1;
                    layout.setWidth(@intFromFloat(available * pango.SCALE));
                    p.textAt(cr, hl, text[0..end], x, y, available);
                }
                x += col + 2 * p.cell_w;
            }
        }
        if (m.count < pop.total) {
            const scale = m.h / px(pop.total);
            rect(cr, p.model.highlight(p.model.pmenu).fg, 0.45, m.w - 3, px(pop.offset + m.first) * scale, 3, @max(2, px(m.count) * scale));
        }
    }
};

test "default three-line scroll settles within 200 ms at 60 and 120 Hz" {
    for ([_]usize{ 60, 120 }) |hz| {
        var d: f64 = 60;
        var v: f64 = 0;
        for (0..hz / 5) |_| _ = advance(&d, &v, 1.0 / px(hz), default_scroll_time);
        try std.testing.expectEqual(0, @round(d));
    }
}

test "three lines finish moving within the configured scroll time" {
    var d: f64 = 60;
    var v: f64 = 0;
    for (0..18) |_| _ = advance(&d, &v, 1.0 / 60.0, 0.3);
    try std.testing.expectEqual(0, @round(d));
}

test "Neovim motion is frame-rate independent and settles without overshoot" {
    var d: f64 = 100;
    var v: f64 = 0;
    try std.testing.expect(advance(&d, &v, 1.0 / 60.0, 0.15));
    try std.testing.expect(d > 70 and d < 90);
    var fast: f64 = 100;
    var speed: f64 = 0;
    for (0..2) |_| _ = advance(&fast, &speed, 1.0 / 120.0, 0.15);
    try std.testing.expectApproxEqAbs(d, fast, 0.0001);
    d = -20;
    for (0..24) |_| {
        const previous = d;
        _ = advance(&d, &v, 1.0 / 60.0, 0.2);
        try std.testing.expect(d >= previous and d <= 0);
    }
    try std.testing.expect(d == 0 and v == 0);
}

test "timed guicursor sizes feed the shader and motion restarts blinkwait" {
    const saved = settings.current;
    defer settings.current = saved;
    settings.current.cursor_style = .program;
    settings.current.cursor_blink = true;
    var model = grid.Model.init(std.testing.allocator);
    defer model.deinit();
    model.cursor = .{ .shape = .vertical, .percentage = 30, .blink = .{ .wait = 700, .on = 250, .off = 400 } };
    var p: Paint = .{ .model = &model };
    defer p.stopBlink();
    const bar = p.cursorShape(true, 20, 40, 10, 20);
    try std.testing.expectEqual([4]f64{ 20, 40, 3, 20 }, bar.box);
    try std.testing.expectEqual(2, bar.shaderStyle());
    const timer = p.blink.?.timer;
    p.blink.?.on = false;
    try std.testing.expect(!p.cursorShape(true, 20, 40, 10, 20).visible);
    try std.testing.expectEqual(timer, p.blink.?.timer);
    model.cursor.col += 1;
    try std.testing.expect(p.cursorShape(true, 30, 40, 10, 20).visible);
    try std.testing.expect(timer != p.blink.?.timer);
    model.cursor.shape = .horizontal;
    const line = p.cursorShape(true, 30, 40, 10, 20);
    try std.testing.expectEqual([4]f64{ 30, 54, 10, 6 }, line.box);
    try std.testing.expectEqual(3, line.shaderStyle());
    model.cursor.percentage = 1;
    try std.testing.expectEqual(1, p.cursorShape(true, 30, 40, 10, 20).box[3]);
}

test "far jumps replace queued scrolling; a zero length never leaves a stale offset" {
    var layer: Layer = .{ .id = 1, .rows = &.{}, .cols = 80, .pending = 5, .dy = 40, .velocity = 30 };
    var g: grid.Grid = .{ .id = 1, .scroll_rows = -22, .scroll_bot = 22, .scroll_right = 80, .far_jump = true };
    layer.queue(&g, 1);
    try std.testing.expect(layer.pending == -1 and layer.dy == 0 and layer.velocity == 0);
    g.scroll_rows = 22;
    layer.queue(&g, 0);
    try std.testing.expectEqual(0, layer.pending);
    g.far_jump = false;
    layer.queue(&g, 1);
    try std.testing.expectEqual(22, layer.pending);
}

test "a repaint with no new redraw doesn't scroll the last frame again" {
    var model = grid.Model.init(std.testing.allocator);
    defer model.deinit();
    try redraw(&model, "[[\"grid_resize\",[1,4,6]], [\"flush\",[]]]");
    var p: Paint = .{ .model = &model, .cell_w = 10, .cell_h = 10 };
    defer p.deinit();
    const layer = p.layerFor(model.grid(1).?).?;
    try redraw(&model, "[[\"grid_scroll\",[1,0,6,0,4,2,0]], [\"flush\",[]]]");
    try std.testing.expect(p.updateLayers(true));
    try std.testing.expectEqual(2, layer.pending);
    // What paging the messages or pressing a key does.
    _ = p.updateLayers(true);
    try std.testing.expectEqual(2, layer.pending);
}

test "GUI preferences support zero durations and preserve local zoom during live changes" {
    const prefs = try std.json.parseFromSlice(json.Value, std.testing.allocator,
        \\{"scale_factor":1.5,"position_animation_length":0,"scroll_animation_length":0,"scroll_animation_far_lines":0,"padding_left":8,"floating_shadow":false}
    , .{});
    defer prefs.deinit();
    var p = Paint{ .scale = 1.25 };
    try std.testing.expect(p.configure(prefs.value));
    try std.testing.expect(p.position_time == 0 and p.scroll_time == 0 and p.far_lines == 0 and !p.shadows);
    try std.testing.expectEqual(1.875, p.scale);
    try std.testing.expectEqual(8, p.extra[0]);
    try std.testing.expect(!p.configure(prefs.value));
    try std.testing.expect(p.configure(null));
    try std.testing.expectEqual(1.25, p.scale);
    try std.testing.expect(p.position_time == 0.15 and p.scroll_time == default_scroll_time and p.shadows);
}

test "cursor follows the rounded scroll offset only inside the moving rectangle" {
    const layer: Layer = .{ .id = 1, .rows = &.{}, .cols = 10, .dy = 7.6, .top = 1, .bot = 4, .left = 2, .right = 8 };
    try std.testing.expectEqual(48, layer.cursorY(.{ .col = 2, .row = 2 }, 20).?);
    try std.testing.expectEqual(40, layer.cursorY(.{ .col = 1, .row = 2 }, 20).?);
    try std.testing.expectEqual(80, layer.cursorY(.{ .col = 2, .row = 4 }, 20).?);
    try std.testing.expect(layer.cursorY(.{ .col = 2, .row = 3 }, 20) == null);
}

test "Neovim grid fitting, hit testing and overlays share one inset" {
    var model = grid.Model.init(std.testing.allocator);
    defer model.deinit();
    const win = try model.overlay(grid.cmdline_id, 12, 4, 2, 1);
    win.focusable = true;
    const previous_x = termview.pad_x;
    const previous_y = termview.pad_y;
    defer termview.pad_x = previous_x;
    defer termview.pad_y = previous_y;
    termview.pad_x = 6;
    termview.pad_y = 4;
    var p: Paint = .{ .model = &model, .cell_w = 10, .cell_h = 20, .top_rows = 1, .extra = .{ 0, 64, 0, 64 } };
    defer p.deinit();
    try std.testing.expectEqual(Size{ .cols = 12, .rows = 8 }, p.size(132, 296));
    try std.testing.expectEqual(68, p.pad_y);
    try std.testing.expectEqual(Size{ .cols = 12, .rows = 8 }, p.size(132, 168));
    try std.testing.expectEqual(4, p.pad_y);
    try std.testing.expectEqual(Size{ .cols = 0, .rows = 0 }, p.size(1, 2));
    try std.testing.expectEqual(Hit{}, p.hit(16, 63));
    try std.testing.expectEqual(Hit{ .grid = win.id, .col = 1, .row = 1 }, p.hit(26, 84));
    win.focusable = false;
    try std.testing.expect(p.hit(26, 84).chrome and p.hit(120, 400).chrome);
    try std.testing.expect(!p.hit(26, 63).chrome);
    // A GTK tick may arrive between a resize and the next complete redraw.
    try std.testing.expect(p.layerFor(win) != null);
    win.rows -= 1;
    try std.testing.expect(p.layerFor(win) == null);
}

fn redraw(model: *grid.Model, events: []const u8) !void {
    const parsed = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, events, .{});
    defer parsed.deinit();
    try std.testing.expect(try model.apply(parsed.value));
}

test "guifont applies styles, fallback families and fractional point spacing at pane zoom" {
    const saved = settings.current;
    defer settings.current = saved;
    settings.current.custom_style_fonts = false;
    settings.current.font_features = &.{};
    settings.current.ligatures = false;
    settings.current.font_smoothing = true;
    settings.current.letter_spacing = 0.25;
    settings.current.line_height = 1;
    var term: termview.TermView = undefined;
    term.own_font = termview.Font.init("Monospace 11");
    defer term.own_font.?.deinit();
    term.cell_w = 9;
    term.cell_h = 18;
    term.baseline = 14;
    var model = grid.Model.init(std.testing.allocator);
    defer model.deinit();
    const image = cairo.Surface.recordingCreate(.color_alpha, null);
    defer image.destroy();
    const cr = cairo.Context.create(image);
    defer cr.destroy();
    const layout = pangocairo.createLayout(cr);
    pangocairo.contextSetResolution(layout.getContext(), 144);
    var p: Paint = .{ .term = &term, .model = &model, .layout = layout, .scale = 2 };
    defer p.deinit();
    const spec = "First_Font,Second\\ Font:h11.5:b:i:#h-normal:#e-alias";
    @memcpy(model.guifont[0..spec.len], spec);
    p.fontChanged();
    const desc = p.font.?.regular;
    try std.testing.expect(std.mem.startsWith(u8, std.mem.span(desc.getFamily().?), "First Font,Second Font,Monospace"));
    try std.testing.expectEqual(23 * pango.SCALE, desc.getSize());
    try std.testing.expectEqual(.bold, desc.getWeight());
    try std.testing.expectEqual(.italic, desc.getStyle());
    try std.testing.expectEqual(.normal, p.icon_font.?.getStyle());
    try std.testing.expectEqual(.normal, p.icon_font.?.getWeight());
    const opts = pangocairo.contextGetFontOptions(layout.getContext()).?;
    try std.testing.expectEqual(.none, opts.getAntialias());
    try std.testing.expectEqual(.medium, opts.getHintStyle());
    const original = p.cell_w;
    const width = ":w-0.5:wNaN:winf";
    @memcpy(model.guifont[spec.len..][0..width.len], width);
    p.fontChanged();
    try std.testing.expectEqual(original - 2, p.cell_w);
    model.guifont[0] = 0;
    try std.testing.expect(p.zoom(0));
    try std.testing.expectEqual(11 * pango.SCALE, p.font.?.regular.getSize());
    try std.testing.expectEqual(.normal, p.font.?.regular.getStyle());
    try std.testing.expectEqual(term.cell_w, p.cell_w);
    try std.testing.expectEqual(term.cell_h, p.cell_h);
}

test "Nerd icons borrow only spare space and never widen adjacent text or separators" {
    var cells: [2]grid.Cell = @splat(.{});
    cells[0].set("\u{f024b}");
    try std.testing.expectEqual(1.5, iconCells(&cells, 0).?);
    try std.testing.expectEqual(1, iconCells(cells[0..1], 0).?);
    cells[1].set("x");
    try std.testing.expectEqual(1, iconCells(&cells, 0).?);
    cells[1].set("");
    try std.testing.expectEqual(2, iconCells(&cells, 0).?);
    cells[1].set(" ");
    cells[0].set("\u{e0b0}");
    try std.testing.expect(iconCells(&cells, 0) == null);
}

test "touching Neovim highlights have no seams at fractional display scale" {
    var model = grid.Model.init(std.testing.allocator);
    defer model.deinit();
    try redraw(&model,
        \\[["grid_resize",[1,2,2]], ["busy_start",[]],
        \\ ["hl_attr_define",[1,{"background":16711680}],[2,{"background":65280}]],
        \\ ["grid_line",[1,0,0,[[" ",1],[" ",2]]],[1,1,0,[[" ",1],[" ",2]]]], ["flush",[]]]
    );
    var p: Paint = .{ .model = &model, .cell_w = 10.25, .cell_h = 21 };
    defer p.deinit();
    var pixels: [53][27]u32 = @splat(@splat(0));
    const image = cairo.Surface.imageCreateForData(@ptrCast(&pixels), .argb32, 27, 53, 27 * 4);
    defer image.destroy();
    const cr = cairo.Context.create(image);
    defer cr.destroy();
    cr.scale(1.25, 1.25);
    p.drawGrids(cr, 21, 42);
    image.flush();
    for (pixels[1..51]) |row| {
        try std.testing.expectEqual(0xffff0000, row[1]);
        try std.testing.expectEqual(0xff00ff00, row[24]);
        for (row[1..25]) |color| try std.testing.expect(color == 0xffff0000 or color == 0xff00ff00);
    }
}

test "Neovim underline styles keep their patterns, thickness and special colors" {
    var model = grid.Model.init(std.testing.allocator);
    defer model.deinit();
    try redraw(&model,
        \\[["grid_resize",[1,5,1]], ["busy_start",[]],
        \\ ["hl_attr_define",[1,{"underline":true}],[2,{"underdouble":true,"special":255}],
        \\ [3,{"underdotted":true,"foreground":65280}],[4,{"underdashed":true}],[5,{"undercurl":true}]],
        \\ ["grid_line",[1,0,0,[[" ",1],[" ",2],[" ",3],[" ",4],[" ",5]]]], ["flush",[]]]
    );
    var p: Paint = .{ .model = &model, .cell_w = 12, .cell_h = 32, .baseline = 24, .underline_width = boxdraw.lineThickness(32) };
    defer p.deinit();
    var pixels: [32][60]u32 = @splat(@splat(0));
    const image = cairo.Surface.imageCreateForData(@ptrCast(&pixels), .argb32, 60, 32, 60 * 4);
    defer image.destroy();
    const cr = cairo.Context.create(image);
    defer cr.destroy();
    p.drawGrids(cr, 60, 32);
    image.flush();
    try std.testing.expectEqual(0xffffffff, pixels[28][0]);
    try std.testing.expectEqual(0xffffffff, pixels[29][0]);
    try std.testing.expectEqual(0xff0000ff, pixels[26][12]);
    try std.testing.expectEqual(0, pixels[28][12]);
    try std.testing.expectEqual(0xff0000ff, pixels[30][12]);
    try std.testing.expectEqual(0xff00ff00, pixels[28][24]);
    try std.testing.expectEqual(0, pixels[28][26]);
    try std.testing.expectEqual(0xffffffff, pixels[28][40]);
    try std.testing.expectEqual(0, pixels[28][42]);
    for (pixels[26..]) |row| try std.testing.expectEqual(0, row[47]);
    try std.testing.expect(!std.mem.allEqual(u32, pixels[26][48..], 0));
}

test "transparent window hides stale root pixels when a split closes" {
    var model = grid.Model.init(std.testing.allocator);
    defer model.deinit();
    try redraw(&model,
        \\[ ["grid_resize",[1,5,1],[2,2,1],[3,2,1]], ["busy_start",[]],
        \\ ["hl_attr_define",[1,{"background":16711680}]], ["grid_line",[1,0,2,[[" ",1]]]],
        \\ ["win_pos",[2,12,0,0,2,1],[3,13,0,3,2,1]], ["flush",[]]]
    );
    var p: Paint = .{ .model = &model, .cell_w = 10, .cell_h = 10 };
    defer p.deinit();
    var pixels: [10][50]u32 = @splat(@splat(0));
    const image = cairo.Surface.imageCreateForData(@ptrCast(&pixels), .argb32, 50, 10, 50 * 4);
    defer image.destroy();
    const cr = cairo.Context.create(image);
    defer cr.destroy();
    p.drawGrids(cr, 50, 10);
    image.flush();
    try std.testing.expectEqual(0xffff0000, pixels[5][25]);
    try redraw(&model,
        \\[ ["win_close",[3]], ["grid_resize",[2,5,1]], ["win_pos",[2,12,0,0,5,1]], ["flush",[]]]
    );
    _ = p.updateLayers(false);
    cr.setOperator(.clear);
    cr.paint();
    cr.setOperator(.over);
    p.drawGrids(cr, 50, 10);
    image.flush();
    try std.testing.expectEqual(0, pixels[5][25]);
}

test "float peers overwrite instead of blending and cannot shade each other or spill onto chrome" {
    var model = grid.Model.init(std.testing.allocator);
    defer model.deinit();
    try redraw(&model,
        \\[["grid_resize",[1,8,4],[2,5,1],[3,3,1]], ["busy_start",[]],
        \\ ["hl_attr_define",[1,{"background":16711680}],[2,{"background":255,"blend":50}]],
        \\ ["grid_line",[2,0,0,[[" ",1,5]]],[3,0,0,[[" ",2,3]]]],
        \\ ["win_float_pos",[3,13,"NW",1,0,0,true,50,2,0,6],[2,12,"NW",1,0,0,true,50,1,0,2]], ["flush",[]]]
    );
    var p: Paint = .{ .model = &model, .cell_w = 10, .cell_h = 10, .top_rows = 1 };
    defer p.deinit();
    var pixels: [60][90]u32 = @splat(@splat(0));
    const image = cairo.Surface.imageCreateForData(@ptrCast(&pixels), .argb32, 90, 60, 90 * 4);
    defer image.destroy();
    const cr = cairo.Context.create(image);
    defer cr.destroy();
    p.drawGrids(cr, 90, 60);
    image.flush();
    try std.testing.expectEqual(0, pixels[9][35]); // no shadow on the tab bar
    try std.testing.expect(pixels[21][35] != 0); // shadow below the lower float
    try std.testing.expectEqual(0xffff0000, pixels[15][59]); // no sibling shadow
    try std.testing.expectEqual(0x80000080, pixels[15][65]); // no red through the upper float
    try std.testing.expectEqual(0, pixels[15][81]); // clipped at the grid, not the widget
    try std.testing.expectEqual(3, p.hit(65, 15).grid);
    try std.testing.expectEqual(1, p.hit(81, 15).grid);

    // Change only the stacking: different layers should now blend.
    try redraw(&model,
        \\[["win_float_pos",[3,13,"NW",1,0,0,true,60,2,0,6]], ["flush",[]]]
    );
    _ = p.updateLayers(false);
    p.drawGrids(cr, 90, 60);
    image.flush();
    try std.testing.expectEqual(0xff7f0080, pixels[15][65]);
}

test "floating layers move independently, hit where drawn and snap with reduced motion" {
    var model = grid.Model.init(std.testing.allocator);
    defer model.deinit();
    try redraw(&model,
        \\[["grid_resize",[1,30,10],[2,5,2],[3,3,1]],
        \\ ["win_float_pos",[2,12,"NW",1,1,1,true,50],[3,13,"NW",2,1,1,false,60]], ["flush",[]]]
    );
    var p: Paint = .{ .model = &model, .cell_w = 10, .cell_h = 10 };
    defer p.deinit();
    try std.testing.expect(p.updateLayers(true));
    try std.testing.expectEqual(13, p.bounds(model.grid(2).?).y);
    try std.testing.expectEqual(1, p.hit(11, 11).grid);
    try std.testing.expectEqual(2, p.hit(21, 25).grid); // the nested float passes mouse events through
    try redraw(&model,
        \\[["win_float_pos",[2,12,"NW",1,1,20,true,50],[3,13,"NW",1,2,1,true,60]], ["flush",[]]]
    );
    try std.testing.expect(p.updateLayers(true));
    try std.testing.expectEqual(10, p.bounds(model.grid(2).?).x);
    try std.testing.expectEqual(20, p.bounds(model.grid(3).?).x);
    try std.testing.expectEqual(2, p.hit(11, 15).grid);
    try std.testing.expect(!p.updateLayers(false));
    try std.testing.expectEqual(1, p.hit(193, 15).grid);
    try std.testing.expectEqual(3, p.hit(11, 21).grid);
    try redraw(&model,
        \\[["win_hide",[2],[3]], ["flush",[]]]
    );
    try std.testing.expect(!p.updateLayers(true));
    try std.testing.expectEqual(0, p.layers.items.len);
}

test "Neovim popup keeps a distant selection visible in a tiny allocation" {
    var model = grid.Model.init(std.testing.allocator);
    defer model.deinit();
    const p: Paint = .{ .model = &model, .cell_w = 9, .cell_h = 20 };
    const pop = &model.popup;
    try pop.items.appendNTimes(pop.arena.allocator(), .{ .word = "word", .kind = "", .menu = "", .info = "" }, 55);
    pop.selected = 54;
    pop.row = 120;
    pop.col = 220;
    try std.testing.expect(p.menu(42, 19) == null);
    const m = p.menu(42, 43).?;
    try std.testing.expectEqual(53, m.first);
    try std.testing.expectEqual(2, m.count);
    try std.testing.expect(m.x >= 0 and m.x + m.w <= 42 and m.y >= 0 and m.y + m.h <= 43);
    pop.top = 10; // moved by the wheel
    try std.testing.expectEqual(10, p.menu(42, 43).?.first);
    pop.top = 55;
    try std.testing.expectEqual(53, p.menu(42, 43).?.first);
}
