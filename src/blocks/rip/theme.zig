//! rip's own colors in this pane: what has a color in the terminal has the same one here, and
//! an agent has the same one wherever its name is. The rules only apply below a class that no
//! other pane has, as each rip can have a theme of its own.
const std = @import("std");
const gtk = @import("gtk");
const gdk = @import("gdk");
const glib = @import("glib");
const gobject = @import("gobject");
const pango = @import("pango");
const json = @import("../../util/json.zig");
const stream = @import("../../rex/stream.zig");
const termview = @import("../../terminal/termview.zig");
const Rgb = @import("../../theme/theme.zig").Rgb;
const syntax = @import("../markdown/syntax.zig");
const document = @import("../markdown/block.zig");
const gpa = std.heap.c_allocator;
const Widget = gtk.Widget;

/// `&` is this pane, `$` the color, and `%` the color as it reads on the pane's background.
const rules = [_]struct { []const u8, []const u8 }{
    .{ "mdHeading", "& .md-heading { color: %; }" },
    .{ "mdLink", "& .renux-markdown link, & .team-link { color: %; }" },
    .{ "mdListBullet", "& .md-marker { color: %; }" },
    .{ "mdQuote", "& .md-quote { color: %; }" },
    .{ "mdHr", "& .md-rule { background-color: $; }" },
    .{ "customMessageLabel", "& .rip-notice { background-color: alpha($, 0.08); } & .rip-notice .rip-title { color: %; }" },
    .{ "accent", "& .rip-target, & .rip-state.rip-running { color: %; } & .team-pill.going { color: %; background-color: alpha($, 0.16); }" },
    .{ "success", "& .rip-state.rip-done, & .team-going { color: %; } & .team-dot.going { background-color: $; } & .team-pill.done { color: %; background-color: alpha($, 0.16); }" },
    .{ "warning", "& .rip-warning { background-color: alpha($, 0.08); } & .rip-warning .rip-prose, & .team-draft, & .team-question, & .team-note { color: %; } & .team-dot.asks { background-color: $; } & .team-card.team-asks { border-color: alpha($, 0.6); } & .team-pill.asks { color: %; background-color: alpha($, 0.16); }" },
    .{ "error", "& .rip-notice.rip-failed { background-color: alpha($, 0.08); } & .rip-call.rip-failed { border-color: alpha($, 0.35); } & .rip-state.rip-error, & .rip-notice.rip-failed .rip-prose { color: %; } & .team-dot.failed { background-color: $; } & .team-pill.failed { color: %; background-color: alpha($, 0.16); }" },
    .{ "toolDiffAdded", "& .rip-plus, & .rip-add .rip-sign { color: %; } & .rip-diff > .rip-add { background-color: alpha($, 0.105); }" },
    .{ "toolDiffRemoved", "& .rip-minus, & .rip-del .rip-sign { color: %; } & .rip-diff > .rip-del { background-color: alpha($, 0.105); }" },
};
/// The same for who a name belongs to, which `#` is the class of.
const name_rules = "& .team-face# { background-color: %; } & .rip-name# { color: %; } & .rip-notice# { background-color: alpha(%, 0.08); }";
const last_rules = "& .team-place.team-selected .rip-name, & .team-place.team-selected .team-draft { color: @view_fg_color; }";
/// The shade behind code is made for dark panes. On light ones it would take the contrast away.
const light_rules = "& .rip-row .md-code, & .rip-output { background-color: alpha(black, 0.05); } & .team-sidebar { background: alpha(black, 0.045); } & .team-badge.asks { color: mix(@view_fg_color, black, 0.6); }" ++
    // So would the shadow of the prompt on the cards that come out from under it.
    " & .rip-menu { background: linear-gradient(to top, alpha(black, 0.13), alpha(black, 0.04) 7px, transparent 18px), mix(@view_bg_color, @view_fg_color, 0.055); }";
const code_tokens = [_]struct { []const u8, syntax.Token }{
    .{ "syntaxKeyword", .keyword },  .{ "syntaxString", .string }, .{ "syntaxNumber", .number },
    .{ "syntaxComment", .comment },  .{ "syntaxFunction", .name }, .{ "syntaxType", .type },
    .{ "syntaxType", .primitive },   .{ "toolDiffAdded", .added }, .{ "toolDiffRemoved", .removed },
};

