//! Native Markdown for a read-only block. md4c supplies structure, not HTML:
//! only the fixed inline styles below ever become GtkLabel markup. Navigation
//! and media are opt-in host callbacks; the renderer never fetches resources.
const std = @import("std");
const gtk = @import("gtk");
const gdk = @import("gdk");
const glib = @import("glib");
const gobject = @import("gobject");
const pango = @import("pango");
const md = @import("md4c");
const Hooks = @import("hooks.zig").Hooks;
const media_files = @import("media.zig");
const syntax = @import("syntax.zig");
const math = @import("math.zig");
const Figure = @import("passages.zig").Figure;

/// Object data on a label: the names of the HTML anchors just before or in it.
pub const anchor_key = "renux-anchor";
/// The transport caps documents at this. Text from elsewhere is cut to it.
pub const max_bytes = 128 * 1024;
/// The most blocks that get widgets. A text with more is shown as source.
pub const max_blocks = 2048;
/// Every cell is a widget. A wider table is shown as source.
pub const max_columns = 32;

/// Whether a table gets its widgets. One that is too wide, or would use up the blocks of the rest
/// of the document and replace all of it with source, is shown as source and costs one block.
pub fn tableFits(detail: *const md.MD_BLOCK_TABLE_DETAIL, blocks_left: usize) bool {
    const needed = (@as(usize, detail.col_count) + 1) * (@as(usize, detail.head_row_count) + detail.body_row_count);
    return detail.col_count <= max_columns and needed + needed / 8 + 2 <= blocks_left;
}

pub fn render(text: []const u8) *gtk.Widget {
    return renderWith(text, .{});
}

pub fn renderWith(text: []const u8, hooks: Hooks) *gtk.Widget {
    var arena = std.heap.ArenaAllocator.init(std.heap.c_allocator);
    defer arena.deinit();
    const bounded = text[0..@min(text.len, max_bytes)];
    const clean = @import("sections.zig").withoutComments(arena.allocator(), bounded) catch bounded;
    const page = renderPart(clean, hooks, compactLists(clean), "");
    if (text.len > bounded.len) warn(page, std.fmt.comptimePrint("Markdown size limit reached. Showing only the first {d} KiB.", .{max_bytes / 1024}));
    return page;
}

pub fn compactLists(text: []const u8) bool {
    return std.mem.countScalar(u8, text, '\n') >= 1024;
}

pub fn warn(page: *gtk.Widget, message: [*:0]const u8) void {
    if (page.getFirstChild()) |child| if (child.hasCssClass("warning") != 0) return;
    const warning = gtk.Label.new(message);
    warning.setWrap(1);
    warning.setXalign(0);
    warning.as(gtk.Widget).addCssClass("warning");
    gobject.ext.cast(gtk.Box, page).?.prepend(warning.as(gtk.Widget));
}

/// `definitions` are the document's link definitions, which show nothing.
pub fn renderPart(text: []const u8, hooks: Hooks, long_document: bool, definitions: []const u8) *gtk.Widget {
    const box = if (hooks.box) |new| new() else gtk.Box.new(.vertical, 14);
    const root = box.as(gtk.Widget);
    installCss(root.getDisplay());
    root.addCssClass("renux-markdown");
    if (text.len == 0) return root;

    // Keep the transport's bound here too, and replace embedded NULs and
    // invalid UTF-8 before handing text to GTK.
    // Definitions go first: after an unclosed fence they would show as code.
    const joined = glib.String.new(null);
    defer _ = joined.free(1);
    if (definitions.len != 0) _ = joined.appendLen(@ptrCast(definitions.ptr), @intCast(definitions.len)).append("\n\n");
    const lead = joined.f_len;
    _ = joined.appendLen(@ptrCast(text.ptr), @intCast(@min(text.len, max_bytes)));
    const valid = glib.utf8MakeValid(joined.f_str.?, @intCast(joined.f_len));
    defer glib.free(valid);
    var arena = std.heap.ArenaAllocator.init(std.heap.c_allocator);
    defer arena.deinit();
    const source: math.Text = math.extract(arena.allocator(), std.mem.span(valid), lead) catch .{ .bytes = std.mem.span(valid) };
    const clean = source.bytes;
    const parser: md.MD_PARSER = .{
        .flags = md.MD_FLAG_NOHTMLBLOCKS | md.MD_FLAG_TABLES | md.MD_FLAG_TASKLISTS | md.MD_FLAG_STRIKETHROUGH | md.MD_FLAG_PERMISSIVEURLAUTOLINKS,
        .enter_block = Renderer.enterBlock,
        .leave_block = Renderer.leaveBlock,
        .enter_span = Renderer.enterSpan,
        .leave_span = Renderer.leaveSpan,
        .text = Renderer.writeText,
    };
    var r: Renderer = .{
        .buf = glib.String.new(null),
        .media_text = glib.String.new(null),
        .anchors = glib.String.new(null),
        .source = source,
        .current = .{ .box = box },
        .hooks = hooks,
        .compact_lists = long_document,
    };
    // md4c text spans point into clean; synthetic breaks may point elsewhere.
    // Resolve the requested source position once, before wrapping or styling.
    if (hooks.jump) |jump| if (jump.label == null) {
        var lines = std.mem.splitAny(u8, clean[lead..], &math.line_ends);
        var line = hooks.first_line;
        while (line < jump.line and lines.next() != null) line += 1;
        if (lines.index) |pos| r.source_start = @intFromPtr(clean.ptr + lead + pos);
        r.source_end = @intFromPtr(clean.ptr) + clean.len;
    };
    defer r.quoted.deinit(std.heap.c_allocator);
    defer _ = r.anchors.free(1);
    defer _ = r.media_text.free(1);
    defer _ = r.buf.free(1);
    if (md.md_parse(clean.ptr, @intCast(clean.len), &parser, &r) != 0) {
        // A small file can describe thousands of empty cells, nested quotes
        // or links. Fall back to selectable source instead of a partial page.
        if (hooks.jump) |jump| if (jump.label) |l| {
            if (l.as(gtk.Widget).isAncestor(root) != 0) jump.label = null;
        };
        while (root.getFirstChild()) |child| box.remove(child);
        warn(root, "Markdown rendering limit reached. Showing source instead.");
        const plain = plainText(valid + lead);
        plain.addCssClass("monospace");
        box.append(plain);
    } else r.markAnchors(root); // Nothing followed them in this part.
    return root;
}

fn label(leading: f64) *gtk.Label {
    const l = gtk.Label.new(null);
    l.setXalign(0);
    l.setWrap(1);
    l.setWrapMode(.word_char);
    l.setSelectable(1);
    const attrs = pango.AttrList.new();
    defer attrs.unref();
    attrs.insert(pango.attrLineHeightNew(leading));
    l.setAttributes(attrs);
    return l;
}

// Pango's word-boundary search is quadratic on very long unbroken tokens.
// Use character wrapping only for those labels, without changing copied text.
pub fn wrapLongWords(l: *gtk.Label) void {
    const text = std.mem.span(l.getText());
    // GTK asks every label how narrow it can get, and lays its text out one letter a line for
    // that. A long text takes milliseconds then, but only a fraction with a few letters a line.
    if (text.len > 80) l.setWidthChars(12);
    var words = std.mem.tokenizeAny(u8, text, " \t\r\n");
    while (words.next()) |word| if (word.len > 512) {
        l.setWrapMode(.char);
        return;
    };
}

// Likewise, keep many thousands of hard line breaks out of a single layout.
fn plainText(text: [*:0]const u8) *gtk.Widget {
    const box = gtk.Box.new(.vertical, 0);
    var lines = std.mem.splitScalar(u8, std.mem.span(text), '\n');
    while (lines.index) |start| {
        for (0..512) |_| _ = lines.next() orelse break;
        const end = if (lines.index) |i| i - 1 else lines.buffer.len;
        const z = glib.strndup(text + start, end - start) orelse break;
        defer glib.free(z);
        const l = label(1.15);
        l.setText(z);
        wrapLongWords(l);
        box.append(l.as(gtk.Widget));
    }
    return box.as(gtk.Widget);
}

fn detailAs(comptime T: type, ptr: ?*anyopaque) *const T {
    return @ptrCast(@alignCast(ptr.?));
}

pub fn spaceHeading(h: *gtk.Widget) void {
    if (h.hasCssClass("md-heading") != 0) h.setMarginTop(if (h.hasCssClass("h1") != 0 or h.hasCssClass("h2") != 0) 14 else 6);
}

