//! Which neighbouring steps fold into one line, and what that line says.
const std = @import("std");
const json = @import("../../util/json.zig");
const Patch = @import("diff.zig").Patch;
const eq = std.mem.eql;

pub const Kind = enum { edit, write, run, read, search, web, list, page, agent, other, chat, summary, thought };

pub const Step = struct {
    kind: Kind,
    /// The file it was about. The same file twice is still one file.
    what: u64 = 0,
    ms: ?u64 = null,
    failed: bool = false,
    added: usize = 0,
    removed: usize = 0,

    /// Everything but what was made to be looked at: questions, figures and pages.
    pub fn of(item: json.Value) ?Step {
        const Row = enum { tool, thought, compaction, chat };
        const row = std.meta.stringToEnum(Row, json.str(item, "kind") orelse "") orelse return null;
        const quiet = json.boolean(item, "quiet") == true;
        const patch = Patch.parse(json.str(item, "diff") orelse "");
        const ms = json.int(item, "duration_ms");
        return .{
            .kind = switch (row) {
                .thought => .thought,
                .compaction => .summary,
                .chat => if (quiet) return null else .chat,
                .tool => of: {
                    const Name = enum { read, grep, find, web_search, web_fetch, browser, ls, bash, edit, ast, write, subagent, artifact, figure, ask_user, codemode };
                    break :of switch (std.meta.stringToEnum(Name, json.str(item, "name") orelse return null) orelse break :of .other) {
                        .read => .read,
                        .grep, .find => .search,
                        .web_search, .web_fetch, .browser => .web,
                        .ls => .list,
                        .bash => .run,
                        .edit, .ast => .edit,
                        .write => .write,
                        .subagent => .agent,
                        // Publishing a page, or removing one, is not a look at it.
                        .artifact => if (quiet) .page else return null,
                        .figure, .ask_user, .codemode => return null,
                    };
                },
            },
            .what = std.hash.Wyhash.hash(0, json.str(item, "detail") orelse ""),
            .ms = if (ms) |n| std.math.cast(u64, n) else null,
            .failed = eq(u8, json.str(item, "state") orelse "", "error"),
            .added = patch.added,
            .removed = patch.removed,
        };
    }

    fn call(s: Step) bool {
        return s.kind != .thought;
    }
};

/// Where the steps that start at `from` end. Fewer than two stay as they are.
pub fn end(steps: []const ?Step, from: usize) usize {
    var i = from;
    while (i < steps.len and steps[i] != null) i += 1;
    return if (i - from < 2) from else i;
}

/// The one that says it all, if the others are only thoughts.
pub fn only(steps: []const ?Step) ?usize {
    var found: ?usize = null;
    for (steps, 0..) |step, i| if (step) |s| if (s.call()) {
        if (found != null) return null;
        found = i;
    };
    return found orelse steps.len - 1;
}

pub const Sum = struct { failed: usize = 0, added: usize = 0, removed: usize = 0 };

pub fn sum(steps: []const ?Step) Sum {
    var all: Sum = .{};
    for (steps) |step| if (step) |s| {
        all.failed += @intFromBool(s.failed);
        all.added += s.added;
        all.removed += s.removed;
    };
    return all;
}

/// "Edited 2 files, ran 9 commands". What changed something comes first.
pub fn title(buf: []u8, steps: []const ?Step) [:0]const u8 {
    var counts: [@typeInfo(Kind).@"enum".field_names.len]usize = @splat(0);
    for (steps, 0..) |step, i| {
        const s = step orelse continue;
        const again = switch (s.kind) {
            .read, .list, .edit, .write => for (steps[0..i]) |other| {
                if (other) |o| if (o.kind == s.kind and o.what == s.what) break true;
            } else false,
            else => false,
        };
        if (!again) counts[@backingInt(s.kind)] += 1;
    }
    var w = std.Io.Writer.fixed(buf[0 .. buf.len - 1]);
    for (counts, 0..) |n, i| {
        if (n == 0) continue;
        const word: [3][]const u8 = switch (@as(Kind, @fromBackingInt(@intCast(i)))) {
            .edit => .{ "edited", "file", "files" },
            .write => .{ "wrote", "file", "files" },
            .run => .{ "ran", "command", "commands" },
            .read => .{ "read", "file", "files" },
            .search => .{ "searched", "time", "times" },
            .web => .{ "looked online", "time", "times" },
            .list => .{ "listed", "folder", "folders" },
            .page => .{ "looked at pages", "time", "times" },
            .agent => .{ "asked", "agent", "agents" },
            .other => .{ "used", "other tool", "other tools" },
            .chat => .{ "got", "chat message", "chat messages" },
            .summary => .{ "summarized the context", "time", "times" },
            // Said only where nothing else is.
            .thought => if (w.end != 0) continue else .{ "thought", "time", "times" },
        };
        if (w.end != 0) w.writeAll(", ") catch break;
        w.print("{s} {d} {s}", .{ word[0], n, word[@min(n, 2)] }) catch break;
    }
    if (w.end != 0) buf[0] = std.ascii.toUpper(buf[0]);
    buf[w.end] = 0;
    return buf[0..w.end :0];
}

