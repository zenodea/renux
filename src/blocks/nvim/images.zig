const gtk = @import("gtk");
const cairo = @import("cairo");
const termview = @import("../../terminal/termview.zig");
const Paint = @import("renderer.zig").Paint;

// Only the TUI receives Kitty transfers. Composite its image layer, never its text.
pub fn draw(p: *Paint, cr: *cairo.Context, above: bool) void {
    const v = p.term;
    const t = v.term() orelse return;
    if (!above) {
        t.refreshImages();
        const revision = if (t.images.items.len == 0) 0 else t.image_revision;
        if (p.placements != revision) {
            p.placements = revision;
            p.dirty = true;
            v.pruneTextures(t);
        }
    }
    if (t.images.items.len == 0) return;
    const sn = gtk.Snapshot.new();
    termview.drawImages(v, sn, t, above, 0, true);
    const node = sn.freeToNode() orelse return;
    defer node.unref();
    cr.save();
    defer cr.restore();
    cr.translate(0, @as(f64, @floatFromInt(p.top_rows)) * p.cell_h);
    cr.scale(p.cell_w / t.image_cell[0], p.cell_h / t.image_cell[1]);
    node.draw(cr);
}

// Virtual placements are one strip per row. Record them on the owning grid
// after its background so they move and clip with text, including in floats.
pub fn strip(p: *Paint, cr: *cairo.Context, row: i32, col: i32, end: i32, origin: i32) void {
    const v = p.term;
    const t = v.term() orelse return;
    for (t.images.items) |im| {
        if (!im.virtual or im.row != row or im.col < col or im.col >= end or im.sw == 0 or im.sh == 0 or im.width == 0 or im.height == 0) continue;
        const entry = v.textureFor(t, im) orelse continue;
        const surface = entry.surface() orelse continue;
        const x = @as(f64, @floatFromInt(im.col - origin)) * p.cell_w + @as(f64, @floatFromInt(im.off_x)) * p.cell_w / t.image_cell[0];
        const y = @round(@as(f64, @floatFromInt(im.off_y)) * p.cell_h / t.image_cell[1]);
        const w = @as(f64, @floatFromInt(im.width)) * p.cell_w / t.image_cell[0];
        const h = @round(@as(f64, @floatFromInt(im.height)) * p.cell_h / t.image_cell[1]);
        if (h < 1) continue;
        cr.save();
        defer cr.restore();
        cr.rectangle(x, y, @min(w, @as(f64, @floatFromInt(end - origin)) * p.cell_w - x), h);
        cr.clip();
        cr.translate(x, y);
        cr.scale(w / @as(f64, @floatFromInt(im.sw)), h / @as(f64, @floatFromInt(im.sh)));
        cr.setSourceSurface(surface, -@as(f64, @floatFromInt(im.sx)), -@as(f64, @floatFromInt(im.sy)));
        cr.getSource().setExtend(.pad);
        cr.paint();
    }
}
