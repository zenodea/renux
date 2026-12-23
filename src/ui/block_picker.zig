//! A new split, before it has a block. Keep real button focus as the selection so Tab,
//! arrow keys and the viewport's scroll-to-focus all agree about which tile Enter opens.
const std = @import("std");
const gtk = @import("gtk");
const adw = @import("adw");
const gdk = @import("gdk");
const gobject = @import("gobject");
const cairo = @import("cairo");
const icons = @import("../icons/icons.zig");
const programs = @import("../icons/programs.zig");
const draw = @import("../util/draw.zig");
const Rgb = @import("../theme/theme.zig").Rgb;

const names = [_][:0]const u8{
    "Terminal",     "Yazi",   "Nvim",     "Lazygit",
    "File Browser", "Viewer", "Markdown", "System",
};
const Choose = *const fn (*anyopaque, ?usize) void;

const Picker = struct {
    ctx: *anyopaque,
    choose: Choose,
    buttons: [names.len]*gtk.Widget = undefined,

    fn free(data: ?*anyopaque) callconv(.c) void {
        const p: *Picker = @ptrCast(@alignCast(data.?));
        std.heap.c_allocator.destroy(p);
    }

    fn clicked(button: *gtk.Button, p: *Picker) callconv(.c) void {
        for (p.buttons, 0..) |w, i| if (button.as(gtk.Widget) == w) return p.choose(p.ctx, i);
    }

    fn from(root: *gtk.Widget) ?*Picker {
        return @ptrCast(@alignCast(root.as(gobject.Object).getData("renux-picker") orelse return null));
    }
};

fn keyPressed(_: *gtk.EventControllerKey, keyval: c_uint, _: c_uint, mods: gdk.ModifierType, root: *gtk.Widget) callconv(.c) c_int {
    if (mods.control_mask or mods.alt_mask or mods.super_mask or mods.meta_mask) return 0;
    return @intFromBool(key(root, keyval));
}

/// Unmodified keys, shared by the controller and the development script driver.
pub fn key(root: *gtk.Widget, keyval: c_uint) bool {
    const p = Picker.from(root) orelse return false;
    const at = for (p.buttons, 0..) |w, i| {
        if (w.isFocus() != 0) break i;
    } else 0;
    switch (keyval) {
        gdk.KEY_Escape => p.choose(p.ctx, null),
        gdk.KEY_Return, gdk.KEY_KP_Enter, gdk.KEY_space => p.choose(p.ctx, at),
        else => _ = p.buttons[step(at, keyval) orelse return false].grabFocus(),
    }
    return true;
}

fn step(at: usize, keyval: c_uint) ?usize {
    return switch (keyval) {
        'h', gdk.KEY_Left, gdk.KEY_KP_Left => at & ~@as(usize, 1),
        'l', gdk.KEY_Right, gdk.KEY_KP_Right => at | 1,
        'k', gdk.KEY_Up, gdk.KEY_KP_Up => if (at >= 2) at - 2 else at,
        'j', gdk.KEY_Down, gdk.KEY_KP_Down => if (at + 2 < names.len) at + 2 else at,
        else => null,
    };
}

test "picker navigation stays in its column and stops at the edges" {
    const expect = std.testing.expectEqual;
    try expect(@as(?usize, 0), step(0, 'h'));
    try expect(@as(?usize, 1), step(0, 'l'));
    try expect(@as(?usize, 3), step(1, 'j'));
    try expect(@as(?usize, 5), step(3, gdk.KEY_Down));
    try expect(@as(?usize, 7), step(5, 'j'));
    try expect(@as(?usize, 7), step(7, gdk.KEY_Down));
    try expect(@as(?usize, 6), step(7, gdk.KEY_Left));
    try expect(@as(?usize, 6), step(6, 'j'));
    try expect(@as(?usize, 4), step(6, gdk.KEY_Up));
    try expect(@as(?usize, 6), step(4, gdk.KEY_KP_Down));
    try expect(@as(?usize, 7), step(6, 'l'));
    try expect(@as(?usize, 5), step(7, 'k'));
    try expect(@as(?usize, 2), step(4, 'k'));
}