/// How long they took together, unless a tool didn't say or it was nothing.
pub fn took(buf: []u8, steps: []const ?Step) [:0]const u8 {
    var ms: u64 = 0;
    for (steps) |step| if (step) |s| {
        ms +|= s.ms orelse if (s.call()) return "" else 0;
    };
    if (ms < 100) return "";
    const tenths = (ms + 50) / 100;
    const seconds = (ms + 500) / 1000;
    return (if (tenths < 100 and tenths % 10 != 0)
        std.fmt.bufPrintSentinel(buf, "{d}.{d} s", .{ tenths / 10, tenths % 10 }, 0)
    else if (seconds < 60)
        std.fmt.bufPrintSentinel(buf, "{d} s", .{seconds}, 0)
    else
        std.fmt.bufPrintSentinel(buf, "{d} min {d} s", .{ seconds / 60, seconds % 60 }, 0)) catch "";
}

test "rip steps: all but questions, figures and pages fold, two or more at a time" {
    const Case = struct { source: []const u8, kind: ?Kind, failed: bool = false };
    for ([_]Case{
        .{ .source =
        \\{"kind":"tool","state":"done","name":"read","detail":"a.rs","duration_ms":3}
        , .kind = .read },
        .{ .source =
        \\{"kind":"tool","state":"running","name":"bash"}
        , .kind = .run },
        .{ .source =
        \\{"kind":"tool","state":"error","name":"grep"}
        , .kind = .search, .failed = true },
        .{ .source =
        \\{"kind":"tool","state":"done","name":"mcp__server__tool"}
        , .kind = .other },
        .{ .source =
        \\{"kind":"thought","state":"done","text":"Hm"}
        , .kind = .thought },
        .{ .source =
        \\{"kind":"tool","state":"done","name":"artifact","quiet":true}
        , .kind = .page },
        .{ .source =
        \\{"kind":"tool","state":"done","name":"artifact","page":{}}
        , .kind = null },
        .{ .source =
        \\{"kind":"tool","state":"done","name":"figure"}
        , .kind = null },
        .{ .source =
        \\{"kind":"shell","state":"done","detail":"ls"}
        , .kind = null },
        .{ .source =
        \\{"kind":"assistant","state":"done","text":"read"}
        , .kind = null },
    }) |case| {
        const parsed = try std.json.parseFromSlice(json.Value, std.testing.allocator, case.source, .{});
        defer parsed.deinit();
        const step = Step.of(parsed.value);
        try std.testing.expectEqual(case.kind, if (step) |s| s.kind else null);
        if (step) |s| try std.testing.expectEqual(case.failed, s.failed);
    }
    const s: ?Step = .{ .kind = .read };
    const row = [_]?Step{ s, null, s, s, s, null };
    try std.testing.expectEqual(0, end(&row, 0));
    try std.testing.expectEqual(5, end(&row, 2));
    try std.testing.expectEqual(5, end(&row, 5));
    try std.testing.expectEqual(4, end(row[0..4], 2));
}

test "rip steps: the line counts files once and adds up the rest" {
    var buf: [160]u8 = undefined;
    const steps = [_]?Step{
        .{ .kind = .thought },
        .{ .kind = .read, .what = 1, .ms = 1200 },
        .{ .kind = .read, .what = 2, .ms = 300 },
        .{ .kind = .read, .what = 1, .ms = 0 },
        .{ .kind = .run, .ms = 2500, .failed = true },
        .{ .kind = .edit, .what = 1, .added = 3, .removed = 1 },
        .{ .kind = .edit, .what = 1, .added = 4 },
    };
    try std.testing.expectEqualStrings("Edited 1 file, ran 1 command, read 2 files", title(&buf, &steps));
    try std.testing.expectEqualStrings("Looked at pages 2 times", title(&buf, &.{ .{ .kind = .page }, .{ .kind = .page }, .{ .kind = .thought } }));
    try std.testing.expectEqualStrings("Thought 2 times", title(&buf, &.{ .{ .kind = .thought }, .{ .kind = .thought } }));
    try std.testing.expectEqual(Sum{ .failed = 1, .added = 7, .removed = 1 }, sum(&steps));
    try std.testing.expectEqual(null, only(&steps));
    try std.testing.expectEqual(1, only(steps[0..2]));
    try std.testing.expectEqual(1, only(&.{ .{ .kind = .thought }, .{ .kind = .thought } }));
    try std.testing.expectEqualStrings("4 s", took(&buf, steps[0..5]));
    try std.testing.expectEqualStrings("1.5 s", took(&buf, steps[0..3]));
    try std.testing.expectEqualStrings("", took(&buf, &steps));
    try std.testing.expectEqualStrings("1 min 5 s", took(&buf, &.{.{ .kind = .read, .ms = 65_000 }}));
}