pub const max_items = 8192;
const Renderer = struct {
    const Frame = struct { box: *gtk.Box, ordinal: ?u32 = null, compact: bool = false };
    const RawTable = struct { from: usize = std.math.maxInt(usize), to: usize = 0, jump: ?usize = null };
    buf: *glib.String,
    hooks: Hooks,
    source_start: usize = 0,
    source_end: usize = 0,
    source_byte: ?usize = null,
    local_links: bool = false,
    media_text: *glib.String,
    media_left: usize = media_files.max_images,
    syntax_left: usize = syntax.max_fences,
    capturing: bool = false,
    source: math.Text,
    /// The formulas in the next label, and how much of its markup was already measured.
    quoted: std.ArrayList(math.Quoted.Part) = .empty,
    measured: struct { markup: usize = 0, text: usize = 0 } = .{},
    formula_tags: usize = 0,
    raw_table: ?RawTable = null,
    anchors: *glib.String,
    link_open: bool = false,
    empty_anchor: ?struct { start: usize, end: usize } = null,
    trim_leading: bool = false,
    line_break: bool = false,
    paragraph: ?gtk.Align = null,
    heading: ?struct { level: usize, alignment: ?gtk.Align } = null,
    block: md.MD_BLOCKTYPE = md.MD_BLOCK_DOC,
    callout_title: ?[*:0]const u8 = null,
    html: [8]struct { tag: HtmlTag, depth: usize } = undefined,
    html_depth: usize = 0,
    current: Frame,
    parents: [24]Frame = undefined,
    depth: usize = 0,
    too_deep: usize = 0,
    closing: [32][*:0]const u8 = undefined,
    spans: usize = 0,
    compact_lists: bool,
    items_left: usize = max_items,
    blocks_left: usize = max_blocks,
    spans_left: usize = 16384,
    label_spans: usize = 0,
    href_bytes_left: usize = max_bytes,
    hard_breaks: usize = 0,
    code: bool = false,
    image_depth: usize = 0,
    remote_image: ?usize = null,
    table: *gtk.Grid = undefined,
    wide_table: bool = false,
    widths: [max_columns]c_int = undefined,
    row: c_int = 0,
    col: c_int = 0,

    fn enterBlock(kind: md.MD_BLOCKTYPE, info: ?*anyopaque, data: ?*anyopaque) callconv(.c) c_int {
        const r: *Renderer = @ptrCast(@alignCast(data.?));
        if (r.raw_table != null) return 0;
        // md4c sends tight item text directly, with no paragraph callbacks.
        // Batch long lists into short layouts instead of four widgets per row.
        const compact = kind == md.MD_BLOCK_LI and r.current.compact;
        const left = if (compact) &r.items_left else &r.blocks_left;
        if (left.* == 0) return 1;
        left.* -= 1;
        if (!compact or r.hard_breaks >= 63 or r.label_spans >= 256 or r.paragraph != null) r.flush();
        r.block = kind;
        r.trim_leading = false;
        r.paragraph = null;
        r.heading = null;
        const box = r.current.box;
        switch (kind) {
            md.MD_BLOCK_QUOTE, md.MD_BLOCK_OL, md.MD_BLOCK_UL, md.MD_BLOCK_LI => {
                // GTK lays out nested boxes recursively. Keep the text of
                // deeper levels, but stop nesting them.
                if (!compact and (r.too_deep != 0 or r.depth == r.parents.len)) {
                    r.too_deep += 1;
                    return 0;
                }
                const inner = if (compact) box else gtk.Box.new(.vertical, if (kind == md.MD_BLOCK_QUOTE) 12 else 6);
                if (kind == md.MD_BLOCK_LI) {
                    const item = detailAs(md.MD_BLOCK_LI_DETAIL, info);
                    var digits: [16]u8 = undefined;
                    const number = r.current.ordinal;
                    if (number) |n| r.current.ordinal = n + 1;
                    const mark: [*:0]const u8 = if (item.is_task != 0)
                        (if (item.task_mark == ' ') "☐" else "☑")
                    else if (number) |n|
                        std.fmt.bufPrintSentinel(&digits, "{d}.", .{n}, 0) catch unreachable
                    else
                        "•";
                    if (compact) {
                        if (r.buf.f_len != 0) {
                            _ = r.buf.append("\n");
                            r.hard_breaks += 1;
                        }
                        _ = r.buf.append(mark).append("  ");
                        return 0;
                    }
                    // A horizontal GtkBox can reserve the height of a table
                    // at its minimum width even when the item gets more room.
                    const line = gtk.Grid.new();
                    line.setColumnSpacing(8);
                    const marker = gtk.Label.new(mark);
                    marker.as(gtk.Widget).setValign(.start);
                    marker.as(gtk.Widget).addCssClass("md-marker");
                    line.attach(marker.as(gtk.Widget), 0, 0, 1, 1);
                    inner.as(gtk.Widget).addCssClass("md-list-item");
                    inner.as(gtk.Widget).setHexpand(1);
                    line.attach(inner.as(gtk.Widget), 1, 0, 1, 1);
                    box.append(line.as(gtk.Widget));
                } else {
                    if (r.current.compact) inner.as(gtk.Widget).setMarginStart(20);
                    if (kind == md.MD_BLOCK_QUOTE) inner.as(gtk.Widget).addCssClass("md-quote");
                    box.append(inner.as(gtk.Widget));
                }
                r.parents[r.depth] = r.current;
                r.depth += 1;
                r.current = .{ .box = inner };
                if (kind == md.MD_BLOCK_OL) {
                    const list = detailAs(md.MD_BLOCK_OL_DETAIL, info);
                    r.current.ordinal = list.start;
                    r.current.compact = r.compact_lists and list.is_tight != 0;
                } else if (kind == md.MD_BLOCK_UL) r.current.compact = r.compact_lists and detailAs(md.MD_BLOCK_UL_DETAIL, info).is_tight != 0;
            },
            md.MD_BLOCK_HR => r.addRule(),
            md.MD_BLOCK_CODE => r.code = true,
            md.MD_BLOCK_TABLE => {
                const detail = detailAs(md.MD_BLOCK_TABLE_DETAIL, info);
                if (!tableFits(detail, r.blocks_left)) {
                    r.raw_table = .{};
                    return 0;
                }
                r.table = gtk.Grid.new();
                r.row = 0;
                // The grid negotiates height for width directly. Only wide
                // tables need a horizontal viewport with stable cell widths.
                r.wide_table = detail.col_count >= 4;
                @memset(&r.widths, 3);
                const widget = r.table.as(gtk.Widget);
                widget.addCssClass("md-table");
                widget.setOverflow(.hidden);
                if (r.wide_table) {
                    const scroll = gtk.ScrolledWindow.new();
                    scroll.setPolicy(.automatic, .never);
                    scroll.setChild(widget);
                    box.append(scroll.as(gtk.Widget));
                } else box.append(widget);
            },
            md.MD_BLOCK_TR => r.col = 0,
            else => {},
        }
        return 0;
    }

    fn leaveBlock(kind: md.MD_BLOCKTYPE, info: ?*anyopaque, data: ?*anyopaque) callconv(.c) c_int {
        const r: *Renderer = @ptrCast(@alignCast(data.?));
        const box = r.current.box;
        if (r.raw_table) |raw| {
            if (kind == md.MD_BLOCK_TABLE) {
                r.raw_table = null;
                if (raw.from < raw.to) r.tableSource(raw);
            }
            return 0;
        }
        switch (kind) {
            md.MD_BLOCK_H => r.addHeading(detailAs(md.MD_BLOCK_H_DETAIL, info).level),
            md.MD_BLOCK_CODE => {
                r.code = false;
                if (r.buf.f_len > 0 and r.buf.f_str.?[r.buf.f_len - 1] == '\n') _ = r.buf.truncate(r.buf.f_len - 1);
                var name: [64]u8 = undefined;
                const language = attribute(detailAs(md.MD_BLOCK_CODE_DETAIL, info).lang, &name);
                const code = r.buf.f_str.?[0..r.buf.f_len];
                if (std.ascii.eqlIgnoreCase(language, "mermaid") and r.media("mermaid", code, "", null)) {
                    r.readable("Diagram", code);
                } else box.append(codePanel(r, r.buf.f_str.?, language));
                _ = r.buf.truncate(0);
            },
            md.MD_BLOCK_TABLE => if (r.wide_table) {
                // One minimum per column, based on its actual content. Small
                // numeric columns needn't consume a whole text column's width.
                for (0..@intCast(r.col)) |i| {
                    const header = r.table.getChildAt(@intCast(i), 0) orelse continue;
                    gobject.ext.cast(gtk.Label, header).?.setWidthChars(r.widths[i]);
                }
            },
            md.MD_BLOCK_TR => r.row += 1,
            md.MD_BLOCK_TD, md.MD_BLOCK_TH => {
                if (r.col >= r.widths.len) return 1;
                const cell = r.richLabel(1.13);
                const widget = cell.as(gtk.Widget);
                widget.addCssClass("md-cell");
                if (kind == md.MD_BLOCK_TH) widget.addCssClass("md-th") else if (@mod(r.row, 2) == 0) widget.addCssClass("md-stripe");
                widget.setHexpand(1);
                if (r.wide_table) {
                    const width = &r.widths[@intCast(r.col)];
                    const chars = glib.utf8Strlen(cell.getText(), -1);
                    // Width chars uses the font’s average glyph. Leave room
                    // for bold headers and wider-than-average letters.
                    width.* = @max(width.*, @as(c_int, @intCast(@min(chars + 1, 22))));
                }
                cell.setMaxWidthChars(if (r.wide_table) 22 else 36);
                cell.setYalign(0);
                switch (detailAs(md.MD_BLOCK_TD_DETAIL, info).@"align") {
                    md.MD_ALIGN_RIGHT => {
                        cell.setXalign(1);
                        cell.setJustify(.right);
                    },
                    md.MD_ALIGN_CENTER => {
                        cell.setXalign(0.5);
                        cell.setJustify(.center);
                    },
                    else => {},
                }
                r.table.attach(widget, r.col, r.row, 1, 1);
                r.col += 1;
            },
            md.MD_BLOCK_QUOTE, md.MD_BLOCK_UL, md.MD_BLOCK_OL, md.MD_BLOCK_LI => {
                if (kind == md.MD_BLOCK_LI and r.current.compact) {
                    r.closeHtml();
                    return 0;
                }
                r.flush();
                if (r.too_deep != 0) {
                    r.too_deep -= 1;
                    return 0;
                }
                r.depth -= 1;
                r.current = r.parents[r.depth];
            },
            else => r.flush(),
        }
        return 0;
    }

    fn richLabel(r: *Renderer, leading: f64) *gtk.Label {
        r.closeHtml();
        const l = label(leading);
        if (if (r.heading) |h| h.alignment orelse r.paragraph else r.paragraph) |alignment| {
            l.setXalign(if (alignment == .center) 0.5 else if (alignment == .end) 1 else 0);
            l.setJustify(if (alignment == .center) .center else if (alignment == .end) .right else .left);
        }
        if (r.local_links) {
            // Signal data must outlive parsing, including if a label is
            // reparented when the host assembles document sections.
            const action: Hooks = .{ .ctx = r.hooks.ctx, .link = r.hooks.link, .accepts_link = r.hooks.accepts_link, .web = r.hooks.web };
            const hooks: *Hooks = @ptrCast(@alignCast(glib.memdup2(&action, @sizeOf(Hooks)).?));
            l.as(gobject.Object).setDataFull("renux-links", hooks, &glib.free);
            _ = gtk.Label.signals.activate_link.connect(l, *Hooks, &activateLink, hooks, .{});
            r.local_links = false;
        }
        l.setMarkup(r.buf.f_str.?);
        if (r.quoted.items.len != 0) math.Quoted.set(l, r.quoted.items);
        r.quoted.clearRetainingCapacity();
        r.measured = .{};
        r.formula_tags = 0;
        if (r.source_byte) |byte| {
            r.hooks.jump.?.label = l;
            r.hooks.jump.?.byte = byte;
            r.source_byte = null;
        }
        wrapLongWords(l);
        r.markAnchors(l.as(gtk.Widget));
        r.hard_breaks = 0;
        r.label_spans = 0;
        r.line_break = false;
        _ = r.buf.truncate(0);
        return l;
    }

    fn markAnchors(r: *Renderer, target: *gtk.Widget) void {
        if (r.anchors.f_len == 0) return;
        target.as(gobject.Object).setDataFull(anchor_key, glib.strdup(r.anchors.f_str), &glib.free);
        _ = r.anchors.truncate(0);
    }

    fn addAnchor(r: *Renderer, name: ?[]const u8) void {
        const id = name orelse return;
        if (id.len == 0 or id.len > 256 or r.anchors.f_len > 4096) return;
        for (id) |c| if (c < ' ') return;
        if (r.anchors.f_len != 0) _ = r.anchors.append("\n");
        _ = r.anchors.appendLen(@ptrCast(id.ptr), @intCast(id.len));
    }

    fn addHeading(r: *Renderer, level: usize) void {
        const classes = [_][*:0]const u8{ "h1", "h2", "h3", "h4", "h5", "h6" };
        const h = r.richLabel(1.04).as(gtk.Widget);
        h.addCssClass("md-heading");
        h.addCssClass(classes[level - 1]);
        if (r.current.box.as(gtk.Widget).getFirstChild() != null) spaceHeading(h);
        r.current.box.append(h);
    }

    fn addRule(r: *Renderer) void {
        const rule = gtk.Separator.new(.horizontal).as(gtk.Widget);
        rule.addCssClass("md-rule");
        r.current.box.append(rule);
    }

    // md4c reports cells, not rows of source. Show the lines they came from.
    fn tableSource(r: *Renderer, raw: RawTable) void {
        const all = r.source.bytes;
        const from = if (std.mem.findScalarLast(u8, all[0..raw.from], '\n')) |i| i + 1 else 0;
        const to = std.mem.findScalarPos(u8, all, raw.to, '\n') orelse all.len;
        const text = glib.String.new(null);
        defer _ = text.free(1);
        const jump = raw.jump orelse from;
        for ([_][]const u8{ all[from..jump], all[jump..to] }, 0..) |part, i| {
            if (i == 1 and raw.jump != null) r.source_byte = text.f_len;
            var rest = part;
            while (r.source.split(rest)) |s| : (rest = s.after) {
                _ = text.appendLen(@ptrCast(s.before.ptr), @intCast(s.before.len));
                _ = text.appendLen(@ptrCast(s.formula.source.ptr), @intCast(s.formula.source.len));
            }
            _ = text.appendLen(@ptrCast(rest.ptr), @intCast(rest.len));
        }
        r.current.box.append(codePanel(r, text.f_str.?, ""));
    }

    fn flush(r: *Renderer) void {
        if (r.callout_title) |fallback| {
            if (r.buf.f_len == 0) _ = r.buf.append(fallback);
            const title = r.richLabel(1.12).as(gtk.Widget);
            title.addCssClass("md-callout-title");
            r.current.box.append(title);
            r.callout_title = null;
        } else if (r.buf.f_len != 0) {
            if (r.heading) |h| r.addHeading(h.level) else r.current.box.append(r.richLabel(1.23).as(gtk.Widget));
        }
    }

    // One layout with thousands of lines is slow, so a label only gets so many.
    fn newline(r: *Renderer) void {
        r.line_break = false;
        if (r.hard_breaks < 1024) {
            r.hard_breaks += 1;
            _ = r.buf.append("\n");
        } else _ = r.buf.append(" ");
    }

    // Text after a block-level HTML tag starts on its own line, or right after
    // a list marker, which ends in two spaces.
    fn startLine(r: *Renderer) void {
        var text: []const u8 = r.buf.f_str.?[0..r.buf.f_len];
        // Tags alone, as in <a><h1>, are not text yet.
        while (std.mem.endsWith(u8, text, ">")) text = text[0 .. std.mem.findScalarLast(u8, text, '<') orelse 0];
        if (text.len != 0 and !std.mem.endsWith(u8, text, "\n") and !std.mem.endsWith(u8, text, "  ")) r.line_break = true;
        r.trim_leading = true;
    }

    fn beforeText(r: *Renderer) void {
        r.trim_leading = false;
        if (r.line_break) r.newline();
    }

    fn plainParagraph(r: *Renderer) bool {
        return (r.block == md.MD_BLOCK_P or r.block == md.MD_BLOCK_LI) and
            r.spans == 0 and r.html_depth == 0 and r.callout_title == null;
    }

    fn canEmbed(r: *Renderer) bool {
        // GtkLabel cannot contain widgets. Split plain paragraphs at media,
        // but keep alt/source text in headings, cells and styled spans.
        return r.plainParagraph() and r.hooks.media != null and r.media_left != 0 and
            (r.hooks.media_left == null or r.hooks.media_left.?.* != 0);
    }

    fn media(r: *Renderer, kind: []const u8, source: []const u8, alt: []const u8, width: ?u16) bool {
        const show = r.hooks.media orelse return false;
        if (source.len == 0 or source.len > media_files.max_source or !take(&r.media_left, r.hooks.media_left)) return false;
        const widget = show(r.hooks.ctx, kind, source, alt);
        if (r.paragraph) |alignment| widget.setHalign(alignment);
        if (width) |px| media_files.limitWidth(widget, px);
        r.current.box.append(widget);
        r.trim_leading = true;
        return true;
    }

    fn flushTrimmed(r: *Renderer) void {
        const text = std.mem.trimEnd(u8, r.buf.f_str.?[0..r.buf.f_len], " \t\n");
        _ = r.buf.truncate(text.len);
        r.flush();
    }

    fn embed(r: *Renderer, kind: []const u8, source: []const u8, alt: []const u8, width: ?u16) bool {
        if (source.len == 0 or @max(source.len, alt.len) > media_files.max_source) return false;
        r.flushTrimmed();
        return r.media(kind, source, alt, width);
    }

    /// The figure that was just added can be read by this text, where comments go by a terminal's.
    fn readable(r: *Renderer, name: [:0]const u8, text: []const u8) void {
        if (!r.hooks.plain_quotes) return;
        const figure = r.current.box.as(gtk.Widget).getLastChild().?;
        const words = gobject.ext.cast(gtk.Label, figure.getLastChild() orelse return) orelse return;
        Figure.set(figure, words, name, text, null);
    }

    fn openLink(r: *Renderer, href: []const u8, title: []const u8) !bool {
        if (r.link_open) return false;
        if (r.hooks.accepts_link) |accepts| {
            if (r.hooks.link == null or !accepts(href)) return false;
            r.local_links = true;
        } else if (!webLink(href)) {
            if (r.hooks.link == null or !localLink(href)) return false;
            r.local_links = true;
        } else if (r.hooks.web != null) r.local_links = true;
        // A reference definition can expand many times over.
        if (href.len + title.len > r.href_bytes_left) return error.TooManyLinks;
        r.href_bytes_left -= href.len + title.len;
        _ = r.buf.append("<a href=\"");
        escape(r.buf, href);
        // rip's pane has no tooltips.
        if (title.len != 0 and !r.hooks.same_font) {
            _ = r.buf.append("\" title=\"");
            // GtkLabel reparses a link's title as tooltip markup.
            const safe = glib.markupEscapeText(@ptrCast(title.ptr), @intCast(title.len));
            defer glib.free(safe);
            escape(r.buf, std.mem.span(safe));
        }
        _ = r.buf.append("\">");
        r.link_open = true;
        return true;
    }

    // Remote images never load. Keep a row of badges on one line of text.
    fn openRemoteImage(r: *Renderer, src: []const u8) bool {
        var buf: [512]u8 = undefined;
        const title = std.fmt.bufPrint(&buf, "External image, not loaded: {s}", .{src}) catch "External image, not loaded";
        return r.openLink(src, title) catch false;
    }

    // A badge is a separate image widget, not an empty clickable text label.
    fn unwrapBadge(r: *Renderer) void {
        const anchor = r.empty_anchor orelse return;
        if (r.html_depth != 1 or r.spans != 0 or r.hooks.media == null or anchor.end > r.buf.f_len) return;
        if (std.mem.trim(u8, r.buf.f_str.?[anchor.end..r.buf.f_len], " \t\n").len != 0) return;
        _ = r.buf.truncate(anchor.start);
        r.html_depth = 0;
        r.link_open = false;
        r.empty_anchor = null;
    }

    fn enterSpan(kind: md.MD_SPANTYPE, info: ?*anyopaque, data: ?*anyopaque) callconv(.c) c_int {
        const r: *Renderer = @ptrCast(@alignCast(data.?));
        if (r.raw_table != null) return 0;
        if (r.spans_left == 0 or r.label_spans == 4096 or r.spans == r.closing.len) return 1;
        r.spans_left -= 1;
        r.label_spans += 1;
        r.trim_leading = false;
        var address: [media_files.max_address]u8 = undefined;
        var remote: ?[]const u8 = null;
        if (kind == md.MD_SPAN_IMG) {
            const src = attribute(detailAs(md.MD_SPAN_IMG_DETAIL, info).src, &address);
            if (src.len != 0 and media_files.projectPath(src) == null) remote = src else r.unwrapBadge();
        }
        if (remote == null and r.canEmbed() and kind == md.MD_SPAN_IMG) {
            r.capturing = true;
            _ = r.media_text.truncate(0);
        }
        const nested = r.image_depth != 0;
        if (kind == md.MD_SPAN_IMG) r.image_depth += 1;
        const tags: [2][*:0]const u8 = if (r.image_depth != 0) blk: {
            const src = remote orelse break :blk .{ "", "" };
            if (nested) break :blk .{ "", "" };
            const linked = r.openRemoteImage(src);
            r.remote_image = r.buf.f_len;
            break :blk .{ "", if (linked) "</a>" else "" };
        } else switch (kind) {
            md.MD_SPAN_EM => .{ "<i>", "</i>" },
            md.MD_SPAN_STRONG => .{ "<b>", "</b>" },
            md.MD_SPAN_DEL => .{ "<s>", "</s>" },
            md.MD_SPAN_CODE => .{ r.hooks.code_style orelse codeStyle(r.hooks.same_font), "</span>" },
            md.MD_SPAN_A => blk: {
                const link = detailAs(md.MD_SPAN_A_DETAIL, info);
                if (link.href.size == 0) break :blk .{ "", "" };
                var words: [1024]u8 = undefined;
                const href = attribute(link.href, &address);
                const title = if (link.title.size <= words.len) attribute(link.title, &words) else "";
                if (!(r.openLink(href, title) catch return 1)) break :blk .{ "", "" };
                break :blk .{ "", "</a>" };
            },
            else => .{ "", "" },
        };
        _ = r.buf.append(tags[0]);
        r.closing[r.spans] = tags[1];
        r.spans += 1;
        return 0;
    }

    fn leaveSpan(kind: md.MD_SPANTYPE, info: ?*anyopaque, data: ?*anyopaque) callconv(.c) c_int {
        const r: *Renderer = @ptrCast(@alignCast(data.?));
        if (r.raw_table != null) return 0;
        if (kind == md.MD_SPAN_IMG) {
            r.image_depth -= 1;
            if (r.image_depth == 0) {
                if (r.remote_image == r.buf.f_len) {
                    r.beforeText();
                    _ = r.buf.append("image");
                }
                r.remote_image = null;
            }
        }
        r.closeHtml();
        r.spans -= 1;
        if ((kind == md.MD_SPAN_A or kind == md.MD_SPAN_IMG) and r.closing[r.spans][0] != 0) r.link_open = false;
        _ = r.buf.append(r.closing[r.spans]);
        if (r.spans == 0 and r.capturing) {
            r.capturing = false;
            const text = r.media_text.f_str.?[0..r.media_text.f_len];
            var address: [media_files.max_address]u8 = undefined;
            const src = attribute(detailAs(md.MD_SPAN_IMG_DETAIL, info).src, &address);
            if (src.len == 0 or !r.embed("image", src, text, null)) escape(r.buf, text);
        }
        return 0;
    }

    // Raw tags may be unpaired or cross Markdown spans. Never let an HTML
    // close tag close a Markdown style, or leave a dangling Pango tag.
    fn closeHtml(r: *Renderer) void {
        while (r.html_depth != 0 and r.html[r.html_depth - 1].depth == r.spans) {
            r.popHtml();
        }
    }

    fn popHtml(r: *Renderer) void {
        r.html_depth -= 1;
        const tag = r.html[r.html_depth].tag;
        if (tag == .a) {
            r.link_open = false;
            r.empty_anchor = null;
        }
        _ = r.buf.append(tag.close());
    }

    // Known tags become fixed styles and line breaks, without their attributes.
    // Anything else, such as <file> in a sentence, is probably meant to be read.
    fn inlineHtml(r: *Renderer, bytes: []const u8) bool {
        // md4c reports these as inline tags. Scope alignment to this block,
        // and charge the block budget for each extra paragraph we can emit.
        if (r.plainParagraph()) {
            if (r.paragraph != null and (std.ascii.eqlIgnoreCase(bytes, "</p>") or std.ascii.eqlIgnoreCase(bytes, "</div>") or std.ascii.eqlIgnoreCase(bytes, "</center>"))) {
                r.flushTrimmed();
                r.paragraph = null;
                r.trim_leading = true;
                return true;
            }
            if (r.paragraph == null and r.buf.f_len == 0 and r.blocks_left != 0) {
                if (htmlParagraph(bytes)) |alignment| {
                    r.blocks_left -= 1;
                    r.paragraph = alignment;
                    r.trim_leading = true;
                    return true;
                }
            }
        }
        if (htmlImage(bytes)) |img| {
            if (media_files.projectPath(img.src) == null) {
                r.beforeText();
                const linked = r.openRemoteImage(img.src);
                escape(r.buf, if (img.alt.len != 0) img.alt else "image");
                if (linked) {
                    _ = r.buf.append("</a>");
                    r.link_open = false;
                }
                return true;
            }
            r.unwrapBadge();
            if (!r.canEmbed() or !r.embed("image", img.src, img.alt, img.width)) {
                r.beforeText();
                escape(r.buf, img.alt);
            }
            return true;
        }
        var lower: [16]u8 = undefined;
        const written = tagName(bytes);
        if (written.len == 0 or written.len > lower.len) return false;
        const name = std.ascii.lowerString(&lower, written);
        const close = bytes[1] == '/';
        if (name.len == 2 and name[0] == 'h' and name[1] >= '1' and name[1] <= '6') {
            r.htmlHeading(name[1] - '0', if (close) null else bytes[3..]);
            return true;
        }
        if (std.mem.eql(u8, name, "hr")) {
            if (r.plainParagraph() and !r.current.compact and r.blocks_left != 0) {
                r.blocks_left -= 1;
                r.flushTrimmed();
                r.addRule();
                r.trim_leading = true;
            } else r.startLine();
            return true;
        }
        if (std.meta.stringToEnum(HtmlTag, name)) |tag| {
            if (tag == .summary or tag == .pre) r.startLine();
            if (close) r.closeTag(tag) else r.openTag(tag, bytes[1 + name.len ..]);
            return true;
        }
        switch (html_layout.get(name) orelse return false) {
            .text => if (r.buf.f_len == 0) {
                r.trim_leading = true;
            },
            .line => r.startLine(),
            .item => {
                r.startLine();
                if (close) return true;
                r.beforeText();
                _ = r.buf.append("•  ");
                r.trim_leading = true;
            },
            .cell => {
                if (!close and !r.line_break and r.buf.f_len != 0) _ = r.buf.append(" | ");
                r.trim_leading = true;
            },
        }
        return true;
    }

    // A null `rest` is the closing tag.
    fn htmlHeading(r: *Renderer, level: usize, rest: ?[]const u8) void {
        if (rest) |text| {
            if (!r.plainParagraph() or r.current.compact or r.blocks_left < 2) return r.startLine();
            r.blocks_left -= 2;
            r.flushTrimmed();
            const attrs = htmlAttributes(text) orelse Attributes{};
            r.heading = .{ .level = level, .alignment = attrs.alignment };
            r.addAnchor(attrs.anchor);
        } else {
            if (r.heading == null or r.spans != 0) return r.startLine();
            r.closeHtml();
            r.flushTrimmed();
            r.heading = null;
        }
        r.trim_leading = true;
    }

    fn openTag(r: *Renderer, tag: HtmlTag, rest: []const u8) void {
        const start = r.buf.f_len;
        const attrs = if (tag == .a) htmlAttributes(rest) orelse return else Attributes{};
        r.addAnchor(attrs.anchor);
        if (r.html_depth == r.html.len or r.spans_left == 0 or r.label_spans == 4096) return;
        if (tag == .a) {
            if (!(r.openLink(attrs.href orelse return, "") catch false)) return;
            r.empty_anchor = .{ .start = start, .end = r.buf.f_len };
        } else _ = r.buf.append(if (tag == .code or tag == .samp or tag == .tt) r.hooks.code_style orelse codeStyle(r.hooks.same_font) else tag.open(r.hooks.same_font));
        r.spans_left -= 1;
        r.label_spans += 1;
        r.html[r.html_depth] = .{ .tag = tag, .depth = r.spans };
        r.html_depth += 1;
    }

    // Also closes tags left open inside this one. Never let an HTML tag close a
    // Markdown style. A closing tag that matches nothing shows nothing.
    fn closeTag(r: *Renderer, tag: HtmlTag) void {
        if (tag == .a and r.buf.f_len == 0) r.trim_leading = true;
        var i = r.html_depth;
        while (i != 0 and r.html[i - 1].depth == r.spans) {
            i -= 1;
            if (r.html[i].tag != tag) continue;
            while (r.html_depth > i) r.popHtml();
            return;
        }
    }

    fn preformatted(r: *Renderer) bool {
        for (r.html[0..r.html_depth]) |open| if (open.tag == .pre) return true;
        return false;
    }

    fn writeText(kind: md.MD_TEXTTYPE, ptr: [*c]const u8, len: md.MD_SIZE, data: ?*anyopaque) callconv(.c) c_int {
        const r: *Renderer = @ptrCast(@alignCast(data.?));
        var rest: []const u8 = ptr[0..len];
        if (kind == md.MD_TEXT_NORMAL and r.raw_table == null) while (r.source.split(rest)) |s| : (rest = s.after) {
            _ = r.writePart(kind, s.before);
            r.formula(s.formula);
        };
        return r.writePart(kind, rest);
    }

    fn formula(r: *Renderer, f: math.Formula) void {
        if (r.capturing) {
            _ = r.media_text.appendLen(@ptrCast(f.plain.ptr), @intCast(f.plain.len));
            return;
        }
        if (f.display and !f.open and r.canEmbed() and r.embed("math", f.tex, "", null)) return r.readable("Formula", f.plain);
        if (r.image_depth != 0 or f.tex.len > math.max_markup or r.formula_tags > 4096) {
            r.beforeText();
            return escape(r.buf, f.source);
        }
        if (f.open and r.plainParagraph()) {
            // Where its picture will be, and as high.
            r.flushTrimmed();
            r.paragraph = .center;
            math.preview(r.buf, f.tex);
            const l = r.richLabel(1.23).as(gtk.Widget);
            l.setSizeRequest(-1, media_files.formula_height);
            r.current.box.append(l);
            r.trim_leading = true;
            return;
        }
        r.beforeText();
        const start = r.displayed();
        const from = r.buf.f_len;
        math.write(r.buf, f.tex);
        r.formula_tags += std.mem.countScalar(u8, r.buf.f_str.?[from..r.buf.f_len], '<') / 2;
        const plain = if (r.hooks.plain_quotes) f.plain else f.estimate;
        r.quoted.append(std.heap.c_allocator, .{ .start = start, .end = r.displayed(), .plain = plain }) catch {};
    }

    /// How long the text is so far, without measuring all of it for each formula.
    fn displayed(r: *Renderer) u32 {
        if (r.measured.markup > r.buf.f_len) r.measured = .{};
        r.measured.text += displayedBytes(r.buf.f_str.?[r.measured.markup..r.buf.f_len]);
        r.measured.markup = r.buf.f_len;
        return @intCast(r.measured.text);
    }

    fn writePart(r: *Renderer, kind: md.MD_TEXTTYPE, part: []const u8) c_int {
        const ptr = part.ptr;
        const len: md.MD_SIZE = @intCast(part.len);
        if (len == 0) return 0;
        if (r.raw_table) |*raw| {
            const at = @intFromPtr(ptr) -% @intFromPtr(r.source.bytes.ptr);
            if (at >= r.source.bytes.len) return 0;
            raw.from = @min(raw.from, at);
            raw.to = @max(raw.to, at + len);
            if (r.source_start != 0 and @intFromPtr(ptr) >= r.source_start) {
                raw.jump = at;
                r.source_start = 0;
            }
            return 0;
        }
        if (r.source_start != 0 and !r.capturing and @intFromPtr(ptr) >= r.source_start and @intFromPtr(ptr) < r.source_end and
            kind != md.MD_TEXT_SOFTBR and kind != md.MD_TEXT_BR and kind != md.MD_TEXT_HTML)
        {
            r.source_byte = if (r.code) r.buf.f_len else displayedBytes(r.buf.f_str.?[0..r.buf.f_len]) + @intFromBool(r.line_break);
            r.source_start = 0;
        }
        if (r.capturing and (kind == md.MD_TEXT_SOFTBR or kind == md.MD_TEXT_BR)) {
            _ = r.media_text.append(" ");
            return 0;
        }
        if (r.code or r.capturing) {
            _ = (if (r.code) r.buf else r.media_text).appendLen(@ptrCast(ptr), len);
            return 0;
        }
        var bytes = part;
        if (r.trim_leading and kind != md.MD_TEXT_HTML) {
            bytes = std.mem.trimStart(u8, bytes, " \t\n");
            if (bytes.len == 0) return 0;
        }
        const box = r.current.box.as(gtk.Widget);
        if (kind == md.MD_TEXT_NORMAL and r.block == md.MD_BLOCK_P and r.buf.f_len == 0 and box.getFirstChild() == null and box.hasCssClass("md-quote") != 0) {
            if (callout(bytes)) |notice| {
                box.removeCssClass("md-quote");
                box.addCssClass("md-callout");
                box.addCssClass(notice.style);
                r.current.box.setSpacing(6);
                r.callout_title = notice.title;
                bytes = notice.rest;
                if (bytes.len == 0) return 0;
            }
        }
        const html_break = kind == md.MD_TEXT_HTML and std.ascii.eqlIgnoreCase(tagName(bytes), "br");
        if (kind == md.MD_TEXT_SOFTBR or kind == md.MD_TEXT_BR or html_break) {
            if (r.callout_title != null and r.spans == 0) {
                r.flush();
            } else if (kind == md.MD_TEXT_SOFTBR and !r.hooks.keep_lines and !r.preformatted()) {
                _ = r.buf.append(" ");
            } else if (r.buf.f_len != 0) r.newline(); // An image can come first.
            r.trim_leading = html_break;
            return 0;
        }
        if (kind != md.MD_TEXT_HTML) r.beforeText();
        switch (kind) {
            md.MD_TEXT_HTML => if (r.image_depth != 0 or !r.inlineHtml(bytes)) {
                r.beforeText();
                escape(r.buf, bytes);
            },
            md.MD_TEXT_ENTITY => {
                var symbol: [4]u8 = undefined;
                escape(r.buf, entityText(bytes, &symbol));
            },
            md.MD_TEXT_NORMAL => r.plainText(bytes),
            else => escape(r.buf, bytes),
        }
        return 0;
    }

    /// Text in which md4c found no link. It leaves out addresses with a port or without a dot,
    /// such as http://localhost:5173, which coding agents often write.
    fn plainText(r: *Renderer, text: []const u8) void {
        var rest = text;
        if (!r.link_open and r.image_depth == 0) while (bareLink(rest)) |href| {
            const at = @intFromPtr(href.ptr) - @intFromPtr(rest.ptr);
            escape(r.buf, rest[0..at]);
            const linked = r.openLink(href, "") catch false;
            escape(r.buf, href);
            if (linked) _ = r.buf.append("</a>");
            r.link_open = false;
            rest = rest[at + href.len ..];
        };
        escape(r.buf, rest);
    }
};

