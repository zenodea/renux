//! Document-wide Markdown extensions. md4c decides which bytes are prose; only
//! those bytes can introduce a disclosure or a note. No HTML is sent to GTK.
const std = @import("std");
const gtk = @import("gtk");
const glib = @import("glib");
const gobject = @import("gobject");
const md = @import("md4c");
const Hooks = @import("hooks.zig").Hooks;
const markdown = @import("renderer.zig");
const Allocator = std.mem.Allocator;
const max_depth = 12;
const whitespace = " \t\r\n";

pub fn render(input: []const u8, hooks: Hooks, previous: ?*gtk.Widget) *gtk.Widget {
    if (!std.unicode.utf8ValidateSlice(input) or std.mem.findScalar(u8, input, 0) != null) return markdown.renderWith(input, hooks);
    var arena = std.heap.ArenaAllocator.init(std.heap.c_allocator);
    defer arena.deinit();
    const text = withoutComments(arena.allocator(), input) catch input;
    const plan = prepare(arena.allocator(), text) catch |err| {
        const page = markdown.renderPart(text, hooks, markdown.compactLists(text), "");
        if (err != error.IncompleteSection) markdown.warn(page, "Markdown section limit reached. Showing without sections.");
        return page;
    };
    const root = gtk.Box.new(.vertical, 14);
    var frames: [max_depth + 1]Frame = undefined;
    frames[0] = .{ .box = root, .previous = previous };
    var depth: usize = 0;
    if (plan.metadata) |yaml| {
        const frame = frames[0].disclose(.{ .title = "Metadata" }, true);
        frame.box.as(gtk.Widget).addCssClass("renux-markdown");
        const panel = gtk.Box.new(.vertical, 0);
        panel.as(gtk.Widget).addCssClass("md-code");
        const source = gtk.Label.new(yaml);
        source.setXalign(0);
        source.setSelectable(1);
        source.setWrap(1);
        source.setWrapMode(.char);
        source.as(gtk.Widget).addCssClass("md-source");
        source.as(gtk.Widget).setMarginTop(12);
        panel.append(source.as(gtk.Widget));
        frame.box.append(panel.as(gtk.Widget));
    }
    const compact = markdown.compactLists(text);
    var part_hooks = hooks;
    var previous_start: usize = 0;
    for (plan.parts.items) |part| {
        const frame = frames[depth];
        if (hooks.jump != null) {
            part_hooks.first_line += std.mem.countScalar(u8, text[previous_start..part.start], '\n');
            previous_start = part.start;
        }
        if (std.mem.trim(u8, part.text, whitespace).len > 0) {
            const content = markdown.renderPart(part.text, part_hooks, compact, plan.linksFor(part.text));
            if (frame.box.as(gtk.Widget).getLastChild() != null) {
                if (content.getFirstChild()) |first| markdown.spaceHeading(first);
            }
            frame.box.append(content);
        }
        switch (part.after) {
            .done => break,
            .close => depth -= 1,
            .open => |summary| {
                depth += 1;
                frames[depth] = frame.disclose(summary, false);
            },
        }
    }
    if (plan.notes.items.len != 0) {
        const notes = gtk.Box.new(.vertical, 10);
        notes.as(gtk.Widget).addCssClass("md-footnotes");
        notes.append(gtk.Separator.new(.horizontal).as(gtk.Widget));
        // The title and the links back are in no line of the file.
        var added = hooks;
        added.jump = null;
        notes.append(markdown.renderWith("### Footnotes", added));
        for (plan.notes.items, 1..) |note, number| {
            // As with list items, measure nested tables at the body column's width.
            const row = gtk.Grid.new();
            row.setColumnSpacing(10);
            row.as(gtk.Widget).addCssClass("md-footnote");
            row.as(gobject.Object).setDataFull("renux-note", glib.strdup(note.anchor), &glib.free);
            var digits: [16]u8 = undefined;
            const n = gtk.Label.new(std.fmt.bufPrintSentinel(&digits, "{d}.", .{number}, 0) catch unreachable);
            n.setWidthChars(if (plan.notes.items.len >= 10) 3 else 2);
            n.setXalign(1);
            n.as(gtk.Widget).setValign(.start);
            n.as(gtk.Widget).setMarginTop(5);
            row.attach(n.as(gtk.Widget), 0, 0, 1, 1);
            var note_hooks = hooks;
            note_hooks.first_line += note.line;
            const body = markdown.renderPart(note.body, note_hooks, compact, plan.linksFor(note.body));
            body.setHexpand(1);
            row.attach(body, 1, 0, 1, 1);
            if (note.backlink) |link| {
                const back = markdown.renderWith(link, added);
                back.setValign(.start);
                row.attach(back, 2, 0, 1, 1);
            }
            notes.append(row.as(gtk.Widget));
        }
        root.append(notes.as(gtk.Widget));
    }
    return root.as(gtk.Widget);
}

/// The first heading with this displayed title, also in a closed section. A
/// leading # is part of the title.
pub fn titled(content: *gtk.Widget, title: []const u8) ?*gtk.Widget {
    var search: Search = .{ .a = std.heap.c_allocator, .target = title };
    return search.find(content);
}