/// The twelve that rip gives its agents in the terminal.
const name_colors = [_]u8{ 39, 208, 41, 170, 220, 203, 44, 141, 149, 175, 67, 180 };

pub const Theme = struct {
    tv: *termview.TermView,
    root: *Widget,
    provider: *gtk.CssProvider,
    class: [24:0]u8 = @splat(0),
    /// What rip sent, and the colors around it at that time.
    source: []u8 = &.{},
    generation: usize = 0,
    /// Changes with the colors that are part of a text and not of its style.
    revision: u64 = 0,
    style: u64 = 0,
    background: u32 = 0,
    palette: [256]u32 = stream.builtin_palette,
    /// Sorted, as an older rip sends them in another order each time.
    names: std.StringArrayHashMapUnmanaged(Rgb) = .empty,
    link: ?Rgb = null,
    accent: ?Rgb = null,
    code: ?Rgb = null,
    /// How inline code begins.
    code_style: [160:0]u8 = @splat(0),
    syntax: syntax.Colors = .initFill(null),

    pub fn init(tv: *termview.TermView, root: *Widget) Theme {
        const Count = struct {
            var next: usize = 0;
        };
        Count.next += 1;
        var self = Theme{ .tv = tv, .root = root, .provider = gtk.CssProvider.new() };
        _ = std.fmt.bufPrint(&self.class, "rip-{d}", .{Count.next}) catch unreachable;
        root.addCssClass(&self.class);
        // Above the rules that all panes share.
        gtk.StyleContext.addProviderForDisplay(root.getDisplay(), self.provider.as(gtk.StyleProvider), gtk.STYLE_PROVIDER_PRIORITY_USER + 1);
        return self;
    }

    pub fn deinit(self: *Theme) void {
        gtk.StyleContext.removeProviderForDisplay(self.root.getDisplay(), self.provider.as(gtk.StyleProvider));
        self.provider.as(gobject.Object).unref();
        self.forget();
        self.names.deinit(gpa);
        gpa.free(self.source);
    }

    const ByName = struct {
        names: []const []const u8,

        pub fn lessThan(self: @This(), a: usize, b: usize) bool {
            return std.mem.lessThan(u8, self.names[a], self.names[b]);
        }
    };

    fn forget(self: *Theme) void {
        for (self.names.keys()) |name| gpa.free(name);
        self.names.clearRetainingCapacity();
    }

    /// The app's own colors changed since the last frame.
    pub fn stale(self: *const Theme) bool {
        return self.generation != document.theme_generation;
    }

    /// Whether texts that are already there have other colors now.
    pub fn update(self: *Theme, frame: json.Value) !bool {
        const theme = json.get(frame, "theme");
        const source = try std.json.Stringify.valueAlloc(gpa, theme orelse .null, .{});
        if (!self.stale() and std.mem.eql(u8, source, self.source)) {
            gpa.free(source);
            return false;
        }
        gpa.free(self.source);
        self.source = source;
        self.generation = document.theme_generation;
        if (self.tv.server.streams.get(self.tv.block_id)) |s| self.palette = s.palette();
        var rgba: gdk.RGBA = undefined;
        self.background = if (self.root.getStyleContext().lookupColor("view_bg_color", &rgba) != 0) Rgb.fromRgba(&rgba).pack() else 0x1e1e1e;

        const colors = json.get(theme, "colors");
        self.link = self.readable(self.color(colors, "mdLink"));
        self.accent = self.readable(self.color(colors, "accent"));
        self.code = self.readable(self.color(colors, "mdCode"));
        for (code_tokens) |token| self.syntax.set(token[1], self.readable(self.color(colors, token[0])));
        self.code_style = @splat(0);
        // A color of its own sets code apart. Without one it needs a background.
        _ = if (self.code) |c| std.fmt.bufPrint(&self.code_style, "<span weight=\"medium\" foreground=\"{f}\">", .{c}) catch unreachable
        else std.fmt.bufPrint(&self.code_style, "<span weight=\"medium\" background=\"#808080\" background_alpha=\"15%\">", .{}) catch unreachable;
        self.forget();
        if (json.get(theme, "names")) |names| if (names == .object) {
            var it = names.object.iterator();
            while (it.next()) |entry| {
                const c = self.readable(self.color(names, entry.key_ptr.*)) orelse continue;
                const name = try gpa.dupe(u8, entry.key_ptr.*);
                errdefer gpa.free(name);
                try self.names.put(gpa, name, c);
            }
            self.names.sort(ByName{ .names = self.names.keys() });
        };
        try self.writeRules(theme, colors);

        var hash = std.hash.Wyhash.init(1);
        hash.update(&self.code_style);
        hash.update(std.mem.asBytes(&self.background));
        for ([_]?Rgb{ self.link, self.accent }) |c| std.hash.autoHash(&hash, if (c) |ink| ink.pack() else 0);
        for (self.syntax.values) |c| std.hash.autoHash(&hash, if (c) |ink| ink.pack() else 0);
        for (self.names.keys(), self.names.values()) |name, c| {
            hash.update(name);
            std.hash.autoHash(&hash, c.pack());
        }
        const was = self.revision;
        self.revision = hash.final();
        return was != 0 and was != self.revision;
    }

    /// `#rrggbb`, or the number of one of the terminal's colors.
    fn color(self: *const Theme, from: ?json.Value, name: []const u8) ?Rgb {
        const value = json.get(from, name) orelse return null;
        return switch (value) {
            .string => |text| if (stream.hex(text) != 0) Rgb.of(stream.hex(text)) else null,
            .integer => |n| if (n >= 0 and n < 256) Rgb.of(self.palette[@intCast(n)]) else null,
            else => null,
        };
    }

    fn light(self: *const Theme) bool {
        return termview.contrast(0, self.background) > termview.contrast(0xffffff, self.background);
    }

    /// As close to this color as text can be on the pane's background.
    fn readable(self: *const Theme, c: ?Rgb) ?Rgb {
        const from = c orelse return null;
        const far = Rgb.of(if (self.light()) 0 else 0xffffff);
        for (0..20) |i| {
            const ink = from.mix(far, @as(f64, @floatFromInt(i)) / 20);
            if (termview.contrast(ink.pack(), self.background) >= 4.5) return ink;
        }
        return far;
    }

    fn writeRules(self: *Theme, theme: ?json.Value, colors: ?json.Value) !void {
        var out: std.Io.Writer.Allocating = .init(gpa);
        defer out.deinit();
        const w = &out.writer;
        for (rules) |rule| if (self.color(colors, rule[0])) |c| try self.write(w, rule[1], c, "");
        if (self.color(theme, "thinking")) |c| try self.write(w, "& .rip-level { color: %; }", c, "");
        var buf: [24]u8 = undefined;
        for (name_colors, 0..) |n, i|
            try self.write(w, name_rules, Rgb.of(self.palette[n]), std.fmt.bufPrint(&buf, "by-n{d}", .{i}) catch unreachable);
        var it = self.names.iterator();
        while (it.next()) |entry| try self.write(w, name_rules, entry.value_ptr.*, classOf(&buf, entry.key_ptr.*));
        if (self.names.get("you")) |c| try self.write(w, "& .rip-user { background-color: alpha($, 0.1); }", c, "");
        try self.write(w, last_rules, Rgb.of(0), "");
        if (self.light()) try self.write(w, light_rules, Rgb.of(0), "");
        try w.writeByte(0);
        const hash = std.hash.Wyhash.hash(0, out.written());
        if (hash == self.style) return;
        self.style = hash;
        self.provider.loadFromString(@ptrCast(out.written().ptr));
    }

    fn write(self: *const Theme, w: *std.Io.Writer, rule: []const u8, c: Rgb, person_class: []const u8) !void {
        const ink = self.readable(c).?;
        for (rule) |char| switch (char) {
            '&' => try w.print(".{s}", .{std.mem.sliceTo(&self.class, 0)}),
            '$' => try w.print("{f}", .{c}),
            '%' => try w.print("{f}", .{ink}),
            '#' => try w.print(".{s}", .{person_class}),
            else => try w.writeByte(char),
        };
        try w.writeByte('\n');
    }

    /// Colors what no style can reach: the names of agents in a text, and code in one that
    /// is shown as it was typed.
    pub fn paint(self: *const Theme, w: *Widget) void {
        self.walk(w, false);
    }

    fn walk(self: *const Theme, w: *Widget, markdown: bool) void {
        if (w.hasCssClass("md-code") != 0 or w.hasCssClass("rip-diff") != 0) return;
        if (gobject.ext.cast(gtk.Label, w)) |label| {
            if (markdown or w.hasCssClass("rip-prose") != 0) self.words(label, !markdown);
            if (w.hasCssClass("rip-agents") != 0) self.addressee(label);
            return;
        }
        const inside = markdown or w.hasCssClass("renux-markdown") != 0;
        var child = w.getFirstChild();
        while (child) |c| : (child = c.getNextSibling()) self.walk(c, inside);
    }

    fn words(self: *const Theme, label: *gtk.Label, plain: bool) void {
        const text = std.mem.span(label.getText());
        var ink = Ink{ .label = label };
        defer ink.apply();
        var i: usize = 0;
        while (std.mem.findAnyPos(u8, text, i, if (plain) "@`" else "@")) |at| {
            i = at + 1;
            if (text[at] == '`') {
                const end = codeEnd(text, at) orelse {
                    while (i < text.len and text[i] == '`') i += 1;
                    continue;
                };
                if (self.code) |c| ink.add(at, end, c);
                i = end;
            } else if (mention(text, at)) |name| {
                i = at + 1 + name.len;
                if (self.names.get(name) orelse self.link) |c| if (!ink.isCode(at)) ink.add(at, i, c);
            }
        }
    }

    /// The names in a line such as "main, builder", which has nothing else.
    pub fn members(self: *const Theme, label: *gtk.Label) void {
        const text = std.mem.span(label.getText());
        // New attributes lay the page out again, also when they are the same.
        const now = std.hash.Wyhash.hash(self.revision, text);
        const seen: *u64 = @ptrCast(@alignCast(label.as(gobject.Object).getData("rip-members") orelse blk: {
            const new = glib.malloc0(@sizeOf(u64)).?;
            label.as(gobject.Object).setDataFull("rip-members", new, &glib.free);
            break :blk new;
        }));
        if (seen.* == now) return;
        seen.* = now;
        label.setAttributes(null);
        var ink = Ink{ .label = label };
        defer ink.apply();
        var it = std.mem.splitSequence(u8, text, ", ");
        while (it.next()) |name| if (self.names.get(name)) |c| {
            const start = @intFromPtr(name.ptr) - @intFromPtr(text.ptr);
            ink.add(start, start + name.len, c);
        };
    }

    /// "Messaged builder  Fix the tests": the name before the two spaces.
    fn addressee(self: *const Theme, label: *gtk.Label) void {
        const text = std.mem.span(label.getText());
        var ink = Ink{ .label = label };
        defer ink.apply();
        var it = std.mem.tokenizeAny(u8, std.mem.sliceTo(text[0 .. std.mem.find(u8, text, "  ") orelse text.len], '\n'), " ,");
        while (it.next()) |name| if (self.names.get(name)) |c| ink.add(it.index - name.len, it.index, c);
    }
};

