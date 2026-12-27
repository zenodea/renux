//! A new split or window, before it has a block. Keep button focus as the selection so Tab,
//! arrow keys and the viewport's scroll-to-focus all agree about which tile Enter opens.
const std = @import("std");
const gtk = @import("gtk");
const adw = @import("adw");
const gdk = @import("gdk");
const gobject = @import("gobject");
const cairo = @import("cairo");
const settings = @import("../settings/settings.zig");
const icons = @import("../icons/icons.zig");
const programs = @import("../icons/programs.zig");
const Rgb = @import("../theme/theme.zig").Rgb;

const Server = @import("../rex/server.zig").Server;
const catalog = @import("../blocks/catalog.zig");
const native = @import("native_blocks.zig");
const Kind = catalog.Kind;
const Choose = *const fn (*anyopaque, ?Kind) void;

// Snapshot the visible order on open. Both window and split pickers return
// the same block kind, even if preferences change while the picker has focus.
const Choices = struct {
    kinds: [catalog.picker.len]Kind = undefined,
    len: usize = 0,

    fn filtered(show: std.EnumSet(Kind)) Choices {
        var choices: Choices = .{};
        for (catalog.picker) |kind| {
            if (!show.contains(kind)) continue;
            choices.kinds[choices.len] = kind;
            choices.len += 1;
        }
        // Without Browser (e.g. on remote hosts), promote the next tile
        // instead of putting Yazi back alongside rip in the main grid.
        if (choices.len > 4 and show.contains(.rip)) {
            if (std.mem.indexOfScalar(Kind, choices.kinds[0..4], .yazi)) |i| {
                std.mem.rotate(Kind, choices.kinds[i..5], 1);
            }
        }
        return choices;
    }

    /// What the person wants to see and the host can make.
    fn current(server: *const Server) Choices {
        var show: std.EnumSet(Kind) = .empty;
        inline for (catalog.picker) |kind| {
            if (@field(settings.current, kind.pickerSetting()) and server.canCreate(kind)) show.insert(kind);
        }
        return filtered(show);
    }
};

pub fn enabled(server: *const Server) bool {
    return Choices.current(server).len != 0;
}

fn gridHeight(len: usize) c_int {
    return switch (len) {
        0...2 => 170,
        3, 4 => 330,
        5, 6 => 410,
        else => 480,
    };
}

pub fn windowHeight(server: *const Server) c_int {
    return gridHeight(Choices.current(server).len) + 48;
}