/// Host goto uses displayed titles. Markdown #links use GitHub-style fragment
/// IDs, with duplicate headings numbered in document order, even when hidden.
pub fn heading(content: *gtk.Widget, title: []const u8) ?*gtk.Widget {
    if (title.len == 0 or !std.unicode.utf8ValidateSlice(title)) return null;
    if (title[0] != '#') if (titled(content, title)) |w| return w;
    var arena = std.heap.ArenaAllocator.init(std.heap.c_allocator);
    defer arena.deinit();
    var search: Search = .{ .a = arena.allocator(), .target = if (title[0] == '#') title[1..] else title };
    if (search.target.len == 0) return null;
    if (std.mem.startsWith(u8, search.target, "fnref-")) {
        search.ref = std.fmt.allocPrint(search.a, "<a href=\"#fn-{s}\"", .{search.target[6..]}) catch return null;
    }
    search.fragment = true;
    return search.find(content);
}

const Search = struct {
    a: Allocator,
    target: []const u8,
    fragment: bool = false,
    ref: ?[]const u8 = null,
    seen: std.StringHashMapUnmanaged(usize) = .empty,

    fn find(s: *Search, widget: *gtk.Widget) ?*gtk.Widget {
        if (gobject.ext.cast(gtk.Expander, widget)) |e| {
            // A closed expander's child is not in the ordinary widget tree.
            const target = s.find(e.getChild() orelse return null) orelse return null;
            e.setExpanded(1);
            return target;
        }
        if (s.fragment and widget.hasCssClass("md-footnote") != 0) {
            if (widget.as(gobject.Object).getData("renux-note")) |ptr| {
                if (std.mem.eql(u8, s.target, std.mem.span(@as([*:0]const u8, @ptrCast(ptr))))) return widget;
            }
        }
        if (s.fragment) if (widget.as(gobject.Object).getData(markdown.anchor_key)) |ptr| {
            var names = std.mem.splitScalar(u8, std.mem.span(@as([*:0]const u8, @ptrCast(ptr))), '\n');
            while (names.next()) |name| if (std.ascii.eqlIgnoreCase(name, s.target)) return widget;
        };
        if (gobject.ext.cast(gtk.Label, widget)) |label| {
            if (s.ref) |ref| if (label.getUseMarkup() != 0 and std.mem.find(u8, std.mem.span(label.getLabel()), ref) != null) return widget;
            if (widget.hasCssClass("md-heading") != 0) {
                const name = if (s.fragment) s.slug(label.getText()) catch return null else std.mem.span(label.getText());
                if (std.ascii.eqlIgnoreCase(name, s.target)) return widget;
            }
            return null;
        }
        var next = widget.getFirstChild();
        while (next) |child| : (next = child.getNextSibling()) {
            if (s.find(child)) |result| return result;
        }
        return null;
    }

    fn slug(s: *Search, text: [*:0]const u8) ![]const u8 {
        const lower = glib.utf8Strdown(text, -1);
        defer glib.free(lower);
        var name: std.ArrayList(u8) = .empty;
        var it = std.unicode.Utf8View.initUnchecked(std.mem.span(lower)).iterator();
        while (it.nextCodepointSlice()) |bytes| {
            const cp = std.unicode.utf8Decode(bytes) catch continue;
            if (cp == ' ') try name.append(s.a, '-') else if (cp == '-' or cp == '_' or glib.unicharIsalnum(cp) != 0 or glib.unicharIsmark(cp) != 0) try name.appendSlice(s.a, bytes);
        }
        const entry = try s.seen.getOrPut(s.a, name.items);
        if (!entry.found_existing) {
            entry.value_ptr.* = 0;
            return name.items;
        }
        while (true) {
            entry.value_ptr.* += 1;
            const id = try std.fmt.allocPrint(s.a, "{s}-{d}", .{ name.items, entry.value_ptr.* });
            if (!s.seen.contains(id)) {
                try s.seen.put(s.a, id, 0);
                return id;
            }
        }
    }
};

const Summary = struct { title: [:0]const u8, open: bool = false };
const Frame = struct {
    box: *gtk.Box,
    previous: ?*gtk.Widget,

    // Match within the same parent by summary and occurrence. Inserting an
    // unrelated section on reload must not move another section's open state.
    fn disclose(frame: Frame, summary: Summary, metadata: bool) Frame {
        const expander = gtk.Expander.new(summary.title);
        const widget = expander.as(gtk.Widget);
        widget.addCssClass(if (metadata) "md-metadata" else "md-details");
        const label = gobject.ext.cast(gtk.Label, expander.getLabelWidget().?).?;
        label.setXalign(0);
        label.setWrap(1);
        label.setWrapMode(.word_char);
        label.as(gtk.Widget).setMarginStart(4);
        label.as(gtk.Widget).setHexpand(1);
        label.as(gtk.Widget).setSizeRequest(-1, 44);
        label.as(gtk.Widget).addCssClass("heading");
        const body = gtk.Box.new(.vertical, 14);
        body.as(gtk.Widget).setMarginStart(18);
        expander.setChild(body.as(gtk.Widget));
        const old = frame.match(summary.title, metadata);
        expander.setExpanded(if (old) |e| e.getExpanded() else @intFromBool(summary.open));
        frame.box.append(widget);
        return .{ .box = body, .previous = if (old) |e| e.getChild() else null };
    }

    fn match(frame: Frame, title: []const u8, metadata: bool) ?*gtk.Expander {
        const old = frame.previous orelse return null;
        var skip: usize = 0;
        for ([_]*gtk.Widget{ frame.box.as(gtk.Widget), old }) |parent| {
            var next = parent.getFirstChild();
            while (next) |child| : (next = child.getNextSibling()) {
                const e = gobject.ext.cast(gtk.Expander, child) orelse continue;
                if ((child.hasCssClass("md-metadata") != 0) != metadata or !std.mem.eql(u8, title, std.mem.span(e.getLabel() orelse continue))) continue;
                if (parent != old) skip += 1 else if (skip == 0) return e else skip -= 1;
            }
        }
        return null;
    }
};