/// Collects the colors of a label, on top of those that it has.
const Ink = struct {
    label: *gtk.Label,
    attrs: ?*pango.AttrList = null,

    fn add(ink: *Ink, start: usize, end: usize, c: Rgb) void {
        const attrs = ink.attrs orelse pango.AttrList.copy(ink.label.getAttributes()) orelse pango.AttrList.new();
        ink.attrs = attrs;
        const v = c.pack();
        const attr = pango.attrForegroundNew(@intCast((v >> 16) * 257), @intCast(((v >> 8) & 255) * 257), @intCast((v & 255) * 257));
        attr.f_start_index = @intCast(start);
        attr.f_end_index = @intCast(end);
        attrs.insert(attr);
    }

    /// Code in Markdown has a font of its own, and `@types/node` in it is no name.
    fn isCode(ink: *Ink, at: usize) bool {
        const attrs = ink.label.getLayout().getAttributes() orelse return false;
        const it = attrs.getIterator();
        defer it.destroy();
        while (true) {
            var start: c_int = 0;
            var end: c_int = 0;
            it.range(&start, &end);
            if (at < end) return it.get(.family) != null;
            if (it.next() == 0) return false;
        }
    }

    fn apply(ink: *Ink) void {
        const attrs = ink.attrs orelse return;
        ink.label.setAttributes(attrs);
        attrs.unref();
    }
};

