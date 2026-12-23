//! Neovim owns the cells; GTK owns the type, composition and animation clock.
//! Keep a recording per row, not a second copy of the buffer. Cursor motion
//! and completion selection must not reshape every line of a large split.
const std = @import("std");
const gtk = @import("gtk");
const glib = @import("glib");
const adw = @import("adw");
const gdk = @import("gdk");
const gobject = @import("gobject");
const cairo = @import("cairo");
const pango = @import("pango");
const pangocairo = @import("pangocairo");
const grid = @import("grid.zig");
const images = @import("images.zig");
const termview = @import("../../terminal/termview.zig");
const boxdraw = @import("../../terminal/boxdraw.zig");
const settings = @import("../../settings/settings.zig");
const draw = @import("../../util/draw.zig");
const gpa = std.heap.c_allocator;

pub const Size = struct { cols: usize, rows: usize };
pub const Hit = struct { grid: usize = 1, row: usize = 0, col: usize = 0, popup: ?usize = null };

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
fn iconSpace(cells: []const grid.Cell, i: usize) bool {
    if (i + 1 >= cells.len or !std.mem.eql(u8, cells[i + 1].text(), " ")) return false;
    const glyph = cells[i].text();
    if (glyph.len < 3 or glyph.len > 4 or (std.unicode.utf8ByteSequenceLength(glyph[0]) catch return false) != glyph.len) return false;
    const cp = std.unicode.utf8Decode(glyph) catch return false;
    return switch (cp) {
        0xe000...0xe09f, 0xe100...0xf8ff, 0xf0000...0xffffd => true,
        else => false, // Keep Powerline separators and ordinary glyphs on the grid.
    };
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

fn shadow(cr: *cairo.Context, w: f64, h: f64, fg: u32) void {
    cr.save();
    defer cr.restore();
    // Leave the interior alone, including through winblend/pumblend.
    cr.rectangle(-12, -12, w + 24, h + 28);
    cr.rectangle(0, 0, w, h);
    cr.setFillRule(.even_odd);
    cr.clip();
    for (1..11) |i| {
        const d = px(i);
        draw.roundRect(cr, -d, -d * 0.5, w + d * 2, h + d * 2, d);
        cr.setSourceRgba(0, 0, 0, 0.065 * (1 - d / 11));
        cr.fill();
    }
    rect(cr, fg, 0.13, -1, -1, w + 2, h + 2);
}

// Exact critically damped motion in seconds. Preserve velocity when another
// input moves the target mid-frame, but never coast past the destination.
fn advance(offset: *f64, velocity: *f64, seconds: f64, rate: f64) bool {
    const d = offset.*;
    if (seconds >= 0.25 or @abs(d) < 0.08) {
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

const Row = struct {
    key: u64 = 0,
    image: ?*cairo.Surface = null,

    fn clear(r: *Row) void {
        if (r.image) |s| s.destroy();
        r.* = .{};
    }

    fn show(r: Row, cr: *cairo.Context, y: f64) void {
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

    fn contains(b: Bounds, x: f64, y: f64) bool {
        return x >= b.x and x < b.x + b.w and y >= b.y and y < b.y + b.h;
    }

    fn clip(b: Bounds, cr: *cairo.Context) void {
        cr.rectangle(b.x, b.y, b.w, b.h);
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
            cr.rectangle(peer.x, peer.y, peer.w, peer.h);
            cr.clip();
        }
    }
};

const Slide = struct {
    col: i32,
    row: i32,
    x: f64 = 0,
    y: f64 = 3,
    vx: f64 = 0,
    vy: f64 = 0,

    fn move(s: *Slide, p: *const Paint, g: *const grid.Grid) void {
        // Follow small moves, but don't fly across the editor when an anchor flips.
        s.x = std.math.clamp(s.x + px(s.col - g.col) * p.cell_w, -8, 8);
        s.y = std.math.clamp(s.y + px(s.row - g.row) * p.cell_h, -8, 8);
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

    fn queue(l: *Layer, g: *const grid.Grid) void {
        if (g.scroll_rows == 0) return;
        if (l.top != g.scroll_top or l.bot != g.scroll_bot or l.left != g.scroll_left or l.right != g.scroll_right) {
            l.dy = 0;
            l.velocity = 0;
            l.pending = 0;
        }
        l.top = g.scroll_top;
        l.bot = g.scroll_bot;
        l.left = g.scroll_left;
        l.right = g.scroll_right;
        l.pending +|= g.scroll_rows;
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

    fn show(l: *Layer, p: *const Paint, cr: *cairo.Context) void {
        const h = p.cell_h;
        const dy = @round(l.dy);
        const x = @round(px(l.left) * p.cell_w);
        const w = @round(px(l.right) * p.cell_w) - x;
        const y = px(l.top) * h;
        const height = px(l.bot -| l.top) * h;
        if (dy != 0) {
            cr.save();
            cr.rectangle(x, y, w, height);
            cr.clip();
            for (l.rows[l.top..l.bot], 0..) |r, i| r.show(cr, y + px(i) * h + dy);
            for (l.trail, 0..) |r, i| {
                if (px(i) * h >= @abs(dy)) break;
                const edge = if (dy > 0) y - px(i + 1) * h else y + height + px(i) * h;
                r.show(cr, edge + dy);
            }
            cr.restore();
            // Number columns, winbars and status lines outside the scroll
            // rectangle are already up to date. They stay pinned.
            cr.rectangle(0, 0, @round(px(l.cols) * p.cell_w), px(l.rows.len) * h);
            cr.rectangle(x, y, w, height);
            cr.setFillRule(.even_odd);
            cr.clip();
        }
        for (l.rows, 0..) |r, i| {
            if (dy != 0 and l.left == 0 and l.right == l.cols and i >= l.top and i < l.bot) continue;
            r.show(cr, px(i) * h);
        }
    }
};

const Menu = struct { x: f64, y: f64, w: f64, h: f64, first: usize, count: usize, word_width: f64, kind_width: f64 };

pub const Paint = struct {
    area: ?*gtk.DrawingArea = null,
    model: *grid.Model = undefined,
    selection: ?@import("input.zig").Selection = null,
    term: *termview.TermView = undefined,
    look: @import("../../terminal/shader.zig").Look = .{},
    top_rows: u32 = 0,
    pad_x: f64 = 0,
    pad_y: f64 = 0,
    cell_w: f64 = 1,
    cell_h: f64 = 1,
    baseline: f64 = 0,
    scale: f64 = 1,
    font: ?termview.Font = null,
    layout: ?*pango.Layout = null,
    layers: std.ArrayList(Layer) = .empty,
    dirty: bool = true,
    placements: u64 = 0,
    popup_info: bool = true,
    icon_font: ?*pango.FontDescription = null,
    tick: c_uint = 0,
    last_us: i64 = 0,

    pub fn init(p: *Paint, area: *gtk.DrawingArea, model: *grid.Model, tv: *termview.TermView) void {
        p.term = tv;
        p.area = area;
        p.model = model;
        const context = area.as(gtk.Widget).createPangoContext();
        defer context.as(gobject.Object).unref();
        p.layout = pango.Layout.new(context);
        p.layout.?.setAutoDir(0);
        p.layout.?.setSingleParagraphMode(1);
        p.fontChanged();
        area.setDrawFunc(&paint, p, &detached);
    }

    fn detached(data: ?*anyopaque) callconv(.c) void {
        const p: *Paint = @ptrCast(@alignCast(data.?));
        if (p.tick != 0) p.area.?.as(gtk.Widget).removeTickCallback(p.tick);
        p.tick = 0;
        p.area = null;
    }

    pub fn deinit(p: *Paint) void {
        if (p.area) |a| a.setDrawFunc(null, null, null);
        if (p.layout) |l| l.as(gobject.Object).unref();
        if (p.icon_font) |desc| desc.free();
        if (p.font) |*f| f.deinit();
        for (p.layers.items) |*layer| layer.deinit();
        p.layers.deinit(gpa);
        p.* = .{};
    }

    // Convert Nvim's Family_Name:h14 style to Pango, retaining fallback families.
    fn guiFont(spec: []const u8, scale: f64) termview.Font {
        var names: [256:0]u8 = @splat(0);
        var len: usize = 0;
        var point_size: ?f64 = null;
        var fonts = std.mem.tokenizeScalar(u8, spec, ',');
        while (fonts.next()) |item| {
            var parts = std.mem.splitScalar(u8, item, ':');
            const family = std.mem.trim(u8, parts.next().?, " ");
            if (family.len == 0 or len + family.len + 1 > names.len) continue;
            if (len != 0) {
                names[len] = ',';
                len += 1;
            }
            for (family) |ch| {
                names[len] = if (ch == '_') ' ' else ch;
                len += 1;
            }
            while (parts.next()) |part| {
                if (point_size == null and std.mem.startsWith(u8, part, "h")) {
                    const points = std.fmt.parseFloat(f64, part[1..]) catch continue;
                    if (points >= 4 and points <= 96) point_size = points;
                }
            }
        }
        var base = if (termview.font) |f| f.scaled(1) else termview.Font.init("Monospace 12");
        defer base.deinit();
        if (len > 0) base.regular.setFamily(&names);
        if (point_size) |points| base.regular.setSize(@intFromFloat(points * pango.SCALE));
        return base.scaled(scale);
    }

    pub fn fontChanged(p: *Paint) void {
        const layout = p.layout orelse return;
        if (p.font) |*f| f.deinit();
        const custom = std.mem.sliceTo(&p.model.guifont, 0);
        p.font = if (custom.len != 0) guiFont(custom, p.scale) else if (termview.font) |f| f.scaled(p.scale) else termview.Font.init("Monospace 12");
        // Prefer the full-width symbols face when installed; the bundled mono
        // face remains the fallback for machines without a Nerd Font.
        if (p.icon_font) |desc| desc.free();
        p.icon_font = p.font.?.regular.copy();
        if (p.icon_font) |desc| if (desc.getFamily()) |family| {
            var buf: [512]u8 = undefined;
            if (std.fmt.bufPrintSentinel(&buf, "Symbols Nerd Font,{s}", .{std.mem.span(family)}, 0)) |names| desc.setFamily(names.ptr) else |_| {}
        };
        const prefs = &settings.current;
        p.pad_x = termview.pad_x;
        p.pad_y = termview.pad_y;
        const opts = cairo.FontOptions.create();
        defer opts.destroy();
        opts.setAntialias(if (prefs.font_smoothing) .default else .none);
        pangocairo.contextSetFontOptions(layout.getContext(), opts);
        layout.contextChanged();
        layout.setFontDescription(p.font.?.regular);
        termview.setTextAttrs(layout, 0);
        layout.setText("MMMMMMMMMMMMMMMMMMMMMMMMMMMMMMMMMMMMMMMM", -1);
        var width: c_int = 0;
        var height: c_int = 0;
        layout.getSize(&width, &height);
        const natural = @ceil(px(height) / pango.SCALE);
        p.cell_w = @max(1, px(width) / pango.SCALE / 40 + prefs.letter_spacing);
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
        termview.setTextAttrs(layout, prefs.letter_spacing);
        for (p.layers.items) |*layer| layer.deinit();
        p.layers.clearRetainingCapacity();
        p.look.cursor_visible = false;
        p.dirty = true;
        if (p.area) |a| a.as(gtk.Widget).queueDraw();
    }

    pub fn zoom(p: *Paint, delta: i32) bool {
        const next = if (delta == 0) 1 else std.math.clamp(p.scale * std.math.pow(f64, 1.1, px(delta)), 0.4, 4);
        if (next == p.scale) return false;
        p.scale = next;
        p.fontChanged();
        return true;
    }

    pub fn size(p: *const Paint, width: c_int, height: c_int) Size {
        return .{ .cols = @intFromFloat(@max(0, (px(width) - 2 * p.pad_x) / p.cell_w)), .rows = @intFromFloat(@max(0, (px(height) - 2 * p.pad_y) / p.cell_h)) };
    }

    fn bounds(p: *const Paint, g: *const grid.Grid) Bounds {
        var b: Bounds = .{
            .x = @round(px(g.col) * p.cell_w),
            .y = (px(g.row) + px(p.top_rows)) * p.cell_h,
            .w = @round(px(g.cols) * p.cell_w),
            .h = px(g.rows) * p.cell_h,
            .float_z = if (g.visible and g.floating) g.zindex else null,
        };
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

    pub fn hit(p: *const Paint, widget_x: f64, widget_y: f64) Hit {
        const x = widget_x - p.pad_x;
        const y = widget_y - p.pad_y;
        var result: Hit = .{};
        if (p.area) |a| {
            const w = a.as(gtk.Widget);
            if (p.menu(px(w.getWidth()) - 2 * p.pad_x, px(w.getHeight()) - 2 * p.pad_y)) |m| {
                if (x >= m.x and x < m.x + m.w and y >= m.y and y < m.y + m.h)
                    result.popup = m.first + @as(usize, @intFromFloat((y - m.y) / p.cell_h));
            }
        }
        var grids = std.mem.reverseIterator(p.model.grids.items);
        while (grids.next()) |g| {
            if (!g.visible or !g.focusable or g.rows == 0 or g.cols == 0) continue;
            const b = p.bounds(&g);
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

    pub fn changed(p: *Paint) void {
        const w = (p.area orelse return).as(gtk.Widget);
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
        var moving = false;
        var i: usize = 0;
        while (i < p.layers.items.len) {
            const l = &p.layers.items[i];
            const g = p.model.grid(l.id);
            if (g == null or !g.?.visible or g.?.rows != l.rows.len or g.?.cols != l.cols) {
                l.deinit();
                _ = p.layers.swapRemove(i);
                continue;
            }
            if (!motion or !g.?.floating) l.slide = null;
            if (motion) l.queue(g.?) else {
                l.pending = 0;
                l.dy = 0;
                l.velocity = 0;
            }
            moving = moving or l.pending != 0 or l.dy != 0;
            i += 1;
        }
        if (motion) for (p.model.grids.items) |*g| {
            if (!g.visible or !g.floating) continue;
            const l = p.layerFor(g) orelse continue;
            if (l.slide) |*s| s.move(p, g) else l.slide = .{ .col = g.col, .row = g.row };
            moving = moving or l.slide.?.x != 0 or l.slide.?.y != 0;
        };
        return moving;
    }

    fn frame(w: *gtk.Widget, clock: *gdk.FrameClock, data: ?*anyopaque) callconv(.c) c_int {
        const p: *Paint = @ptrCast(@alignCast(data.?));
        const now = clock.getFrameTime();
        const motion = adw.getEnableAnimations(w) != 0;
        const seconds = if (motion) px(@max(0, now - p.last_us)) / 1_000_000 else 1;
        p.last_us = @max(p.last_us, now);
        var moving = false;
        for (p.layers.items) |*l| {
            if (motion) l.shift(p.cell_h) else l.pending = 0;
            moving = advance(&l.dy, &l.velocity, seconds, 41) or moving;
            if (l.slide) |*s| {
                moving = advance(&s.x, &s.vx, seconds, 72) or moving;
                moving = advance(&s.y, &s.vy, seconds, 72) or moving;
            }
        }
        if (!moving) p.tick = 0;
        w.queueDraw();
        return @intFromBool(moving);
    }

    fn paint(_: *gtk.DrawingArea, cr: *cairo.Context, widget_w: c_int, widget_h: c_int, data: ?*anyopaque) callconv(.c) void {
        const p: *Paint = @ptrCast(@alignCast(data.?));
        p.look.cursor_visible = false;
        defer if (termview.on_drawn) |drawn| drawn(p.term);
        // Leave the default background clear so the Renux pane shows through.
        const width = px(widget_w) - 2 * p.pad_x;
        const height = px(widget_h) - 2 * p.pad_y;
        if (width <= 0 or height <= 0) return;
        cr.save();
        defer cr.restore();
        cr.translate(p.pad_x, p.pad_y);
        cr.rectangle(0, 0, width, height);
        cr.clip();
        images.draw(p, cr, false);
        p.drawGrids(cr, width, height);
        images.draw(p, cr, true);
        if (p.menu(width, height)) |m| {
            p.drawMenu(cr, m);
            if (p.popup_info) p.drawInfo(cr, m, width, height);
        }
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
                shadow(cr, b.w, b.h, p.model.highlight(0).fg);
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
                if (p.dirty or r.image == null) p.record(g, @intCast(i), r, b.w);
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

    fn record(p: *Paint, g: *const grid.Grid, row: u32, cache: *Row, width: f64) void {
        const start = row * g.cols;
        const cells = g.cells[start..][0..g.cols];
        const overlay = g.floating or (g.zindex > 0 and g.id != grid.cmdline_id and g.row >= 0);
        var hash = std.hash.Wyhash.init(@intFromBool(overlay));
        std.hash.autoHash(&hash, p.model.defaults.bg);
        var prev: ?u32 = null;
        var has_image = false;
        for (cells) |*cell| {
            if (prev != cell.hl) {
                std.hash.autoHash(&hash, p.model.highlight(cell.hl));
                prev = cell.hl;
            }
            const text = cell.text();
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
        if (cache.image != null and cache.key == key) return;
        cache.clear();
        cache.key = key;
        const image = cairo.Surface.recordingCreate(.color_alpha, &.{ .x = 0, .y = 0, .width = width, .height = p.cell_h });
        cache.image = image;
        const cr = cairo.Context.create(image);
        defer cr.destroy();
        // Backgrounds first, so an italic overhang isn't erased by the next run.
        var a: usize = 0;
        while (a < cells.len) {
            var b = a + 1;
            while (b < cells.len and cells[b].hl == cells[a].hl) b += 1;
            const hl = p.model.highlight(cells[a].hl);
            const x = @round(px(a) * p.cell_w);
            const w = @round(px(b) * p.cell_w) - x;
            if (overlay or hl.bg != p.model.defaults.bg or hl.reverse)
                rect(cr, hl.bg, 1 - px(hl.blend orelse 0) / 100, x, 0, w, p.cell_h);
            if (hl.undercurl) {
                draw.setColor(cr, hl.sp);
                pangocairo.showErrorUnderline(cr, x, p.cell_h - 3, w, 3);
            } else if (hl.underline) rect(cr, hl.sp, 1, x, p.cell_h - 2, w, 1);
            if (hl.strikethrough) rect(cr, hl.fg, 1, x, @floor(p.cell_h * 0.55), w, 1);
            a = b;
        }
        // Shape single-width ASCII in runs for programming ligatures. A wide
        // cell or grapheme gets its own origin so fallback advances can't
        // displace the remainder of the line.
        a = 0;
        while (a < cells.len) {
            const text = cells[a].text();
            if (has_image and std.mem.startsWith(u8, text, "\u{10eeee}")) {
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
                if (iconSpace(cells, a)) {
                    p.iconAt(cr, hl, text, x, 0);
                } else p.textAt(cr, hl, text, x, 0, if (wide) 2 * p.cell_w else p.cell_w);
                a += 1;
            } else {
                const run = std.mem.trimEnd(u8, buf[0 .. b - a], " ");
                p.textAt(cr, hl, run, x, 0, px(run.len) * p.cell_w);
                a = b;
            }
        }
    }

    fn iconAt(p: *Paint, cr: *cairo.Context, hl: grid.Highlight, text: []const u8, x: f64, y: f64) void {
        const layout = p.layout.?;
        layout.setFontDescription(p.icon_font orelse p.font.?.regular);
        layout.setText(@ptrCast(text.ptr), @intCast(text.len));
        var ink: pango.Rectangle = undefined;
        layout.getExtents(&ink, null);
        if (ink.f_width <= 0 or ink.f_height <= 0) return;
        const extent = @min(1.5 * p.cell_w, 0.8 * p.cell_h);
        const scale = extent * pango.SCALE / px(@max(ink.f_width, ink.f_height));
        cr.save();
        defer cr.restore();
        cr.translate(x + (extent - scale * px(ink.f_width) / pango.SCALE) / 2, y + (p.cell_h - scale * px(ink.f_height) / pango.SCALE) / 2);
        cr.scale(scale, scale);
        cr.moveTo(-px(ink.f_x) / pango.SCALE, -px(ink.f_y) / pango.SCALE);
        draw.setColor(cr, hl.fg);
        pangocairo.showLayout(cr, layout);
    }

    fn textAt(p: *Paint, cr: *cairo.Context, hl: grid.Highlight, text: []const u8, x: f64, y: f64, width: f64) void {
        const layout = p.layout.?;
        const f = p.font.?;
        layout.setFontDescription(if (hl.bold) (if (hl.italic) f.bold_italic else f.bold) else if (hl.italic) f.italic else f.regular);
        layout.setText(@ptrCast(text.ptr), @intCast(text.len));
        var text_width: c_int = 0;
        layout.getSize(&text_width, null);
        const natural = px(text_width) / pango.SCALE;
        cr.save();
        defer cr.restore();
        cr.translate(x, y + p.baseline - px(layout.getBaseline()) / pango.SCALE);
        if (natural > width + 0.5) cr.scale(width / natural, 1);
        draw.setColor(cr, hl.fg);
        cr.moveTo(0, 0);
        pangocairo.showLayout(cr, layout);
    }

    fn cursor(p: *Paint, cr: *cairo.Context, g: *const grid.Grid, bounds_px: Bounds, layer: *const Layer) void {
        const c = p.model.cursor;
        if (p.term.cursor_suspended or c.row >= g.rows or c.col >= g.cols) return;
        const cell = g.cell(c.row, c.col);
        var hl = p.model.highlight(cell.hl);
        const color = if (termview.cursor_accent != 0) termview.cursor_accent else p.model.defaults.fg;
        const wide = c.col + 1 < g.cols and g.cell(c.row, c.col + 1).text().len == 0;
        const x = @round(px(c.col) * p.cell_w);
        const y = layer.cursorY(c, p.cell_h) orelse return;
        const w = @round(if (wide) 2 * p.cell_w else p.cell_w);
        const h = p.cell_h;
        const shape = termview.PaneCursor.resolve(p.term, switch (c.shape) {
            .vertical => 0,
            .block => 1,
            .horizontal => 2,
        }, x, y, w, h);
        const box = shape.box;
        const left = p.pad_x + bounds_px.x + box[0];
        const top = p.pad_y + bounds_px.y + box[1];
        p.look = .{
            .cursor_visible = p.term.active_pane and p.term.widget().hasFocus() != 0,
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
            hl.fg = if (settings.current.cursor_text_color != 0) settings.current.cursor_text_color else p.model.defaults.bg;
            if (boxCodepoint(cell.text())) |cp| {
                drawBox(cr, cp, hl.fg, x, y, w, h);
            } else if (iconSpace(g.cells[c.row * g.cols ..][0..g.cols], c.col)) {
                cr.save();
                cr.rectangle(x, y, w, h);
                cr.clip();
                p.iconAt(cr, hl, cell.text(), x, y);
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
        const first = if (pop.selected < 0) 0 else @min(pop.items.items.len - count, @as(usize, @intCast(pop.selected)) -| count / 2);
        const word = pop.word_cols;
        const kind = pop.kind_cols;
        const detail = pop.menu_cols;
        // Fixed columns keep completions steady as the selection scrolls.
        // On a narrow pane, sacrifice metadata before the candidate itself.
        const cols = word + (if (kind == 0) 0 else kind + 2) + (if (detail == 0) 0 else detail + 2) + 2;
        // Allow one cell for the scrollbar and independently rounded columns.
        const w = @min(width, @ceil(px(@max(cols + 1, 16)) * p.cell_w));
        const h = px(count) * p.cell_h;
        const y = if (below >= px(count) or below >= above) (row + 1) * p.cell_h else row * p.cell_h - h;
        return .{
            .x = std.math.clamp(x + @round((px(pop.col) - 1) * p.cell_w), 0, width - w),
            .y = std.math.clamp(y + dy, 0, height - h),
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
        shadow(cr, m.w, m.h, p.model.highlight(0).fg);
        cr.rectangle(0, 0, m.w, m.h);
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
        if (m.count < pop.items.items.len) {
            const scale = m.h / px(pop.items.items.len);
            rect(cr, p.model.highlight(p.model.pmenu).fg, 0.45, m.w - 3, px(m.first) * scale, 3, @max(2, px(m.count) * scale));
        }
    }
};

test "Neovim motion is frame-rate independent and settles without overshoot" {
    var d: f64 = 100;
    var v: f64 = 0;
    try std.testing.expect(advance(&d, &v, 1.0 / 60.0, 54));
    try std.testing.expect(d > 70 and d < 90);
    var fast: f64 = 100;
    var speed: f64 = 0;
    for (0..2) |_| _ = advance(&fast, &speed, 1.0 / 120.0, 54);
    try std.testing.expectApproxEqAbs(d, fast, 0.0001);
    d = -20;
    for (0..24) |_| {
        const previous = d;
        _ = advance(&d, &v, 1.0 / 60.0, 41);
        try std.testing.expect(d >= previous and d <= 0);
    }
    try std.testing.expect(d == 0 and v == 0);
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
    var p: Paint = .{ .model = &model, .cell_w = 10, .cell_h = 20, .top_rows = 1, .pad_x = 6, .pad_y = 4 };
    defer p.deinit();
    try std.testing.expectEqual(Size{ .cols = 12, .rows = 8 }, p.size(132, 168));
    try std.testing.expectEqual(Size{ .cols = 0, .rows = 0 }, p.size(1, 2));
    try std.testing.expectEqual(Hit{}, p.hit(16, 63));
    try std.testing.expectEqual(Hit{ .grid = win.id, .col = 1, .row = 1 }, p.hit(26, 84));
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

test "Nerd icons borrow only spare space and never widen adjacent text or separators" {
    var cells: [2]grid.Cell = @splat(.{});
    cells[0].set("\u{f024b}");
    try std.testing.expect(iconSpace(&cells, 0));
    try std.testing.expect(!iconSpace(cells[0..1], 0));
    cells[1].set("x");
    try std.testing.expect(!iconSpace(&cells, 0));
    cells[1].set(" ");
    cells[0].set("\u{e0b0}");
    try std.testing.expect(!iconSpace(&cells, 0));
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
    try std.testing.expectEqual(192, p.bounds(model.grid(2).?).x);
    try std.testing.expectEqual(18, p.bounds(model.grid(3).?).x);
    try std.testing.expectEqual(2, p.hit(193, 15).grid);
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
}