const Part = struct { start: usize, text: []const u8, after: union(enum) { open: Summary, close, done } };
/// `line`: how many lines of the document are before its definition.
const Note = struct { anchor: [:0]const u8, body: []const u8, line: usize, backlink: ?[]const u8 = null, number: usize = 0 };
const Plan = struct {
    metadata: ?[:0]const u8 = null,
    parts: std.ArrayList(Part) = .empty,
    notes: std.ArrayList(*Note) = .empty,
    links: []const u8 = "",

    fn linksFor(plan: Plan, text: []const u8) []const u8 {
        return if (std.mem.findScalar(u8, text, '[') != null) plan.links else "";
    }
};

fn prepare(a: Allocator, text: []const u8) !Plan {
    var plan: Plan = .{};
    const start = try frontmatter(a, text, &plan);
    const raw = text[start..];
    if (std.mem.find(u8, raw, "[^") == null and std.ascii.findIgnoreCase(raw, "<details") == null) {
        try plan.parts.append(a, .{ .start = start, .text = raw, .after = .done });
        return plan;
    }
    const body = try a.dupe(u8, raw);
    const source = try Prose.scan(a, body, .sections);
    var notes = try definitions(a, body, source);
    const skipped = std.mem.countScalar(u8, text[0..start], '\n');
    for (notes.values()) |*note| note.line += skipped;
    plan.links = try linkDefinitions(a, body, source);
    var chunk: std.ArrayList(u8) = .empty;
    var depth: usize = 0;
    var nested: usize = 0;
    var cursor: usize = 0;
    var part_start = start;
    var refs: usize = 0;
    var i: usize = 0;
    while (i < body.len) : (i += 1) {
        if (!source[i].prose or (body[i] != '[' and body[i] != '<')) continue;
        var before = i;
        while (before > 0 and body[before - 1] == '\\') before -= 1;
        if ((i - before) % 2 != 0) continue;
        const rest = body[i..];
        if (rest[0] == '[') {
            const id = noteId(rest) orelse continue;
            const note = notes.getPtr(id) orelse continue;
            const end = i + id.len + 3;
            if (end < body.len and (body[end] == '(' or body[end] == ':')) continue;
            refs += 1;
            if (refs > 512) return error.TooManyReferences;
            if (note.number == 0) {
                try plan.notes.append(a, note);
                note.number = plan.notes.items.len;
                note.backlink = try std.fmt.allocPrint(a, "[↩ Back](#fnref-{s} \"Back to reference {d}\")", .{ id, note.number });
            }
            try chunk.appendSlice(a, body[cursor..i]);
            // Keep titles short and inert: GTK interprets a link's tooltip as
            // markup, and the title must not be able to end the Markdown link.
            var preview: [180]u8 = undefined;
            const tip = previewText(&preview, note.body);
            try chunk.print(a, "[\\[{d}\\]](#{s} \"{s}\")", .{ note.number, note.anchor, tip });
            if (chunk.items.len > markdown.max_bytes) return error.TooLarge;
            cursor = end;
            i = end - 1;
        } else {
            // Splitting inside a list item or a quote would end the list or the
            // quote, so a section there stays open in its place. A tag at the
            // start of a line is never inside: md4c only takes it for more of
            // the paragraph above.
            if (source[i].contained and i != 0 and body[i - 1] != '\n') {
                if (std.ascii.startsWithIgnoreCase(rest, "</details>")) {
                    if (nested != 0) {
                        nested -= 1;
                        continue;
                    }
                } else {
                    if (try disclosure(a, rest) != null) nested += 1;
                    continue;
                }
            } else nested = 0;
            if (std.ascii.startsWithIgnoreCase(rest, "</details>") and depth != 0) {
                try chunk.appendSlice(a, body[cursor..i]);
                try plan.parts.append(a, .{ .start = part_start, .text = try chunk.toOwnedSlice(a), .after = .close });
                depth -= 1;
                cursor = i + "</details>".len;
            } else if (try disclosure(a, rest)) |d| {
                if (depth == max_depth) return error.TooDeep;
                try chunk.appendSlice(a, body[cursor..i]);
                try plan.parts.append(a, .{ .start = part_start, .text = try chunk.toOwnedSlice(a), .after = .{ .open = d.summary } });
                depth += 1;
                cursor = i + d.len;
            } else continue;
            part_start = start + cursor;
            if (plan.parts.items.len > 128) return error.TooManySections;
            i = cursor - 1;
        }
    }
    if (depth != 0) return error.IncompleteSection;
    try chunk.appendSlice(a, body[cursor..]);
    try plan.parts.append(a, .{ .start = part_start, .text = chunk.items, .after = .done });
    for (plan.parts.items) |part| if (part.text.len > markdown.max_bytes) return error.TooLarge;
    for (notes.values()) |*note| if (note.number == 0) try plan.notes.append(a, note);
    return plan;
}

// Require a YAML mapping so an ordinary pair of Markdown rules is not folded.
fn frontmatter(a: Allocator, text: []const u8, plan: *Plan) !usize {
    var lines = std.mem.splitScalar(u8, text, '\n');
    const first = std.mem.trimEnd(u8, lines.first(), " \t\r");
    if (!std.mem.eql(u8, first, "---") and !std.mem.eql(u8, first, "\u{feff}---")) return 0;
    const from = lines.index orelse return 0;
    var mapping = false;
    for (0..512) |_| {
        const pos = lines.index orelse break;
        const line = std.mem.trimEnd(u8, lines.next().?, " \t\r");
        if (std.mem.eql(u8, line, "---") or std.mem.eql(u8, line, "...")) {
            if (!mapping) return 0;
            plan.metadata = try a.dupeSentinel(u8, std.mem.trimEnd(u8, text[from..pos], "\r\n"), 0);
            return lines.index orelse text.len;
        }
        if (mapping or line.len == 0 or line[0] == '#') continue;
        const k = std.mem.findScalar(u8, line, ':') orelse return 0;
        if (k == 0 or (k + 1 < line.len and !std.ascii.isWhitespace(line[k + 1]))) return 0;
        mapping = true;
    }
    return 0;
}

