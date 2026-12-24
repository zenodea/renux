//! A two-step, viewport-only jump. Never change the labels' markup, selection
//! or focus. The document cancels the overlay on scroll or content replacement.
const std = @import("std");
const gtk = @import("gtk");
const adw = @import("adw");
const gdk = @import("gdk");
const glib = @import("glib");
const gobject = @import("gobject");
const pango = @import("pango");
const cairo = @import("cairo");
const pangocairo = @import("pangocairo");
const draw = @import("../../util/draw.zig");
const keys = @import("../../terminal/keys.zig");
const passages = @import("passages.zig");
const gpa = std.heap.c_allocator;
const letters = "asdfghjklqwertyuiopzxcvbnm";
const prompt = "Type a character  ·  Esc to cancel";
const retry = "No match  ·  Type a character";

pub const Target = struct { label: *gtk.Label, byte: c_int };

// Keep only screen positions between keystrokes. An expander can unparent
// a whole subtree in the meantime. Re-pick the original glyph before jumping.
const Hit = struct {
    x: f64,
    y: f64,
    width: f64,
    height: f64,
    baseline: f64,
    identity: usize,
    byte: c_int,

    fn resolve(h: Hit, root: *gtk.Widget, vp: *gtk.Widget) ?Target {
        const label = passages.pickedLabel(vp, h.x, h.y) orelse return null;
        if (@intFromPtr(label) != h.identity or label.as(gtk.Widget).isAncestor(root) == 0) return null;
        var byte: c_int = 0;
        var trailing: c_int = 0;
        if (!passages.layoutIndex(vp, label, h.x, h.y, &byte, &trailing) or byte != h.byte) return null;
        return .{ .label = label, .byte = byte };
    }
};

pub const Flash = struct {
    root: *gtk.Widget = undefined,
    vp: *gtk.Widget = undefined,
    layer: ?*gtk.DrawingArea = null,
    position_id: c_ulong = 0,
    hits: std.ArrayList(Hit) = .empty,
    visible: []const Hit = &.{},
    /// The targets before each letter typed, for Backspace. No page needs 16 letters.
    wider: [16][]const Hit = undefined,
    depth: usize = 0,
    message: [:0]const u8 = prompt,
};

pub fn active(f: *Flash) bool {
    return f.layer != null;
}

pub fn start(f: *Flash, root: *gtk.Widget, gutter: *gtk.Overlay) void {
    cancel(f);
    const vp = gutter.as(gtk.Widget).getAncestor(gtk.Viewport.getGObjectType()) orelse return;
    const area = gtk.DrawingArea.new();
    const w = area.as(gtk.Widget);
    _ = area.as(gobject.Object).refSink();
    f.* = .{ .root = root, .vp = vp, .layer = area };
    f.position_id = gtk.Overlay.signals.get_child_position.connect(gutter, *Flash, &position, f, .{});
    w.setCanTarget(0);
    area.setDrawFunc(&paint, f, null);
    gutter.addOverlay(w);
    w.as(gtk.Accessible).announce(prompt, .medium);
}

// Allocate only the viewport, not the entire document. A margin would cap
// the scroll offset at GtkWidget's 32767 px limit on long pages.
fn position(overlay: *gtk.Overlay, child: *gtk.Widget, rect: *gdk.Rectangle, f: *Flash) callconv(.c) c_int {
    if (child != (f.layer orelse return 0).as(gtk.Widget)) return 0;
    var x: f64 = 0;
    var y: f64 = 0;
    if (f.vp.translateCoordinates(overlay.as(gtk.Widget), 0, 0, &x, &y) == 0) return 0;
    rect.* = .{ .f_x = @intFromFloat(@round(x)), .f_y = @intFromFloat(@round(y)), .f_width = f.vp.getWidth(), .f_height = f.vp.getHeight() };
    return 1;
}

pub fn cancel(f: *Flash) void {
    const area = f.layer orelse return;
    f.layer = null;
    const w = area.as(gtk.Widget);
    if (w.getParent()) |parent| {
        gobject.signalHandlerDisconnect(parent.as(gobject.Object), f.position_id);
        gobject.ext.cast(gtk.Overlay, parent).?.removeOverlay(w);
    }
    area.as(gobject.Object).unref();
    f.hits.deinit(gpa);
    f.* = .{};
}

