const std = @import("std");
const glib = @import("glib");

/// Only explicit web links, never paths, custom protocols or user info.
pub fn valid(bytes: []const u8) bool {
    if (bytes.len > 4096 or !(std.ascii.startsWithIgnoreCase(bytes, "https://") or std.ascii.startsWithIgnoreCase(bytes, "http://"))) return false;
    for (bytes) |c| if (c <= ' ' or c == 0x7f or c == '\\') return false;
    // GLib accepts an empty explicit port, but the Chromium helpers reject it.
    const rest = bytes[std.mem.indexOf(u8, bytes, "://").? + 3 ..];
    const authority = rest[0 .. std.mem.indexOfAny(u8, rest, "/?#") orelse rest.len];
    if (std.mem.endsWith(u8, authority, ":")) return false;
    var buf: [4097]u8 = undefined;
    const z = std.fmt.bufPrintSentinel(&buf, "{s}", .{bytes}, 0) catch return false;
    const uri = glib.Uri.parse(z, .{}, null) orelse return false;
    defer uri.unref();
    const host = uri.getHost() orelse return false;
    return host[0] != 0 and uri.getUserinfo() == null;
}