const Disclosure = struct { summary: Summary, len: usize };
fn disclosure(a: Allocator, rest: []const u8) !?Disclosure {
    if (!std.ascii.startsWithIgnoreCase(rest, "<details")) return null;
    const end = std.mem.findScalar(u8, rest[0..@min(64, rest.len)], '>') orelse return null;
    const attr = std.mem.trim(u8, rest[8..end], whitespace);
    if (attr.len != 0 and (!std.ascii.isWhitespace(rest[8]) or
        !(std.ascii.eqlIgnoreCase(attr, "open") or std.ascii.eqlIgnoreCase(attr, "open=\"open\"") or std.ascii.eqlIgnoreCase(attr, "open=\"\"")))) return null;
    var result = Disclosure{ .summary = .{ .title = "Details", .open = attr.len != 0 }, .len = end + 1 };
    const tail = std.mem.trimStart(u8, rest[result.len..], whitespace);
    if (std.ascii.startsWithIgnoreCase(tail, "<summary>")) {
        const content = tail["<summary>".len..@min(1024, tail.len)];
        const close = std.ascii.findIgnoreCase(content, "</summary>") orelse return null;
        const title = std.mem.trim(u8, content[0..close], whitespace);
        if (title.len != 0) result.summary.title = try a.dupeSentinel(u8, title, 0);
        result.len = rest.len - tail.len + "<summary>".len + close + "</summary>".len;
    }
    return result;
}

fn noteId(rest: []const u8) ?[]const u8 {
    if (!std.mem.startsWith(u8, rest, "[^")) return null;
    for (rest[2..@min(67, rest.len)], 2..) |c, i| {
        if (c == ']' and i > 2) return rest[2..i];
        if (!std.ascii.isAlphanumeric(c) and c != '-' and c != '_' and c != '.') return null;
    }
    return null;
}

fn definitions(a: Allocator, body: []u8, source: []const Source) !std.StringArrayHashMapUnmanaged(Note) {
    var notes: std.StringArrayHashMapUnmanaged(Note) = .empty;
    var lines = std.mem.splitScalar(u8, body, '\n');
    while (lines.index) |pos| {
        const raw = lines.next().?;
        const line = std.mem.trimStart(u8, raw, " ");
        const id = noteId(line) orelse continue;
        const colon = id.len + 3;
        const indent = raw.len - line.len;
        if (indent > 3 or !source[pos + indent].prose or colon >= line.len or line[colon] != ':' or notes.contains(id)) continue;
        if (notes.count() >= 96) return error.TooManyNotes;
        var note: std.ArrayList(u8) = .empty;
        try note.appendSlice(a, std.mem.trim(u8, line[colon + 1 ..], whitespace));
        var look = lines;
        var blanks: usize = 0;
        while (look.next()) |next| {
            if (std.mem.trim(u8, next, whitespace).len == 0) {
                blanks += 1;
                continue;
            }
            const offset: usize = if (next[0] == '\t') 1 else if (std.mem.startsWith(u8, next, "    ")) 4 else break;
            try note.appendNTimes(a, '\n', blanks + 1);
            try note.appendSlice(a, next[offset..]);
            blanks = 0;
            lines = look;
        }
        const anchor = try std.fmt.allocPrintSentinel(a, "fn-{s}", .{id}, 0);
        try notes.put(a, anchor[3..], .{ .anchor = anchor, .body = note.items, .line = std.mem.countScalar(u8, body[0..pos], '\n') });
        for (body[pos .. lines.index orelse body.len]) |*c| if (c.* != '\n') {
            c.* = ' ';
        };
    }
    return notes;
}

// Each part is parsed on its own, but a link can use a definition from any part
// of the document. md4c shows nothing at all for a definition, unlike for an
// example of one in a paragraph or a code block.
fn linkDefinitions(a: Allocator, body: []const u8, source: []const Source) ![]const u8 {
    var links: std.ArrayList(u8) = .empty;
    var lines = std.mem.splitScalar(u8, body, '\n');
    while (lines.index) |pos| {
        const raw = lines.next().?;
        const line = std.mem.trimStart(u8, raw, " \t>");
        if (line.len == 0 or line[0] != '[' or noteId(line) != null) continue;
        const start = pos + raw.len - line.len;
        const colon = std.mem.find(u8, line, "]:") orelse continue;
        if (source[start + colon + 1].shown) continue;
        const text = if (isDefinition(line)) line else blk: {
            // The address may be on the next line.
            const next = lines.peek() orelse continue;
            const both = body[start .. pos + raw.len + 1 + next.len];
            if (!isDefinition(both)) continue;
            break :blk both;
        };
        if (links.items.len + text.len > 32 * 1024) break;
        try links.appendSlice(a, text);
        try links.append(a, '\n');
    }
    return links.items;
}