pub fn key(f: *Flash, k: c_uint, mods: u4) ?Target {
    const w = (f.layer orelse return null).as(gtk.Widget);
    const cp = glib.unicharTolower(gdk.keyvalToUnicode(k));
    if (k == gdk.KEY_Escape or mods & ~@as(u4, keys.shift) != 0 or w.getParent() == null) {
        cancel(f);
        return null;
    }
    if (k == gdk.KEY_BackSpace) {
        if (f.depth > 0) {
            f.depth -= 1;
            f.visible = f.wider[f.depth];
        } else {
            f.hits.clearRetainingCapacity();
            f.visible = &.{};
            f.message = prompt;
        }
    } else if (glib.unicharIsprint(cp) == 0) {
        return null;
    } else if (f.visible.len == 0) {
        collect(f, cp) catch {
            cancel(f);
            return null;
        };
        f.visible = f.hits.items;
        f.message = retry;
        w.as(gtk.Accessible).announce(if (f.visible.len == 0) retry else "Type a jump label", .medium);
    } else {
        const index = (if (cp <= 127) std.mem.indexOfScalar(u8, letters, @intCast(cp)) else null) orelse return null;
        const labels: Labels = .of(f.visible.len);
        const from = labels.first(index);
        if (from >= f.visible.len) return null;
        f.wider[f.depth] = f.visible;
        f.depth += 1;
        f.visible = f.visible[from..@min(f.visible.len, labels.first(index + 1))];
        if (f.visible.len == 1) {
            defer cancel(f);
            return f.visible[0].resolve(f.root, f.vp);
        }
    }
    w.queueDraw();
    return null;
}

// Each keystroke narrows a contiguous group in reading order. As many letters
// as possible jump straight to one target; the last ones share the rest. Even
// very dense pages never truncate the set of targets.
const Labels = struct {
    single: usize,
    step: usize,

    fn of(count: usize) Labels {
        if (count <= letters.len) return .{ .single = letters.len, .step = 1 };
        // Sharing a letter makes room for up to 25 more targets.
        const shared = @min(letters.len, (count - 2) / (letters.len - 1));
        const single = letters.len - shared;
        return .{ .single = single, .step = (count - single + shared - 1) / shared };
    }

    /// The first target of a letter. Past the last target if the letter has none.
    fn first(l: Labels, index: usize) usize {
        return if (index <= l.single) index else l.single + (index - l.single) * l.step;
    }

    fn letter(l: Labels, target: usize) usize {
        return if (target < l.single) target else l.single + (target - l.single) / l.step;
    }
};

test "flash gives most targets one letter and reaches every target" {
    for ([_]usize{ 1, 2, 26, 27, 51, 52, 100, 676, 677, 5000 }) |count| {
        const labels: Labels = .of(count);
        for (0..count) |target| {
            const i = labels.letter(target);
            try std.testing.expect(i < letters.len and labels.first(i) <= target and target < labels.first(i + 1));
        }
        // Two letters are enough until every pair is taken.
        if (count <= letters.len * letters.len) try std.testing.expect(labels.step <= letters.len);
    }
    try std.testing.expectEqual(25, Labels.of(27).single);
    try std.testing.expectEqual(24, Labels.of(52).single);
}

fn px(n: c_int) f64 {
    return @as(f64, @floatFromInt(n)) / pango.SCALE;
}