/// The first web address in plain text, without the punctuation after it.
fn bareLink(text: []const u8) ?[]const u8 {
    var from: usize = 0;
    while (std.mem.indexOfPos(u8, text, from, "http")) |at| : (from = at + 4) {
        if (at > 0 and (std.ascii.isAlphanumeric(text[at - 1]) or text[at - 1] >= 0x80)) continue;
        const end = std.mem.indexOfAnyPos(u8, text, at, " \t\r\n<>\"") orelse text.len;
        const href = std.mem.trimEnd(u8, text[at..end], ".,;:!?)'");
        if (webLink(href)) return href;
    }
    return null;
}

// The renderer emits only fixed markup and single-character XML escapes.
fn displayedBytes(markup: []const u8) usize {
    var i: usize = 0;
    var n: usize = 0;
    while (i < markup.len) : (i += 1) {
        if (markup[i] == '<') {
            i = std.mem.indexOfScalarPos(u8, markup, i, '>') orelse break;
            continue;
        }
        if (markup[i] == '&') i = std.mem.indexOfScalarPos(u8, markup, i, ';') orelse break;
        n += 1;
    }
    return n;
}

fn take(local: *usize, shared: ?*usize) bool {
    if (local.* == 0) return false;
    if (shared) |budget| {
        if (budget.* == 0) return false;
        budget.* -= 1;
    }
    local.* -= 1;
    return true;
}