// Whether md4c takes all of this text as link definitions, and shows nothing.
fn isDefinition(text: []const u8) bool {
    const Check = struct {
        fn block(kind: md.MD_BLOCKTYPE, _: ?*anyopaque, _: ?*anyopaque) callconv(.c) c_int {
            return @intFromBool(kind != md.MD_BLOCK_DOC);
        }
        fn span(_: md.MD_SPANTYPE, _: ?*anyopaque, _: ?*anyopaque) callconv(.c) c_int {
            return 1;
        }
        fn shown(_: md.MD_TEXTTYPE, _: [*c]const u8, _: md.MD_SIZE, _: ?*anyopaque) callconv(.c) c_int {
            return 1;
        }
    };
    const parser: md.MD_PARSER = .{
        .flags = md.MD_FLAG_NOHTMLBLOCKS,
        .enter_block = Check.block,
        .leave_block = Check.block,
        .enter_span = Check.span,
        .leave_span = Check.span,
        .text = Check.shown,
    };
    return md.md_parse(text.ptr, @intCast(text.len), &parser, null) == 0;
}

fn previewText(buf: []u8, body: []const u8) []const u8 {
    var len = @min(buf.len, body.len);
    while (len > 0 and !std.unicode.utf8ValidateSlice(body[0..len])) len -= 1;
    for (body[0..len], 0..) |c, i| buf[i] = switch (c) {
        '"' => '\'',
        0...31, '<', '>', '&', '\\' => ' ',
        else => c,
    };
    return std.mem.trim(u8, buf[0..len], whitespace);
}

// Remove complete comments before looking for sections or footnotes, including
// across blank lines. Preserve source line numbers and literal code examples.
pub fn withoutComments(a: Allocator, text: []const u8) ![]const u8 {
    if (std.mem.find(u8, text, "<!--") == null) return text;
    const source = try Prose.scan(a, text, .comments);
    var out: std.ArrayList(u8) = .empty;
    var cursor: usize = 0;
    var i: usize = 0;
    while (std.mem.findPos(u8, text, i, "<!--")) |start| {
        i = start + 4;
        if (!source[start].prose) continue;
        var before = start;
        while (before > 0 and text[before - 1] == '\\') before -= 1;
        if ((start - before) % 2 != 0) continue;
        const end = std.mem.findPos(u8, text, i, "-->") orelse break;
        try out.appendSlice(a, text[cursor..start]);
        try out.appendNTimes(a, '\n', std.mem.countScalar(u8, text[start..end], '\n'));
        cursor = end + 3;
        i = cursor;
    }
    if (cursor == 0) return text;
    try out.appendSlice(a, text[cursor..]);
    return out.items;
}

/// What md4c says about one byte: ordinary text, any text at all, or inside a
/// list item or a quote. Bytes with the same number are in the same block.
pub const Source = struct { prose: bool = false, shown: bool = false, contained: bool = false, block: u32 = 0 };
/// Asks the same Markdown parser about literal ranges instead of approximating
/// fences in nested quotes/lists, escaped delimiters, inline code and math.
pub const Prose = struct {
    source: []const u8,
    mask: []Source,
    blocks_left: usize = markdown.max_blocks,
    items_left: usize = markdown.max_items,
    containers: usize = 0,
    /// Inside a table that the renderer shows as source.
    raw_table: bool = false,
    link_depth: usize = 0,
    block: u32 = 0,
    /// Looking for math, md4c must not know about it: this shows what the text is without.
    mode: enum { sections, comments, math },

    pub fn scan(a: Allocator, body: []const u8, mode: @FieldType(Prose, "mode")) ![]Source {
        const source = try a.dupe(u8, body);
        // Otherwise md4c may consume a one-word note as a link definition.
        for (source, 0..) |*c, i| if (c.* == '[') {
            const id = noteId(source[i..]) orelse continue;
            const end = i + id.len + 3;
            if (end < source.len and source[end] == ':') c.* = 'x';
        };
        var p = Prose{ .source = source, .mask = try a.alloc(Source, source.len), .mode = mode };
        @memset(p.mask, .{});
        const plain = md.MD_FLAG_NOHTML | md.MD_FLAG_TABLES;
        const flags: c_uint = if (mode == .math)
            plain | md.MD_FLAG_TASKLISTS | md.MD_FLAG_STRIKETHROUGH | md.MD_FLAG_PERMISSIVEURLAUTOLINKS
        else
            plain | md.MD_FLAG_LATEXMATHSPANS;
        const parser: md.MD_PARSER = .{
            .flags = flags,
            .enter_block = enterBlock,
            .leave_block = leaveBlock,
            .enter_span = enterSpan,
            .leave_span = leaveSpan,
            .text = mark,
        };
        if (md.md_parse(source.ptr, @intCast(source.len), &parser, &p) != 0) return error.Markdown;
        return p.mask;
    }
    fn enterBlock(kind: md.MD_BLOCKTYPE, info: ?*anyopaque, data: ?*anyopaque) callconv(.c) c_int {
        // Splitting the file must not grant every section a fresh widget budget.
        const p: *Prose = @ptrCast(@alignCast(data.?));
        p.block += 1;
        if (p.raw_table) return 0; // A single block.
        if (kind == md.MD_BLOCK_LI or kind == md.MD_BLOCK_QUOTE) p.containers += 1;
        const left = if (kind == md.MD_BLOCK_LI) &p.items_left else &p.blocks_left;
        if (left.* == 0) return 1;
        left.* -= 1;
        if (kind == md.MD_BLOCK_TABLE) p.raw_table = !markdown.tableFits(@ptrCast(@alignCast(info.?)), p.blocks_left);
        return 0;
    }
    fn leaveBlock(kind: md.MD_BLOCKTYPE, _: ?*anyopaque, data: ?*anyopaque) callconv(.c) c_int {
        const p: *Prose = @ptrCast(@alignCast(data.?));
        p.block += 1;
        if (kind == md.MD_BLOCK_TABLE) p.raw_table = false;
        if (kind == md.MD_BLOCK_LI or kind == md.MD_BLOCK_QUOTE) p.containers -= 1;
        return 0;
    }
    fn enterSpan(kind: md.MD_SPANTYPE, info: ?*anyopaque, data: ?*anyopaque) callconv(.c) c_int {
        const p: *Prose = @ptrCast(@alignCast(data.?));
        if (p.linked(kind, info)) p.link_depth += 1;
        return 0;
    }
    fn leaveSpan(kind: md.MD_SPANTYPE, info: ?*anyopaque, data: ?*anyopaque) callconv(.c) c_int {
        const p: *Prose = @ptrCast(@alignCast(data.?));
        if (p.linked(kind, info)) p.link_depth -= 1;
        return 0;
    }
    /// The text of a link can hold a formula, but an address in the text cannot.
    fn linked(p: *Prose, kind: md.MD_SPANTYPE, info: ?*anyopaque) bool {
        if (p.mode != .math) return kind == md.MD_SPAN_A or kind == md.MD_SPAN_IMG;
        return kind == md.MD_SPAN_A and @as(*const md.MD_SPAN_A_DETAIL, @ptrCast(@alignCast(info.?))).is_autolink != 0;
    }
    fn mark(kind: md.MD_TEXTTYPE, ptr: [*c]const u8, len: md.MD_SIZE, data: ?*anyopaque) callconv(.c) c_int {
        const p: *Prose = @ptrCast(@alignCast(data.?));
        const start = @intFromPtr(ptr) -% @intFromPtr(p.source.ptr);
        if (start > p.mask.len or len > p.mask.len - start) return 0;
        const prose = kind == md.MD_TEXT_NORMAL and (p.mode == .comments or p.link_depth == 0);
        @memset(p.mask[start..][0..len], .{ .prose = prose, .shown = true, .contained = p.containers != 0, .block = p.block });
        return 0;
    }
};