fn collect(f: *Flash, cp: u32) !void {
    var page: passages.Page = .{};
    defer page.arena.deinit();
    try page.collect(f.root, null);
    const width: f64 = @floatFromInt(f.vp.getWidth());
    const height: f64 = @floatFromInt(f.vp.getHeight());
    for (page.items.items) |p| {
        const w = p.label.as(gtk.Widget);
        var x: f64 = 0;
        var y: f64 = 0;
        if (w.getMapped() == 0 or w.translateCoordinates(f.vp, 0, 0, &x, &y) == 0) continue;
        if (y >= height or y + @as(f64, @floatFromInt(w.getHeight())) <= 0) continue;
        var ox: c_int = 0;
        var oy: c_int = 0;
        p.label.getLayoutOffsets(&ox, &oy);
        x += @floatFromInt(ox);
        y += @floatFromInt(oy);
        const text = p.label.getText();
        const nested = w.getAncestor(gtk.Viewport.getGObjectType()) != f.vp;
        const it = p.label.getLayout().getIter();
        defer it.free();
        while (true) {
            var top: c_int = 0;
            var bottom: c_int = 0;
            it.getLineYrange(&top, &bottom);
            if (y + px(top) >= height) break;
            if (y + px(bottom) <= 0) {
                if (it.nextLine() == 0) break;
                continue;
            }
            const byte = it.getIndex();
            if (byte < p.text.len and glib.unicharTolower(glib.utf8GetChar(text + @as(usize, @intCast(byte)))) == cp) {
                var r: pango.Rectangle = undefined;
                it.getCharExtents(&r);
                const cx = x + px(r.f_x) + px(r.f_width) / 2;
                const cy = y + px(r.f_y) + px(r.f_height) / 2;
                // Only tables need a second clip against a horizontal viewport.
                if (cx >= 0 and cy >= 0 and cx < width and cy < height and (!nested or passages.pickedLabel(f.vp, cx, cy) == p.label)) {
                    try f.hits.append(gpa, .{
                        .x = cx,
                        .y = cy,
                        .width = @abs(px(r.f_width)),
                        .height = px(r.f_height),
                        .baseline = y + px(it.getRunBaseline()),
                        .identity = @intFromPtr(p.label),
                        .byte = byte,
                    });
                }
            }
            if (it.nextChar() == 0) break;
        }
    }
}

fn paint(area: *gtk.DrawingArea, cr: *cairo.Context, width: c_int, _: c_int, data: ?*anyopaque) callconv(.c) void {
    const f: *Flash = @ptrCast(@alignCast(data.?));
    // Renux themes override GTK's named colors, not the desktop accent.
    const widget = area.as(gtk.Widget);
    const ctx = widget.getStyleContext();
    var ink: gdk.RGBA = undefined;
    widget.getColor(&ink);
    var accent: gdk.RGBA = undefined;
    if (ctx.lookupColor("accent_color", &accent) == 0) accent = ink;
    var bg: gdk.RGBA = undefined;
    if (ctx.lookupColor("view_bg_color", &bg) == 0) return;
    // Some palettes choose a dark accent for filled controls. Inline letters
    // need to stand out against the page itself, even at body-text size.
    const Rgb = @import("../../theme/theme.zig").Rgb;
    const color = Rgb.fromRgba(&accent);
    if (@abs(color.luma() - Rgb.fromRgba(&bg).luma()) < 0.4)
        accent = color.mix(Rgb.fromRgba(&ink), 0.5).rgba();
    const layout = widget.createPangoLayout(null);
    defer layout.as(gobject.Object).unref();
    const w: f64 = @floatFromInt(width);
    if (f.visible.len == 0) {
        layout.setText(f.message.ptr, -1);
        layout.setWidth(@max(1, width - 36) * pango.SCALE);
        layout.setWrap(.word_char);
        var tw: c_int = 0;
        var th: c_int = 0;
        layout.getPixelSize(&tw, &th);
        const x = w - @as(f64, @floatFromInt(tw)) - 18;
        draw.roundRect(cr, x - 10, 8, w - x + 2, @as(f64, @floatFromInt(th)) + 12, 8);
        draw.setRgba(cr, bg, 0.97);
        cr.fillPreserve();
        draw.setRgba(cr, accent, 0.36);
        cr.setLineWidth(1);
        cr.stroke();
        draw.setRgba(cr, ink, 1);
        cr.moveTo(x, 14);
        pangocairo.showLayout(cr, layout);
        return;
    }
    // Quiet the page without changing its layout or text attributes.
    draw.setRgba(cr, bg, 0.42);
    cr.paint();
    // Show only the next key in each original character cell. A prefix
    // narrows the matches in place, never covering the following letter.
    const labels: Labels = .of(f.visible.len);
    const font = pango.FontDescription.fromString("Bold");
    defer font.free();
    for (f.visible, 0..) |hit, i| {
        const cell = @max(1, hit.width);
        draw.setRgba(cr, bg, 1);
        cr.rectangle(@round(hit.x - cell / 2), @round(hit.y - hit.height / 2), @ceil(cell), @ceil(hit.height));
        cr.fill();
        font.setAbsoluteSize(hit.height * 0.84 * pango.SCALE);
        layout.setFontDescription(font);
        layout.setText(letters.ptr + labels.letter(i), 1);
        var bounds: pango.Rectangle = undefined;
        layout.getExtents(&bounds, null);
        const scale = @min(1, cell / @max(1, px(bounds.f_width)));
        cr.save();
        cr.translate(hit.x, @round(hit.baseline - px(layout.getBaseline())));
        cr.scale(scale, 1);
        cr.moveTo(-px(bounds.f_x) - px(bounds.f_width) / 2, 0);
        draw.setRgba(cr, accent, 1);
        pangocairo.showLayout(cr, layout);
        cr.restore();
    }
}

