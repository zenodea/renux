//! Zoom belongs to the document root, which survives Markdown reloads. Scale
//! only the content clamp: its descendants use em sizes, and the path bar,
//! review controls and underlying terminal are outside it.
const std = @import("std");
const gtk = @import("gtk");
const gdk = @import("gdk");
const gobject = @import("gobject");
const keys = @import("../../terminal/keys.zig");

const levels = blk: {
    const percentages = [_][]const u8{ "80", "90", "100", "110", "120", "130", "140", "150", "160", "170", "180", "190", "200" };
    var names: [percentages.len][:0]const u8 = undefined;
    var css: [:0]const u8 = "";
    for (percentages, 0..) |pct, i| {
        names[i] = "md-zoom-" ++ pct;
        css = css ++ ".renux-document." ++ names[i] ++ " .md-content { font-size: " ++ pct ++ "%; }\n";
    }
    break :blk .{ .names = names, .css = css };
};
const normal = 2; // 100%, represented by no zoom class.

fn installCss(display: *gdk.Display) void {
    const obj = display.as(gobject.Object);
    if (obj.getData("renux-md-zoom-css") != null) return;
    const css = gtk.CssProvider.new();
    defer css.as(gobject.Object).unref();
    css.loadFromString(levels.css);
    gtk.StyleContext.addProviderForDisplay(display, css.as(gtk.StyleProvider), gtk.STYLE_PROVIDER_PRIORITY_APPLICATION);
    obj.setData("renux-md-zoom-css", css);
}

fn level(root: *gtk.Widget) usize {
    for (levels.names, 0..) |name, i| {
        if (root.hasCssClass(name) != 0) return i;
    }
    return normal;
}

pub fn percent(child: *gtk.Widget) c_int {
    var parent = child.getParent();
    while (parent) |w| : (parent = w.getParent()) {
        if (w.hasCssClass("renux-document") != 0) return @intCast(80 + level(w) * 10);
    }
    return 100;
}

fn resizeMath(w: *gtk.Widget) void {
    if (w.hasCssClass("md-math") != 0) return w.queueResize();
    var child = w.getFirstChild();
    while (child) |c| : (child = c.getNextSibling()) resizeMath(c);
}

pub fn key(root: *gtk.Widget, k: c_uint, mods: u4) bool {
    if (mods & ~@as(u4, keys.shift) != keys.ctrl) return false;
    const action: enum { increase, decrease, reset } = switch (k) {
        '+', '=', gdk.KEY_KP_Add => .increase,
        '-', gdk.KEY_KP_Subtract => .decrease,
        '0', gdk.KEY_KP_0 => .reset,
        else => return false,
    };
    const old = level(root);
    const next = switch (action) {
        .increase => @min(old + 1, levels.names.len - 1),
        .decrease => old -| 1,
        .reset => normal,
    };
    // Even at a limit, don't let the terminal handle the key.
    if (old == next) return true;
    if (old != normal) root.removeCssClass(levels.names[old]);
    if (next != normal) {
        installCss(root.getDisplay());
        root.addCssClass(levels.names[next]);
    }
    resizeMath(root);
    return true;
}

test "Markdown zoom consumes keys at the limits and resets to the theme" {
    if (std.c.getenv("RENUX_MARKDOWN_TEST") == null) return error.SkipZigTest;
    @import("adw").init();
    const window = gtk.Window.new();
    defer window.destroy();
    const root = gtk.Box.new(.vertical, 0).as(gtk.Widget);
    root.addCssClass("renux-document");
    window.setChild(root);
    const expect = std.testing.expect;
    try expect(!key(root, '=', 0));
    try expect(!key(root, '-', keys.ctrl | keys.alt));
    try expect(!key(root, 'x', keys.ctrl));
    try expect(key(root, '+', keys.ctrl | keys.shift));
    try expect(root.hasCssClass("md-zoom-110") != 0);
    for (0..20) |_| try expect(key(root, gdk.KEY_KP_Add, keys.ctrl));
    try expect(root.hasCssClass("md-zoom-200") != 0);
    try expect(key(root, '0', keys.ctrl));
    for (0..4) |_| try expect(key(root, gdk.KEY_KP_Subtract, keys.ctrl));
    try expect(root.hasCssClass("md-zoom-80") != 0);
    try expect(key(root, gdk.KEY_KP_0, keys.ctrl));
    for (levels.names) |name| try expect(root.hasCssClass(name) == 0);
}
