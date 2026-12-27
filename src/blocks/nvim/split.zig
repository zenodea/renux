//! One moving divider for a tiled Nvim layout change. Use the same pixel
//! coordinates for painting, the cursor and pointer input. Never scale glyphs.
const std = @import("std");
const cairo = @import("cairo");
const grid = @import("grid.zig");

const Point = [2]f64;
pub const Tile = struct { id: u32, lo: Point, hi: Point };

pub const Layout = struct {
    tiles: [grid.max_grids]Tile = undefined,
    len: usize = 0,
    composed: bool = false,
    cols: u32 = 0,
    rows: u32 = 0,
    row_height: f64 = 1,

    pub fn read(model: *grid.Model, windows: []const std.json.Value, cell: Point, top: u32) Layout {
        const root = model.grid(1) orelse return .{};
        var layout: Layout = .{ .cols = root.cols, .rows = root.rows, .row_height = cell[1], .composed = windows.len != 0 };
        if (windows.len > grid.max_grids) return .{};
        if (layout.composed) {
            for (windows) |item| {
                const args = grid.array(item) catch return .{};
                var w: [5]u32 = undefined;
                for (&w, 0..) |*v, i| v.* = grid.number(u32, args, i) catch return .{};
                if (w[0] == 0 or w[3] == 0 or w[4] == 0 or w[3] > root.cols -| w[1] or w[4] > root.rows -| w[2]) return .{};
                layout.add(w[0], w[1], w[2] + top, w[3], w[4], cell);
            }
        } else for (model.grids.items) |g| {
            if (!g.visible or g.id == 1 or g.floating or g.zindex != 0 or g.col < 0 or g.row < 0) continue;
            layout.add(g.id, @intCast(g.col), @as(u32, @intCast(g.row)) + top, g.cols, g.rows, cell);
        }
        return layout;
    }

    fn add(l: *Layout, id: u32, x: u32, y: u32, w: u32, h: u32, cell: Point) void {
        const lo: Point = .{ @round(cell[0] * @as(f64, @floatFromInt(x))), cell[1] * @as(f64, @floatFromInt(y)) };
        const hi: Point = .{ @round(cell[0] * @as(f64, @floatFromInt(x + w))), cell[1] * @as(f64, @floatFromInt(y + h)) };
        l.tiles[l.len] = .{ .id = id, .lo = lo, .hi = hi };
        l.len += 1;
    }

    fn find(l: *const Layout, id: u32) ?Tile {
        for (l.tiles[0..l.len]) |t| if (t.id == id) return t;
        return null;
    }

    pub fn same(l: *const Layout, other: *const Layout) bool {
        if (l.cols != other.cols or l.rows != other.rows or l.composed != other.composed or l.len != other.len) return false;
        for (l.tiles[0..l.len], other.tiles[0..l.len]) |a, b| if (!std.meta.eql(a, b)) return false;
        return true;
    }
};

// A 150 ms exponential slide spent 54% of its travel on the first 60 Hz
// frame. Spread it across the interval, independent of the display rate.
pub fn decay(remaining: *f64, seconds: f64) f64 {
    const previous = remaining.*;
    remaining.* = @max(0, previous - seconds);
    if (remaining.* == 0) return 0;
    const ratio = remaining.* / previous;
    return ratio * ratio;
}

test "a slide spreads its motion across frames at both 60 and 120 Hz" {
    var slow: f64 = 0.15;
    var fast = slow;
    const first = decay(&slow, 1.0 / 60.0);
    try std.testing.expect(first > 0.75 and first < 0.85);
    const half = decay(&fast, 1.0 / 120.0);
    try std.testing.expectApproxEqAbs(first, half * decay(&fast, 1.0 / 120.0), 0.00001);
    try std.testing.expectEqual(0, decay(&slow, 0.15));
    try std.testing.expectEqual(0, decay(&slow, 0));
}

