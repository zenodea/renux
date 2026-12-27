//! The welcome picture of an empty conversation: a small gravestone
//! made of letters, and a glow of letters that spreads out from it in slow waves.
const std = @import("std");
const glib = @import("glib");
const gobject = @import("gobject");
const gtk = @import("gtk");
const gdk = @import("gdk");
const adw = @import("adw");
const cairo = @import("cairo");
const pango = @import("pango");
const pangocairo = @import("pangocairo");
const draw = @import("../../util/draw.zig");
const programs = @import("../../icons/programs.zig");
const fold = @import("fold.zig");
const Widget = gtk.Widget;

/// Outlines are drawn as they stand here. The rest is filled in anew for each
/// picture: o stone, m moss, # carved, F the flower on its stem S. The last row
/// is the ground.
const stone = [_]*const [26:0]u8{
    "       _.-======-._       ",
    "    .-'oooooooooooo'-.    ",
    "   /oooooooooooooooooo\\   ",
    "  |ooooooooo##ooooooooo|  ",
    "  |ooooooo######ooooooo|  ",
    "  |ooooooooo##ooooooooo|  ",
    "  |ooooooooo##ooooooooo|  ",
    "  |oooooooooooooooooooo|  ",
    "  |ooo###ooo##oo###oooo|  ",
    "  |ooo#oo#oo##oo#oo#ooo|  ",
    "  |ooo###ooo##oo###oooo|  ",
    "  |ooo#o#ooo##oo#oooooo|  ",
    "  |ooo#oo#oo##oo#oooooo|  ",
    "  |mooooooooooooooooooo|F ",
    " _|mmoooooooooooooooooo|S ",
    "|______________________|S ",
    "\"w,v|\",.w'v\",|w.v\"',w\"v|,'",
};
const columns = stone[0].len;

const letters = " .:-=+*#%@/\\|_'\",vw";
const levels = 9;
/// About as fast as the letters change anyway.
const step_ms = 60;

/// What a letter is drawn with. The glow comes first, one ink a level.
const edge = levels + 1;
const body = edge + 1; // and two brighter ones
const carved = body + 3;
const grass = carved + 1; // and a lighter one
const petal = grass + 2;
const inks = petal + 1;

const Cell = struct { letter: u8 = 0, ink: u8 = 0 };
const most_columns = 160;
const most_rows = 40;

const State = struct {
    timer: c_uint = 0,
    /// Moves only while the picture is on screen, so it goes on where it was.
    time: f64 = 2.4,
    last: i64 = 0,
    /// How far each letter is from the stone, for the size it was last drawn at.
    size: [4]f64 = @splat(0),
    away: [most_columns * most_rows]f32 = undefined,
};

/// A picture that floats at the bottom of `stage` while it is revealed.
pub fn new(stage: *gtk.Overlay) *gtk.Revealer {
    const area = gtk.DrawingArea.new();
    const w = area.as(Widget);
    const state = std.heap.c_allocator.create(State) catch @panic("OOM");
    state.* = .{};
    w.as(gobject.Object).setDataFull("rip-grave", state, &free);
    w.as(gtk.Accessible).updateProperty(.label, "rip", @as(c_int, -1));
    area.setDrawFunc(&paint, state, null);
    _ = Widget.signals.map.connect(w, *State, &shown, state, .{});
    _ = Widget.signals.unmap.connect(w, *State, &hidden, state, .{});
    _ = Widget.signals.state_flags_changed.connect(w, *State, &focused, state, .{});
    const reveal = fold.new(w, .crossfade);
    reveal.setRevealChild(1);
    reveal.as(Widget).setCanTarget(0);
    _ = gtk.Overlay.signals.get_child_position.connect(stage, *Widget, &place, reveal.as(Widget), .{});
    stage.addOverlay(reveal.as(Widget));
    return reveal;
}

