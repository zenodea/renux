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

pub fn render(text: []const u8) *gtk.Widget {
    return renderWith(text, .{});
}

pub fn renderWith(text: []const u8, hooks: Hooks) *gtk.Widget {
    var arena = std.heap.ArenaAllocator.init(std.heap.c_allocator);
    defer arena.deinit();
    const bounded = text[0..@min(text.len, 128 * 1024)];
    const clean = @import("sections.zig").withoutComments(arena.allocator(), bounded) catch bounded;
    const page = renderPart(clean, hooks, compactLists(clean));
    if (text.len > bounded.len) warn(page, "Markdown size limit reached. Showing only the first 128 KiB.");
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

pub fn renderPart(text: []const u8, hooks: Hooks, long_document: bool) *gtk.Widget {
    const box = gtk.Box.new(.vertical, 14);
    const root = box.as(gtk.Widget);
    installCss(root.getDisplay());
    root.addCssClass("renux-markdown");
    if (text.len == 0) return root;

    // The transport caps documents at 128 KiB. Keep the same bound here and
    // replace embedded NULs and invalid UTF-8 before handing text to GTK.
    const valid = glib.utf8MakeValid(@ptrCast(text.ptr), @intCast(@min(text.len, 128 * 1024)));
    defer glib.free(valid);
    const clean = std.mem.span(valid);
    const parser: md.MD_PARSER = .{
        .flags = md.MD_FLAG_NOHTMLBLOCKS | md.MD_FLAG_TABLES | md.MD_FLAG_TASKLISTS | md.MD_FLAG_STRIKETHROUGH | md.MD_FLAG_PERMISSIVEURLAUTOLINKS | md.MD_FLAG_LATEXMATHSPANS,
        .enter_block = Renderer.enterBlock,
        .leave_block = Renderer.leaveBlock,
        .enter_span = Renderer.enterSpan,
        .leave_span = Renderer.leaveSpan,
        .text = Renderer.writeText,
    };
    var r: Renderer = .{
        .buf = glib.String.new(null),
        .media_text = glib.String.new(null),
        .current = .{ .box = box },
        .hooks = hooks,
        .compact_lists = long_document,
    };
    // md4c text spans point into clean; synthetic breaks may point elsewhere.
    // Resolve the requested source position once, before wrapping or styling.
    if (hooks.jump) |jump| if (jump.label == null) {
        var lines = std.mem.splitScalar(u8, clean, '\n');
        var line = hooks.first_line;
        while (line < jump.line and lines.next() != null) line += 1;
        if (lines.index) |pos| r.source_start = @intFromPtr(clean.ptr + pos);
        r.source_end = @intFromPtr(clean.ptr) + clean.len;
    };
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
        const source = plainText(valid);
        source.addCssClass("monospace");
        box.append(source);
    }
    return root;
}

