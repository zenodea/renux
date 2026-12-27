//! One in-flight, bounded view per window. A later terminal-only answer always
//! wins, including in the middle of a large transcript transfer.
const std = @import("std");
const json = @import("../../util/json.zig");
const limit = 8 * 1024 * 1024 + 1024;

pub const Transfer = struct {
    seq: i64 = 0,
    bytes: []u8 = &.{},
    offset: usize = 0,

    pub fn reset(t: *Transfer, a: std.mem.Allocator) void {
        a.free(t.bytes);
        t.* = .{};
    }

    /// Non-null when the final byte has arrived. The caller must apply the
    /// frame before freeing the response and resetting this buffer.
    pub fn accept(t: *Transfer, a: std.mem.Allocator, response: json.Value) !?[]const u8 {
        const seq = json.int(response, "seq") orelse return error.InvalidSequence;
        const total = std.math.cast(usize, json.int(response, "total") orelse -1) orelse return error.InvalidSize;
        if (seq <= 0 or total == 0 or total > limit) return error.InvalidSize;
        if (t.offset == 0) {
            t.bytes = try a.alloc(u8, total);
            t.seq = seq;
        } else if (seq != t.seq or total != t.bytes.len) return error.Changed;
        const data = json.str(response, "data") orelse return error.InvalidChunk;
        const decoder = std.base64.standard.Decoder;
        const count = try decoder.calcSizeForSlice(data);
        if (count == 0 or count > total - t.offset) return error.InvalidChunk;
        try decoder.decode(t.bytes[t.offset..][0..count], data);
        t.offset += count;
        return if (t.offset == total) t.bytes else null;
    }
};

pub const Delta = struct {
    drop: usize,
    skip: usize,
    items: []const json.Value,

    pub fn parse(frame: json.Value, shown: usize) !Delta {
        if (json.int(frame, "v") != 1 or json.boolean(frame, "terminal") != false) return error.InvalidFrame;
        const skip = std.math.cast(usize, json.int(frame, "skip") orelse 0) orelse return error.InvalidPrefix;
        const drop = std.math.cast(usize, json.int(frame, "drop") orelse 0) orelse return error.InvalidPrefix;
        if (drop > shown or skip > shown - drop or skip > 1024) return error.InvalidPrefix;
        const items = json.get(frame, "items") orelse return error.MissingTranscript;
        if (items != .array or items.array.items.len > 1024 - skip) return error.InvalidTranscript;
        for (items.array.items) |item| {
            if (json.str(item, "kind") == null or json.str(item, "text") == null) return error.InvalidItem;
        }
        return .{ .drop = drop, .skip = skip, .items = items.array.items };
    }
};

test "rip transfer rejects changed, oversized and misaligned frames" {
    const a = std.testing.allocator;
    var t: Transfer = .{};
    defer t.reset(a);
    const first = try std.json.parseFromSlice(json.Value, a,
        \\{"seq":2,"data":"YWJj","total":6}
    , .{});
    defer first.deinit();
    try std.testing.expect(try t.accept(a, first.value) == null);
    const other = try std.json.parseFromSlice(json.Value, a,
        \\{"seq":3,"data":"YWJj","total":6}
    , .{});
    defer other.deinit();
    try std.testing.expectError(error.Changed, t.accept(a, other.value));
    try std.testing.expectEqualStrings("abcabc", (try t.accept(a, first.value)).?);
    try std.testing.expectError(error.InvalidChunk, t.accept(a, first.value));
    t.reset(a);
    const huge = try std.json.parseFromSlice(json.Value, a,
        \\{"seq":3,"data":"YWJj","total":999999999}
    , .{});
    defer huge.deinit();
    try std.testing.expectError(error.InvalidSize, t.accept(a, huge.value));
}

test "rip cannot retain a prefix that the client never received" {
    const page = try std.json.parseFromSlice(json.Value, std.testing.allocator,
        \\{"v":1,"terminal":false,"skip":2,"items":[{"kind":"user","text":"next"}]}
    , .{});
    defer page.deinit();
    try std.testing.expectError(error.InvalidPrefix, Delta.parse(page.value, 1));
    const delta = try Delta.parse(page.value, 3);
    try std.testing.expectEqual(2, delta.skip);
    try std.testing.expectEqual(1, delta.items.len);
}