fn free(data: ?*anyopaque) callconv(.c) void {
    const state: *State = @ptrCast(@alignCast(data.?));
    if (state.timer != 0) _ = glib.Source.remove(state.timer);
    std.heap.c_allocator.destroy(state);
}

fn place(stage: *gtk.Overlay, child: *Widget, rect: *gdk.Rectangle, own: *Widget) callconv(.c) c_int {
    if (child != own) return 0;
    const all = stage.as(Widget).getWidth();
    const height = @min(stage.as(Widget).getHeight(), 300);
    const width = @min(all, 760);
    rect.* = .{ .f_x = @divTrunc(all - width, 2), .f_y = stage.as(Widget).getHeight() - height, .f_width = width, .f_height = height };
    return 1;
}

fn shown(w: *Widget, state: *State) callconv(.c) void {
    // Nobody watches a window in the background. It keeps its last picture.
    if (state.timer != 0 or w.getMapped() == 0 or adw.getEnableAnimations(w) == 0 or w.getStateFlags().backdrop) return;
    state.last = glib.getMonotonicTime();
    state.timer = glib.timeoutAdd(step_ms, &step, w);
}

fn hidden(_: *Widget, state: *State) callconv(.c) void {
    if (state.timer != 0) _ = glib.Source.remove(state.timer);
    state.timer = 0;
}

fn focused(w: *Widget, _: gtk.StateFlags, state: *State) callconv(.c) void {
    if (w.getStateFlags().backdrop) hidden(w, state) else shown(w, state);
}

fn step(data: ?*anyopaque) callconv(.c) c_int {
    const w: *Widget = @ptrCast(@alignCast(data.?));
    const state: *State = @ptrCast(@alignCast(w.as(gobject.Object).getData("rip-grave").?));
    const now = glib.getMonotonicTime();
    state.time += @as(f64, @floatFromInt(now - state.last)) / 1e6;
    state.last = now;
    w.queueDraw();
    if (adw.getEnableAnimations(w) != 0) return 1;
    state.timer = 0;
    return 0;
}

const speed = 1.5;