/// First matching heading in reading order, including inside lists and quotes.
/// Match the displayed title, without Markdown delimiters or Pango markup.
pub fn heading(content: *gtk.Widget, title: []const u8) ?*gtk.Widget {
    var next = content.getFirstChild();
    while (next) |child| : (next = child.getNextSibling()) {
        if (child.hasCssClass("md-heading") != 0) {
            const h = gobject.ext.cast(gtk.Label, child) orelse continue;
            if (std.ascii.eqlIgnoreCase(std.mem.span(h.getText()), title)) return child;
        } else if (gobject.ext.cast(gtk.Box, child) != null or gobject.ext.cast(gtk.Grid, child) != null) {
            if (heading(child, title)) |result| return result;
        }
    }
    return null;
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
fn wrapLongWords(l: *gtk.Label) void {
    var words = std.mem.tokenizeAny(u8, std.mem.span(l.getText()), " \t\r\n");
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
    buf: *glib.String,
    hooks: Hooks,
    source_start: usize = 0,
    source_end: usize = 0,
    source_byte: ?usize = null,
    local_links: bool = false,
    media_text: *glib.String,
    media_left: usize = 32,
    syntax_left: usize = 32,
    capturing: bool = false,
    inline_math: bool = false,
    link_open: bool = false,
    empty_anchor: ?struct { start: usize, end: usize } = null,
    trim_leading: bool = false,
    paragraph: ?gtk.Align = null,
    block: md.MD_BLOCKTYPE = md.MD_BLOCK_DOC,
    callout_title: ?[*:0]const u8 = null,
    html: [4]struct { tag: HtmlTag, depth: usize } = undefined,
    html_depth: usize = 0,
    current: Frame,
    parents: [24]Frame = undefined,
    depth: usize = 0,
    closing: [32][*:0]const u8 = undefined,
    spans: usize = 0,
    compact_lists: bool,
    items_left: usize = max_items,
    blocks_left: usize = 2048,
    spans_left: usize = 16384,
    label_spans: usize = 0,
    href_bytes_left: usize = 128 * 1024,
    hard_breaks: usize = 0,
    code: bool = false,
    image_depth: usize = 0,
    table: *gtk.Grid = undefined,
    wide_table: bool = false,
    widths: [32]c_int = undefined,
    row: c_int = 0,
    col: c_int = 0,

    fn enterBlock(kind: md.MD_BLOCKTYPE, info: ?*anyopaque, data: ?*anyopaque) callconv(.c) c_int {
        const r: *Renderer = @ptrCast(@alignCast(data.?));
        if (r.depth == r.parents.len) return 1;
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
        const box = r.current.box;
        switch (kind) {
            md.MD_BLOCK_QUOTE, md.MD_BLOCK_OL, md.MD_BLOCK_UL, md.MD_BLOCK_LI => {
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
            md.MD_BLOCK_HR => {
                const rule = gtk.Separator.new(.horizontal).as(gtk.Widget);
                rule.addCssClass("md-rule");
                box.append(rule);
            },
            md.MD_BLOCK_CODE => r.code = true,
            md.MD_BLOCK_TABLE => {
                const cols = detailAs(md.MD_BLOCK_TABLE_DETAIL, info).col_count;
                if (cols > 32) return 1;
                r.table = gtk.Grid.new();
                r.row = 0;
                // The grid negotiates height for width directly. Only wide
                // tables need a horizontal viewport with stable cell widths.
                r.wide_table = cols >= 4;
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
        switch (kind) {
            md.MD_BLOCK_H => {
                const level = detailAs(md.MD_BLOCK_H_DETAIL, info).level;
                const classes = [_][*:0]const u8{ "h1", "h2", "h3", "h4", "h5", "h6" };
                const h = r.richLabel(1.04).as(gtk.Widget);
                h.addCssClass("md-heading");
                h.addCssClass(classes[level - 1]);
                if (box.as(gtk.Widget).getFirstChild() != null) spaceHeading(h);
                box.append(h);
            },
            md.MD_BLOCK_CODE => {
                r.code = false;
                const lang = detailAs(md.MD_BLOCK_CODE_DETAIL, info).lang;
                if (r.buf.f_len > 0 and r.buf.f_str.?[r.buf.f_len - 1] == '\n') _ = r.buf.truncate(r.buf.f_len - 1);
                const language = if (lang.size == 0) "" else lang.text[0..lang.size];
                if (!std.ascii.eqlIgnoreCase(language, "mermaid") or !r.media("mermaid", r.buf.f_str.?[0..r.buf.f_len], "", null)) {
                    box.append(codePanel(r, r.buf.f_str.?, language));
                }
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
        if (r.paragraph) |alignment| {
            l.setXalign(if (alignment == .center) 0.5 else if (alignment == .end) 1 else 0);
            l.setJustify(if (alignment == .center) .center else if (alignment == .end) .right else .left);
        }
        if (r.local_links) {
            // Signal data must outlive parsing, including if a label is
            // reparented when the host assembles document sections.
            const action: Hooks = .{ .ctx = r.hooks.ctx, .link = r.hooks.link };
            const hooks: *Hooks = @ptrCast(@alignCast(glib.memdup2(&action, @sizeOf(Hooks)).?));
            l.as(gobject.Object).setDataFull("renux-links", hooks, &glib.free);
            _ = gtk.Label.signals.activate_link.connect(l, *Hooks, &activateLink, hooks, .{});
            r.local_links = false;
        }
        l.setMarkup(r.buf.f_str.?);
        if (r.source_byte) |byte| {
            r.hooks.jump.?.label = l;
            r.hooks.jump.?.byte = byte;
            r.source_byte = null;
        }
        wrapLongWords(l);
        r.hard_breaks = 0;
        r.label_spans = 0;
        _ = r.buf.truncate(0);
        return l;
    }

    fn flush(r: *Renderer) void {
        if (r.callout_title) |fallback| {
            if (r.buf.f_len == 0) _ = r.buf.append(fallback);
            const title = r.richLabel(1.12).as(gtk.Widget);
            title.addCssClass("md-callout-title");
            r.current.box.append(title);
            r.callout_title = null;
        } else if (r.buf.f_len != 0) r.current.box.append(r.richLabel(1.23).as(gtk.Widget));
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
        if (source.len == 0 or source.len > 16384 or !take(&r.media_left, r.hooks.media_left)) return false;
        const widget = show(r.hooks.ctx, kind, source, alt);
        if (r.paragraph) |alignment| widget.setHalign(alignment);
        if (width) |px| @import("media.zig").limitWidth(widget, px);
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
        if (source.len == 0 or source.len > 16384 or alt.len > 16384) return false;
        r.flushTrimmed();
        return r.media(kind, source, alt, width);
    }

    fn openLink(r: *Renderer, href: []const u8, title: []const u8) !bool {
        if (r.link_open) return false;
        if (!webLink(href)) {
            if (r.hooks.link == null or !localLink(href)) return false;
            r.local_links = true;
        }
        // A reference definition can expand many times over.
        if (href.len + title.len > r.href_bytes_left) return error.TooManyLinks;
        r.href_bytes_left -= href.len + title.len;
        _ = r.buf.append("<a href=\"");
        escape(r.buf, href);
        if (title.len != 0) {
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
        if (r.spans_left == 0 or r.label_spans == 4096 or r.spans == r.closing.len) return 1;
        r.spans_left -= 1;
        r.label_spans += 1;
        r.trim_leading = false;
        if (kind == md.MD_SPAN_IMG) r.unwrapBadge();
        if (kind == md.MD_SPAN_LATEXMATH) r.inline_math = true;
        if (r.canEmbed() and (kind == md.MD_SPAN_IMG or kind == md.MD_SPAN_LATEXMATH_DISPLAY)) {
            r.capturing = true;
            _ = r.media_text.truncate(0);
        }
        if (kind == md.MD_SPAN_IMG) r.image_depth += 1;
        const tags: [2][*:0]const u8 = if (r.image_depth != 0) .{ "", "" } else switch (kind) {
            md.MD_SPAN_EM => .{ "<i>", "</i>" },
            md.MD_SPAN_STRONG => .{ "<b>", "</b>" },
            md.MD_SPAN_DEL => .{ "<s>", "</s>" },
            md.MD_SPAN_CODE => .{ "<span font_family=\"monospace\" size=\"94%\" weight=\"medium\" background=\"#808080\" background_alpha=\"22%\">", "</span>" },
            md.MD_SPAN_LATEXMATH => .{ "<span font_family=\"serif\">", "</span>" },
            md.MD_SPAN_LATEXMATH_DISPLAY => if (r.capturing) .{ "", "" } else .{ "$$", "$$" },
            md.MD_SPAN_A => blk: {
                const link = detailAs(md.MD_SPAN_A_DETAIL, info);
                if (link.href.size == 0) break :blk .{ "", "" };
                const href = link.href.text[0..link.href.size];
                const title = if (link.title.size > 0 and link.title.size <= 1024) link.title.text[0..link.title.size] else "";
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
        if (kind == md.MD_SPAN_IMG) r.image_depth -= 1;
        if (kind == md.MD_SPAN_LATEXMATH) r.inline_math = false;
        r.closeHtml();
        r.spans -= 1;
        if (kind == md.MD_SPAN_A and r.closing[r.spans][0] != 0) r.link_open = false;
        _ = r.buf.append(r.closing[r.spans]);
        if (r.spans == 0 and r.capturing) {
            r.capturing = false;
            const text = r.media_text.f_str.?[0..r.media_text.f_len];
            if (kind == md.MD_SPAN_IMG) {
                const src = detailAs(md.MD_SPAN_IMG_DETAIL, info).src;
                if (src.size == 0 or !r.embed("image", src.text[0..src.size], text, null)) escape(r.buf, text);
            } else if (!r.embed("math", std.mem.trim(u8, text, " \t\r\n"), "", null)) {
                _ = r.buf.append("$$");
                escape(r.buf, text);
                _ = r.buf.append("$$");
            }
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
            r.unwrapBadge();
            if (!r.canEmbed() or !r.embed("image", img.src, img.alt, img.width)) escape(r.buf, img.alt);
            return true;
        }
        const name = tagName(bytes);
        inline for (.{ "div", "span", "center", "section", "article", "picture", "source", "header", "footer", "p" }) |wrapper| {
            if (std.ascii.eqlIgnoreCase(name, wrapper)) {
                if (r.buf.f_len == 0) r.trim_leading = true;
                return true;
            }
        }
        inline for (comptime std.meta.tags(HtmlTag)) |tag| {
            if (std.ascii.eqlIgnoreCase(bytes, "</" ++ @tagName(tag) ++ ">")) {
                if (r.html_depth == 0) {
                    if (tag == .a and r.buf.f_len == 0) r.trim_leading = true;
                    return tag == .a;
                }
                const last = r.html[r.html_depth - 1];
                if (last.tag != tag or last.depth != r.spans) return tag == .a;
                r.popHtml();
                return true;
            }
            const opening = if (tag == .a) std.ascii.eqlIgnoreCase(name, "a") else std.ascii.eqlIgnoreCase(bytes, "<" ++ @tagName(tag) ++ ">");
            if (opening) {
                if (r.html_depth == r.html.len or r.spans_left == 0 or r.label_spans == 4096) return tag == .a;
                if (tag == .a) {
                    const attrs = htmlAttributes(bytes[2..]) orelse return true;
                    const start = r.buf.f_len;
                    if (!(r.openLink(attrs.href orelse return true, "") catch false)) return true;
                    r.empty_anchor = .{ .start = start, .end = r.buf.f_len };
                } else _ = r.buf.append(tag.open());
                r.spans_left -= 1;
                r.label_spans += 1;
                r.html[r.html_depth] = .{ .tag = tag, .depth = r.spans };
                r.html_depth += 1;
                return true;
            }
        }
        return false;
    }

    fn writeText(kind: md.MD_TEXTTYPE, ptr: [*c]const u8, len: md.MD_SIZE, data: ?*anyopaque) callconv(.c) c_int {
        const r: *Renderer = @ptrCast(@alignCast(data.?));
        if (len == 0) return 0;
        if (r.source_start != 0 and !r.capturing and @intFromPtr(ptr) >= r.source_start and @intFromPtr(ptr) < r.source_end and
            kind != md.MD_TEXT_SOFTBR and kind != md.MD_TEXT_BR and kind != md.MD_TEXT_HTML)
        {
            r.source_byte = if (r.code) r.buf.f_len else displayedBytes(r.buf.f_str.?[0..r.buf.f_len]);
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
        var bytes: []const u8 = ptr[0..len];
        if (r.trim_leading) {
            bytes = std.mem.trimStart(u8, bytes, " \t\n");
            if (bytes.len == 0) return 0;
            r.trim_leading = false;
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
        if (kind == md.MD_TEXT_SOFTBR or kind == md.MD_TEXT_BR or (kind == md.MD_TEXT_HTML and isBreak(bytes))) {
            if (r.callout_title != null and r.spans == 0) {
                r.flush();
            } else if (kind == md.MD_TEXT_SOFTBR) {
                _ = r.buf.append(" ");
            } else {
                r.hard_breaks += 1;
                if (r.hard_breaks > 1024) return 1;
                _ = r.buf.append("\n");
            }
            return 0;
        }
        switch (kind) {
            md.MD_TEXT_HTML => if (r.image_depth != 0 or !r.inlineHtml(bytes)) escape(r.buf, bytes),
            md.MD_TEXT_LATEXMATH => if (r.inline_math and r.image_depth == 0) inlineMath(r.buf, bytes) else escape(r.buf, bytes),
            md.MD_TEXT_ENTITY => {
                // md4c reports entity names verbatim. Only pass the five XML
                // entities through to GMarkup; unknown ones stay literal.
                inline for (.{ "&lt;", "&gt;", "&amp;", "&quot;", "&apos;" }) |entity| {
                    if (std.mem.eql(u8, bytes, entity)) {
                        _ = r.buf.append(entity);
                        return 0;
                    }
                }
                if (std.mem.startsWith(u8, bytes, "&#")) {
                    const hex = bytes[2] == 'x' or bytes[2] == 'X';
                    const value = std.fmt.parseInt(u21, bytes[if (hex) @as(usize, 3) else 2 .. bytes.len - 1], if (hex) 16 else 10) catch 0xfffd;
                    var encoded: [4]u8 = undefined;
                    const n = std.unicode.utf8Encode(if (value < 32) 0xfffd else value, &encoded) catch {
                        _ = r.buf.append("�");
                        return 0;
                    };
                    escape(r.buf, encoded[0..n]);
                } else if (std.mem.eql(u8, bytes, "&nbsp;")) _ = r.buf.append("\u{a0}") else escape(r.buf, bytes);
            },
            else => escape(r.buf, bytes),
        }
        return 0;
    }
};

// GtkLabel cannot contain a MathJax widget. Keep simple inline notation
// selectable and copyable; leave unsupported TeX commands intact.
fn inlineMath(buf: *glib.String, bytes: []const u8) void {
    const symbols = std.StaticStringMap([*:0]const u8).initComptime(.{
        .{ "pi", "π" },
        .{ "alpha", "α" },
        .{ "beta", "β" },
        .{ "gamma", "γ" },
        .{ "delta", "δ" },
        .{ "theta", "θ" },
        .{ "lambda", "λ" },
        .{ "mu", "μ" },
        .{ "sigma", "σ" },
        .{ "omega", "ω" },
        .{ "infty", "∞" },
        .{ "times", "×" },
        .{ "cdot", "·" },
        .{ "pm", "±" },
        .{ "neq", "≠" },
        .{ "leq", "≤" },
        .{ "geq", "≥" },
        .{ "approx", "≈" },
        .{ "sum", "∑" },
        .{ "int", "∫" },
    });
    var rest = bytes;
    while (std.mem.findAny(u8, rest, "\\^_")) |i| {
        escape(buf, rest[0..i]);
        const op = rest[i];
        rest = rest[i + 1 ..];
        if (op == '\\') {
            var end: usize = 0;
            while (end < rest.len and std.ascii.isAlphabetic(rest[end])) end += 1;
            if (symbols.get(rest[0..end])) |symbol| {
                _ = buf.append(symbol);
                rest = rest[end..];
            } else _ = buf.append("\\");
            continue;
        }
        const braced = std.mem.startsWith(u8, rest, "{");
        const end = if (braced) std.mem.findScalar(u8, rest[0..@min(rest.len, 32)], '}') orelse 0 else @min(1, rest.len);
        const from: usize = @intFromBool(braced);
        const alphabet = "0123456789+-";
        const script = if (op == '^')
            [_][*:0]const u8{ "⁰", "¹", "²", "³", "⁴", "⁵", "⁶", "⁷", "⁸", "⁹", "⁺", "⁻" }
        else
            [_][*:0]const u8{ "₀", "₁", "₂", "₃", "₄", "₅", "₆", "₇", "₈", "₉", "₊", "₋" };
        if (end <= from or std.mem.findNone(u8, rest[from..end], alphabet) != null) {
            _ = buf.append(if (op == '^') "^" else "_");
            continue;
        }
        for (rest[from..end]) |c| _ = buf.append(script[std.mem.findScalar(u8, alphabet, c).?]);
        rest = rest[end + from ..];
    }
    escape(buf, rest);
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

const HtmlTag = enum {
    a,
    kbd,
    mark,
    sub,
    sup,

    fn open(tag: HtmlTag) [*:0]const u8 {
        return switch (tag) {
            .a => unreachable,
            .kbd => "<span font_family=\"monospace\" weight=\"bold\" size=\"94%\" background=\"#808080\" background_alpha=\"34%\" underline=\"single\">",
            .mark => "<span background=\"#e5ac00\" background_alpha=\"32%\">",
            .sub => "<sub>",
            .sup => "<sup>",
        };
    }
    fn close(tag: HtmlTag) [*:0]const u8 {
        return switch (tag) {
            .a => "</a>",
            .kbd, .mark => "</span>",
            .sub => "</sub>",
            .sup => "</sup>",
        };
    }
};

fn isBreak(s: []const u8) bool {
    return std.ascii.eqlIgnoreCase(s, "<br>") or std.ascii.eqlIgnoreCase(s, "<br/>") or std.ascii.eqlIgnoreCase(s, "<br />");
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
    const alignment = value[1 .. value.len - 1];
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

// Accept only quoted attributes. Never forward HTML, style or events to GTK.
fn htmlImage(tag: []const u8) ?struct { src: []const u8, alt: []const u8, width: ?u16 } {
    if (tag.len < 6 or tag.len > 16384 or !std.ascii.startsWithIgnoreCase(tag, "<img") or !std.ascii.isWhitespace(tag[4])) return null;
    const img = htmlAttributes(tag[4..]) orelse return null;
    return .{ .src = img.src orelse return null, .alt = img.alt, .width = img.width };
}

const Attributes = struct { src: ?[]const u8 = null, alt: []const u8 = "", width: ?u16 = null, href: ?[]const u8 = null };
fn htmlAttributes(rest: []const u8) ?Attributes {
    var result: Attributes = .{};
    var attrs = rest;
    while (true) {
        attrs = std.mem.trimStart(u8, attrs, " \t\r\n");
        if (std.mem.eql(u8, attrs, ">") or std.mem.eql(u8, attrs, "/>")) break;
        const eq = std.mem.findScalar(u8, attrs, '=') orelse return null;
        const name = std.mem.trimEnd(u8, attrs[0..eq], " \t");
        attrs = std.mem.trimStart(u8, attrs[eq + 1 ..], " \t");
        if (attrs.len == 0 or (attrs[0] != '"' and attrs[0] != '\'')) return null;
        const end = std.mem.findScalarPos(u8, attrs, 1, attrs[0]) orelse return null;
        if (std.ascii.eqlIgnoreCase(name, "src")) {
            if (result.src != null) return null;
            result.src = attrs[1..end];
        } else if (std.ascii.eqlIgnoreCase(name, "href")) {
            if (result.href != null) return null;
            result.href = attrs[1..end];
        } else if (std.ascii.eqlIgnoreCase(name, "alt")) {
            result.alt = attrs[1..end];
        } else if (std.ascii.eqlIgnoreCase(name, "width")) result.width = imageWidth(attrs[1..end]);
        attrs = attrs[end + 1 ..];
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
    if (href.len == 0 or href.len > 4096 or href[0] == '/') return false;
    for (href) |c| if (c < ' ' or c == 0x7f or c == '\\') return false;
    if (href[0] == '#') return href.len > 1;
    const path = href[0 .. std.mem.findScalar(u8, href, '#') orelse href.len];
    return std.mem.findAny(u8, path, ":?") == null and (std.ascii.endsWithIgnoreCase(path, ".md") or std.ascii.endsWithIgnoreCase(path, ".markdown"));
}

fn activateLink(_: *gtk.Label, uri: [*:0]u8, hooks: *Hooks) callconv(.c) c_int {
    const href = std.mem.span(uri);
    if (webLink(href)) return 0;
    if (localLink(href)) hooks.link.?(hooks.ctx, href);
    return 1; // Never pass a non-web URI to the desktop handler.
}

fn escape(buf: *glib.String, bytes: []const u8) void {
    const escaped = glib.markupEscapeText(@ptrCast(bytes.ptr), @intCast(bytes.len));
    defer glib.free(escaped);
    _ = buf.append(escaped);
}

/// GtkLabel opens an activated link using the desktop's URI handler. Never
/// hand it paths, custom protocols, or ambiguous authorities with user info.
fn webLink(bytes: []const u8) bool {
    if (bytes.len > 4096 or !(std.ascii.startsWithIgnoreCase(bytes, "https://") or std.ascii.startsWithIgnoreCase(bytes, "http://"))) return false;
    for (bytes) |c| if (c <= ' ' or c == 0x7f or c == '\\') return false;
    var buf: [4097]u8 = undefined;
    const z = std.fmt.bufPrintSentinel(&buf, "{s}", .{bytes}, 0) catch return false;
    const uri = glib.Uri.parse(z, .{}, null) orelse return false;
    defer uri.unref();
    const host = uri.getHost() orelse return false;
    return host[0] != 0 and uri.getUserinfo() == null;
}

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
    if (lang.len != 0 and lang.len <= 64) {
        var next = code.getFirstChild();
        while (next) |child| : (next = child.getNextSibling()) {
            if (!take(&r.syntax_left, r.hooks.syntax_left)) break;
            const l = gobject.ext.cast(gtk.Label, child).?;
            @import("syntax.zig").highlight(l, std.mem.span(l.getText()), lang);
        }
    }
    code.addCssClass("md-source");
    const copy = gtk.Button.newWithLabel("Copy");
    copy.as(gtk.Widget).addCssClass("flat");
    copy.as(gtk.Widget).setTooltipText("Copy code");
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
        \\.renux-markdown .md-quote { border-left: 3px solid alpha(@accent_color, 0.72); padding: 4px 0 4px 14px; color: alpha(@view_fg_color, 0.86); }
        \\.renux-markdown .md-rule { min-height: 2px; margin: 8px 0; background-color: alpha(@view_fg_color, 0.16); }
        \\.renux-markdown .md-callout { padding: 12px 16px; border-left: 3px solid; border-radius: 2px 9px 9px 2px; color: @view_fg_color; }
        \\.renux-markdown .md-callout-title { font-weight: 700; }
        \\.renux-markdown .md-note { border-color: @blue_3; background-color: alpha(@blue_3, 0.09); }
        \\.renux-markdown .md-note > .md-callout-title { color: mix(@blue_3, @view_fg_color, 0.48); }
        \\.renux-markdown .md-tip { border-color: @green_4; background-color: alpha(@green_4, 0.09); }
        \\.renux-markdown .md-tip > .md-callout-title { color: mix(@green_4, @view_fg_color, 0.48); }
        \\.renux-markdown .md-important { border-color: @purple_2; background-color: alpha(@purple_2, 0.1); }
        \\.renux-markdown .md-important > .md-callout-title { color: mix(@purple_2, @view_fg_color, 0.48); }
        \\.renux-markdown .md-warning { border-color: @orange_3; background-color: alpha(@orange_3, 0.09); }
        \\.renux-markdown .md-warning > .md-callout-title { color: mix(@orange_4, @view_fg_color, 0.5); }
        \\.renux-markdown .md-caution { border-color: @red_2; background-color: alpha(@red_2, 0.09); }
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

test "Markdown only gives GTK unambiguous HTTP(S) links" {
    for ([_][]const u8{ "https://example.org", "HTTP://localhost:8080/a?x=1&y=2" }) |url| try std.testing.expect(webLink(url));
    for ([_][]const u8{ "file:///tmp/x", "javascript:alert(1)", "data:text/plain,a", "//example.org", "https:///path", "https://a@b", "https://a\nb", "https://a\x00b" }) |url| try std.testing.expect(!webLink(url));
}

test "Markdown host links, quoted image attributes and callout markers" {
    for ([_][]const u8{ "#one", "dir/Read%20me.md#here", "../notes.MD" }) |href| try std.testing.expect(localLink(href));
    for ([_][]const u8{ "", "#", "/f.md", "//host/f.md", "file:doc.md", "https://x.md", "file.txt", "a\nb.md", "a\\b.md" }) |href| try std.testing.expect(!localLink(href));
    const img = htmlImage("<IMG width='24' SRC=\"a%20b.png\" alt='A > B' />").?;
    try std.testing.expectEqualStrings("a%20b.png", img.src);
    try std.testing.expectEqualStrings("A > B", img.alt);
    try std.testing.expectEqual(24, img.width.?);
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
    try std.testing.expectEqualStrings("The area is π r², roughly.", std.mem.span(area.getText()));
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
    try std.testing.expectEqualStrings("<b>literal</b> code <kbd x='y'>bad</kbd> cross</mark>", std.mem.span(gobject.ext.cast(gtk.Label, tip.getLastChild().?).?.getText()));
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
    var images: usize = 4;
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
    try std.testing.expectEqual(4, host.calls);
    try std.testing.expectEqual(0, images);
    try std.testing.expectEqual(0, highlights);
    var child = first;
    for ([_][]const u8{ "image:a%20b.png:Map", "image:other.png:Alt", "Before x₁ after", "math:y^2:", "mermaid:graph TD:", "fallback" }) |expected| {
        child = child.getNextSibling().?;
        try std.testing.expectEqualStrings(expected, std.mem.span(gobject.ext.cast(gtk.Label, child).?.getText()));
    }

    // Even a larger or missing shared budget cannot lift the local limits.
    const many = glib.String.new(null);
    defer _ = many.free(1);
    for (0..33) |_| _ = many.append("![alt](a.png)\n\n```sh\necho hi\n```\n\n");
    host.calls = 0;
    images = 100;
    highlights = 100;
    window.setChild(renderWith(many.f_str.?[0..many.f_len], hooks));
    try std.testing.expectEqual(32, host.calls);
    try std.testing.expectEqual(68, images);
    try std.testing.expectEqual(68, highlights);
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
    try std.testing.expectEqualStrings("no alt <b>text</b> < >", std.mem.span(p.getText()));
    try std.testing.expect(std.mem.find(u8, std.mem.span(p.getLabel()), "<a ") == null);
    const code = gobject.ext.cast(gtk.Label, panel.getLastChild().?.getFirstChild().?).?;
    try std.testing.expectEqualStrings("a < b && b > c", std.mem.span(code.getText()));
    const invalid = render("# a\x00\xffb");
    window.setChild(invalid);
    try std.testing.expect(heading(invalid, "a��b") != null);
    const quotes = ">>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>text";
    const deep = render(quotes);
    window.setChild(deep);
    try std.testing.expect(deep.getFirstChild().?.hasCssClass("warning") != 0);
    const source = gobject.ext.cast(gtk.Label, deep.getLastChild().?.getFirstChild().?).?;
    try std.testing.expectEqualStrings(quotes, std.mem.span(source.getText()));
}
