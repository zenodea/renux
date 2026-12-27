//! Neovim's completion menu: where it goes, the wheel over it, its rows and the documentation
//! of the selected item.
const std = @import("std");
const gtk = @import("gtk");
const cairo = @import("cairo");
const pango = @import("pango");
const pangocairo = @import("pangocairo");
const grid = @import("grid.zig");
const renderer = @import("renderer.zig");
const draw = @import("../../util/draw.zig");
const Paint = renderer.Paint;
const px = renderer.px;
const rect = renderer.rect;
const shadow = renderer.shadow;

pub const Menu = struct { x: f64, y: f64, w: f64, h: f64, first: usize, count: usize, word_width: f64, kind_width: f64 };

pub fn menu(p: *const Paint, width: f64, height: f64) ?Menu {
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

pub fn drawInfo(p: *Paint, cr: *cairo.Context, m: Menu, width: f64, height: f64) void {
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

pub fn drawMenu(p: *Paint, cr: *cairo.Context, m: Menu) void {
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

pub fn shownMenu(p: *const Paint) ?Menu {
    const w = (p.area orelse return null).as(gtk.Widget);
    return menu(p, px(w.getWidth()) - p.pad_x - p.pad_right, px(w.getHeight()) - p.pad_y - p.pad_bottom);
}

// The wheel moves a long completion list, not the selection.
pub fn scrollMenu(p: *Paint, lines: i32) void {
    const m = shownMenu(p) orelse return;
    const pop = &p.model.popup;
    pop.top = if (lines < 0) m.first -| @abs(lines) else @min(m.first + @abs(lines), pop.items.items.len - m.count);
    p.area.?.as(gtk.Widget).queueDraw();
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
    try std.testing.expect(menu(&p, 42, 19) == null);
    const m = menu(&p, 42, 43).?;
    try std.testing.expectEqual(53, m.first);
    try std.testing.expectEqual(2, m.count);
    try std.testing.expect(m.x >= 0 and m.x + m.w <= 42 and m.y >= 0 and m.y + m.h <= 43);
    pop.top = 10; // moved by the wheel
    try std.testing.expectEqual(10, menu(&p, 42, 43).?.first);
    pop.top = 55;
    try std.testing.expectEqual(53, menu(&p, 42, 43).?.first);
}