/// The stone and the rings of letters around it, all on one grid. The font is
/// asked for its few letters once a picture and they are placed one by one, which
/// is far cheaper than laying out thousands of them as text.
fn paint(area: *gtk.DrawingArea, cr: *cairo.Context, width: c_int, height: c_int, data: ?*anyopaque) callconv(.c) void {
    const state: *State = @ptrCast(@alignCast(data.?));
    const w: f64 = @floatFromInt(width);
    const h: f64 = @as(f64, @floatFromInt(height)) - 18;
    const size: f64 = if (h >= 200) 11 else if (h >= 160) 9 else if (h >= 124) 7 else return;

    // Kept apart, or a coding font joins some of them into one sign.
    const spaced = comptime blk: {
        var all: [letters.len * 2:0]u8 = @splat(' ');
        for (letters, 0..) |one, i| all[i * 2] = one;
        break :blk all;
    };
    const layout = area.as(Widget).createPangoLayout(&spaced);
    defer layout.as(gobject.Object).unref();
    const about = area.as(Widget).getPangoContext().getFontDescription().?.copy().?;
    defer about.free();
    about.setAbsoluteSize(size * pango.SCALE);
    layout.setFontDescription(about);
    const line = layout.getLineReadonly(0) orelse return;
    const run: *pango.LayoutRun = @ptrCast(@alignCast((line.f_runs orelse return).f_data orelse return));
    const font = run.f_item.?.f_analysis.f_font orelse return;
    const known = run.f_glyphs.?;
    if (known.f_num_glyphs != spaced.len) return;

    var across: c_int = 0;
    var down: c_int = 0;
    layout.getSize(&across, &down);
    const cw = @as(f64, @floatFromInt(across)) / pango.SCALE / spaced.len;
    // Rows closer together than text, so that the rings look round, not striped.
    const ch = @round(@as(f64, @floatFromInt(down)) / pango.SCALE * 0.82);
    if (cw < 1 or ch < 1) return;
    // As many columns on one side of the stone as on the other.
    const beside: usize = @min((most_columns - columns) / 2, @as(usize, @intFromFloat(@max(0, (w / cw - columns) / 2))));
    const cols = columns + beside * 2;
    const rows: usize = @min(most_rows, @as(usize, @intFromFloat(h / ch)));
    if (rows < stone.len or w < cw * columns) return;
    const above = rows - stone.len;
    if (!std.meta.eql(state.size, .{ cw, ch, @floatFromInt(cols), @floatFromInt(rows) })) {
        state.size = .{ cw, ch, @floatFromInt(cols), @floatFromInt(rows) };
        for (0..rows) |y| for (0..cols) |x| {
            state.away[y * cols + x] = @floatCast(distance(x, y, beside, above, cw, ch));
        };
    }

    var cells: [most_columns * most_rows]Cell = undefined;
    for (0..rows) |y| for (0..cols) |x| {
        const cell = &cells[y * cols + x];
        const grain = @as(f64, @floatFromInt((x *% 73 ^ y *% 151 ^ (x *% y) *% 37) % 17)) / 17 - 0.5;
        const on = if (y >= above and x >= beside and x < beside + columns) stone[y - above][x - beside] else ' ';
        if (on != ' ') {
            cell.* = part(on, x - beside, y - above, state.time, grain);
            continue;
        }
        cell.* = .{};
        const away: f64 = state.away[y * cols + x];
        // A little air, so that the outline of the stone stays clear.
        if (away < cw * 1.3) continue;
        const dx = (@as(f64, @floatFromInt(x)) + 0.5 - @as(f64, @floatFromInt(cols)) / 2) * cw;
        const up = @as(f64, @floatFromInt(rows - y)) - 0.5;
        const middle: f64 = comptime @as(f64, stone.len) * 0.5;
        const fade = 1 - std.math.hypot(dx / (w / 2), (up - middle) * ch / (h - middle * ch));
        if (fade <= 0) continue;
        const wave = 0.5 + 0.5 * @sin(away * 0.06 - state.time * speed + 0.35 * @sin(dx * 0.021 + state.time * 0.5));
        const near = @min(1, away / (cw * 5));
        // Settles towards the ground instead of ending in a line.
        const v = (wave * wave * fade * 1.3 * near + grain * 0.10) * @min(1, up / 5) - 0.05;
        if (v > 0.04) {
            const level: u8 = @intCast(@min(levels, @as(usize, @intFromFloat(v * (levels + 1))) + 1));
            cell.* = .{ .letter = level, .ink = level };
        }
    };

    var color: gdk.RGBA = undefined;
    area.as(Widget).getColor(&color);
    const dark = draw.luma(draw.rgb(color)) > 0.5;
    const glow = draw.channels(programs.tileColor(programs.iconFor(null, "rip"), dark, draw.rgb(color)));
    const plain = draw.channels(draw.rgb(color));
    // The carving takes the light of each wave as it leaves.
    const lit = 0.5 + 0.5 * @sin(-state.time * speed);
    const left = (w - @as(f64, @floatFromInt(cols)) * cw) / 2;
    const top = h - @as(f64, @floatFromInt(rows)) * ch + @as(f64, @floatFromInt(layout.getBaseline())) / pango.SCALE;
    var placed: [cells.len]pango.GlyphInfo = undefined;
    for (1..inks) |ink| {
        var n: usize = 0;
        for (cells[0 .. rows * cols], 0..) |cell, i| if (cell.ink == ink) {
            placed[n] = known.f_glyphs.?[cell.letter * 2];
            placed[n].f_geometry = .{
                .f_width = 0,
                .f_x_offset = @intFromFloat(@as(f64, @floatFromInt(i % cols)) * cw * pango.SCALE),
                .f_y_offset = @intFromFloat(@as(f64, @floatFromInt(i / cols)) * ch * pango.SCALE),
            };
            n += 1;
        };
        if (n == 0) continue;
        const c, const alpha: f64 = switch (ink) {
            0...levels => .{ glow, (if (dark) @as(f64, 0.14) else 0.22) + 0.76 * @as(f64, @floatFromInt(ink)) / levels },
            edge => .{ plain, 0.78 },
            body...body + 2 => .{ plain, 0.30 + 0.16 * @as(f64, @floatFromInt(ink - body)) },
            carved => .{ glow, 0.72 + 0.28 * lit },
            grass => .{ draw.channels(0x4f8a45), 0.9 },
            grass + 1 => .{ draw.channels(if (dark) 0x7fb56a else 0x5d9a4c), 1 },
            else => .{ draw.channels(0xe8637a), 1 },
        };
        cr.setSourceRgba(c[0], c[1], c[2], alpha);
        cr.moveTo(left, top);
        var string: pango.GlyphString = .{ .f_num_glyphs = @intCast(n), .f_glyphs = &placed, .f_log_clusters = null, .f_space = 0 };
        pangocairo.showGlyphString(cr, font, &string);
    }
}