/// The caller owns `ctx` and may remove the picker inside `choose`. Escape passes null.
pub fn create(ctx: *anyopaque, choose: Choose) *gtk.Widget {
    const bin = adw.BreakpointBin.new();
    const root = bin.as(gtk.Widget);
    installCss(root.getDisplay());
    root.addCssClass("pane-card");
    root.addCssClass("focused");
    root.addCssClass("renux-block-picker");
    root.setFocusable(1);
    root.setSizeRequest(1, 1);
    const p = std.heap.c_allocator.create(Picker) catch @panic("OOM");
    p.* = .{ .ctx = ctx, .choose = choose };
    root.as(gobject.Object).setDataFull("renux-picker", p, &Picker.free);

    // In shallow, wide splits put each icon beside its label rather than scrolling.
    const shallow = adw.Breakpoint.new(adw.BreakpointCondition.parse("max-height: 320sp and min-width: 320sp"));
    const grid = gtk.Grid.new();
    grid.setColumnHomogeneous(1);
    grid.setColumnSpacing(10);
    grid.setRowSpacing(10);
    for (names, 0..) |name, i| {
        const button = gtk.Button.new();
        const w = button.as(gtk.Widget);
        p.buttons[i] = w;
        w.setCursorFromName("pointer");
        if (i == 0) w.addCssClass("terminal");
        if (i < 4) w.setVexpand(1) else w.addCssClass("minor");
        const content = gtk.Box.new(.vertical, if (i < 4) 8 else 4);
        content.as(gtk.Widget).setValign(.center);
        content.as(gtk.Widget).setHalign(.center);
        shallow.addSetters(content.as(gobject.Object), "orientation", @backingInt(gtk.Orientation.horizontal), @as(?*anyopaque, null));
        content.append(iconFor(i));
        const label = gtk.Label.new(name.ptr);
        label.setEllipsize(.end);
        content.append(label.as(gtk.Widget));
        button.setChild(content.as(gtk.Widget));
        _ = gtk.Button.signals.clicked.connect(button, *Picker, &Picker.clicked, p, .{});
        const row = if (i < 4) i / 2 else i / 2 + 1; // Skip the divider.
        grid.attach(w, @intCast(i % 2), @intCast(row), 1, 1);
    }
    const divider = gtk.Box.new(.horizontal, 12);
    for (0..2) |i| {
        if (i == 1) divider.append(gtk.Label.new("More blocks").as(gtk.Widget));
        const line = gtk.Separator.new(.horizontal).as(gtk.Widget);
        line.setHexpand(1);
        line.setValign(.center);
        divider.append(line);
    }
    divider.as(gtk.Widget).addCssClass("guide");
    grid.attach(divider.as(gtk.Widget), 0, 2, 2, 1);

    // Give the two primary rows the spare space. On a small split hide the divider before
    // resorting to scrolling, and never let the picker push the other split out of place.
    const height = adw.Clamp.new();
    height.as(gtk.Orientable).setOrientation(.vertical);
    height.setMaximumSize(480);
    height.setChild(grid.as(gtk.Widget));
    const width = adw.Clamp.new();
    width.setMaximumSize(472);
    width.setChild(height.as(gtk.Widget));
    const scroll = gtk.ScrolledWindow.new();
    scroll.setChild(width.as(gtk.Widget));
    bin.setChild(scroll.as(gtk.Widget));
    const compact = adw.Breakpoint.new(adw.BreakpointCondition.parse("max-height: 390sp or max-width: 290sp"));
    for ([_]*adw.Breakpoint{ compact, shallow }) |bp| {
        bp.addSetters(divider.as(gobject.Object), "visible", @as(c_int, 0), @as(?*anyopaque, null));
        bp.addSetters(grid.as(gobject.Object), "row-spacing", @as(c_uint, 6), grid.as(gobject.Object), "column-spacing", @as(c_uint, 6), @as(?*anyopaque, null));
        bin.addBreakpoint(bp);
    }

    const keys = gtk.EventControllerKey.new();
    keys.as(gtk.EventController).setPropagationPhase(.capture);
    _ = gtk.EventControllerKey.signals.key_pressed.connect(keys, *gtk.Widget, &keyPressed, root, .{});
    root.addController(keys.as(gtk.EventController));
    _ = gtk.Widget.signals.map.connect(root, ?*anyopaque, &mapped, null, .{});
    return root;
}

/// Select Terminal on entry, even when the first allocation hasn't happened yet.
pub fn focus(root: *gtk.Widget) void {
    const p = Picker.from(root) orelse return;
    if (p.buttons[0].grabFocus() == 0) _ = root.grabFocus();
}

fn mapped(root: *gtk.Widget, _: ?*anyopaque) callconv(.c) void {
    if (adw.getEnableAnimations(root) != 0) root.addCssClass("arriving");
}

