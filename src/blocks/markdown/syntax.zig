//! Color the existing label, never code-as-markup. Tree-sitter node offsets and
//! Pango ranges are both UTF-8 byte indices.
const std = @import("std");
const gtk = @import("gtk");
const gdk = @import("gdk");
const glib = @import("glib");
const pango = @import("pango");
const ts = @import("tree_sitter");
const Rgb = @import("../../theme/theme.zig").Rgb;

pub fn highlight(label: *gtk.Label, source: []const u8, lang: []const u8) void {
    if (source.len == 0 or source.len > 16 * 1024) return;
    const name = language(lang) orelse return;
    var library: ?*anyopaque = null;
    defer if (library) |lib| {
        _ = std.c.dlclose(lib);
    };
    const parser = ts.ts_parser_new() orelse return;
    defer ts.ts_parser_delete(parser);
    library = load(parser, name) orelse return;
    const tree = parse(parser, source) orelse return;
    defer ts.ts_tree_delete(tree);

    const colors = palette(label.as(gtk.Widget).getStyleContext());
    const attrs = pango.AttrList.copy(label.getAttributes()) orelse pango.AttrList.new();
    defer attrs.unref();
    var cursor = ts.ts_tree_cursor_new(ts.ts_tree_root_node(tree));
    defer ts.ts_tree_cursor_delete(&cursor);
    var ranges: usize = 0;
    for (0..8192) |_| {
        const node = ts.ts_tree_cursor_current_node(&cursor);
        const start = ts.ts_node_start_byte(node);
        const end = ts.ts_node_end_byte(node);
        if (token(node, &cursor)) |kind| {
            // Whole tokens (e.g. quoted strings) own their children too.
            if (start < end and end <= source.len) {
                if (ranges == 2048) return;
                const rgb = colors.get(kind).pack();
                const attr = pango.attrForegroundNew(
                    @intCast((rgb >> 16) * 257),
                    @intCast(((rgb >> 8) & 255) * 257),
                    @intCast((rgb & 255) * 257),
                );
                attr.f_start_index = start;
                attr.f_end_index = end;
                attrs.insert(attr);
                ranges += 1;
            }
        } else if (ts.ts_tree_cursor_goto_first_child(&cursor)) continue;
        while (!ts.ts_tree_cursor_goto_next_sibling(&cursor)) {
            if (!ts.ts_tree_cursor_goto_parent(&cursor)) {
                if (ranges > 0) label.setAttributes(attrs);
                return;
            }
        }
    }
}

// Only these constants reach dlopen/dlsym, never a document's fence text.
const languages = [_][]const u8{
    "bash sh shell", "c h",       "cpp c++ cxx hpp", "c_sharp cs c#", "css",  "diff patch", "dockerfile docker",
    "elixir ex",     "go golang", "graphql",         "hcl",           "html", "java",       "javascript js jsx",
    "json",          "kotlin kt", "lua",             "nix",           "php",  "python py",  "ruby rb",
    "rust rs",       "sql",       "swift",           "terraform tf",  "toml", "tsx",        "typescript ts",
    "vim vimscript", "yaml yml",  "zig",
};

fn language(lang: []const u8) ?[]const u8 {
    if (lang.len == 0 or lang.len > 16) return null;
    for (languages) |names| {
        var it = std.mem.tokenizeScalar(u8, names, ' ');
        const name = it.next().?;
        if (std.ascii.eqlIgnoreCase(lang, name)) return name;
        while (it.next()) |alias| if (std.ascii.eqlIgnoreCase(lang, alias)) return name;
    }
    return null;
}

fn load(parser: *ts.TSParser, name: []const u8) ?*anyopaque {
    var symbol_buf: [48]u8 = undefined;
    const symbol = std.fmt.bufPrintSentinel(&symbol_buf, "tree_sitter_{s}", .{name}, 0) catch return null;
    var buf: [std.c.PATH_MAX]u8 = undefined;
    var resolved: [std.c.PATH_MAX]u8 = undefined;
    // Distribution packages commonly symlink the parser to libtree-sitter-*.so.
    inline for (.{
        "/usr/lib/tree_sitter/{s}.so",
        "/usr/lib/libtree-sitter-{s}.so",
        "/usr/share/nvim/runtime/parser/{s}.so",
        "/usr/lib/nvim/parser/{s}.so",
    }) |pattern| {
        const path = std.fmt.bufPrintSentinel(&buf, pattern, .{name}, 0) catch return null;
        if (std.c.realpath(path, &resolved)) |p| {
            if (open(parser, std.mem.span(p), symbol, 0)) |lib| return lib;
        }
    }

    // Use only the account's standard Neovim site, not HOME, XDG paths,
    // editor config, queries or any of the project's files.
    const uid = std.c.getuid();
    if (uid != std.c.geteuid()) return null;
    var pw: std.c.passwd = undefined;
    var result: ?*std.c.passwd = null;
    if (std.c.getpwuid_r(uid, &pw, &resolved, resolved.len, &result) != 0 or result == null) return null;
    const home = std.mem.span(pw.dir orelse return null);
    const path = std.fmt.bufPrintSentinel(&buf, "{s}/.local/share/nvim/site/parser/{s}.so", .{ home, name }, 0) catch return null;
    return open(parser, path, symbol, uid);
}