/// From the middle of a letter to the nearest one of the stone.
fn distance(x: usize, y: usize, beside: usize, above: usize, cw: f64, ch: f64) f64 {
    var best: f64 = std.math.inf(f64);
    for (stone[0 .. stone.len - 1], above..) |row, at| {
        // The flower stands beside it.
        const text = std.mem.trimEnd(u8, row, " FS");
        const first: f64 = @floatFromInt(beside + text.len - std.mem.trimStart(u8, text, " ").len);
        const last: f64 = @floatFromInt(beside + text.len - 1);
        const from: f64 = @floatFromInt(x);
        const dx = @max(0, first - from, from - last) * cw;
        const dy = (@as(f64, @floatFromInt(y)) - @as(f64, @floatFromInt(at))) * ch;
        best = @min(best, std.math.hypot(dx, dy));
    }
    return best;
}

fn part(on: u8, x: usize, y: usize, time: f64, grain: f64) Cell {
    if (y == stone.len - 1) return .{ .letter = letter(on), .ink = if (grain > 0) grass + 1 else grass };
    const across: f64 = @floatFromInt(x);
    const down: f64 = @floatFromInt(y);
    switch (on) {
        'F' => return .{ .letter = letter('@'), .ink = petal },
        'S' => return .{ .letter = letter('|'), .ink = grass },
        'm' => return .{ .letter = letter(if (grain > 0) ':' else '"'), .ink = grass },
        '#' => {
            const v = 0.5 + 0.5 * @sin(-time * speed + down * 0.25);
            return .{ .letter = letter(if (v > 0.66) '@' else if (v > 0.33) '%' else '#'), .ink = carved };
        },
        'o' => {
            // Light from the upper left, and a faint gleam that wanders over it.
            const gleam = @max(0, @sin((across + down * 1.6) * 0.16 - time * 0.7));
            const v = 0.62 - across * 0.016 - down * 0.022 + grain * 0.22 + gleam * gleam * 0.24;
            const level: u8 = if (v > 0.62) 2 else if (v > 0.38) 1 else 0;
            return .{ .letter = 1 + level, .ink = body + level };
        },
        else => return .{ .letter = letter(on), .ink = edge },
    }
}

fn letter(of: u8) u8 {
    return @intCast(std.mem.findScalar(u8, letters, of) orelse 0);
}

test "every letter of the stone can be drawn" {
    for (stone, 0..) |row, y| for (row, 0..) |on, x| {
        if (on == ' ') continue;
        const cell = part(on, x, y, 1, 0);
        try std.testing.expect(cell.letter != 0 and cell.ink != 0 and cell.ink < inks);
    };
}
