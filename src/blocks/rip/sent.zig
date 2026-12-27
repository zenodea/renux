//! The comments that rip puts at the front of a message (notes.rs, submit).
const std = @import("std");
const header = "Notes on what you wrote:\n\n";

pub const Comment = struct { quote: []const u8, text: []const u8 };
pub const Sent = struct { comments: []const Comment, message: []const u8 };

/// Null unless the message is exactly what rip writes: numbered from one
/// without a gap, and nothing further down that looks like another comment.
pub fn parse(text: []const u8, buf: []Comment) ?Sent {
    var rest = std.mem.cutPrefix(u8, text, header) orelse return null;
    var n: usize = 0;
    while (rest.len != 0) {
        const block, const after = std.mem.cut(u8, rest, "\n\n") orelse .{ rest, "" };
        const number, const comment = one(block) orelse break;
        if (number != n + 1 or n == buf.len) return null;
        buf[n] = comment;
        n += 1;
        rest = after;
    }
    if (n == 0) return null;
    var it = std.mem.splitSequence(u8, rest, "\n\n");
    while (it.next()) |block| if (one(block) != null) return null;
    return .{ .comments = buf[0..n], .message = std.mem.trim(u8, rest, "\n") };
}

fn one(block: []const u8) ?struct { usize, Comment } {
    const head, const text = std.mem.cutScalar(u8, block, '\n') orelse return null;
    if (std.mem.trim(u8, text, " \t\r\n").len == 0) return null;
    const number, const quoted = std.mem.cut(u8, std.mem.cutPrefix(u8, head, "[") orelse return null, "] \"") orelse return null;
    const quote = std.mem.cutSuffix(u8, quoted, "\"") orelse return null;
    if (quote.len == 0) return null;
    for (number) |c| if (!std.ascii.isDigit(c)) return null;
    return .{ std.fmt.parseInt(usize, number, 10) catch return null, .{ .quote = quote, .text = text } };
}

test "rip sent comments: exactly rip's format, or plain text" {
    var buf: [2]Comment = undefined;
    const full = parse(header ++ "[1] \"Say \"hi\"] now.\"\nwhy?\nreally?\n\n[2] \"Two\"\nyes\n\nand run\n\nthe tests", &buf).?;
    try std.testing.expectEqual(2, full.comments.len);
    try std.testing.expectEqualStrings("Say \"hi\"] now.", full.comments[0].quote);
    try std.testing.expectEqualStrings("why?\nreally?", full.comments[0].text);
    try std.testing.expectEqualStrings("yes", full.comments[1].text);
    try std.testing.expectEqualStrings("and run\n\nthe tests", full.message);
    try std.testing.expectEqualStrings("", parse(header ++ "[1] \"One\"\nyes", &buf).?.message);
    for ([_][]const u8{
        "Notes on what you wrote: nothing",
        header,
        header ++ "just words",
        header ++ "[1] \"No comment\"",
        header ++ "[1] \"Never closed\nyes",
        header ++ "[2] \"Starts at two\"\nyes",
        header ++ "[1] \"One\"\nyes\n\n[3] \"Three\"\nno",
        header ++ "[1] \"One\"\nyes\n\nwords\n\n[2] \"Two\"\nno",
        header ++ "[1] \"a\"\na\n\n[2] \"b\"\nb\n\n[3] \"too many for the buffer\"\nc",
        " " ++ header ++ "[1] \"One\"\nyes",
    }) |text| try std.testing.expect(parse(text, &buf) == null);
}