pub const Motion = struct {
    axis: usize,
    lo: Point,
    hi: Point,
    from: f64,
    to: f64,
    offset: f64,
    remaining: f64 = 0.15,
    divider: f64 = 0,
    previous: ?*cairo.Surface = null,

    pub fn init(old: *const Layout, new: *const Layout) ?Motion {
        if (old.cols != new.cols or old.rows != new.rows or old.composed != new.composed) return null;
        // With laststatus=1 the first split takes a row for the statusline.
        // Keep that row pinned rather than treating it as a second moving edge.
        if ((old.len == 1 and new.len == 2) or (old.len == 2 and new.len == 1)) {
            const one = if (old.len == 1) old else new;
            const two = if (old.len == 1) new else old;
            const bottom = @max(two.tiles[0].hi[1], two.tiles[1].hi[1]);
            if (one.tiles[0].hi[1] - bottom == one.row_height) {
                var adjusted = one.*;
                adjusted.tiles[0].hi[1] = bottom;
                return if (one == old) init(&adjusted, new) else init(old, &adjusted);
            }
        }
        // Find a surviving pane whose leading or trailing edge moved. The
        // opposite pane owns the separator; include it even on the last frame.
        for (new.tiles[0..new.len]) |b| {
            const a = old.find(b.id) orelse continue;
            for (0..2) |axis| {
                const cross = 1 - axis;
                if (a.lo[cross] != b.lo[cross] or a.hi[cross] != b.hi[cross]) continue;
                const leading = a.lo[axis] != b.lo[axis];
                if (leading == (a.hi[axis] != b.hi[axis])) continue;
                const from = if (leading) a.lo[axis] else a.hi[axis];
                const to = if (leading) b.lo[axis] else b.hi[axis];
                const split = if ((from < to) == leading) new else old;
                const other = if (split == new) old else new;
                for (split.tiles[0..split.len]) |peer| {
                    if (peer.id == b.id or peer.lo[cross] != b.lo[cross] or peer.hi[cross] != b.hi[cross]) continue;
                    const point = if (leading) peer.hi[axis] else peer.lo[axis];
                    const edge = if (split == new) to else from;
                    const gap = if (leading) edge - point else point - edge;
                    if (gap < 0 or gap > 80) continue;
                    const lo = if (leading) peer.lo else b.lo;
                    const hi = if (leading) b.hi else peer.hi;
                    var m: Motion = .{ .lo = lo, .hi = hi, .axis = axis, .from = from, .to = to, .offset = from - to };
                    if (other.find(peer.id)) |before| {
                        // A resize always carries the separator with the far pane.
                        // At fractional cell widths the same one-column separator
                        // can round to different pixel widths at its two positions.
                        const other_gap = (if (split == new) from else to) - before.hi[axis];
                        if (!leading or before.lo[axis] != lo[axis] or @abs(other_gap - gap) > 1) continue;
                        m.divider = if (split == new) gap else other_gap;
                    } else if ((if (leading) lo[axis] else hi[axis]) != (if (split == new) from else to)) continue;
                    return m;
                }
            }
        }
        return null;
    }

    pub fn retarget(m: *Motion, old: Motion) void {
        if (m.axis == old.axis and std.meta.eql(m.lo, old.lo) and std.meta.eql(m.hi, old.hi)) {
            m.offset = old.to + old.offset - m.to;
        }
    }

    pub fn step(m: *Motion, seconds: f64) bool {
        m.offset *= decay(&m.remaining, seconds);
        return @abs(m.offset) >= 0.5;
    }

    fn inside(m: Motion, pos: Point) bool {
        return pos[0] >= m.lo[0] and pos[0] < m.hi[0] and pos[1] >= m.lo[1] and pos[1] < m.hi[1];
    }

    pub fn visible(m: Motion, pos: Point, drawn: Point) bool {
        if (!m.inside(pos)) return true;
        if (!m.inside(drawn)) return false;
        const i = m.axis;
        return m.from == m.lo[i] or pos[i] >= m.to - m.divider or drawn[i] < m.to - m.divider + @round(m.offset);
    }

    pub fn map(m: Motion, pos: Point, inverse: bool) Point {
        if (!m.inside(pos)) return pos;
        var result = pos;
        const i = m.axis;
        const delta = @round(m.offset);
        const boundary = m.to - m.divider + (if (inverse) delta else 0);
        if (pos[i] >= boundary or m.from == m.lo[i]) {
            result[i] += if (inverse) -delta else delta;
        }
        if (inverse) {
            // An outgoing strip still belongs to the shrinking pane. Never
            // dispatch its clicks to a newly exposed neighbour behind it.
            if (pos[i] < boundary and m.from != m.lo[i]) result[i] = @min(result[i], m.to - m.divider - 1);
            result[i] = std.math.clamp(result[i], m.lo[i], m.hi[i] - 1);
        }
        return result;
    }

    fn strip(m: Motion, cr: *cairo.Context, source: *cairo.Surface, start: f64, end: f64, shift: f64) void {
        if (end <= start) return;
        cr.save();
        defer cr.restore();
        var lo = m.lo;
        var hi = m.hi;
        lo[m.axis] = start;
        hi[m.axis] = end;
        cr.rectangle(lo[0], lo[1], hi[0] - lo[0], hi[1] - lo[1]);
        cr.clip();
        cr.setSourceSurface(source, if (m.axis == 0) shift else 0, if (m.axis == 1) shift else 0);
        cr.paint();
    }

    pub fn show(m: Motion, cr: *cairo.Context, live: *cairo.Surface, width: f64, height: f64) void {
        cr.save();
        cr.rectangle(0, 0, width, height);
        cr.rectangle(m.lo[0], m.lo[1], m.hi[0] - m.lo[0], m.hi[1] - m.lo[1]);
        cr.setFillRule(.even_odd);
        cr.clip();
        cr.setSourceSurface(live, 0, 0);
        cr.paint();
        cr.restore();
        const lo = m.lo[m.axis];
        const hi = m.hi[m.axis];
        const d = @round(m.offset);
        const cut = m.to + d;
        const old = m.previous.?;
        // The entering left/top pane and the editor translate as one piece.
        // Replay the live scene once rather than through two adjacent clips.
        if (m.from == lo) {
            m.strip(cr, live, lo, hi + d, d);
            m.strip(cr, old, hi + d, hi, cut - m.from);
            return;
        }
        if (m.to == lo) {
            m.strip(cr, old, lo, cut, cut - m.from);
        } else {
            m.strip(cr, live, lo, @min(cut, m.to) - m.divider, 0);
            m.strip(cr, old, m.to - m.divider, cut - m.divider, 0);
            m.strip(cr, live, cut - m.divider, cut, d);
        }
        // The far pane translates with the divider. Keep the outgoing rows
        // only for the strip the newly narrowed grid can no longer supply.
        const end = @min(hi, hi + d);
        m.strip(cr, live, cut, end, d);
        m.strip(cr, old, end, hi, cut - m.from);
    }
};