test "Markdown sections ignore fenced and inline examples and keep note order" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const plan = try prepare(arena.allocator(),
        \\---
        \\title: Report
        \\---
        \\~~~markdown
        \\<details><summary>Code</summary>
        \\[^note]: Literal
        \\~~~
        \\> ```
        \\> [^a]
        \\> ```
        \\An escaped \[^a] and [a link [^a]](https://example.org).
        \\`[^a]` then [^note] and [^a].
        \\[^a]: Alpha
        \\[^note]: First
        \\    continued
    );
    try std.testing.expectEqualStrings("title: Report", plan.metadata.?);
    try std.testing.expectEqual(1, plan.parts.items.len);
    const body = plan.parts.items[0].text;
    try std.testing.expect(std.mem.find(u8, body, "[^note]: Literal") != null);
    try std.testing.expect(std.mem.find(u8, body, "\\[^a] and [a link [^a]]") != null);
    try std.testing.expect(std.mem.find(u8, body, "`[^a]` then") != null);
    try std.testing.expect(std.mem.find(u8, body, "> [^a]") != null);
    try std.testing.expectEqual(2, plan.notes.items.len);
    try std.testing.expectEqualStrings("First\ncontinued", plan.notes.items[0].body);
    try std.testing.expectEqualStrings("fn-a", plan.notes.items[1].anchor);
}

test "Markdown sections preserve rules, reject arbitrary attributes and bound expansion" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const raw = "---\nSome text\n---\n<details onclick=bad>Not a disclosure</details>";
    const plan = try prepare(a, raw);
    try std.testing.expect(plan.metadata == null);
    try std.testing.expectEqualStrings(raw, plan.parts.items[0].text);
    try std.testing.expectError(error.IncompleteSection, prepare(a, "<details>Still typing"));
    var input: std.ArrayList(u8) = .empty;
    for (0..max_depth + 1) |_| try input.appendSlice(a, "<details>");
    try std.testing.expectError(error.TooDeep, prepare(a, input.items));
    input.clearRetainingCapacity();
    for (0..513) |_| try input.appendSlice(a, "[^x]");
    try input.appendSlice(a, "\n\n[^x]: Text");
    try std.testing.expectError(error.TooManyReferences, prepare(a, input.items));
}

test "Markdown parts share link definitions, and a section in a list stays in it" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const plan = try prepare(a,
        \\See the [docs][d] and [this][e].
        \\<details><summary>More</summary>
        \\
        \\```
        \\[code]: https://example.org/no
        \\```
        \\</details>
        \\
        \\1. One
        \\   <details><summary>Log</summary>
        \\
        \\   text
        \\
        \\   </details>
        \\2. Two
        \\
        \\[d]: https://example.org/docs "Title"
        \\[e]:
        \\  https://example.org/next
        \\[plain]: is not a definition
    );
    try std.testing.expectEqualStrings("[d]: https://example.org/docs \"Title\"\n[e]:\n  https://example.org/next\n", plan.links);
    try std.testing.expectEqual(3, plan.parts.items.len);
    try std.testing.expectEqualStrings("More", plan.parts.items[0].after.open.title);
    try std.testing.expect(std.mem.find(u8, plan.parts.items[2].text, "   <details><summary>Log</summary>") != null);
}