fn codeStyle(same_font: bool) [*:0]const u8 {
    const look = " weight=\"medium\" background=\"#808080\" background_alpha=\"22%\">";
    return if (same_font) "<span" ++ look else "<span font_family=\"monospace\" size=\"94%\"" ++ look;
}
const key_style = " weight=\"bold\" size=\"94%\" background=\"#808080\" background_alpha=\"34%\" underline=\"single\">";

const HtmlTag = enum {
    a,
    b,
    strong,
    summary,
    i,
    em,
    cite,
    dfn,
    @"var",
    s,
    strike,
    del,
    u,
    ins,
    small,
    sub,
    sup,
    code,
    samp,
    tt,
    pre,
    kbd,
    mark,

    fn open(tag: HtmlTag, same_font: bool) [*:0]const u8 {
        return switch (tag) {
            .a => unreachable,
            .b, .strong, .summary => "<b>",
            .i, .em, .cite, .dfn, .@"var" => "<i>",
            .s, .strike, .del => "<s>",
            .u, .ins => "<u>",
            .small => "<small>",
            .sub => "<sub>",
            .sup => "<sup>",
            .code, .samp, .tt => codeStyle(same_font),
            .pre => if (same_font) "<span size=\"94%\">" else "<span font_family=\"monospace\" size=\"94%\">",
            .kbd => if (same_font) "<span" ++ key_style else "<span font_family=\"monospace\"" ++ key_style,
            .mark => "<span background=\"#e5ac00\" background_alpha=\"32%\">",
        };
    }
    fn close(tag: HtmlTag) [*:0]const u8 {
        return switch (tag) {
            .a => "</a>",
            .b, .strong, .summary => "</b>",
            .i, .em, .cite, .dfn, .@"var" => "</i>",
            .s, .strike, .del => "</s>",
            .u, .ins => "</u>",
            .small => "</small>",
            .sub => "</sub>",
            .sup => "</sup>",
            .code, .samp, .tt, .pre, .kbd, .mark => "</span>",
        };
    }
};

