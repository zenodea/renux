//! rip's own status texts (status.rs), taken apart so that every number can
//! have a name. Null means it is something else: show it as it came.
const std = @import("std");
const cut = std.mem.cut;
const eq = std.mem.eql;

/// "$0.080 12.0%/200k │ gpt-6-luna · yolo │ 󰽘 3 │ ⚑ 1 blocked · ● 2 for you"
pub const Costs = struct {
    cost: f64,
    /// As rip wrote it.
    exact: []const u8,
    /// Unknown until the first answer.
    percent: ?f64,
    window: []const u8,
    /// The model that checks permissions.
    judge: ?[]const u8 = null,
    yolo: bool = false,
    adhd: bool = false,
    pages: usize = 0,
    badges: []const u8 = "",

    pub fn parse(text: []const u8) ?Costs {
        var parts = std.mem.splitSequence(u8, text, " │ ");
        const exact, const context = std.mem.cutScalar(u8, std.mem.cutPrefix(u8, parts.first(), "$") orelse return null, ' ') orelse return null;
        const percent, const window = std.mem.cutScalar(u8, context, '/') orelse return null;
        if (window.len == 0 or !std.ascii.isDigit(window[0]) or std.mem.findScalar(u8, window, ' ') != null) return null;
        var c: Costs = .{
            .cost = decimal(exact) orelse return null,
            .exact = exact,
            .percent = if (eq(u8, percent, "?")) null else decimal(std.mem.cutSuffix(u8, percent, "%") orelse return null) orelse return null,
            .window = window,
        };
        var stage: enum { permissions, pages, badges, done } = .permissions;
        while (parts.next()) |part| {
            if (std.mem.startsWith(u8, part, "⚑ ") or std.mem.startsWith(u8, part, "● ")) {
                if (stage == .done) return null;
                c.badges = part;
                stage = .done;
            } else if (std.mem.cutPrefix(u8, part, "\u{F0F58} ")) |n| {
                if (stage == .badges or stage == .done) return null;
                c.pages = std.fmt.parseInt(usize, n, 10) catch return null;
                stage = .badges;
            } else {
                if (stage != .permissions) return null;
                stage = .pages;
                var flags = std.mem.splitSequence(u8, part, " · ");
                var first = true;
                while (flags.next()) |flag| : (first = false) {
                    if (eq(u8, flag, "yolo")) c.yolo = true else if (eq(u8, flag, "adhd")) c.adhd = true else if (first and flag.len != 0) c.judge = flag else return null;
                }
            }
        }
        return c;
    }

    /// Everything but the context, which has its own bar.
    pub fn brief(c: Costs, buf: []u8) ?[]const u8 {
        var w = std.Io.Writer.fixed(buf);
        w.print("${d:.2}", .{c.cost}) catch return null;
        if (c.yolo) w.writeAll(" · yolo") catch return null;
        if (c.adhd) w.writeAll(" · adhd") catch return null;
        if (c.pages != 0) w.print(" · {d} page{s}", .{ c.pages, if (c.pages == 1) "" else "s" }) catch return null;
        if (c.badges.len != 0) w.print(" · {s}", .{c.badges}) catch return null;
        return w.buffered();
    }
};

fn decimal(s: []const u8) ?f64 {
    if (s.len == 0) return null;
    for (s) |c| if (!std.ascii.isDigit(c) and c != '.') return null;
    return std.fmt.parseFloat(f64, s) catch null;
}

/// "1m05s · ↑45k · ↓1.2k", written anew each second while rip works.
pub const Activity = struct {
    minutes: u32,
    seconds: u32,
    sent: []const u8,
    written: []const u8,

    pub fn parse(text: []const u8) ?Activity {
        const time, const rest = cut(u8, text, " · ↑") orelse return null;
        const sent, const written = cut(u8, rest, " · ↓") orelse return null;
        const before = std.mem.cutSuffix(u8, time, "s") orelse return null;
        const minutes, const seconds = std.mem.cutScalar(u8, before, 'm') orelse .{ "0", before };
        for ([_][]const u8{ sent, written }) |n| _ = decimal(std.mem.trimEnd(u8, n, "kM")) orelse return null;
        return .{
            .minutes = std.fmt.parseInt(u32, minutes, 10) catch return null,
            .seconds = std.fmt.parseInt(u32, seconds, 10) catch return null,
            .sent = sent,
            .written = written,
        };
    }

    pub fn brief(a: Activity, buf: []u8) ?[]const u8 {
        var w = std.Io.Writer.fixed(buf);
        w.writeAll("Working for ") catch return null;
        if (a.minutes != 0) w.print("{d} min ", .{a.minutes}) catch return null;
        w.print("{d} s", .{a.seconds}) catch return null;
        if (!eq(u8, a.written, "0")) w.print(" · {s} token{s} written", .{ a.written, if (eq(u8, a.written, "1")) "" else "s" }) catch return null;
        return w.buffered();
    }
};

test "rip status: costs get names, anything else stays as it came" {
    var buf: [128]u8 = undefined;
    const c = Costs.parse("$0.085 12.0%/200k │ gpt-6-luna · yolo · adhd │ \u{F0F58} 3 │ ⚑ 1 blocked · ● 2 for you").?;
    try std.testing.expectEqual(12, c.percent.?);
    try std.testing.expectEqualStrings("gpt-6-luna", c.judge.?);
    try std.testing.expectEqualStrings("$0.09 · yolo · adhd · 3 pages · ⚑ 1 blocked · ● 2 for you", c.brief(&buf).?);
    const fresh = Costs.parse("$0.000 ?/128k").?;
    try std.testing.expect(fresh.percent == null and fresh.judge == null);
    try std.testing.expectEqualStrings("$0.00", fresh.brief(&buf).?);
    try std.testing.expectEqualStrings("$0.00 · ● 1 for you", Costs.parse("$0.001 0.4%/1.0M │ ● 1 for you").?.brief(&buf).?);
    for ([_][]const u8{ "", "Save with Enter", "$0.080", "$0.080 12.0%", "0.080 12.0%/200k", "$0.080 12.0/200k", "$0.080 12.0%/200k left", "$x 1.0%/2k", "$0.080 1.0%/2k │ a · b", "$0.080 1.0%/2k │ a │ b" }) |text|
        try std.testing.expect(Costs.parse(text) == null);
}

test "rip status: the activity line in words" {
    var buf: [128]u8 = undefined;
    try std.testing.expectEqualStrings("Working for 2 s · 5 tokens written", Activity.parse("2s · ↑0 · ↓5").?.brief(&buf).?);
    try std.testing.expectEqualStrings("Working for 1 min 5 s · 1.2k tokens written", Activity.parse("1m05s · ↑45k · ↓1.2k").?.brief(&buf).?);
    try std.testing.expectEqualStrings("Working for 0 s", Activity.parse("0s · ↑0 · ↓0").?.brief(&buf).?);
    for ([_][]const u8{ "", "Retrying (1/3) in 4s... (escape to cancel)", "2s · ↑0", "xs · ↑0 · ↓5", "Steering: 2s · ↑0 · ↓5", "2s · ↑a · ↓5" }) |text|
        try std.testing.expect(Activity.parse(text) == null);
}