test "all four split edges, hit mapping and reversal from the displayed position" {
    var base: Layout = .{ .cols = 40, .rows = 40 };
    base.add(2, 0, 0, 40, 40, .{ 10, 10 });
    for (0..2) |i| for ([_]bool{ true, false }) |before| {
        var opened = base;
        opened.len = 2;
        opened.tiles[1] = base.tiles[0];
        opened.tiles[1].id = 3;
        if (before) {
            opened.tiles[0].lo[i] = 110;
            opened.tiles[1].hi[i] = 100;
        } else {
            opened.tiles[0].hi[i] = 290;
            opened.tiles[1].lo[i] = 300;
        }
        var motion = Motion.init(&base, &opened).?;
        try std.testing.expectEqual(i, motion.axis);
        try std.testing.expect(motion.step(0.05));
        var pos = Point{ 35, 35 };
        pos[i] = if (before) 140 else 310;
        const drawn = motion.map(pos, false);
        try std.testing.expect(motion.visible(pos, drawn));
        try std.testing.expectEqual(pos, motion.map(drawn, true));
        var closing = Motion.init(&opened, &base).?;
        closing.retarget(motion);
        try std.testing.expectApproxEqAbs(motion.to + motion.offset, closing.to + closing.offset, 0.001);
        try std.testing.expect(!closing.step(0.15));
        try std.testing.expectEqual(0, closing.offset);
    };
}

test "first split pins the new statusline and outgoing cells stay on the original side" {
    var single: Layout = .{ .cols = 80, .rows = 24, .row_height = 20 };
    single.add(2, 0, 0, 80, 23, .{ 10, 20 });
    var pair: Layout = .{ .cols = 80, .rows = 24, .row_height = 20 };
    pair.add(2, 0, 0, 40, 22, .{ 10, 20 });
    pair.add(3, 41, 0, 39, 22, .{ 10, 20 });
    var opening = Motion.init(&single, &pair).?;
    try std.testing.expect(opening.step(0.05));
    const edge = opening.to + @round(opening.offset);
    try std.testing.expect(edge > 460);
    try std.testing.expect(opening.map(.{ 460, 100 }, true)[0] < 400);
    try std.testing.expectEqual(420, opening.map(.{ edge + 20, 100 }, true)[0]);
    pair.len = 0;
    pair.add(3, 0, 0, 80, 10, .{ 10, 20 });
    pair.add(2, 0, 11, 80, 11, .{ 10, 20 });
    try std.testing.expect(Motion.init(&pair, &single) != null);
    try std.testing.expect(Motion.init(&single, &pair) != null);
}

test "resize carries the separator and skips whole-editor resizes and tab switches" {
    var a: Layout = .{ .cols = 40, .rows = 30 };
    a.add(2, 0, 0, 9, 30, .{ 10, 10 });
    a.add(3, 10, 0, 30, 30, .{ 10, 10 });
    var b = a;
    b.tiles[0].hi[0] = 140;
    b.tiles[1].lo[0] = 150;
    var m = Motion.init(&a, &b).?;
    try std.testing.expectEqual(10, m.divider);
    try std.testing.expectEqual(Point{ 95, 10 }, m.map(.{ 145, 10 }, false));
    try std.testing.expect(m.step(0.05));
    try std.testing.expect(m.offset < 0 and m.offset > -50);
    try std.testing.expect(Motion.init(&b, &a) != null);
    b.tiles[0].hi[0] += 1;
    try std.testing.expectEqual(9, Motion.init(&a, &b).?.divider);
    try std.testing.expectEqual(10, Motion.init(&b, &a).?.divider);
    b.rows = 31;
    try std.testing.expect(Motion.init(&a, &b) == null);
    b.rows = 30;
    b.tiles[0].id = 5;
    b.tiles[1].id = 6;
    try std.testing.expect(Motion.init(&a, &b) == null);
}