// Tags without a style of their own. Their text stays.
const html_layout = std.StaticStringMap(enum { text, line, item, cell }).initComptime(.{
    .{ "span", .text },       .{ "font", .text },    .{ "abbr", .text },    .{ "picture", .text },    .{ "source", .text },
    .{ "img", .text },        .{ "wbr", .text },     .{ "col", .text },     .{ "colgroup", .text },   .{ "p", .line },
    .{ "div", .line },        .{ "center", .line },  .{ "section", .line }, .{ "article", .line },    .{ "header", .line },
    .{ "footer", .line },     .{ "main", .line },    .{ "nav", .line },     .{ "aside", .line },      .{ "figure", .line },
    .{ "figcaption", .line }, .{ "details", .line }, .{ "table", .line },   .{ "caption", .line },    .{ "thead", .line },
    .{ "tbody", .line },      .{ "tfoot", .line },   .{ "tr", .line },      .{ "ul", .line },         .{ "ol", .line },
    .{ "dl", .line },         .{ "dt", .line },      .{ "dd", .line },      .{ "blockquote", .line }, .{ "li", .item },
    .{ "td", .cell },         .{ "th", .cell },
});

// The entities people type by hand, not all two thousand of HTML's.
const entities = std.StaticStringMap([*:0]const u8).initComptime(.{
    // zig fmt: off
    .{ "nbsp", "\u{a0}" }, .{ "iexcl", "¡" }, .{ "cent", "¢" }, .{ "pound", "£" }, .{ "curren", "¤" }, .{ "yen", "¥" }, .{ "brvbar", "¦" },
    .{ "sect", "§" }, .{ "uml", "¨" }, .{ "copy", "©" }, .{ "ordf", "ª" }, .{ "laquo", "«" }, .{ "not", "¬" }, .{ "reg", "®" }, .{ "macr", "¯" },
    .{ "deg", "°" }, .{ "plusmn", "±" }, .{ "sup2", "²" }, .{ "sup3", "³" }, .{ "acute", "´" }, .{ "micro", "µ" }, .{ "para", "¶" },
    .{ "middot", "·" }, .{ "cedil", "¸" }, .{ "sup1", "¹" }, .{ "ordm", "º" }, .{ "raquo", "»" }, .{ "frac14", "¼" }, .{ "frac12", "½" },
    .{ "frac34", "¾" }, .{ "iquest", "¿" }, .{ "Agrave", "À" }, .{ "Aacute", "Á" }, .{ "Acirc", "Â" }, .{ "Atilde", "Ã" }, .{ "Auml", "Ä" },
    .{ "Aring", "Å" }, .{ "AElig", "Æ" }, .{ "Ccedil", "Ç" }, .{ "Egrave", "È" }, .{ "Eacute", "É" }, .{ "Ecirc", "Ê" }, .{ "Euml", "Ë" },
    .{ "Igrave", "Ì" }, .{ "Iacute", "Í" }, .{ "Icirc", "Î" }, .{ "Iuml", "Ï" }, .{ "ETH", "Ð" }, .{ "Ntilde", "Ñ" }, .{ "Ograve", "Ò" },
    .{ "Oacute", "Ó" }, .{ "Ocirc", "Ô" }, .{ "Otilde", "Õ" }, .{ "Ouml", "Ö" }, .{ "times", "×" }, .{ "Oslash", "Ø" }, .{ "Ugrave", "Ù" },
    .{ "Uacute", "Ú" }, .{ "Ucirc", "Û" }, .{ "Uuml", "Ü" }, .{ "Yacute", "Ý" }, .{ "THORN", "Þ" }, .{ "szlig", "ß" }, .{ "agrave", "à" },
    .{ "aacute", "á" }, .{ "acirc", "â" }, .{ "atilde", "ã" }, .{ "auml", "ä" }, .{ "aring", "å" }, .{ "aelig", "æ" }, .{ "ccedil", "ç" },
    .{ "egrave", "è" }, .{ "eacute", "é" }, .{ "ecirc", "ê" }, .{ "euml", "ë" }, .{ "igrave", "ì" }, .{ "iacute", "í" }, .{ "icirc", "î" },
    .{ "iuml", "ï" }, .{ "eth", "ð" }, .{ "ntilde", "ñ" }, .{ "ograve", "ò" }, .{ "oacute", "ó" }, .{ "ocirc", "ô" }, .{ "otilde", "õ" },
    .{ "ouml", "ö" }, .{ "divide", "÷" }, .{ "oslash", "ø" }, .{ "ugrave", "ù" }, .{ "uacute", "ú" }, .{ "ucirc", "û" }, .{ "uuml", "ü" },
    .{ "yacute", "ý" }, .{ "thorn", "þ" }, .{ "yuml", "ÿ" }, .{ "OElig", "Œ" }, .{ "oelig", "œ" }, .{ "Scaron", "Š" }, .{ "scaron", "š" },
    .{ "Yuml", "Ÿ" }, .{ "ensp", "\u{2002}" }, .{ "emsp", "\u{2003}" }, .{ "thinsp", "\u{2009}" }, .{ "zwnj", "\u{200c}" }, .{ "zwj", "\u{200d}" },
    .{ "ndash", "–" }, .{ "mdash", "—" }, .{ "lsquo", "‘" }, .{ "rsquo", "’" }, .{ "sbquo", "‚" }, .{ "ldquo", "“" }, .{ "rdquo", "”" },
    .{ "bdquo", "„" }, .{ "dagger", "†" }, .{ "Dagger", "‡" }, .{ "bull", "•" }, .{ "hellip", "…" }, .{ "permil", "‰" }, .{ "prime", "′" },
    .{ "Prime", "″" }, .{ "lsaquo", "‹" }, .{ "rsaquo", "›" }, .{ "euro", "€" }, .{ "trade", "™" }, .{ "larr", "←" }, .{ "uarr", "↑" },
    .{ "rarr", "→" }, .{ "darr", "↓" }, .{ "harr", "↔" }, .{ "crarr", "↵" }, .{ "lArr", "⇐" }, .{ "uArr", "⇑" }, .{ "rArr", "⇒" }, .{ "dArr", "⇓" },
    .{ "hArr", "⇔" }, .{ "alpha", "α" }, .{ "beta", "β" }, .{ "gamma", "γ" }, .{ "delta", "δ" }, .{ "epsilon", "ε" }, .{ "theta", "θ" },
    .{ "lambda", "λ" }, .{ "mu", "μ" }, .{ "pi", "π" }, .{ "rho", "ρ" }, .{ "sigma", "σ" }, .{ "tau", "τ" }, .{ "phi", "φ" }, .{ "psi", "ψ" },
    .{ "omega", "ω" }, .{ "Gamma", "Γ" }, .{ "Delta", "Δ" }, .{ "Theta", "Θ" }, .{ "Lambda", "Λ" }, .{ "Pi", "Π" }, .{ "Sigma", "Σ" },
    .{ "Phi", "Φ" }, .{ "Psi", "Ψ" }, .{ "Omega", "Ω" }, .{ "forall", "∀" }, .{ "part", "∂" }, .{ "exist", "∃" }, .{ "empty", "∅" },
    .{ "nabla", "∇" }, .{ "isin", "∈" }, .{ "notin", "∉" }, .{ "prod", "∏" }, .{ "sum", "∑" }, .{ "minus", "−" }, .{ "radic", "√" },
    .{ "infin", "∞" }, .{ "and", "∧" }, .{ "or", "∨" }, .{ "cap", "∩" }, .{ "cup", "∪" }, .{ "int", "∫" }, .{ "there4", "∴" }, .{ "sim", "∼" },
    .{ "asymp", "≈" }, .{ "ne", "≠" }, .{ "equiv", "≡" }, .{ "le", "≤" }, .{ "ge", "≥" }, .{ "sub", "⊂" }, .{ "sup", "⊃" }, .{ "loz", "◊" },
    .{ "spades", "♠" }, .{ "clubs", "♣" }, .{ "hearts", "♥" }, .{ "diams", "♦" }, .{ "star", "☆" }, .{ "starf", "★" }, .{ "check", "✓" },
    .{ "cross", "✗" }, .{ "num", "#" }, .{ "ast", "*" }, .{ "lowbar", "_" }, .{ "lbrack", "[" }, .{ "rbrack", "]" }, .{ "lbrace", "{" },
    .{ "rbrace", "}" }, .{ "lpar", "(" }, .{ "rpar", ")" }, .{ "vert", "|" }, .{ "sol", "/" }, .{ "bsol", "\\" }, .{ "grave", "`" },
    .{ "comma", "," }, .{ "period", "." }, .{ "colon", ":" }, .{ "semi", ";" }, .{ "excl", "!" }, .{ "quest", "?" }, .{ "percnt", "%" },
    .{ "dollar", "$" }, .{ "commat", "@" }, .{ "equals", "=" }, .{ "plus", "+" }, .{ "hyphen", "‐" }, .{ "dash", "‐" },
    // zig fmt: on
});

/// What an entity stands for. md4c reports entities as they were written: decode the usual HTML
/// ones, and leave unknown ones literal.
fn entityText(entity: []const u8, buf: *[4]u8) []const u8 {
    if (std.mem.startsWith(u8, entity, "&#")) {
        const hex = entity[2] == 'x' or entity[2] == 'X';
        const value = std.fmt.parseInt(u21, entity[if (hex) @as(usize, 3) else 2 .. entity.len - 1], if (hex) 16 else 10) catch 0xfffd;
        return buf[0 .. std.unicode.utf8Encode(if (value < 32) 0xfffd else value, buf) catch return "�"];
    }
    const name = entity[1 .. entity.len - 1];
    inline for (.{ .{ "lt", "<" }, .{ "gt", ">" }, .{ "amp", "&" }, .{ "quot", "\"" }, .{ "apos", "'" } }) |xml| {
        if (std.mem.eql(u8, name, xml[0])) return xml[1];
    }
    return if (entities.get(name)) |symbol| std.mem.span(symbol) else entity;
}

/// What an address, a title or a language says: md4c leaves the entities in them as written.
/// One that is too long for `buf` stays as it is.
fn attribute(attr: md.MD_ATTRIBUTE, buf: []u8) []const u8 {
    if (attr.size == 0) return "";
    if (attr.size > buf.len) return attr.text[0..attr.size];
    var len: usize = 0;
    var i: usize = 0;
    while (attr.substr_offsets[i] < attr.size) : (i += 1) {
        const part = attr.text[attr.substr_offsets[i]..attr.substr_offsets[i + 1]];
        var symbol: [4]u8 = undefined;
        // What an entity stands for is never longer than the entity.
        const text = if (attr.substr_types[i] == md.MD_TEXT_ENTITY) entityText(part, &symbol) else part;
        @memcpy(buf[len..][0..text.len], text);
        len += text.len;
    }
    return buf[0..len];
}

fn tagName(tag: []const u8) []const u8 {
    if (tag.len < 3 or tag[0] != '<' or tag[tag.len - 1] != '>') return "";
    const rest = tag[if (tag[1] == '/') @as(usize, 2) else 1..];
    return rest[0 .. std.mem.findAny(u8, rest, " \t\r\n/>") orelse rest.len];
}

// Only a bare paragraph or a single quoted alignment, never arbitrary markup.
fn htmlParagraph(tag: []const u8) ?gtk.Align {
    if (std.ascii.eqlIgnoreCase(tag, "<center>")) return .center;
    const name = tagName(tag);
    if ((!std.ascii.eqlIgnoreCase(name, "p") and !std.ascii.eqlIgnoreCase(name, "div")) or tag[1] == '/') return null;
    const attrs = std.mem.trim(u8, tag[name.len + 1 .. tag.len - 1], " \t\r\n");
    if (attrs.len == 0) return .start;
    if (!std.ascii.isWhitespace(tag[name.len + 1])) return null;
    const eq = std.mem.findScalar(u8, attrs, '=') orelse return null;
    if (!std.ascii.eqlIgnoreCase(std.mem.trimEnd(u8, attrs[0..eq], " \t"), "align")) return null;
    const value = std.mem.trimStart(u8, attrs[eq + 1 ..], " \t");
    if (value.len < 2 or (value[0] != '"' and value[0] != '\'') or value[0] != value[value.len - 1]) return null;
    return htmlAlign(value[1 .. value.len - 1]);
}