test "Markdown flash labels visible glyphs only, without moving selection or scroll" {
    if (std.c.getenv("RENUX_MARKDOWN_TEST") == null) return error.SkipZigTest;
    adw.init();
    const window = gtk.Window.new();
    defer window.destroy();
    const scroll = gtk.ScrolledWindow.new();
    scroll.setPolicy(.never, .automatic);
    const gutter = gtk.Overlay.new();
    const body = gtk.Box.new(.vertical, 4);
    const root = body.as(gtk.Widget);
    const first = gtk.Label.new(null);
    first.setMarkup("🎉 <b>Été</b>");
    const details = gtk.Expander.new("More");
    const child = gtk.Label.new("Ω");
    child.setSelectable(1);
    details.setChild(child.as(gtk.Widget));
    details.setExpanded(1);
    const prose: [8000]u8 = @splat('e');
    const long = gtk.Label.new(prose ++ "Ω");
    long.setWrap(1);
    long.setWrapMode(.char);
    for ([_]*gtk.Label{ first, long }) |label| {
        label.setSelectable(1);
        label.as(gtk.Widget).setFocusable(0);
        body.append(label.as(gtk.Widget));
    }
    body.insertChildAfter(details.as(gtk.Widget), first.as(gtk.Widget));
    gutter.setChild(root);
    scroll.setChild(gutter.as(gtk.Widget));
    window.setChild(scroll.as(gtk.Widget));
    window.setDefaultSize(920, 440);
    window.present();
    for (0..100) |_| {
        if (root.getWidth() > 0) break;
        _ = glib.MainContext.default().iteration(0);
    }
    first.selectRegion(0, 1);
    const lines = long.getLayout().getLineCount();
    var f: Flash = .{};
    defer cancel(&f);
    start(&f, root, gutter);
    try std.testing.expect(active(&f));
    _ = key(&f, '!', 0);
    try std.testing.expect(f.visible.len == 0 and active(&f));
    _ = key(&f, gdk.unicodeToKeyval('é'), 0);
    try std.testing.expectEqual(2, f.visible.len);
    const hit = key(&f, 's', 0) orelse return error.MissingJump;
    try std.testing.expect(hit.label == first and hit.byte == "🎉 Ét".len);
    try std.testing.expect(!active(&f) and first.getSelectionBounds(null, null) != 0);
    start(&f, root, gutter);
    _ = key(&f, 'e', 0);
    try std.testing.expect(f.visible.len > letters.len);
    const second = f.visible[1];
    // The last letter is always shared here. Backspace takes back only that letter.
    const all = f.visible.len;
    try std.testing.expect(key(&f, 'm', 0) == null and f.visible.len < all);
    _ = key(&f, gdk.KEY_BackSpace, 0);
    try std.testing.expectEqual(all, f.visible.len);
    // Another narrowing key may be needed on displays with >676 matches.
    while (Labels.of(f.visible.len).single < 2) try std.testing.expect(key(&f, 'a', 0) == null);
    const dense = key(&f, 's', 0) orelse return error.MissingJump;
    try std.testing.expectEqual(second.byte, dense.byte);
    start(&f, root, gutter);
    _ = key(&f, gdk.unicodeToKeyval('ω'), 0);
    try std.testing.expectEqual(1, f.visible.len);
    details.setExpanded(0);
    try std.testing.expect(key(&f, 'a', 0) == null and !active(&f));
    start(&f, root, gutter);
    _ = key(&f, gdk.KEY_Escape, 0);
    try std.testing.expect(!active(&f));
    try std.testing.expectEqual(0, scroll.getVadjustment().getValue());
    try std.testing.expectEqual(lines, long.getLayout().getLineCount());
}
