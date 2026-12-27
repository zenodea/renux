//! Neovim's 'guifont' as a Pango font: families, size, weight, spacing and how glyphs are drawn.
const std = @import("std");
const cairo = @import("cairo");
const pango = @import("pango");
const termview = @import("../../terminal/termview.zig");

// Convert Nvim's Family_Name:h14 style to Pango, retaining fallback families.
pub fn parse(source: ?termview.Font, spec: []const u8, scale: f64, opts: *cairo.FontOptions) struct { font: termview.Font, tracking: f64 } {
    if (spec.len == 0) if (source) |f| return .{ .font = f.scaled(scale), .tracking = 0 };
    var base = if (source) |f| f.scaled(1) else termview.Font.init("Monospace 12");
    defer base.deinit();
    var names: [256:0]u8 = @splat(0);
    var len: usize = 0;
    var point_size: ?f64 = null;
    var tracking: f64 = 0;
    var fonts = std.mem.tokenizeScalar(u8, spec, ',');
    while (fonts.next()) |item| {
        var parts = std.mem.splitScalar(u8, item, ':');
        const family = std.mem.trim(u8, parts.next().?, " ");
        if (len + family.len + 1 > names.len) continue;
        if (len != 0 and family.len != 0) {
            names[len] = ',';
            len += 1;
        }
        var escaped = false;
        for (family) |ch| {
            if (!escaped and ch == '\\') {
                escaped = true;
                continue;
            }
            names[len] = if (!escaped and ch == '_') ' ' else ch;
            escaped = false;
            len += 1;
        }
        while (parts.next()) |part| {
            if (part.len == 0) continue;
            if (part[0] == 'h' or part[0] == 'w') {
                const points = std.fmt.parseFloat(f64, part[1..]) catch continue;
                if (part[0] == 'h') {
                    if (point_size == null and points >= 4 and points <= 96) point_size = points;
                } else if (@abs(points) <= 96) tracking = points;
                continue;
            }
            if (std.mem.eql(u8, part, "b")) base.regular.setWeight(.bold);
            if (std.mem.eql(u8, part, "i")) base.regular.setStyle(.italic);
            if (std.mem.eql(u8, part, "#e-alias")) opts.setAntialias(.none);
            if (std.mem.eql(u8, part, "#e-antialias")) opts.setAntialias(.gray);
            if (std.mem.eql(u8, part, "#e-subpixelantialias")) opts.setAntialias(.subpixel);
            if (std.mem.eql(u8, part, "#h-none")) opts.setHintStyle(.none);
            if (std.mem.eql(u8, part, "#h-slight")) opts.setHintStyle(.slight);
            if (std.mem.eql(u8, part, "#h-normal")) opts.setHintStyle(.medium);
            if (std.mem.eql(u8, part, "#h-full")) opts.setHintStyle(.full);
        }
    }
    if (len > 0) {
        // Leave the pane font and bundled symbols behind explicit fallbacks.
        var buf: [512]u8 = undefined;
        const families = if (base.regular.getFamily()) |rest|
            std.fmt.bufPrintSentinel(&buf, "{s},{s}", .{ names[0..len], std.mem.span(rest) }, 0) catch names[0..len :0]
        else
            names[0..len :0];
        base.regular.setFamily(families.ptr);
    }
    if (point_size) |points| base.regular.setSize(@intFromFloat(@round(points * pango.SCALE)));
    return .{ .font = base.scaled(scale), .tracking = tracking * scale };
}