fn htmlAlign(alignment: []const u8) ?gtk.Align {
    if (std.ascii.eqlIgnoreCase(alignment, "left")) return .start;
    if (std.ascii.eqlIgnoreCase(alignment, "center")) return .center;
    if (std.ascii.eqlIgnoreCase(alignment, "right")) return .end;
    return null;
}

fn imageWidth(value: []const u8) ?u16 {
    for (value) |ch| if (!std.ascii.isDigit(ch)) return null;
    const px = std.fmt.parseInt(u16, value, 10) catch return null;
    return if (px > 0 and px <= 4096) px else null;
}

// Read only these attributes. Never forward HTML, style or events to GTK.
fn htmlImage(tag: []const u8) ?struct { src: []const u8, alt: []const u8, width: ?u16 } {
    if (tag.len < 6 or tag.len > media_files.max_source or !std.ascii.startsWithIgnoreCase(tag, "<img") or !std.ascii.isWhitespace(tag[4])) return null;
    const img = htmlAttributes(tag[4..]) orelse return null;
    return .{ .src = img.src orelse return null, .alt = img.alt, .width = img.width };
}

const Attributes = struct { src: ?[]const u8 = null, alt: []const u8 = "", width: ?u16 = null, href: ?[]const u8 = null, anchor: ?[]const u8 = null, alignment: ?gtk.Align = null };
fn htmlAttributes(rest: []const u8) ?Attributes {
    const space = " \t\r\n";
    var result: Attributes = .{};
    var attrs = rest;
    while (true) {
        attrs = std.mem.trimStart(u8, attrs, space ++ "/");
        if (std.mem.eql(u8, attrs, ">")) break;
        const len = std.mem.findAny(u8, attrs, space ++ "=/>") orelse return null;
        if (len == 0) return null;
        const name = attrs[0..len];
        attrs = std.mem.trimStart(u8, attrs[len..], space);
        if (attrs.len == 0 or attrs[0] != '=') continue; // An attribute without a value.
        attrs = std.mem.trimStart(u8, attrs[1..], space);
        if (attrs.len == 0) return null;
        const quoted = attrs[0] == '"' or attrs[0] == '\'';
        const end = (if (quoted) std.mem.findScalarPos(u8, attrs, 1, attrs[0]) else std.mem.findAny(u8, attrs, space ++ ">")) orelse return null;
        const value = attrs[@intFromBool(quoted)..end];
        attrs = attrs[end + @intFromBool(quoted) ..];
        if (std.ascii.eqlIgnoreCase(name, "src")) {
            if (result.src != null) return null;
            result.src = value;
        } else if (std.ascii.eqlIgnoreCase(name, "href")) {
            if (result.href != null) return null;
            result.href = value;
        } else if (std.ascii.eqlIgnoreCase(name, "alt")) {
            result.alt = value;
        } else if (std.ascii.eqlIgnoreCase(name, "width")) {
            result.width = imageWidth(value);
        } else if (std.ascii.eqlIgnoreCase(name, "align")) {
            result.alignment = htmlAlign(value);
        } else if (std.ascii.eqlIgnoreCase(name, "id") or std.ascii.eqlIgnoreCase(name, "name")) result.anchor = value;
    }
    return result;
}

fn callout(s: []const u8) ?struct { title: [*:0]const u8, style: [*:0]const u8, rest: []const u8 } {
    if (!std.mem.startsWith(u8, s, "[!")) return null;
    const end = std.mem.findScalar(u8, s, ']') orelse return null;
    var rest = s[end + 1 ..];
    if (rest.len > 0 and (rest[0] == '+' or rest[0] == '-')) rest = rest[1..];
    if (rest.len > 0 and !std.ascii.isWhitespace(rest[0])) return null;
    const styles = [_]struct { [*:0]const u8, [*:0]const u8 }{
        .{ "Note", "md-note" },           .{ "Info", "md-note" },         .{ "Todo", "md-note" },       .{ "Abstract", "md-note" },   .{ "Summary", "md-note" },
        .{ "Tip", "md-tip" },             .{ "Hint", "md-tip" },          .{ "Success", "md-tip" },     .{ "Check", "md-tip" },       .{ "Done", "md-tip" },
        .{ "Important", "md-important" }, .{ "Example", "md-important" }, .{ "Quote", "md-important" }, .{ "Warning", "md-warning" }, .{ "Attention", "md-warning" },
        .{ "Question", "md-warning" },    .{ "Help", "md-warning" },      .{ "FAQ", "md-warning" },     .{ "Caution", "md-caution" }, .{ "Danger", "md-caution" },
        .{ "Error", "md-caution" },       .{ "Failure", "md-caution" },   .{ "Bug", "md-caution" },
    };
    for (styles) |style| {
        if (std.ascii.eqlIgnoreCase(s[2..end], std.mem.span(style[0]))) return .{ .title = style[0], .style = style[1], .rest = std.mem.trimStart(u8, rest, " \t") };
    }
    return null;
}

fn localLink(href: []const u8) bool {
    if (href.len == 0 or href.len > 4096 or std.mem.startsWith(u8, href, "//") or std.mem.eql(u8, href, "/")) return false;
    for (href) |c| if (c < ' ' or c == 0x7f or c == '\\') return false;
    if (href[0] == '#') return href.len > 1;
    const path = href[0 .. std.mem.findScalar(u8, href, '#') orelse href.len];
    return std.mem.findAny(u8, path, ":?") == null;
}

fn activateLink(_: *gtk.Label, uri: [*:0]u8, hooks: *Hooks) callconv(.c) c_int {
    const href = std.mem.span(uri);
    if (hooks.accepts_link) |accepts| {
        if (accepts(href)) hooks.link.?(hooks.ctx, href);
    } else if (webLink(href)) return @intFromBool(hooks.web != null and hooks.web.?(hooks.ctx, href)) else if (localLink(href)) hooks.link.?(hooks.ctx, href);
    return 1; // Never pass a non-web URI to the desktop handler.
}

fn escape(buf: *glib.String, bytes: []const u8) void {
    const escaped = glib.markupEscapeText(@ptrCast(bytes.ptr), @intCast(bytes.len));
    defer glib.free(escaped);
    _ = buf.append(escaped);
}

const webLink = @import("../web_link.zig").valid;

fn codePanel(r: *Renderer, text: [*:0]const u8, lang: []const u8) *gtk.Widget {
    const panel = gtk.Box.new(.vertical, 0);
    panel.as(gtk.Widget).addCssClass("md-code");
    const bar = gtk.Box.new(.horizontal, 8);
    const name = gtk.Label.new(null);
    name.setXalign(0);
    name.setEllipsize(.end);
    name.as(gtk.Widget).setHexpand(1);
    name.as(gtk.Widget).addCssClass("md-lang");
    if (lang.len != 0) {
        const z = glib.utf8MakeValid(@ptrCast(lang.ptr), @intCast(lang.len));
        defer glib.free(z);
        name.setText(z);
    }
    bar.append(name.as(gtk.Widget));
    const code = plainText(text);
    if (r.source_byte) |offset| {
        var pos = offset;
        var next = code.getFirstChild();
        while (next) |child| : (next = child.getNextSibling()) {
            const l = gobject.ext.cast(gtk.Label, child).?;
            const n = std.mem.len(l.getText());
            if (pos <= n) {
                r.hooks.jump.?.label = l;
                r.hooks.jump.?.byte = pos;
                break;
            }
            pos -= n + 1;
        }
        r.source_byte = null;
    }
    // Only a fence that can have colors counts, and only once.
    if (syntax.available(lang) and take(&r.syntax_left, r.hooks.syntax_left)) {
        var next = code.getFirstChild();
        var start: usize = 0;
        while (next) |child| : (next = child.getNextSibling()) {
            const l = gobject.ext.cast(gtk.Label, child).?;
            syntax.highlightPart(l, std.mem.span(text), start, lang, r.hooks.syntax);
            start += std.mem.len(l.getText()) + 1;
        }
    }
    code.addCssClass("md-source");
    const copy = gtk.Button.newWithLabel("Copy");
    copy.as(gtk.Widget).setFocusOnClick(0);
    copy.as(gtk.Widget).addCssClass("flat");
    copy.as(gtk.Accessible).updateProperty(.label, "Copy code", @as(c_int, -1));
    const source = glib.strdup(text);
    copy.as(gobject.Object).setDataFull("renux-code", source, &glib.free);
    _ = gtk.Button.signals.clicked.connect(copy, [*:0]u8, &copyCode, source, .{});
    bar.append(copy.as(gtk.Widget));
    panel.append(bar.as(gtk.Widget));
    panel.append(code);
    return panel.as(gtk.Widget);
}

fn copyCode(button: *gtk.Button, text: [*:0]u8) callconv(.c) void {
    button.as(gtk.Widget).getClipboard().setText(text);
    button.setLabel("Copied");
    _ = glib.timeoutAdd(1500, &restoreCopy, button.as(gobject.Object).ref());
}

fn restoreCopy(data: ?*anyopaque) callconv(.c) c_int {
    const button: *gtk.Button = @ptrCast(@alignCast(data.?));
    button.setLabel("Copy");
    button.as(gobject.Object).unref();
    return 0;
}

fn installCss(display: *gdk.Display) void {
    const obj = display.as(gobject.Object);
    if (obj.getData("renux-markdown-css") != null) return;
    const css = gtk.CssProvider.new();
    defer css.as(gobject.Object).unref();
    css.loadFromString(
        \\.renux-markdown { font-family: sans-serif; font-size: 1.1em; color: @view_fg_color; }
        \\.renux-document .renux-markdown label { caret-color: transparent; }
        \\.renux-markdown .md-heading { font-weight: 700; }
        \\.renux-markdown .h1 { font-size: 1.9em; letter-spacing: -0.5px; }
        \\.renux-markdown .h2 { font-size: 1.48em; letter-spacing: -0.25px; }
        \\.renux-markdown .h3 { font-size: 1.23em; }
        \\.renux-markdown .h4 { font-size: 1.08em; }
        \\.renux-markdown .h6, .renux-markdown .md-lang, .renux-markdown .md-marker { color: alpha(@view_fg_color, 0.78); }
        \\.renux-markdown link { color: mix(@accent_color, @view_fg_color, 0.3); text-decoration: underline; }
        \\.renux-markdown .md-marker { min-width: 20px; margin-top: 2px; }
        \\.renux-markdown .md-quote { background-color: alpha(@view_fg_color, 0.06); border-radius: 10px; padding: 10px 14px; color: alpha(@view_fg_color, 0.86); }
        \\.renux-markdown .md-rule { min-height: 2px; margin: 8px 0; background-color: alpha(@view_fg_color, 0.16); }
        \\.renux-markdown .md-callout { padding: 12px 16px; border-radius: 10px; color: @view_fg_color; }
        \\.renux-markdown .md-callout-title { font-weight: 700; }
        \\.renux-markdown .md-note { background-color: alpha(@blue_3, 0.09); }
        \\.renux-markdown .md-note > .md-callout-title { color: mix(@blue_3, @view_fg_color, 0.48); }
        \\.renux-markdown .md-tip { background-color: alpha(@green_4, 0.09); }
        \\.renux-markdown .md-tip > .md-callout-title { color: mix(@green_4, @view_fg_color, 0.48); }
        \\.renux-markdown .md-important { background-color: alpha(@purple_2, 0.1); }
        \\.renux-markdown .md-important > .md-callout-title { color: mix(@purple_2, @view_fg_color, 0.48); }
        \\.renux-markdown .md-warning { background-color: alpha(@orange_3, 0.09); }
        \\.renux-markdown .md-warning > .md-callout-title { color: mix(@orange_4, @view_fg_color, 0.5); }
        \\.renux-markdown .md-caution { background-color: alpha(@red_2, 0.09); }
        \\.renux-markdown .md-caution > .md-callout-title { color: mix(@red_2, @view_fg_color, 0.48); }
        \\.renux-markdown .md-code, .renux-markdown .md-table { border-radius: 10px; border: 1px solid alpha(@view_fg_color, 0.14); }
        \\.renux-markdown .md-code { background-color: alpha(@view_fg_color, 0.045); }
        \\.renux-markdown .md-code button { font-size: 0.88em; min-width: 54px; min-height: 38px; margin: 3px; }
        \\.renux-markdown .md-lang { font-size: 0.86em; margin-left: 14px; }
        \\.renux-markdown .md-source { font-family: monospace; font-size: 0.92em; padding: 0 14px 14px; }
        \\.renux-markdown .md-cell { padding: 8px 12px; font-size: 0.94em; font-feature-settings: "tnum"; border-top: 1px solid alpha(@view_fg_color, 0.1); }
        \\.renux-markdown .md-th { border-top: none; font-weight: 600; background-color: alpha(@view_fg_color, 0.085); }
        \\.renux-markdown .md-stripe { background-color: alpha(@view_fg_color, 0.035); }
    );
    gtk.StyleContext.addProviderForDisplay(display, css.as(gtk.StyleProvider), gtk.STYLE_PROVIDER_PRIORITY_APPLICATION);
    obj.setData("renux-markdown-css", css);
}

