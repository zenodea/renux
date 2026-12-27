//! The Neovim cursor: its shape and blink timing from 'guicursor', the cell under a block, and
//! what an input method is still composing.
const std = @import("std");
const gtk = @import("gtk");
const glib = @import("glib");
const gdk = @import("gdk");
const cairo = @import("cairo");
const grid = @import("grid.zig");
const renderer = @import("renderer.zig");
const termview = @import("../../terminal/termview.zig");
const settings = @import("../../settings/settings.zig");
const draw = @import("../../util/draw.zig");
const Paint = renderer.Paint;
const Bounds = renderer.Bounds;
const Layer = renderer.Layer;
const px = renderer.px;
const rect = renderer.rect;
const boxCodepoint = renderer.boxCodepoint;
const drawBox = renderer.drawBox;
const iconCells = renderer.iconCells;

pub const Blink = struct { cursor: grid.Cursor, mode: u32, on: bool = true, timer: c_uint = 0 };

pub fn stopBlink(p: *Paint) void {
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
        if (b.mode != p.model.mode or !std.meta.eql(b.cursor, c)) stopBlink(p);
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
        .{ .box = .{ x, y, w, h }, .style = style, .visible = blinkVisible(p, c.blink.?) }
    else shared: {
        stopBlink(p);
        break :shared termview.PaneCursor.resolve(p.term, style, x, y, w, h);
    };
    if (program and c.shape != .block) {
        const extent = if (c.shape == .vertical) w else h;
        const thickness = if (c.percentage == 0) prefs.cursor_width else @max(1, @round(extent * px(c.percentage) / 100));
        shape.box = if (c.shape == .vertical) .{ x, y, thickness, h } else .{ x, y + h - thickness, w, thickness };
    }
    return shape;
}

pub fn show(p: *Paint, cr: *cairo.Context, g: *const grid.Grid, bounds_px: Bounds, layer: *const Layer) void {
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
    const shape = cursorShape(p, focused, x, y, w, h);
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

test "timed guicursor sizes feed the shader and motion restarts blinkwait" {
    const saved = settings.current;
    defer settings.current = saved;
    settings.current.cursor_style = .program;
    settings.current.cursor_blink = true;
    var model = grid.Model.init(std.testing.allocator);
    defer model.deinit();
    model.cursor = .{ .shape = .vertical, .percentage = 30, .blink = .{ .wait = 700, .on = 250, .off = 400 } };
    var p: Paint = .{ .model = &model };
    defer stopBlink(&p);
    const bar = cursorShape(&p, true, 20, 40, 10, 20);
    try std.testing.expectEqual([4]f64{ 20, 40, 3, 20 }, bar.box);
    try std.testing.expectEqual(2, bar.shaderStyle());
    const timer = p.blink.?.timer;
    p.blink.?.on = false;
    try std.testing.expect(!cursorShape(&p, true, 20, 40, 10, 20).visible);
    try std.testing.expectEqual(timer, p.blink.?.timer);
    model.cursor.col += 1;
    try std.testing.expect(cursorShape(&p, true, 30, 40, 10, 20).visible);
    try std.testing.expect(timer != p.blink.?.timer);
    model.cursor.shape = .horizontal;
    const line = cursorShape(&p, true, 30, 40, 10, 20);
    try std.testing.expectEqual([4]f64{ 30, 54, 10, 6 }, line.box);
    try std.testing.expectEqual(3, line.shaderStyle());
    model.cursor.percentage = 1;
    try std.testing.expectEqual(1, cursorShape(&p, true, 30, 40, 10, 20).box[3]);
}