const Picker = struct {
    ctx: *anyopaque,
    choose: Choose,
    choices: Choices,
    server: *Server,
    root: *gtk.Widget,
    buttons: [catalog.picker.len]*gtk.Widget = undefined,

    fn free(data: ?*anyopaque) callconv(.c) void {
        const p: *Picker = @ptrCast(@alignCast(data.?));
        std.heap.c_allocator.destroy(p);
    }

    fn clicked(button: *gtk.Button, p: *Picker) callconv(.c) void {
        for (p.buttons[0..p.choices.len], 0..) |w, at| {
            if (button.as(gtk.Widget) == w) return p.activate(p.choices.kinds[at]);
        }
    }

    fn activate(p: *Picker, kind: Kind) void {
        if (!p.server.isLive()) return;
        if (!native.prepare(p.root, p.server, kind, ready)) p.choose(p.ctx, kind);
    }

    fn ready(root: *gtk.Widget, kind: Kind) void {
        const p = from(root) orelse return;
        p.choose(p.ctx, kind);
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
    const len = p.choices.len;
    if (len == 0 and keyval != gdk.KEY_Escape) return false;
    const at = for (p.buttons[0..len], 0..) |w, i| {
        if (w.isFocus() != 0) break i;
    } else 0;
    switch (keyval) {
        gdk.KEY_Escape => p.choose(p.ctx, null),
        gdk.KEY_Return, gdk.KEY_KP_Enter, gdk.KEY_space => if (p.buttons[at].getSensitive() != 0) p.activate(p.choices.kinds[at]),
        else => {
            // A disabled Browser must not trap vertical navigation above or below it.
            var pos = at;
            while (step(pos, len, keyval)) |next| {
                if (next == pos or p.buttons[next].grabFocus() != 0) return true;
                pos = next;
            }
            return false;
        },
    }
    return true;
}

fn step(at: usize, len: usize, keyval: c_uint) ?usize {
    return switch (keyval) {
        'h', gdk.KEY_Left, gdk.KEY_KP_Left => at & ~@as(usize, 1),
        'l', gdk.KEY_Right, gdk.KEY_KP_Right => @min(at | 1, len - 1),
        'k', gdk.KEY_Up, gdk.KEY_KP_Up => if (at >= 2) at - 2 else at,
        // The final unpaired tile spans both columns. Reach it from either side.
        'j', gdk.KEY_Down, gdk.KEY_KP_Down => if (at / 2 < (len - 1) / 2) @min(at + 2, len - 1) else at,
        else => null,
    };
}

test "picker navigation stays in its column and stops at the edges" {
    const expect = std.testing.expectEqual;
    try expect(@as(?usize, 0), step(0, 8, 'h'));
    try expect(@as(?usize, 1), step(0, 8, 'l'));
    try expect(@as(?usize, 3), step(1, 8, 'j'));
    try expect(@as(?usize, 5), step(3, 8, gdk.KEY_Down));
    try expect(@as(?usize, 7), step(5, 8, 'j'));
    try expect(@as(?usize, 7), step(7, 8, gdk.KEY_Down));
    try expect(@as(?usize, 6), step(7, 8, gdk.KEY_Left));
    try expect(@as(?usize, 6), step(6, 8, 'j'));
    try expect(@as(?usize, 4), step(6, 8, gdk.KEY_Up));
    try expect(@as(?usize, 6), step(4, 8, gdk.KEY_KP_Down));
    try expect(@as(?usize, 7), step(6, 8, 'l'));
    try expect(@as(?usize, 5), step(7, 8, 'k'));
    try expect(@as(?usize, 2), step(4, 8, 'k'));
    try expect(@as(?usize, 6), step(4, 7, 'j'));
    try expect(@as(?usize, 6), step(5, 7, gdk.KEY_Down));
    try expect(@as(?usize, 4), step(6, 7, 'k'));
}

test "rip is the second main tile, Yazi leads More blocks, and Markdown is preview-only" {
    const choices = Choices.filtered(.full);
    try std.testing.expectEqualSlices(Kind, &.{ .terminal, .rip, .nvim, .web }, choices.kinds[0..4]);
    try std.testing.expectEqualSlices(Kind, &.{ .yazi, .files, .viewer, .lazygit, .system }, choices.kinds[4..choices.len]);
    var remote: std.EnumSet(Kind) = .full;
    remote.remove(.web);
    const fewer = Choices.filtered(remote);
    try std.testing.expectEqualSlices(Kind, &.{ .terminal, .rip, .nvim, .files, .yazi }, fewer.kinds[0..5]);
}

test "filtered picker keeps the table's order and navigates an unpaired last tile" {
    const choices = Choices.filtered(.initMany(&.{ .web, .yazi, .files, .markdown }));
    try std.testing.expectEqualSlices(Kind, &.{ .web, .yazi, .files }, choices.kinds[0..choices.len]);
    const expect = std.testing.expectEqual;
    try expect(@as(?usize, 2), step(0, choices.len, 'j'));
    try expect(@as(?usize, 2), step(1, choices.len, gdk.KEY_Down));
    try expect(@as(?usize, 2), step(2, choices.len, gdk.KEY_Right));
    try expect(@as(?usize, 0), step(2, choices.len, 'k'));
    try expect(@as(?usize, null), step(2, choices.len, gdk.KEY_Tab));
    for ("hjkl") |keyval| try expect(@as(?usize, 0), step(0, 1, keyval));
    try expect(0, Choices.filtered(.empty).len);
}

/// The caller owns `ctx` and may remove the picker inside `choose`. Escape passes null.
pub fn create(ctx: *anyopaque, choose: Choose, server: *Server) *gtk.Widget {
    const bin = adw.BreakpointBin.new();
    const root = bin.as(gtk.Widget);
    installCss(root.getDisplay());
    root.addCssClass("pane-card");
    root.addCssClass("focused");
    root.addCssClass("renux-block-picker");
    root.setFocusable(1);
    root.setSizeRequest(1, 1);
    const p = std.heap.c_allocator.create(Picker) catch @panic("OOM");
    p.* = .{ .ctx = ctx, .choose = choose, .choices = Choices.current(server), .root = root, .server = server };
    server.recheckCreators();
    const len = p.choices.len;
    root.as(gobject.Object).setDataFull("renux-picker", p, &Picker.free);

    // In shallow, wide splits put each icon beside its label rather than scrolling.
    const compact = adw.Breakpoint.new(adw.BreakpointCondition.parse("max-height: 390sp or max-width: 290sp"));
    // File Browser needs more room when promoted to a large tile.
    const large_browser = std.mem.indexOfScalar(Kind, p.choices.kinds[0..@min(len, 4)], .files) != null;
    const shallow = adw.Breakpoint.new(adw.BreakpointCondition.parse(if (large_browser)
        "max-height: 320sp and min-width: 380sp"
    else
        "max-height: 320sp and min-width: 320sp"));
    const grid = gtk.Grid.new();
    grid.setColumnHomogeneous(1);
    grid.setColumnSpacing(10);
    grid.setRowSpacing(10);
    // The first four visible choices fill the primary rows, regardless of block type.
    for (p.choices.kinds[0..len], 0..) |kind, at| {
        const primary = at < 4;
        const button = gtk.Button.new();
        const w = button.as(gtk.Widget);
        p.buttons[at] = w;
        const disabled = kind == .web and !native.haveChromium();
        if (disabled) w.setSensitive(0) else w.setCursorFromName("pointer");
        if (kind == .terminal) w.addCssClass("terminal");
        if (primary) w.setVexpand(1) else w.addCssClass("minor");
        const content = gtk.Box.new(.vertical, if (primary) 8 else 4);
        content.as(gtk.Widget).setValign(.center);
        content.as(gtk.Widget).setHalign(.center);
        shallow.addSetters(content.as(gobject.Object), "orientation", @backingInt(gtk.Orientation.horizontal), @as(?*anyopaque, null));
        content.append(iconFor(kind, if (primary) 40 else 22));
        const label = gtk.Label.new(kind.label().ptr);
        label.setEllipsize(.end);
        content.append(label.as(gtk.Widget));
        const hint = if (disabled) "Chromium not installed" else native.hint(server, kind);
        if (hint) |text| {
            const note = gtk.Label.new(text.ptr);
            note.setEllipsize(.end);
            note.as(gtk.Widget).addCssClass("caption");
            if (!disabled) note.as(gtk.Widget).addCssClass("dim-label");
            content.append(note.as(gtk.Widget));
            w.setTooltipText(text.ptr);
        }
        button.setChild(content.as(gtk.Widget));
        _ = gtk.Button.signals.clicked.connect(button, *Picker, &Picker.clicked, p, .{});
        const row = if (primary) at / 2 else at / 2 + 1; // Skip the divider.
        const unpaired = at % 2 == 0 and at + 1 == len;
        grid.attach(w, @intCast(at % 2), @intCast(row), if (unpaired) 2 else 1, 1);
    }
    if (len > 4) {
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
        for ([_]*adw.Breakpoint{ compact, shallow }) |bp| {
            bp.addSetters(divider.as(gobject.Object), "visible", @as(c_int, 0), @as(?*anyopaque, null));
        }
    }

    // Keep short lists centered. On a small split hide the divider before
    // resorting to scrolling, and never let the picker push the other split out of place.
    const height = adw.Clamp.new();
    height.as(gtk.Orientable).setOrientation(.vertical);
    height.setMaximumSize(gridHeight(len));
    height.setChild(grid.as(gtk.Widget));
    const width = adw.Clamp.new();
    width.setMaximumSize(if (len == 1) 240 else 472);
    width.setChild(height.as(gtk.Widget));
    const scroll = gtk.ScrolledWindow.new();
    scroll.setChild(width.as(gtk.Widget));
    bin.setChild(scroll.as(gtk.Widget));
    for ([_]*adw.Breakpoint{ compact, shallow }) |bp| {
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

/// Select the first available block, even before the first allocation.
pub fn focus(root: *gtk.Widget) void {
    const p = Picker.from(root) orelse return;
    for (p.buttons[0..p.choices.len]) |button| if (button.grabFocus() != 0) return;
    _ = root.grabFocus();
}

fn mapped(root: *gtk.Widget, _: ?*anyopaque) callconv(.c) void {
    if (adw.getEnableAnimations(root) != 0) root.addCssClass("arriving");
}

pub fn iconFor(kind: Kind, size: c_int) *gtk.Widget {
    const icon = kind.info().icon;
    switch (icon) {
        .terminal => return icons.image(.terminal, size),
        .folder => {
            const folder = gtk.Image.newFromIconName("folder-open-symbolic");
            folder.setPixelSize(size);
            return folder.as(gtk.Widget);
        },
        .eye => return icons.image(.eye, size),
        .monitor => return icons.image(.host_desktop, size),
        .program => {
            const area = gtk.DrawingArea.new();
            area.setContentWidth(size);
            area.setContentHeight(size);
            area.setDrawFunc(&drawProgram, @constCast(kind.info()), null);
            area.as(gtk.Widget).setHalign(.center);
            return area.as(gtk.Widget);
        },
    }
}

fn drawProgram(area: *gtk.DrawingArea, cr: *cairo.Context, _: c_int, _: c_int, data: ?*anyopaque) callconv(.c) void {
    const block: *const catalog.Block = @ptrCast(@alignCast(data.?));
    const icon = programs.iconFor(null, block.name);
    var rgba: gdk.RGBA = undefined;
    area.as(gtk.Widget).getColor(&rgba);
    const ink = Rgb.fromRgba(&rgba);
    const brand = if (area.as(gtk.Widget).isSensitive() != 0) Rgb.of(programs.tileColor(icon, ink.luma() > 0.5, ink.pack())) else ink;
    programs.drawGlyph(cr, icon, 0, 0, @floatFromInt(area.getContentWidth()), brand.mix(ink, 0.18).pack());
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
        \\.renux-block-picker button:disabled { opacity: 0.82; color: @view_fg_color; }
        \\.renux-block-picker button:hover:not(:disabled) { background-color: alpha(@view_fg_color, 0.1); border-color: @renux_stroke; color: @view_fg_color; }
        \\.renux-block-picker:focus button:first-child:not(:disabled), .renux-block-picker button:focus { border-color: @accent_bg_color; box-shadow: inset 0 0 0 1px @accent_bg_color; outline: none; background-color: alpha(@accent_bg_color, 0.12); color: @view_fg_color; }
        \\.renux-block-picker button:active { background-color: alpha(@accent_bg_color, 0.22); }
        \\.renux-block-picker.arriving button.minor { animation: renux-block-rise 190ms cubic-bezier(0.2, 0.75, 0.25, 1) backwards; }
        \\.renux-block-picker.arriving button.minor:nth-child(6) { animation-delay: 40ms; }
        \\.renux-block-picker.arriving button.minor:nth-child(7) { animation-delay: 80ms; }
        \\.renux-block-picker.arriving button.minor:nth-child(8) { animation-delay: 120ms; }
        \\.renux-block-picker.arriving button.minor:nth-child(9) { animation-delay: 160ms; }
        \\@keyframes renux-block-rise { from { opacity: 0.15; transform: translateY(15px); } to { opacity: 1; transform: none; } }
    );
    gtk.StyleContext.addProviderForDisplay(display, css.as(gtk.StyleProvider), gtk.STYLE_PROVIDER_PRIORITY_APPLICATION);
    obj.setData("renux-picker-css", css);
}