fn open(parser: *ts.TSParser, path: [:0]u8, symbol: [:0]const u8, uid: std.c.uid_t) ?*anyopaque {
    if (!trusted(path, uid)) return null;
    const lib = std.c.dlopen(path, .{ .NOW = true }) orelse return null;
    const Grammar = *const fn () callconv(.c) ?*const ts.TSLanguage;
    if (std.c.dlsym(lib, symbol)) |p| {
        const grammar: Grammar = @ptrCast(@alignCast(p));
        if (grammar()) |g| if (ts.ts_parser_set_language(parser, g)) return lib;
    }
    _ = std.c.dlclose(lib);
    return null;
}

// Reject symlinks and writable or foreign-owned components, not just files.
fn trusted(path: [:0]u8, uid: std.c.uid_t) bool {
    if (!std.mem.startsWith(u8, path, "/")) return false;
    for (1..path.len + 1) |i| {
        if (i != path.len and path[i] != '/') continue;
        const saved = path[i];
        path[i] = 0;
        defer path[i] = saved;
        var st: ts.struct_stat = undefined;
        if (ts.lstat(path.ptr, &st) != 0 or (st.st_uid != 0 and st.st_uid != uid) or st.st_mode & 0o022 != 0) return false;
        if (i == path.len) return std.c.S.ISREG(st.st_mode);
        if (!std.c.S.ISDIR(st.st_mode)) return false;
    }
    return false;
}

fn parse(parser: *ts.TSParser, source: []const u8) ?*ts.TSTree {
    const budget = 6000; // microseconds on GTK's thread
    if (!@hasDecl(ts, "ts_parser_parse_with_options")) {
        ts.ts_parser_set_timeout_micros(parser, budget);
        return ts.ts_parser_parse_string(parser, null, source.ptr, @intCast(source.len));
    }
    const Input = struct {
        bytes: []const u8,
        deadline: i64,

        fn read(data: ?*anyopaque, at: u32, _: ts.TSPoint, len: [*c]u32) callconv(.c) [*c]const u8 {
            const input: *@This() = @ptrCast(@alignCast(data.?));
            len.* = @intCast(input.bytes.len -| at);
            return if (len.* == 0) null else input.bytes.ptr + at;
        }

        fn expired(state: [*c]ts.TSParseState) callconv(.c) bool {
            const input: *@This() = @ptrCast(@alignCast(state.*.payload.?));
            return glib.getMonotonicTime() >= input.deadline;
        }
    };
    var input = Input{ .bytes = source, .deadline = glib.getMonotonicTime() + budget };
    return ts.ts_parser_parse_with_options(parser, null, .{
        .payload = &input,
        .read = Input.read,
        .encoding = ts.TSInputEncodingUTF8,
    }, .{ .payload = &input, .progress_callback = Input.expired });
}

const Token = enum { keyword, string, number, comment, name };