test "Markdown comments hide entire sections and notes, not literal examples" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const input =
        \\<!-- badges
        \\<details><summary>Hidden</summary>
        \\
        \\[^x]: private
        \\</details> -->
        \\visible<!-- inline -->!
        \\`<!-- literal -->` and \<!-- escaped -->
        \\```html
        \\<!-- example -->
        \\```
    ;
    const text = try withoutComments(a, input);
    try std.testing.expectEqualStrings("\n\n\n\n\nvisible!\n`<!-- literal -->` and \\<!-- escaped -->\n```html\n<!-- example -->\n```", text);
    const plan = try prepare(a, text);
    try std.testing.expectEqual(1, plan.parts.items.len);
    try std.testing.expectEqual(0, plan.notes.items.len);
}

test "Markdown keeps sections, notes and hidden comments beside a table that is shown as source" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var input: std.ArrayList(u8) = .empty;
    try input.appendSlice(a, "<!-- hidden -->\n<details><summary>More</summary>\n\nA note[^n].\n\n</details>\n\n[^n]: Text.\n\n|a|b|c|d|e|\n|-|-|-|-|-|\n");
    for (0..450) |_| try input.appendSlice(a, "|1|2|3|4|5|\n");
    const text = try withoutComments(a, input.items);
    try std.testing.expect(std.mem.find(u8, text, "hidden") == null);
    const plan = try prepare(a, text);
    try std.testing.expectEqual(3, plan.parts.items.len);
    try std.testing.expectEqual(1, plan.notes.items.len);
}

test "Markdown GTK sections: long changelog keeps headings, inline styles and source jumps" {
    if (std.c.getenv("RENUX_MARKDOWN_TEST") == null) return error.SkipZigTest;
    @import("adw").init();
    const window = gtk.Window.new();
    defer window.destroy();
    var input: std.ArrayList(u8) = .empty;
    const a = std.testing.allocator;
    defer input.deinit(a);
    try input.appendSlice(a, "<details><summary>Older</summary>old</details>\n## Changes\n");
    for (0..2100) |i| try input.print(a, "- **Added** `feature {d}`\n", .{i});
    try input.appendSlice(a, "\n### Done");
    var jump: @import("hooks.zig").SourceJump = .{ .line = 2102 };
    const page = render(input.items, .{ .jump = &jump }, null);
    window.setChild(page);
    const title = heading(page, "Changes") orelse return error.MissingHeading;
    try std.testing.expectEqual(14, title.getMarginTop());
    try std.testing.expect(heading(page, "Done") != null);
    const row = jump.label orelse return error.MissingRow;
    try std.testing.expectEqualStrings("Added feature 2099", std.mem.span(row.getText())[jump.byte..]);
    try std.testing.expect(std.mem.find(u8, std.mem.span(row.getLabel()), "<b>Added</b>") != null);
    const list = title.getNextSibling().?;
    var next = list.getFirstChild();
    var labels: usize = 0;
    while (next) |child| : (next = child.getNextSibling()) labels += 1;
    try std.testing.expect(labels > 1 and labels < 64);
    var height: c_int = 0;
    page.measure(.vertical, 540, &height, null, null, null);
    try std.testing.expect(height > 2100);

    input.clearRetainingCapacity();
    for (0..markdown.max_items + 1) |_| try input.appendSlice(a, "- item\n");
    const over = markdown.render(input.items);
    window.setChild(over);
    try std.testing.expect(over.getFirstChild().?.hasCssClass("warning") != 0);
    try std.testing.expect(over.getLastChild().?.hasCssClass("monospace") != 0);
}

