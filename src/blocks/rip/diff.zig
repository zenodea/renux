//! Rip sends either a unified patch or a numbered, sign-prefixed excerpt.
//! Keep line gutters out of the code labels and use byte ranges, not markup,
//! for both syntax colors and the stronger tint on changed words.
const std = @import("std");
const gtk = @import("gtk");
const glib = @import("glib");
const pango = @import("pango");
const syntax = @import("../markdown/syntax.zig");

const Line = struct {
    sign: u8,
    number: ?u32,
    code: []const u8,
    pair: ?usize = null,
};

pub const Patch = struct {
    added: usize = 0,
    removed: usize = 0,
    lines: [80]Line = undefined,
    len: usize = 0,
    clipped: bool = false,

    pub fn parse(raw: []const u8) Patch {
        var patch: Patch = .{};
        var before: ?u32 = null;
        var after: ?u32 = null;
        var first_removed: usize = 0;
        var unpaired: usize = 0;
        var it = std.mem.splitScalar(u8, raw, '\n');
        while (it.next()) |line| {
            if (line.len == 0 or line[0] == '\\') continue;
            if (std.mem.startsWith(u8, line, "@@ -")) {
                var fields = std.mem.tokenizeScalar(u8, line[3..], ' ');
                before = hunkNumber(fields.next() orelse "");
                after = hunkNumber(fields.next() orelse "");
                unpaired = 0;
                continue;
            }
            if (before == null and (std.mem.startsWith(u8, line, "--- ") or std.mem.startsWith(u8, line, "+++ "))) continue;
            switch (line[0]) {
                '-' => patch.removed += 1,
                '+' => patch.added += 1,
                ' ' => {},
                else => continue,
            }
            if (patch.len == patch.lines.len) {
                patch.clipped = true;
                continue;
            }
            const cur = &patch.lines[patch.len];
            cur.* = .{ .sign = line[0], .number = if (line[0] == '-') before else after, .code = std.mem.trimEnd(u8, line[1..], "\r") };
            if (before == null) {
                const rest = std.mem.trimStart(u8, cur.code, " ");
                const field = std.mem.sliceTo(rest, ' ');
                cur.number = std.fmt.parseInt(u32, field, 10) catch null;
                if (cur.number != null) cur.code = rest[@min(rest.len, field.len + 1)..];
            } else {
                if (line[0] != '+') before.? +|= 1;
                if (line[0] != '-' and after != null) after.? +|= 1;
            }
            if (line[0] == '-') {
                if (patch.len == 0 or patch.lines[patch.len - 1].sign != '-') {
                    first_removed = patch.len;
                    unpaired = 0;
                }
                unpaired += 1;
            } else if (line[0] == '+' and unpaired > 0) {
                cur.pair = first_removed;
                patch.lines[first_removed].pair = patch.len;
                first_removed += 1;
                unpaired -= 1;
            } else unpaired = 0;
            patch.len += 1;
        }
        return patch;
    }

    pub fn render(patch: *const Patch, path: []const u8, budget: ?*usize, colors: ?*const syntax.Colors) *gtk.Widget {
        const box = gtk.Box.new(.vertical, 0);
        const ext = std.fs.path.extension(path);
        const lang = if (ext.len > 1) ext[1..] else "";
        const color = (budget == null or budget.?.* > 0) and syntax.available(lang);
        if (color and budget != null) budget.?.* -= 1;
        for (patch.lines[0..patch.len]) |line| {
            const row = gtk.Box.new(.horizontal, 8);
            row.as(gtk.Widget).addCssClass(switch (line.sign) {
                '+' => "rip-add",
                '-' => "rip-del",
                else => "rip-context",
            });
            var buf: [16]u8 = undefined;
            const number = gtk.Label.new(if (line.number) |n| std.fmt.bufPrintSentinel(&buf, "{d}", .{n}, 0) catch "" else "");
            number.setXalign(1);
            number.setWidthChars(4);
            number.as(gtk.Widget).addCssClass("rip-gutter");
            number.as(gtk.Widget).setValign(.start);
            row.append(number.as(gtk.Widget));
            const sign = gtk.Label.new(switch (line.sign) {
                '+' => "+",
                '-' => "−",
                else => " ",
            });
            sign.as(gtk.Widget).setValign(.start);
            sign.as(gtk.Widget).addCssClass("rip-sign");
            row.append(sign.as(gtk.Widget));
            const valid = glib.utf8MakeValid(@ptrCast(line.code.ptr), @intCast(line.code.len));
            defer glib.free(valid);
            const code = gtk.Label.new(valid);
            code.setWrap(1);
            code.setWrapMode(if (line.code.len > 512) .char else .word_char);
            code.setSelectable(1);
            code.as(gtk.Widget).setFocusable(0);
            code.setXalign(0);
            code.as(gtk.Widget).setHexpand(1);
            if (line.pair) |pair| emphasize(code, std.mem.span(valid), patch.lines[pair].code, line.sign == '+');
            if (color) syntax.highlight(code, std.mem.span(valid), lang, colors);
            row.append(code.as(gtk.Widget));
            box.append(row.as(gtk.Widget));
        }
        box.as(gtk.Widget).addCssClass("rip-diff");
        return box.as(gtk.Widget);
    }
};