const heading = @import("sections.zig").titled;

test "Markdown only gives GTK unambiguous HTTP(S) links" {
    for ([_][]const u8{ "https://example.org", "HTTP://localhost:8080/a?x=1&y=2" }) |url| try std.testing.expect(webLink(url));
    for ([_][]const u8{ "file:///tmp/x", "javascript:alert(1)", "data:text/plain,a", "//example.org", "https:///path", "https://a@b", "https://a\nb", "https://a\x00b" }) |url| try std.testing.expect(!webLink(url));
}

test "bare addresses of a development server are links, without the punctuation after them" {
    for ([_]struct { []const u8, ?[]const u8 }{
        .{ "It runs at http://localhost:5173/a?b=1&c=2.", "http://localhost:5173/a?b=1&c=2" },
        .{ "(see http://127.0.0.1:8080/one)", "http://127.0.0.1:8080/one" },
        .{ "http and https://, then https://example.org:8443", "https://example.org:8443" },
        .{ "xhttp://localhost:1", null },
        .{ "http://user:secret@localhost:1/", null },
        .{ "file:///etc/passwd", null },
    }) |case| {
        const found = bareLink(case[0]);
        if (case[1]) |href| try std.testing.expectEqualStrings(href, found.?) else try std.testing.expect(found == null);
    }
}

test "Markdown host links, image attributes and callout markers" {
    for ([_][]const u8{ "#one", "dir/Read%20me.md#here", "../notes.MD", "/docs/guide.md", "LICENSE" }) |href| try std.testing.expect(localLink(href));
    for ([_][]const u8{ "", "#", "/", "//host/f.md", "file:doc.md", "https://x.md", "a\nb.md", "a\\b.md" }) |href| try std.testing.expect(!localLink(href));
    const img = htmlImage("<IMG width='24' SRC=\"a%20b.png\" alt='A > B' />").?;
    try std.testing.expectEqualStrings("a%20b.png", img.src);
    try std.testing.expectEqualStrings("A > B", img.alt);
    try std.testing.expectEqual(24, img.width.?);
    const loose = htmlImage("<img hidden src=/a/b.png width=30 alt=x>").?;
    try std.testing.expectEqualStrings("/a/b.png", loose.src);
    try std.testing.expectEqual(30, loose.width.?);
    const named = htmlAttributes(" align=center id=\"top\"/>").?;
    try std.testing.expectEqual(gtk.Align.center, named.alignment.?);
    try std.testing.expectEqualStrings("top", named.anchor.?);
    for ([_][]const u8{ "", "0", "-1", "1_2", "128px", "50%", "4097", "999999999999" }) |bad| try std.testing.expect(imageWidth(bad) == null);
    try std.testing.expectEqual(gtk.Align.center, htmlParagraph("<P ALIGN = 'Center'>").?);
    for ([_][]const u8{ "<pre>", "<p align=center>", "<p align='bad'>", "<p align='left' onclick='x'>" }) |bad| try std.testing.expect(htmlParagraph(bad) == null);
    try std.testing.expect(htmlImage("<img src='a' src='b'>") == null);
    try std.testing.expect(htmlImage("<image src='a'>") == null);
    try std.testing.expectEqualStrings("Custom title", callout("[!tip]- Custom title").?.rest);
    try std.testing.expect(callout("[!unknown]") == null);
    try std.testing.expect(callout("[!NOTE](url)") == null);
}

test "Markdown GTK integration: inline formulas, wrappers and safe HTML anchors" {
    if (std.c.getenv("RENUX_MARKDOWN_TEST") == null) return error.SkipZigTest;
    @import("adw").init();
    const window = gtk.Window.new();
    defer window.destroy();
    const page = render(
        \\<!-- badges -->
        \\<div align="center">
        \\<span class="badge">The area is $\pi r^2$, roughly.</span>
        \\</div>
        \\
        \\**$x_{12} < y^{-3}$** and `$x^2$`.
        \\
        \\<a href="https://example.org" onclick="x">**site**</a> <a href='file:///tmp'>file</a> <a href='javascript:x'>bad</a> <a href='#local'>local</a>
    );
    window.setChild(page);
    const first = page.getFirstChild().?;
    const area = gobject.ext.cast(gtk.Label, first).?;
    try std.testing.expectEqualStrings("The area is πr², roughly.", std.mem.span(area.getText()));
    try std.testing.expectEqual(@as(f32, 0.5), area.getXalign());
    const next = first.getNextSibling().?;
    try std.testing.expectEqualStrings("x₁₂ < y⁻³ and $x^2$.", std.mem.span(gobject.ext.cast(gtk.Label, next).?.getText()));
    const links = gobject.ext.cast(gtk.Label, next.getNextSibling().?).?;
    try std.testing.expectEqualStrings("<a href=\"https://example.org\"><b>site</b></a> file bad local", std.mem.span(links.getLabel()));
}

test "Markdown GTK integration: callouts, inline HTML, stripes and alignment" {
    if (std.c.getenv("RENUX_MARKDOWN_TEST") == null) return error.SkipZigTest;
    @import("adw").init();
    const window = gtk.Window.new();
    defer window.destroy();
    const page = render(
        \\> [!WARNING]
        \\> Press <kbd>Ctrl</kbd><br/>H<sub>2</sub>O <mark>or</mark> x<sup>2</sup>
        \\
        \\> [!tip]+ **Custom** title
        \\> <b>literal</b> `code` <kbd x='y'>bad</kbd> *<mark>cross*</mark>
        \\
        \\---
        \\
        \\| A | B | C |
        \\| --- | :---: | ---: |
        \\| a | 1 | 2 |
        \\| b | 3 | 4 |
    );
    window.setChild(page);
    const warning = page.getFirstChild().?;
    try std.testing.expect(warning.hasCssClass("md-warning") != 0);
    try std.testing.expectEqualStrings("Warning", std.mem.span(gobject.ext.cast(gtk.Label, warning.getFirstChild().?).?.getText()));
    try std.testing.expectEqualStrings("Press Ctrl\nH2O or x2", std.mem.span(gobject.ext.cast(gtk.Label, warning.getLastChild().?).?.getText()));
    const tip = warning.getNextSibling().?;
    try std.testing.expect(tip.hasCssClass("md-tip") != 0);
    try std.testing.expectEqualStrings("Custom title", std.mem.span(gobject.ext.cast(gtk.Label, tip.getFirstChild().?).?.getText()));
    try std.testing.expectEqualStrings("literal code bad cross", std.mem.span(gobject.ext.cast(gtk.Label, tip.getLastChild().?).?.getText()));
    try std.testing.expect(tip.getNextSibling().?.hasCssClass("md-rule") != 0);
    const grid = gobject.ext.cast(gtk.Grid, page.getLastChild().?).?;
    try std.testing.expect(grid.getChildAt(0, 2).?.hasCssClass("md-stripe") != 0);
    try std.testing.expectEqual(@as(f32, 0.5), gobject.ext.cast(gtk.Label, grid.getChildAt(1, 1).?).?.getXalign());
    try std.testing.expectEqual(@as(f32, 1), gobject.ext.cast(gtk.Label, grid.getChildAt(2, 1).?).?.getXalign());
}

test "Markdown GTK integration: paragraph alignment stays local and code is literal" {
    if (std.c.getenv("RENUX_MARKDOWN_TEST") == null) return error.SkipZigTest;
    @import("adw").init();
    const window = gtk.Window.new();
    defer window.destroy();
    const page = render(
        \\<p align="center">
        \\<img src="icon.png" width="128" alt="A & B">
        \\</p>
        \\<p align='right'>**Text**</p>
        \\`<p align="left">code</p>`
        \\
        \\```html
        \\<p align="center"><img src="icon.png" width="128"></p>
        \\```
    );
    window.setChild(page);
    const fallback = page.getFirstChild().?;
    const text = fallback.getNextSibling().?;
    const literal = text.getNextSibling().?;
    const code = page.getLastChild().?.getLastChild().?.getFirstChild().?;
    try std.testing.expectEqualStrings("A & B", std.mem.span(gobject.ext.cast(gtk.Label, fallback).?.getText()));
    try std.testing.expectEqual(@as(f32, 0.5), gobject.ext.cast(gtk.Label, fallback).?.getXalign());
    try std.testing.expectEqualStrings("Text", std.mem.span(gobject.ext.cast(gtk.Label, text).?.getText()));
    try std.testing.expectEqual(@as(f32, 1), gobject.ext.cast(gtk.Label, text).?.getXalign());
    try std.testing.expectEqualStrings("<p align=\"left\">code</p>", std.mem.span(gobject.ext.cast(gtk.Label, literal).?.getText()));
    try std.testing.expectEqual(@as(f32, 0), gobject.ext.cast(gtk.Label, literal).?.getXalign());
    try std.testing.expectEqualStrings("<p align=\"center\"><img src=\"icon.png\" width=\"128\"></p>", std.mem.span(gobject.ext.cast(gtk.Label, code).?.getText()));
}

test "Markdown GTK integration: list tables use the available width for height" {
    if (std.c.getenv("RENUX_MARKDOWN_TEST") == null) return error.SkipZigTest;
    @import("adw").init();
    const window = gtk.Window.new();
    defer window.destroy();
    const page = render(
        \\1. ### Install
        \\
        \\   | Distribution | Command |
        \\   | --- | --- |
        \\   | Fedora | `sudo dnf install gtk4-devel libadwaita-devel librsvg2-devel poppler-glib-devel md4c-devel tree-sitter-devel` |
        \\
        \\2. Build
    );
    window.setChild(page);
    const body = heading(page, "Install").?.getParent().?;
    try std.testing.expect(body.hasCssClass("md-list-item") != 0);
    try std.testing.expect(body.getLastChild().?.hasCssClass("md-table") != 0);
    const row = body.getParent().?;
    for ([_]c_int{ 365, 630 }) |width| {
        var height: c_int = undefined;
        row.measure(.vertical, width, &height, null, null, null);
        row.allocate(width, height, -1, null);
        var needed: c_int = undefined;
        body.measure(.vertical, body.getWidth(), &needed, null, null, null);
        try std.testing.expectEqual(needed, height);
    }
}