test "Markdown source links map through markup, repeated lines, sections and code" {
    if (std.c.getenv("RENUX_MARKDOWN_TEST") == null) return error.SkipZigTest;
    @import("adw").init();
    const window = gtk.Window.new();
    defer window.destroy();
    const text =
        \\---
        \\title: Test
        \\---
        \\# Title
        \\**Grüße** &amp; [link](https://example.com)
        \\same
        \\same
        \\
        \\- **Several servers.** Connect
        \\<details><summary>Code</summary>
        \\```text
        \\first
        \\second
        \\```
        \\</details>
    ;
    for ([_]struct { line: u32, prefix: []const u8, at: []const u8 }{
        .{ .line = 7, .prefix = "Grüße & link same ", .at = "same" },
        .{ .line = 8, .prefix = "", .at = "Several servers." },
        .{ .line = 9, .prefix = "", .at = "Several servers." },
        .{ .line = 13, .prefix = "first\n", .at = "second" },
    }) |case| {
        var jump: @import("hooks.zig").SourceJump = .{ .line = case.line };
        window.setChild(render(text, .{ .jump = &jump }, null));
        const value = std.mem.span((jump.label orelse return error.NoLabel).getText());
        try std.testing.expectEqualStrings(case.prefix, value[0..jump.byte]);
        try std.testing.expect(std.mem.startsWith(u8, value[jump.byte..], case.at));
    }
}

fn headingsIn(a: Allocator, widget: *gtk.Widget, found: *std.ArrayList(*gtk.Label)) !void {
    // A closed expander's child is not in the ordinary widget tree.
    if (gobject.ext.cast(gtk.Expander, widget)) |e| return headingsIn(a, e.getChild() orelse return, found);
    if (gobject.ext.cast(gtk.Label, widget)) |label| {
        if (widget.hasCssClass("md-heading") != 0) try found.append(a, label);
        return;
    }
    var next = widget.getFirstChild();
    while (next) |child| : (next = child.getNextSibling()) try headingsIn(a, child, found);
}

test "Markdown headings and their anchors are the ones in outline.json, which the host is held to as well" {
    if (std.c.getenv("RENUX_MARKDOWN_TEST") == null) return error.SkipZigTest;
    @import("adw").init();
    const window = gtk.Window.new();
    defer window.destroy();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const Case = struct {
        name: []const u8,
        markdown: []const []const u8,
        headings: []const struct { level: u8, text: []const u8, anchor: []const u8 },
    };
    const cases = try std.json.parseFromSliceLeaky([]const Case, a, @embedFile("outline.json"), .{});
    var wrong: usize = 0;
    for (cases) |case| {
        const page = render(try std.mem.join(a, "\n", case.markdown), .{}, null);
        window.setChild(page);
        var found: std.ArrayList(*gtk.Label) = .empty;
        try headingsIn(a, page, &found);
        const same = found.items.len == case.headings.len and for (case.headings, found.items) |want, label| {
            var class: [4]u8 = undefined;
            const level = try std.fmt.bufPrintSentinel(&class, "h{d}", .{want.level}, 0);
            const link = try std.fmt.allocPrint(a, "#{s}", .{want.anchor});
            if (label.as(gtk.Widget).hasCssClass(level) == 0 or !std.mem.eql(u8, want.text, std.mem.span(label.getText()))) break false;
            if (heading(page, link) != label.as(gtk.Widget)) break false;
        } else true;
        if (same) continue;
        wrong += 1;
        std.debug.print("outline.json, \"{s}\": the reader shows\n", .{case.name});
        var search: Search = .{ .a = a, .target = "" };
        for (found.items) |label| {
            std.debug.print("  {s} \"{s}\" #{s}\n", .{ label.as(gtk.Widget).getCssClasses()[1], label.getText(), try search.slug(label.getText()) });
        }
    }
    try std.testing.expectEqual(0, wrong);
}

test "Markdown source links reach the line of a footnote that was asked for" {
    if (std.c.getenv("RENUX_MARKDOWN_TEST") == null) return error.SkipZigTest;
    @import("adw").init();
    const window = gtk.Window.new();
    defer window.destroy();
    var jump: @import("hooks.zig").SourceJump = .{ .line = 7 };
    window.setChild(render(
        \\---
        \\title: Test
        \\---
        \\Text[^a].
        \\
        \\[^a]: one
        \\    two
        \\    three
        \\    four
    , .{ .jump = &jump }, null));
    const value = std.mem.span((jump.label orelse return error.NoLabel).getText());
    try std.testing.expect(std.mem.startsWith(u8, value[jump.byte..], "two"));
}

test "Markdown GTK sections: reload, nested navigation, note previews and backlinks" {
    if (std.c.getenv("RENUX_MARKDOWN_TEST") == null) return error.SkipZigTest;
    @import("adw").init();
    const window = gtk.Window.new();
    defer window.destroy();
    const hooks: Hooks = .{ .link = struct {
        fn link(_: ?*anyopaque, _: []const u8) void {}
    }.link };
    const text =
        \\---
        \\title: <b>Plain</b>
        \\---
        \\# Let's go!
        \\<details open><summary>Test</summary>
        \\<details>
        \\<summary>Inside</summary>
        \\## Let's go!
        \\A note[^n].
        \\</details>
        \\</details>
        \\[^n]: Text of the note.
    ;
    const page = render(text, hooks, null);
    window.setChild(page);
    const meta = gobject.ext.cast(gtk.Expander, page.getFirstChild().?).?;
    const outer = gobject.ext.cast(gtk.Expander, page.getFirstChild().?.getNextSibling().?.getNextSibling().?).?;
    const inner = gobject.ext.cast(gtk.Expander, outer.getChild().?.getFirstChild().?).?;
    try std.testing.expect(meta.getExpanded() == 0 and outer.getExpanded() != 0 and inner.getExpanded() == 0);
    outer.setExpanded(0);
    try std.testing.expect(heading(page, "#missing") == null and outer.getExpanded() == 0);
    try std.testing.expect(heading(page, "#lets-go-1").? != heading(page, "Let's go!").?);
    try std.testing.expect(outer.getExpanded() != 0 and inner.getExpanded() != 0);
    meta.setExpanded(1);
    const updated = render(text ++ "\nNew text", hooks, page);
    window.setChild(updated);
    const restored = gobject.ext.cast(gtk.Expander, updated.getFirstChild().?).?;
    const old_outer = gobject.ext.cast(gtk.Expander, updated.getFirstChild().?.getNextSibling().?.getNextSibling().?).?;
    const old_inner = gobject.ext.cast(gtk.Expander, old_outer.getChild().?.getFirstChild().?).?;
    try std.testing.expect(restored.getExpanded() != 0 and old_inner.getExpanded() != 0);
    old_outer.setExpanded(0);
    const row = heading(updated, "#fn-n").?;
    try std.testing.expect(row.hasCssClass("md-footnote") != 0);
    const ref = gobject.ext.cast(gtk.Label, heading(updated, "#fnref-n").?).?;
    try std.testing.expect(old_outer.getExpanded() != 0);
    try std.testing.expectEqualStrings("A note[1].", std.mem.span(ref.getText()));
    try std.testing.expect(std.mem.find(u8, std.mem.span(ref.getLabel()), "Text of the note.") != null);

    const linked = render(
        \\See [docs][d].
        \\<details><summary>More</summary>
        \\
        \\<a name="Here"></a>
        \\
        \\## # Literal
        \\</details>
        \\
        \\[d]: https://example.org/docs
    , hooks, null);
    window.setChild(linked);
    const link = gobject.ext.cast(gtk.Label, linked.getFirstChild().?.getFirstChild().?).?;
    try std.testing.expectEqualStrings("See <a href=\"https://example.org/docs\">docs</a>.", std.mem.span(link.getLabel()));
    const literal = titled(linked, "# Literal") orelse return error.MissingHeading;
    try std.testing.expect(heading(linked, "#here") == literal);
}