// Work directly from syntax nodes, without requiring a specific editor's
// highlight queries, Lua predicates or injection support.
fn token(node: ts.TSNode, cursor: *ts.TSTreeCursor) ?Token {
    const kind = std.mem.span(ts.ts_node_type(node));
    if (!ts.ts_node_is_named(node)) return if (kind.len > 0 and std.ascii.isAlphabetic(kind[0])) .keyword else null;
    if (std.mem.endsWith(u8, kind, "comment")) return .comment;
    if (std.mem.startsWith(u8, kind, "keyword_")) return .keyword;
    if (std.mem.endsWith(u8, kind, "string") or std.mem.find(u8, kind, "string_") != null) return .string;
    inline for (.{ "integer", "float", "number" }) |prefix| {
        if (std.mem.startsWith(u8, kind, prefix)) return .number;
    }
    if (std.mem.eql(u8, kind, "identifier")) {
        const field = ts.ts_tree_cursor_current_field_name(cursor);
        if (field != null and (std.mem.eql(u8, std.mem.span(field), "function") or std.mem.eql(u8, std.mem.span(field), "name"))) return .name;
    }
    return std.StaticStringMap(Token).initComptime(.{
        .{ "keyword", .keyword },    .{ "primitive_type", .keyword },   .{ "builtin_type", .keyword },  .{ "tag_name", .keyword },
        .{ "true", .number },        .{ "false", .number },             .{ "null", .number },           .{ "nil", .number },
        .{ "boolean", .number },     .{ "boolean_literal", .number },   .{ "boolean_scalar", .number }, .{ "bool_lit", .number },
        .{ "int_literal", .number }, .{ "char_literal", .string },      .{ "rune_literal", .string },   .{ "literal", .string },
        .{ "addition", .string },    .{ "deletion", .name },            .{ "type_identifier", .name },  .{ "builtin_identifier", .name },
        .{ "command_name", .name },  .{ "property_identifier", .name }, .{ "attribute_name", .name },
    }).get(kind);
}

fn palette(ctx: *gtk.StyleContext) std.EnumArray(Token, Rgb) {
    const fg = color(ctx, "view_fg_color", Rgb.of(0xcccccc));
    const bg = color(ctx, "view_bg_color", Rgb.of(0x222222));
    return .init(.{
        .keyword = tint(ctx, "accent_color", fg, bg),
        .string = tint(ctx, "success_color", fg, bg),
        .number = tint(ctx, "warning_color", fg, bg),
        .name = tint(ctx, "error_color", fg, bg),
        .comment = bg.mix(fg, 0.66),
    });
}

// Some terminal palettes put e.g. yellow very close to the background.
fn tint(ctx: *gtk.StyleContext, name: [*:0]const u8, fg: Rgb, bg: Rgb) Rgb {
    const ink = color(ctx, name, fg).mix(fg, 0.23);
    if (@abs(ink.luma() - bg.luma()) < @abs(fg.luma() - bg.luma()) / 2) return ink.mix(fg, 0.45);
    return ink;
}

fn color(ctx: *gtk.StyleContext, name: [*:0]const u8, fallback: Rgb) Rgb {
    var rgba: gdk.RGBA = undefined;
    return if (ctx.lookupColor(name, &rgba) != 0) Rgb.fromRgba(&rgba) else fallback;
}

test "Markdown fence labels only select known grammars" {
    try std.testing.expectEqualStrings("cpp", language("C++").?);
    try std.testing.expectEqualStrings("bash", language("SH").?);
    try std.testing.expect(language("../../c") == null);
    try std.testing.expect(language("c\x00junk") == null);
    try std.testing.expect(language("text") == null);
}

test "Markdown GTK integration: Tree-sitter colors byte ranges without replacing code or line height" {
    if (std.c.getenv("RENUX_MARKDOWN_TEST") == null) return error.SkipZigTest;
    @import("adw").init();
    const window = gtk.Window.new();
    defer window.destroy();
    const source = "/* π */ int n = 42;";
    const label = gtk.Label.new(source);
    window.setChild(label.as(gtk.Widget));
    const attrs = pango.AttrList.new();
    defer attrs.unref();
    attrs.insert(pango.attrLineHeightNew(1.15));
    label.setAttributes(attrs);
    highlight(label, source, "unknown");
    try std.testing.expect(label.getAttributes() == attrs);
    const large: [16385]u8 = @splat('x');
    highlight(label, &large, "c");
    try std.testing.expect(label.getAttributes() == attrs);
    highlight(label, source, "c");
    if (label.getAttributes() == attrs) {
        // Distinguish a missing optional grammar from a failed highlighter.
        const parser = ts.ts_parser_new().?;
        const lib = load(parser, "c");
        ts.ts_parser_delete(parser);
        _ = std.c.dlclose(lib orelse return error.SkipZigTest);
        return error.MissingHighlight;
    }
    try std.testing.expectEqualStrings(source, std.mem.span(label.getText()));
    const list = label.getAttributes().?.toString();
    defer glib.free(list);
    try std.testing.expect(std.mem.find(u8, std.mem.span(list), "line-height") != null);
    try std.testing.expect(std.mem.find(u8, std.mem.span(list), "17 19 foreground") != null);
}