test "Markdown GTK integration: host callbacks and shared budgets" {
    if (std.c.getenv("RENUX_MARKDOWN_TEST") == null) return error.SkipZigTest;
    @import("adw").init();
    const window = gtk.Window.new();
    defer window.destroy();
    const Host = struct {
        followed: bool = false,
        calls: usize = 0,

        fn link(ctx: ?*anyopaque, href: []const u8) void {
            const host: *@This() = @ptrCast(@alignCast(ctx.?));
            host.followed = std.mem.eql(u8, href, "README.md#intro");
        }
        fn show(ctx: ?*anyopaque, kind: []const u8, source: []const u8, alt: []const u8) *gtk.Widget {
            const host: *@This() = @ptrCast(@alignCast(ctx.?));
            host.calls += 1;
            var buf: [128]u8 = undefined;
            const name = std.fmt.bufPrintSentinel(&buf, "{s}:{s}:{s}", .{ kind, source, alt }, 0) catch unreachable;
            return gtk.Label.new(name).as(gtk.Widget);
        }
    };
    var host: Host = .{};
    var images: usize = 6;
    var highlights: usize = 1;
    const hooks: Hooks = .{ .ctx = &host, .link = Host.link, .media = Host.show, .media_left = &images, .syntax_left = &highlights };
    const page = renderWith(
        \\<a href='README.md#intro'>read</a> [read](notes.md "<b>not markup</b>") [unsafe](file:///tmp/test.md)
        \\
        \\![**Map**](a%20b.png)
        \\<div align="center"><a href="https://example.org">
        \\<img src="other.png" alt="Alt"/>
        \\</a></div>
        \\
        \\Before $x_1$ after
        \\
        \\$$y^2$$
        \\
        \\Speed \(v_1\), \[optional\] and `\(x\)`
        \\
        \\\[ v = \frac{d}{t} \]
        \\
        \\\[
        \\\begin{aligned}x &= y \\ z &= w\end{aligned}
        \\\]
        \\
        \\```mermaid
        \\graph TD
        \\```
        \\
        \\![fallback](a.png)
        \\
        \\```sh
        \\echo hi
        \\```
    , hooks);
    window.setChild(page);
    const first = page.getFirstChild().?;
    const markup = std.mem.span(gobject.ext.cast(gtk.Label, first).?.getLabel());
    try std.testing.expect(std.mem.find(u8, markup, "<a href=\"README.md#intro\">read</a>") != null);
    try std.testing.expect(std.mem.find(u8, markup, "&amp;lt;b&amp;gt;") != null);
    try std.testing.expect(std.mem.find(u8, markup, "file:") == null);
    var handled: c_int = 0;
    gobject.signalEmitByName(first.as(gobject.Object), "activate-link", @as([*:0]const u8, "README.md#intro"), &handled);
    try std.testing.expect(host.followed and handled != 0);
    try std.testing.expectEqual(6, host.calls);
    try std.testing.expectEqual(0, images);
    const colored = syntax.available("sh");
    try std.testing.expectEqual(@intFromBool(!colored), highlights);
    var child = first;
    for ([_][]const u8{
        "image:a%20b.png:Map", "image:other.png:Alt", "Before x₁ after", "math:y^2:",
        "Speed v₁, [optional] and \\(x\\)", "math:v = \\frac{d}{t}:",
        "math:\\begin{aligned}x &= y \\\\ z &= w\\end{aligned}:", "mermaid:graph TD:", "fallback",
    }) |expected| {
        child = child.getNextSibling().?;
        try std.testing.expectEqualStrings(expected, std.mem.span(gobject.ext.cast(gtk.Label, child).?.getText()));
    }

    // Even a larger or missing shared budget cannot lift the local limits.
    const many = glib.String.new(null);
    defer _ = many.free(1);
    // Output that never has colors doesn't use up the limit.
    for (0..33) |_| _ = many.append("![alt](a.png)\n\n```text\nhi\n```\n\n```sh\necho hi\n```\n\n");
    host.calls = 0;
    images = 100;
    highlights = 100;
    window.setChild(renderWith(many.f_str.?[0..many.f_len], hooks));
    try std.testing.expectEqual(32, host.calls);
    try std.testing.expectEqual(68, images);
    try std.testing.expectEqual(@as(usize, if (colored) 68 else 100), highlights);
}

test "Markdown GTK integration: entities in an address, a title and a language are decoded" {
    if (std.c.getenv("RENUX_MARKDOWN_TEST") == null) return error.SkipZigTest;
    @import("adw").init();
    const window = gtk.Window.new();
    defer window.destroy();
    const Host = struct {
        fn show(_: ?*anyopaque, _: []const u8, source: []const u8, _: []const u8) *gtk.Widget {
            const z = glib.strndup(@ptrCast(source.ptr), source.len).?;
            defer glib.free(z);
            return gtk.Label.new(z).as(gtk.Widget);
        }
    };
    const page = renderWith(
        \\[x](https://example.org/?a=1&amp;b=2 "say &quot;hi&quot;")
        \\
        \\![](a&amp;b&#46;png)
        \\
        \\```c&plus;&plus;
        \\int a;
        \\```
    , .{ .media = Host.show });
    window.setChild(page);
    const link = page.getFirstChild().?;
    const markup = std.mem.span(gobject.ext.cast(gtk.Label, link).?.getLabel());
    try std.testing.expectEqualStrings("<a href=\"https://example.org/?a=1&amp;b=2\" title=\"say &amp;quot;hi&amp;quot;\">x</a>", markup);
    const picture = link.getNextSibling().?;
    try std.testing.expectEqualStrings("a&b.png", std.mem.span(gobject.ext.cast(gtk.Label, picture).?.getText()));
    const lang = page.getLastChild().?.getFirstChild().?.getFirstChild().?;
    try std.testing.expectEqualStrings("c++", std.mem.span(gobject.ext.cast(gtk.Label, lang).?.getText()));
}

test "Markdown GTK integration: a message full of math" {
    if (std.c.getenv("RENUX_MARKDOWN_TEST") == null) return error.SkipZigTest;
    @import("adw").init();
    const window = gtk.Window.new();
    defer window.destroy();
    const text =
        \\Where:
        \\
        \\- \(C_i\) — original encrypted message.
        \\- $C'_i$ — output encrypted message.
        \\- \(pk\) — public key.
        \\
        \\The key property is:
        \\$$
        \\\operatorname{Dec}_{sk}(C'_i)
        \\=
        \\\operatorname{Dec}_{sk}(C_{\pi(i)})
        \\$$
        \\In other words, **the messages** remain.
        \\
        \\| $a_i$ | $$b^2$$ |
        \\|---|---|
        \\
        \\# On \(\mathbb{Z}_q\)
        \\
        \\$$
        \\x
        \\=
    ;
    const Host = struct {
        fn show(_: ?*anyopaque, _: []const u8, source: []const u8, _: []const u8) *gtk.Widget {
            const z = glib.strndup(@ptrCast(source.ptr), source.len).?;
            defer glib.free(z);
            return gtk.Label.new(z).as(gtk.Widget);
        }
    };
    var jump: @import("hooks.zig").SourceJump = .{ .line = 13 };
    const page = renderWith(text, .{ .media = Host.show, .jump = &jump });
    window.setChild(page);
    var child = page.getFirstChild();
    var item = child.?.getNextSibling().?.getFirstChild();
    for ([_][]const u8{ "Ci — original encrypted message.", "C′i — output encrypted message.", "pk — public key." }) |expected| {
        const l = gobject.ext.cast(gtk.Label, item.?.getLastChild().?.getFirstChild().?).?;
        try std.testing.expectEqualStrings(expected, std.mem.span(l.getText()));
        item = item.?.getNextSibling();
    }
    for ([_]?[]const u8{
        "Where:", null, "The key property is:", "\\operatorname{Dec}_{sk}(C'_i)\n=\n\\operatorname{Dec}_{sk}(C_{\\pi(i)})",
        "In other words, the messages remain.", null, "On ℤq", "x =",
    }) |expected| {
        const w = child orelse return error.Missing;
        child = w.getNextSibling();
        const l = gobject.ext.cast(gtk.Label, w) orelse {
            try std.testing.expect(expected == null);
            continue;
        };
        try std.testing.expectEqualStrings(expected orelse return error.Unexpected, std.mem.span(l.getText()));
        try std.testing.expectEqual(@intFromBool(std.mem.eql(u8, expected.?, "On ℤq")), w.hasCssClass("md-heading"));
        // The formula that is still open waits where its picture will be.
        if (child == null) try std.testing.expectEqual(@as(f32, 0.5), l.getXalign());
    }
    // Lines are still counted as in the file.
    try std.testing.expect(std.mem.startsWith(u8, std.mem.span(jump.label.?.getText())[jump.byte..], "In other words"));
}

test "Markdown GTK integration: displayed headings, safe markup, code, and fallback" {
    if (std.c.getenv("RENUX_MARKDOWN_TEST") == null) return error.SkipZigTest;
    @import("adw").init();
    const window = gtk.Window.new();
    defer window.destroy();
    const content = render(
        \\# **One** &amp; `two`
        \\> ## [Nested](https://example.org?a=b&c=d)
        \\
        \\[no](file:///tmp) ![alt](https://example.org/image) <b>text</b> &#60; &#x3e;
        \\
        \\```sh
        \\a < b && b > c
        \\```
    );
    window.setChild(content);
    try std.testing.expect(heading(content, "one & two") == content.getFirstChild());
    try std.testing.expect(heading(content, "Nested") != null);
    try std.testing.expect(heading(content, "text") == null);
    const panel = content.getLastChild().?;
    const p = gobject.ext.cast(gtk.Label, panel.getPrevSibling().?).?;
    try std.testing.expectEqualStrings("no alt text < >", std.mem.span(p.getText()));
    try std.testing.expect(std.mem.find(u8, std.mem.span(p.getLabel()), "file:") == null);
    const code = gobject.ext.cast(gtk.Label, panel.getLastChild().?.getFirstChild().?).?;
    try std.testing.expectEqualStrings("a < b && b > c", std.mem.span(code.getText()));
    const invalid = render("# a\x00\xffb");
    window.setChild(invalid);
    try std.testing.expect(heading(invalid, "a��b") != null);
    // Quotes deeper than GTK should nest keep their text.
    const deep = render(">>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>text");
    window.setChild(deep);
    var inner = deep.getFirstChild().?;
    while (inner.getFirstChild()) |child| inner = child;
    try std.testing.expectEqualStrings("text", std.mem.span(gobject.ext.cast(gtk.Label, inner).?.getText()));
}

test "Markdown GTK integration: HTML titles, lists, entities, badges and huge tables" {
    if (std.c.getenv("RENUX_MARKDOWN_TEST") == null) return error.SkipZigTest;
    @import("adw").init();
    const window = gtk.Window.new();
    defer window.destroy();
    const input = glib.String.new(
        \\<a name="top"></a>
        \\<h1 align="center">
        \\  <b>Name</b> &mdash; &copy; 1
        \\</h1>
        \\<ul><li>One</li>
        \\<li>Two <file></li></ul>
        \\
        \\[![CI](https://example.org/ci.svg)](https://example.org/ci) ![](https://example.org/b.svg?x=1)
        \\
        \\
    );
    defer _ = input.free(1);
    const before = input.f_len;
    for ([_][*:0]const u8{ "|a", "|---", "|b" }) |cell| {
        for (0..max_columns + 1) |_| _ = input.append(cell);
        _ = input.append("|\n");
    }
    const after = input.f_len;
    _ = input.append("\nAfter");
    const wide = input.f_str.?[before .. after - 1];
    const page = render(input.f_str.?[0..input.f_len]);
    window.setChild(page);
    const title = page.getFirstChild().?;
    try std.testing.expect(title.hasCssClass("h1") != 0);
    try std.testing.expectEqualStrings("Name — © 1", std.mem.span(gobject.ext.cast(gtk.Label, title).?.getText()));
    try std.testing.expectEqual(@as(f32, 0.5), gobject.ext.cast(gtk.Label, title).?.getXalign());
    try std.testing.expectEqualStrings("top", std.mem.span(@as([*:0]const u8, @ptrCast(title.as(gobject.Object).getData(anchor_key).?))));
    const list = title.getNextSibling().?;
    try std.testing.expectEqualStrings("•  One\n•  Two <file>", std.mem.span(gobject.ext.cast(gtk.Label, list).?.getText()));
    const badges = list.getNextSibling().?;
    try std.testing.expectEqualStrings("CI image", std.mem.span(gobject.ext.cast(gtk.Label, badges).?.getText()));
    const table = badges.getNextSibling().?;
    try std.testing.expect(table.hasCssClass("md-code") != 0);
    const source = gobject.ext.cast(gtk.Label, table.getLastChild().?.getFirstChild().?).?;
    try std.testing.expectEqualStrings(wide, std.mem.span(source.getText()));
    try std.testing.expectEqualStrings("After", std.mem.span(gobject.ext.cast(gtk.Label, page.getLastChild().?).?.getText()));
}
