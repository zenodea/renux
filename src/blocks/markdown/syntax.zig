//! Color the existing label, never code-as-markup. Tree-sitter node offsets and
//! Pango ranges are both UTF-8 byte indices.
const std = @import("std");
const builtin = @import("builtin");
const gtk = @import("gtk");
const gdk = @import("gdk");
const glib = @import("glib");
const pango = @import("pango");
const ts = @import("tree_sitter");
const Rgb = @import("../../theme/theme.zig").Rgb;
const gpa = std.heap.c_allocator;

const Range = struct { start: u32, end: u32, kind: Token };
const Colored = struct { language: usize, len: usize, hash: u64, ranges: []const Range };

// A new revision usually changes one fence at most. Remember where the colors of
// recent ones go, not the colors themselves, so a theme change can reuse them.
var recent: [64]?Colored = @splat(null);
var next_recent: usize = 0;

pub fn highlight(label: *gtk.Label, source: []const u8, lang: []const u8) void {
    if (source.len == 0 or source.len > 16 * 1024) return;
    const index = language(lang) orelse return;
    const ranges = colored(index, source) orelse return;
    if (ranges.len == 0) return;
    const colors = palette(label.as(gtk.Widget).getStyleContext());
    const attrs = pango.AttrList.copy(label.getAttributes()) orelse pango.AttrList.new();
    defer attrs.unref();
    for (ranges) |range| {
        const rgb = colors.get(range.kind).pack();
        const attr = pango.attrForegroundNew(
            @intCast((rgb >> 16) * 257),
            @intCast(((rgb >> 8) & 255) * 257),
            @intCast((rgb & 255) * 257),
        );
        attr.f_start_index = range.start;
        attr.f_end_index = range.end;
        attrs.insert(attr);
    }
    label.setAttributes(attrs);
}

/// Whether fences in this language can be colored here. Loads the grammar.
pub fn available(lang: []const u8) bool {
    return load(language(lang) orelse return false) != null;
}

// Borrowed until the next call.
fn colored(index: usize, source: []const u8) ?[]const Range {
    const hash = std.hash.Wyhash.hash(0, source);
    for (recent) |entry| if (entry) |c| {
        if (c.language == index and c.len == source.len and c.hash == hash) return c.ranges;
    };
    const parser = ts.ts_parser_new() orelse return null;
    defer ts.ts_parser_delete(parser);
    if (!ts.ts_parser_set_language(parser, load(index) orelse return null)) return null;
    // Don't remember a parse that ran out of time: the machine may be less busy next time.
    const tree = parse(parser, source) orelse return null;
    defer ts.ts_tree_delete(tree);
    var ranges: std.ArrayList(Range) = .empty;
    collect(&ranges, tree, source.len);
    const owned = ranges.toOwnedSlice(gpa) catch {
        ranges.deinit(gpa);
        return null;
    };
    const slot = &recent[next_recent];
    if (slot.*) |old| gpa.free(old.ranges);
    slot.* = .{ .language = index, .len = source.len, .hash = hash, .ranges = owned };
    next_recent = (next_recent + 1) % recent.len;
    return owned;
}