fn iconFor(i: usize) *gtk.Widget {
    switch (i) {
        0 => return icons.image(.terminal, 40),
        4 => {
            const folder = gtk.Image.newFromIconName("folder-open-symbolic");
            folder.setPixelSize(22);
            return folder.as(gtk.Widget);
        },
        5 => return icons.image(.eye, 22),
        7 => return icons.image(.host_desktop, 22),
        else => {
            const area = gtk.DrawingArea.new();
            const size: c_int = if (i == 6) 22 else 40;
            area.setContentWidth(size);
            area.setContentHeight(size);
            area.setDrawFunc(if (i == 6) &drawMarkdown else &drawProgram, @ptrFromInt(i), null);
            area.as(gtk.Widget).setHalign(.center);
            return area.as(gtk.Widget);
        },
    }
}

fn drawMarkdown(area: *gtk.DrawingArea, cr: *cairo.Context, _: c_int, _: c_int, _: ?*anyopaque) callconv(.c) void {
    var rgba: gdk.RGBA = undefined;
    area.as(gtk.Widget).getColor(&rgba);
    draw.setRgba(cr, rgba, 1);
    cr.setLineWidth(1.8);
    cr.setLineJoin(.round);
    draw.roundRect(cr, 1, 4, 20, 14, 2);
    cr.moveTo(5, 14.5);
    cr.lineTo(5, 8);
    cr.lineTo(8, 12);
    cr.lineTo(11, 8);
    cr.lineTo(11, 14.5);
    cr.moveTo(16, 7.5);
    cr.lineTo(16, 14);
    cr.moveTo(13.5, 11);
    cr.lineTo(16, 14);
    cr.lineTo(18.5, 11);
    cr.stroke();
}

fn drawProgram(area: *gtk.DrawingArea, cr: *cairo.Context, _: c_int, _: c_int, data: ?*anyopaque) callconv(.c) void {
    const icon = programs.iconFor(null, names[@intFromPtr(data)]);
    var rgba: gdk.RGBA = undefined;
    area.as(gtk.Widget).getColor(&rgba);
    const ink = Rgb.fromRgba(&rgba);
    const brand = Rgb.of(programs.tileColor(icon, ink.luma() > 0.5, ink.pack()));
    programs.drawGlyph(cr, icon, 0, 0, 40, brand.mix(ink, 0.18).pack());
}

fn installCss(display: *gdk.Display) void {
    const obj = display.as(gobject.Object);
    if (obj.getData("renux-picker-css") != null) return;
    const css = gtk.CssProvider.new();
    defer css.as(gobject.Object).unref();
    css.loadFromString(
        \\.renux-block-picker { color: @view_fg_color; }
        \\.renux-block-picker grid { padding: 10px; }
        \\.renux-block-picker .guide { font-size: 0.92em; color: @renux_secondary; }
        \\.renux-block-picker button { padding: 5px; border-radius: 14px; font-weight: 600; font-size: 1.1em; color: @view_fg_color;
        \\  background: alpha(@view_fg_color, 0.06); border: 1px solid @renux_stroke_subtle; box-shadow: none; transition: background-color 120ms ease-out; }
        \\.renux-block-picker .terminal drawingarea { color: @accent_bg_color; }
        \\.renux-block-picker button.minor { border-radius: 11px; padding: 5px 3px; min-height: 36px; font-weight: 400; font-size: 0.95em; background-color: alpha(@view_fg_color, 0.03); color: @renux_secondary; }
        \\.renux-block-picker button:hover { background-color: alpha(@view_fg_color, 0.1); border-color: @renux_stroke; color: @view_fg_color; }
        \\.renux-block-picker:focus button.terminal, .renux-block-picker button:focus { border-color: @accent_bg_color; box-shadow: inset 0 0 0 1px @accent_bg_color; outline: none; background-color: alpha(@accent_bg_color, 0.12); color: @view_fg_color; }
        \\.renux-block-picker button:active { background-color: alpha(@accent_bg_color, 0.22); }
        \\.renux-block-picker.arriving button.minor { animation: renux-block-rise 190ms cubic-bezier(0.2, 0.75, 0.25, 1) backwards; }
        \\.renux-block-picker.arriving button.minor:nth-child(6) { animation-delay: 40ms; }
        \\.renux-block-picker.arriving button.minor:nth-child(7) { animation-delay: 80ms; }
        \\.renux-block-picker.arriving button.minor:nth-child(8) { animation-delay: 120ms; }
        \\@keyframes renux-block-rise { from { opacity: 0.15; transform: translateY(15px); } to { opacity: 1; transform: none; } }
    );
    gtk.StyleContext.addProviderForDisplay(display, css.as(gtk.StyleProvider), gtk.STYLE_PROVIDER_PRIORITY_APPLICATION);
    obj.setData("renux-picker-css", css);
}
