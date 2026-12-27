//! The pane's cursor, which is the terminal's: the same shape, color and blinking, with rip's mode
//! in place of what a program asks for. The window's cursor layer adds the shader's effect to it.
const std = @import("std");
const gtk = @import("gtk");
const gdk = @import("gdk");
const cairo = @import("cairo");
const settings = @import("../../settings/settings.zig");
const termview = @import("../../terminal/termview.zig");
pub const Look = @import("../../terminal/shader.zig").Look;
const caret = @import("../markdown/caret.zig");
const draw = @import("../../util/draw.zig");
const TermView = termview.TermView;
const PaneCursor = termview.PaneCursor;

/// As the terminal numbers them.
pub const bar = 0;
pub const block = 1;
pub const hollow = 3;

pub fn paint(cr: *cairo.Context, c: PaneCursor, at: caret.Box) void {
    if (!c.visible) return;
    draw.setColor(cr, color(at.label));
    const x, const y, const w, const h = c.box;
    if (c.style == hollow) {
        cr.setLineWidth(1);
        cr.rectangle(x + 0.5, y + 0.5, @max(1, w - 1), @max(1, h - 1));
        return cr.stroke();
    }
    cr.rectangle(x, y, w, h);
    cr.fill();
    if (c.style != block) return;
    const prefs = &settings.current;
    draw.setColor(cr, if (prefs.cursor_text_color != 0) prefs.cursor_text_color else termview.theme_bg);
    cr.save();
    defer cr.restore();
    cr.rectangle(x, y, w, h);
    cr.clip();
    cr.translate(x, y);
    caret.paintGlyph(cr, at);
}

/// What the cursor's shader is told of it.
pub fn describe(look: *Look, c: PaneCursor, label: *gtk.Label) void {
    look.cursor_visible = true;
    for (c.box, &look.cursor) |from, *to| to.* = @floatCast(from);
    look.cursor_style = c.shaderStyle();
    look.cursor_color = color(label);
}

fn color(label: *gtk.Label) u32 {
    if (termview.cursor_accent != 0) return termview.cursor_accent;
    var fg: gdk.RGBA = undefined;
    label.as(gtk.Widget).getColor(&fg);
    return draw.rgb(fg);
}

/// Whether nothing that scrolls around `area` hides this part of it.
pub fn inView(area: *gtk.Widget, y: f64, height: f64) bool {
    var at = area.getParent();
    while (at) |p| : (at = p.getParent()) {
        if (@import("gobject").ext.cast(gtk.ScrolledWindow, p) == null) continue;
        var top: f64 = 0;
        if (area.translateCoordinates(p, 0, y + height / 2, null, &top) == 0) return false;
        if (top < 0 or top > @as(f64, @floatFromInt(p.getHeight()))) return false;
    }
    return true;
}

/// It is shown while one types and reads, and only blinks at rest.
pub fn moved(tv: *TermView) void {
    if (tv.active_pane) termview.blinkReset();
}

/// The window's cursor is somewhere else, or looks different.
pub fn changed(tv: *TermView) void {
    if (termview.on_drawn) |drawn| drawn(tv);
}