// Stopping at a limit keeps the colors found so far.
fn collect(ranges: *std.ArrayList(Range), tree: *ts.TSTree, len: usize) void {
    var cursor = ts.ts_tree_cursor_new(ts.ts_tree_root_node(tree));
    defer ts.ts_tree_cursor_delete(&cursor);
    for (0..32 * 1024) |_| {
        const node = ts.ts_tree_cursor_current_node(&cursor);
        if (token(node, &cursor)) |kind| {
            // Whole tokens (e.g. quoted strings) own their children too.
            const start = ts.ts_node_start_byte(node);
            const end = ts.ts_node_end_byte(node);
            if (start < end and end <= len) {
                if (ranges.items.len == 8192) return;
                ranges.append(gpa, .{ .start = start, .end = end, .kind = kind }) catch return;
            }
        } else if (ts.ts_tree_cursor_goto_first_child(&cursor)) continue;
        while (!ts.ts_tree_cursor_goto_next_sibling(&cursor)) {
            if (!ts.ts_tree_cursor_goto_parent(&cursor)) return;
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

fn language(lang: []const u8) ?usize {
    if (lang.len == 0 or lang.len > 16) return null;
    for (languages, 0..) |names, i| {
        var it = std.mem.tokenizeScalar(u8, names, ' ');
        while (it.next()) |alias| if (std.ascii.eqlIgnoreCase(lang, alias)) return i;
    }
    return null;
}

fn grammarName(index: usize) []const u8 {
    return std.mem.sliceTo(languages[index], ' ');
}

// Finding, checking and loading a grammar happens once. It stays loaded.
var grammars: [languages.len]union(enum) { unknown, missing, loaded: *const ts.TSLanguage } = @splat(.unknown);

fn load(index: usize) ?*const ts.TSLanguage {
    switch (grammars[index]) {
        .unknown => {},
        .missing => return null,
        .loaded => |grammar| return grammar,
    }
    const name = grammarName(index);
    if (search(name)) |grammar| {
        grammars[index] = .{ .loaded = grammar };
        return grammar;
    }
    grammars[index] = .missing;
    std.log.debug("no Tree-sitter grammar for {s}; its Markdown fences stay plain", .{name});
    return null;
}

const mac = builtin.os.tag == .macos;
const libraries: []const []const u8 = if (mac) &.{
    "/opt/homebrew/lib",
    "/usr/local/lib",
} else &.{
    "/usr/lib",
    "/usr/lib64",
    "/usr/lib/" ++ @tagName(builtin.cpu.arch) ++ "-linux-gnu",
    "/usr/local/lib",
    "/usr/local/lib64",
    "/run/current-system/sw/lib", // NixOS
};
const in_library = .{
    "{s}/tree_sitter/{s}.so",
    "{s}/libtree-sitter-{s}." ++ (if (mac) "dylib" else "so"),
    "{s}/nvim/parser/{s}.so",
};
const in_share = .{
    "/usr/share/nvim/runtime/parser/{s}.so",
    "/usr/local/share/nvim/runtime/parser/{s}.so",
};
// Use only the account's own Neovim parsers, not HOME, XDG paths, editor
// config, queries or any of the project's files.
const in_home = .{
    "{s}/.local/share/nvim/site/parser/{s}.so",
    "{s}/.local/share/nvim/lazy/nvim-treesitter/parser/{s}.so",
    "{s}/.local/share/nvim/plugged/nvim-treesitter/parser/{s}.so",
    "{s}/.local/share/nvim/site/pack/packer/start/nvim-treesitter/parser/{s}.so",
    "{s}/.nix-profile/lib/nvim/parser/{s}.so",
};

fn search(name: []const u8) ?*const ts.TSLanguage {
    var symbol_buf: [48]u8 = undefined;
    const symbol = std.fmt.bufPrintSentinel(&symbol_buf, "tree_sitter_{s}", .{name}, 0) catch return null;
    var buf: [std.c.PATH_MAX]u8 = undefined;
    const uid = std.c.getuid();
    const own: ?std.c.uid_t = if (uid == std.c.geteuid()) uid else null;
    // Homebrew's files belong to the account that installed it.
    const system: std.c.uid_t = if (mac) own orelse 0 else 0;
    for (libraries) |dir| inline for (in_library) |pattern| {
        const path = std.fmt.bufPrintSentinel(&buf, pattern, .{ dir, name }, 0) catch return null;
        if (open(path, symbol, system)) |grammar| return grammar;
    };
    inline for (in_share) |pattern| {
        const path = std.fmt.bufPrintSentinel(&buf, pattern, .{name}, 0) catch return null;
        if (open(path, symbol, system)) |grammar| return grammar;
    }

    const user = own orelse return null;
    var pw: std.c.passwd = undefined;
    var result: ?*std.c.passwd = null;
    var strings: [4096]u8 = undefined;
    if (std.c.getpwuid_r(user, &pw, &strings, strings.len, &result) != 0 or result == null) return null;
    const home = std.mem.span(pw.dir orelse return null);
    inline for (in_home) |pattern| {
        const path = std.fmt.bufPrintSentinel(&buf, pattern, .{ home, name }, 0) catch return null;
        if (open(path, symbol, user)) |grammar| return grammar;
    }
    return null;
}

fn open(path: []const u8, symbol: [:0]const u8, uid: std.c.uid_t) ?*const ts.TSLanguage {
    var buf: [std.c.PATH_MAX]u8 = undefined;
    const real = trusted(path, uid, &buf) orelse return null;
    const lib = std.c.dlopen(real, .{ .NOW = true }) orelse return null;
    const Grammar = *const fn () callconv(.c) ?*const ts.TSLanguage;
    if (std.c.dlsym(lib, symbol)) |p| {
        const grammar: Grammar = @ptrCast(@alignCast(p));
        if (grammar()) |g| if (ts.ts_parser_new()) |parser| {
            defer ts.ts_parser_delete(parser);
            if (ts.ts_parser_set_language(parser, g)) return g; // Its version matches this Tree-sitter.
        };
    }
    _ = std.c.dlclose(lib);
    return null;
}

// Reject writable or foreign-owned components, not just files. Distributions,
// Homebrew, Nix and dotfile managers all use links. Follow each one here rather
// than with realpath: a link in someone else's folder, met on the way, could
// lead to files that they had added to the Nix store, where root owns them all.
fn trusted(path: []const u8, uid: std.c.uid_t, real: *[std.c.PATH_MAX]u8) ?[:0]u8 {
    var todo_buf: [std.c.PATH_MAX]u8 = undefined;
    var todo: []const u8 = std.fmt.bufPrint(&todo_buf, "{s}", .{path}) catch return null;
    if (!std.mem.startsWith(u8, todo, "/")) return null;
    var len: usize = 0; // What is checked so far has no links left in it.
    var links: usize = 0;
    while (todo.len != 0) {
        const name = todo[0 .. std.mem.findScalar(u8, todo, '/') orelse todo.len];
        todo = todo[@min(name.len + 1, todo.len)..];
        if (name.len == 0 or std.mem.eql(u8, name, ".")) continue;
        if (std.mem.eql(u8, name, "..")) {
            len = std.mem.findScalarLast(u8, real[0..len], '/') orelse 0;
            continue;
        }
        const parent = len;
        if (len + name.len + 2 > real.len) return null;
        real[len] = '/';
        @memcpy(real[len + 1 ..][0..name.len], name);
        len += name.len + 1;
        real[len] = 0;
        const part = real[0..len :0];
        var st: ts.struct_stat = undefined;
        if (ts.lstat(part.ptr, &st) != 0 or (st.st_uid != 0 and st.st_uid != uid)) return null;
        if (std.c.S.ISLNK(st.st_mode)) {
            links += 1;
            var target: [std.c.PATH_MAX]u8 = undefined;
            const n = std.math.cast(usize, std.c.readlink(part.ptr, &target, target.len)) orelse return null;
            if (n == 0 or links > 32 or n + 1 + todo.len > target.len) return null;
            target[n] = '/';
            @memcpy(target[n + 1 ..][0..todo.len], todo);
            const total = n + 1 + todo.len;
            @memcpy(todo_buf[0..total], target[0..total]);
            todo = todo_buf[0..total];
            len = if (target[0] == '/') 0 else parent;
            continue;
        }
        const folder = std.c.S.ISDIR(st.st_mode);
        if (st.st_mode & 0o022 != 0 and !(folder and shared(part, st.st_mode, st.st_gid))) return null;
        if (!folder) return if (todo.len == 0 and std.c.S.ISREG(st.st_mode)) part else null;
    }
    return null;
}

// Nix's builders can add to its store, which is sticky, but can't replace what
// is there. No other sticky folder will do. macOS administrators can write to
// Homebrew's folders, from which Renux loads GTK itself.
fn shared(folder: []const u8, mode: u32, group: u32) bool {
    if (std.mem.eql(u8, folder, "/nix/store")) return mode & 0o1000 != 0;
    return mac and group == 80 and mode & 0o002 == 0;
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
    try std.testing.expectEqualStrings("cpp", grammarName(language("C++").?));
    try std.testing.expectEqualStrings("bash", grammarName(language("SH").?));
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
        return if (available("c")) error.MissingHighlight else error.SkipZigTest;
    }
    try std.testing.expectEqualStrings(source, std.mem.span(label.getText()));
    const list = label.getAttributes().?.toString();
    defer glib.free(list);
    try std.testing.expect(std.mem.find(u8, std.mem.span(list), "line-height") != null);
    try std.testing.expect(std.mem.find(u8, std.mem.span(list), "17 19 foreground") != null);

    // A long fence keeps its colors.
    const a = std.testing.allocator;
    var long: std.ArrayList(u8) = .empty;
    defer long.deinit(a);
    for (0..400) |i| try long.print(a, "int f{d}(void) {{ return {d}; }}\n", .{ i, i });
    try long.append(a, 0);
    const text = long.items[0 .. long.items.len - 1 :0];
    label.setText(text);
    label.setAttributes(attrs);
    highlight(label, text, "c");
    const all = label.getAttributes().?.toString();
    defer glib.free(all);
    const last = std.mem.findLast(u8, text, "return").?;
    var buf: [48]u8 = undefined;
    try std.testing.expect(std.mem.find(u8, std.mem.span(all), "0 3 foreground") != null);
    try std.testing.expect(std.mem.find(u8, std.mem.span(all), try std.fmt.bufPrint(&buf, "{d} {d} foreground", .{ last, last + 6 })) != null);
}