fn hunkNumber(s: []const u8) ?u32 {
    if (s.len < 2) return null;
    return std.fmt.parseInt(u32, std.mem.sliceTo(s[1..], ','), 10) catch null;
}

// Pair complete words and operators (e.g. > → >=), not arbitrary bytes.
// A fixed cap keeps minified code from causing a quadratic layout stall.
const max_tokens = 96;
const Tokens = struct {
    bounds: [max_tokens + 1]usize = undefined,
    len: usize = 0,

    fn split(code: []const u8) ?Tokens {
        var t: Tokens = .{};
        t.bounds[0] = 0;
        for (code, 0..) |c, i| {
            if (i > 0 and group(c) != 0 and group(c) == group(code[i - 1])) continue;
            if (t.len == max_tokens) return null;
            t.bounds[t.len] = i;
            t.len += 1;
        }
        t.bounds[t.len] = code.len;
        return t;
    }

    fn group(c: u8) u8 {
        return switch (c) {
            'a'...'z', 'A'...'Z', '0'...'9', '_', 128...255 => 1,
            ' ', '\t' => 2,
            '+', '-', '/', '*', '|', '&', '>', '<', '=', '!', '^', '%' => 3,
            else => 0,
        };
    }
};

fn emphasize(label: *gtk.Label, code: []const u8, other: []const u8, add: bool) void {
    const a = Tokens.split(code) orelse return;
    const b = Tokens.split(other) orelse return;
    var lengths: [max_tokens + 1][max_tokens + 1]u8 = @splat(@splat(0));
    for (0..a.len) |i| for (0..b.len) |j| {
        const equal = std.mem.eql(u8, code[a.bounds[i]..a.bounds[i + 1]], other[b.bounds[j]..b.bounds[j + 1]]);
        lengths[i + 1][j + 1] = if (equal) lengths[i][j] + 1 else @max(lengths[i][j + 1], lengths[i + 1][j]);
    };
    const attrs = pango.AttrList.new();
    defer attrs.unref();
    var i = a.len;
    var j = b.len;
    while (i > 0) {
        if (j > 0 and lengths[i][j] == lengths[i][j - 1]) {
            j -= 1;
        } else if (lengths[i][j] == lengths[i - 1][j]) {
            i -= 1;
            const bg = if (add) pango.attrBackgroundNew(0x3333, 0xbaba, 0x4545) else pango.attrBackgroundNew(0xeaea, 0x4343, 0x5050);
            for ([_]*pango.Attribute{ bg, pango.attrBackgroundAlphaNew(0x5555) }) |attr| {
                attr.f_start_index = @intCast(a.bounds[i]);
                attr.f_end_index = @intCast(a.bounds[i + 1]);
                attrs.insert(attr);
            }
        } else {
            i -= 1;
            j -= 1;
        }
    }
    label.setAttributes(attrs);
}

test "Rip patch counts and pairs both formats" {
    const patch = Patch.parse("--- a\n+++ b\n@@ -4,3 +8,3 @@\n context\n-foo\n-bar\n+baz\n+qux\n");
    try std.testing.expectEqual(2, patch.added);
    try std.testing.expectEqual(2, patch.removed);
    try std.testing.expectEqual(5, patch.lines[1].number.?);
    try std.testing.expectEqual(9, patch.lines[3].number.?);
    try std.testing.expectEqual(4, patch.lines[2].pair.?);
    const numbered = Patch.parse("  1 a\n- 2     b\n+ 2     c\n  3 d");
    try std.testing.expectEqualStrings("    c", numbered.lines[2].code);
    try std.testing.expectEqual(1, numbered.lines[2].pair.?);
}