/// The name after this `@`, by the same rule as rip's.
fn mention(text: []const u8, at: usize) ?[]const u8 {
    if (at > 0 and std.mem.findScalar(u8, " \t\r\n(", text[at - 1]) == null) return null;
    var end = at + 1;
    while (end < text.len and (std.ascii.isAlphanumeric(text[end]) or text[end] == '-' or text[end] == '_')) end += 1;
    return if (end > at + 1) text[at + 1 .. end] else null;
}

/// Behind the backtick that ends this code, which is on the same line.
fn codeEnd(text: []const u8, at: usize) ?usize {
    const end = std.mem.findAnyPos(u8, text, at + 1, "`\n") orelse return null;
    return if (text[end] == '`' and end > at + 1) end + 1 else null;
}

/// Marks what shows this name or wears its color.
pub fn person(w: *Widget, name: []const u8) void {
    const old = w.getCssClasses();
    defer glib.strfreev(@ptrCast(old));
    for (std.mem.span(@as([*:null]const ?[*:0]const u8, @ptrCast(old)))) |class|
        if (std.mem.startsWith(u8, std.mem.span(class.?), "by-")) w.removeCssClass(class.?);
    if (name.len == 0) return;
    var buf: [24]u8 = undefined;
    w.addCssClass(classOf(&buf, name));
    w.addCssClass(std.fmt.bufPrintSentinel(&buf, "by-n{d}", .{spare(name)}, 0) catch return);
}

/// Which of the twelve has a name that rip doesn't tell the color of. It follows from the
/// name, and only moves on where another name was first.
fn spare(name: []const u8) usize {
    const Taken = struct {
        var by: [name_colors.len]?u64 = @splat(null);
    };
    const hash = std.hash.Wyhash.hash(0, name);
    const first = hash % name_colors.len;
    for (0..name_colors.len) |i| {
        const at = (first + i) % name_colors.len;
        if (Taken.by[at] == null) Taken.by[at] = hash;
        if (Taken.by[at] == hash) return at;
    }
    return first;
}

fn classOf(buf: *[24]u8, name: []const u8) [:0]const u8 {
    return std.fmt.bufPrintSentinel(buf, "by-{x}", .{std.hash.Wyhash.hash(0, name)}, 0) catch unreachable;
}

test "rip agents without a known color share none until there are more than twelve" {
    var used: [name_colors.len]bool = @splat(false);
    var buf: [16]u8 = undefined;
    for (0..name_colors.len) |i| {
        const name = try std.fmt.bufPrint(&buf, "agent{d}", .{i});
        const at = spare(name);
        try std.testing.expect(!used[at]);
        used[at] = true;
        try std.testing.expectEqual(at, spare(name));
    }
    try std.testing.expectEqual(spare("another"), spare("another"));
}

test "rip mentions follow the terminal's rule" {
    const text = "(@builder) a@b.c @ and @x-1, @";
    try std.testing.expectEqualStrings("builder", mention(text, 1).?);
    try std.testing.expect(mention(text, 12) == null);
    try std.testing.expect(mention(text, 17) == null);
    try std.testing.expectEqualStrings("x-1", mention(text, 23).?);
    try std.testing.expect(mention(text, text.len - 1) == null);
}

test "rip code as it was typed ends on its line" {
    try std.testing.expectEqual(5, codeEnd("`a b` c", 0).?);
    try std.testing.expect(codeEnd("```sh\nls```", 0) == null);
    try std.testing.expect(codeEnd("`a\nb`", 0) == null);
}
