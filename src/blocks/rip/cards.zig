//! A single transcript row. Widgets own the displayed text; no JSON, parsing
//! arena, or shared rendering budget is retained by a signal handler.
const std = @import("std");
const gtk = @import("gtk");
const icons = @import("../../icons/icons.zig");
const gdk = @import("gdk");
const glib = @import("glib");
const gobject = @import("gobject");
const json = @import("../../util/json.zig");
const Hooks = @import("../markdown/hooks.zig").Hooks;
const markdown = @import("../markdown/renderer.zig");
const Figure = @import("../markdown/passages.zig").Figure;
const syntax = @import("../markdown/syntax.zig");
const media = @import("../markdown/media.zig");
const preview = @import("../../ui/preview.zig");
const fold = @import("fold.zig");
const sent = @import("sent.zig");
const theme = @import("theme.zig");
const pages = @import("pages.zig");
const parts = @import("parts.zig");
const Patch = @import("diff.zig").Patch;
const eq = std.mem.eql;

pub const css = @embedFile("cards.css");
const Kind = enum { user, assistant, thought, tool, shell, notice, chat, compaction };
const State = enum { running, done, @"error" };

pub fn render(item: std.json.Value, hooks: Hooks) *gtk.Widget {
    const kind = std.meta.stringToEnum(Kind, json.str(item, "kind") orelse "") orelse .notice;
    const state = std.meta.stringToEnum(State, json.str(item, "state") orelse "") orelse .done;
    const text = json.str(item, "text") orelse "";
    const name = json.str(item, "name") orelse "";
    const detail = json.str(item, "detail") orelse "";
    const box = gtk.Box.new(.vertical, 6);
    const root = box.as(gtk.Widget);
    root.addCssClass("rip-row");
    switch (kind) {
        .tool, .thought, .shell, .compaction => return if (json.get(item, "page")) |page|
            pages.card(page, hooks.ctx)
        else if (kind == .tool and state == .done and eq(u8, name, "figure"))
            figure(box, item, detail, hooks)
        else
            call(box, kind, state, item, name, detail, text, hooks),
        .chat => {
            const said = Said.of(name, detail);
            return call(box, kind, if (said.failed) .@"error" else state, item, name, detail, text, hooks);
        },
        .assistant => {
            if (text.len != 0) box.append(markdown.renderWith(text, hooks)) else if (state == .running) box.append(label("Responding…", "rip-muted"));
        },
        .user => {
            root.addCssClass("rip-user");
            if (comments(item, text)) |w| {
                box.setSpacing(14);
                box.append(w);
            } else if (text.len > 0) appendText(box, text, "rip-prose");
            attachments(box, item, hooks, null);
        },
        .notice => {
            if (json.boolean(item, "quiet") == true) return pages.line(text);
            const level = json.str(item, "level") orelse "";
            root.addCssClass("rip-notice");
            if (state == .@"error" or eq(u8, level, "error")) root.addCssClass("rip-failed") else if (eq(u8, level, "warning")) root.addCssClass("rip-warning");
            if (name.len > 0) appendText(box, name, "rip-title");
            if (detail.len > 0) appendText(box, detail, "rip-muted");
            // Labelled help (e.g. /hotkeys) is Markdown; session metadata
            // and diagnostics are literal lines. Don't load notice media.
            if (json.boolean(item, "markdown") == true) {
                box.append(markdown.renderWith(text, .{ .same_font = true, .link = hooks.link, .accepts_link = hooks.accepts_link, .ctx = hooks.ctx, .syntax_left = hooks.syntax_left, .code_style = hooks.code_style, .syntax = hooks.syntax }));
            } else if (text.len > 0) appendText(box, text, "rip-prose");
        },
    }
    if (json.boolean(item, "truncated") == true) box.append(label("Message truncated", "rip-muted"));
    return root;
}

/// A drawing stands in the text as in a paper, with its caption below.
fn figure(box: *gtk.Box, item: json.Value, title: []const u8, hooks: Hooks) *gtk.Widget {
    const root = box.as(gtk.Widget);
    root.addCssClass("rip-figure");
    box.setSpacing(8);
    var buf: [48]u8 = undefined;
    const number = json.int(item, "number") orelse 0;
    const name = if (number > 0) std.fmt.bufPrint(&buf, "Figure {d}", .{number}) catch "Figure" else "Figure";
    var full: [1024]u8 = undefined;
    const caption = if (title.len == 0) name else std.fmt.bufPrint(&full, "{s}: {s}", .{ name, title[0..@min(title.len, 900)] }) catch name;
    const below = label(caption, "rip-caption");
    const text = gobject.ext.cast(gtk.Label, below).?;
    attachments(box, item, hooks, text.getText());
    text.setWrap(1);
    text.setWrapMode(.word_char);
    text.setJustify(.center);
    text.setXalign(0.5);
    text.setSelectable(1);
    below.setFocusable(0);
    box.append(below);
    const words = std.mem.span(text.getText());
    if (title.len != 0 and words.len > name.len + 2) Figure.set(root, text, "Figure", words[name.len + 2 ..], @intCast(name.len + 2));
    return root;
}

/// What an agent wrote, by its short form in rip: "report from scout · succeeded · Workspace is".
const Said = struct {
    kind: []const u8,
    gist: []const u8,
    failed: bool,
    settled: bool,

    fn brief(said: Said, buf: []u8) []const u8 {
        var w = std.Io.Writer.fixed(buf);
        if (said.kind.len != 0) w.print("{s} · ", .{said.kind}) catch {};
        plain(&w, said.gist) catch {};
        var len = w.end;
        while (len > 0 and !std.unicode.utf8ValidateSlice(buf[0..len])) len -= 1;
        return buf[0..len];
    }

    fn of(name: []const u8, line: []const u8) Said {
        const kind, const rest = std.mem.cut(u8, line, " from ") orelse return .{ .kind = "", .gist = line, .failed = false, .settled = false };
        const after = std.mem.cutPrefix(u8, rest, name) orelse return .{ .kind = "", .gist = line, .failed = false, .settled = false };
        const dot = " · ";
        for ([_][]const u8{ "succeeded", "failed" }, 0..) |word, i| {
            const left = std.mem.cutPrefix(u8, std.mem.cutPrefix(u8, after, dot) orelse break, word) orelse continue;
            return .{ .kind = kind, .gist = std.mem.cutPrefix(u8, left, dot) orelse left, .failed = i == 1, .settled = true };
        }
        return .{ .kind = kind, .gist = std.mem.cutPrefix(u8, after, dot) orelse after, .failed = false, .settled = false };
    }
};

test "what an agent wrote is told without its name, which stands before it" {
    const report = Said.of("scout", "report from scout · succeeded · Workspace is here");
    try std.testing.expectEqualStrings("report", report.kind);
    try std.testing.expectEqualStrings("Workspace is here", report.gist);
    try std.testing.expect(report.settled and !report.failed);
    try std.testing.expect(Said.of("scout", "report from scout · failed · No space").failed);
    try std.testing.expectEqualStrings("Hi · you", Said.of("scout", "direct message from scout · Hi · you").gist);
    try std.testing.expectEqualStrings("Something else", Said.of("scout", "Something else").gist);
}

/// The comments sent with a message, each next to what it is about.
pub fn comments(item: json.Value, text: []const u8) ?*gtk.Widget {
    if (json.boolean(item, "truncated") == true) return null;
    var found: [64]sent.Comment = undefined;
    const message = sent.parse(text, &found) orelse return null;
    const box = gtk.Box.new(.vertical, 14);
    for (message.comments, 1..) |comment, n| {
        var buf: [8]u8 = undefined;
        const number = label(std.fmt.bufPrint(&buf, "{d}", .{n}) catch "", "rip-number");
        number.addCssClass(accents[(n - 1) % accents.len]);
        gobject.ext.cast(gtk.Label, number).?.setXalign(0.5);
        number.setValign(.start);
        const both = gtk.Box.new(.vertical, 2);
        appendText(both, comment.quote, "rip-quote");
        appendText(both, comment.text, "rip-prose");
        box.append(parts.pair(number, both.as(gtk.Widget), 10));
    }
    if (message.message.len != 0) appendText(box, message.message, "rip-prose");
    return box.as(gtk.Widget);
}
/// The colors that passages.zig highlights numbered comments with.
const accents = [6][*:0]const u8{ "n1", "n2", "n3", "n4", "n5", "n6" };

/// `own` is one of Renux's icons, for what not every icon theme has.
const Tool = struct { title: []const u8, icon: [:0]const u8 = "", own: ?icons.Kind = null, target: enum { none, file, web, search } = .none };

fn describe(kind: Kind, name: []const u8) Tool {
    if (kind == .thought) return .{ .title = "Thinking", .own = .thought };
    if (kind == .compaction) return .{ .title = "Context summary", .icon = "view-list-symbolic" };
    if (kind == .shell) return .{ .title = "Shell", .icon = "utilities-terminal-symbolic" };
    if (kind == .chat) return .{ .title = name, .own = .chat };
    const Name = enum { bash, read, write, edit, ast, find, ls, grep, web_search, web_fetch, browser, subagent, task, tasks, todo, chat, artifact, figure };
    return switch (std.meta.stringToEnum(Name, name) orelse return .{ .title = if (name.len != 0) name else "Tool", .icon = "system-run-symbolic" }) {
        .bash => .{ .title = "Bash", .icon = "utilities-terminal-symbolic" },
        .read => .{ .title = "Read", .own = .file, .target = .file },
        .edit => .{ .title = "Edit", .icon = "document-edit-symbolic", .target = .file },
        .write => .{ .title = "Write", .own = .write, .target = .file },
        .ast => .{ .title = "AST", .icon = "edit-find-replace-symbolic", .target = .file },
        .find => .{ .title = "Find", .icon = "edit-find-symbolic", .target = .search },
        .ls => .{ .title = "List", .icon = "folder-open-symbolic", .target = .search },
        .grep, .web_search => .{ .title = "Search", .icon = "system-search-symbolic", .target = .search },
        .browser, .web_fetch => .{ .title = "Browser", .own = .globe, .target = .web },
        .subagent => .{ .title = "Subagent", .icon = "system-users-symbolic" },
        .task, .tasks, .todo => .{ .title = "Tasks", .own = .tasks },
        .chat => .{ .title = "Chat", .own = .chat },
        .artifact => .{ .title = "Artifact" },
        .figure => .{ .title = "Figure", .own = .picture },
    };
}

fn call(box: *gtk.Box, kind: Kind, state: State, item: json.Value, name: []const u8, detail: []const u8, text: []const u8, hooks: Hooks) *gtk.Widget {
    const root = box.as(gtk.Widget);
    root.addCssClass("rip-call");
    box.setSpacing(0);
    if (state == .@"error") root.addCssClass("rip-failed") else if (json.boolean(item, "quiet") == true) root.addCssClass("rip-quiet");
    const tool = describe(kind, name);
    const shell = kind == .shell or eq(u8, name, "bash");
    const said: ?Said = if (kind == .chat) .of(name, detail) else null;
    const raw = json.str(item, "diff") orelse "";
    const patch = Patch.parse(raw[0..@min(raw.len, 64 * 1024)]);
    const button = gtk.ToggleButton.new();
    const toggle_widget = button.as(gtk.Widget);
    toggle_widget.addCssClass("rip-toggle");
    toggle_widget.setFocusOnClick(0);
    toggle_widget.setCursorFromName("pointer");
    const header = gtk.Box.new(.horizontal, 8);
    const sign: Sign = if (eq(u8, name, "artifact")) .page else if (tool.own) |own| .{ .own = own } else .{ .named = tool.icon };
    header.append(sign.image(root));
    const title = oneLine(if (kind == .thought and state == .done) "Thought" else tool.title, "rip-title");
    title.setMaxWidthChars(18);
    header.append(title.as(gtk.Widget));
    var short: [512]u8 = undefined;
    const brief = oneLine(if (said) |s| s.brief(&short) else if (detail.len == 0 and kind == .thought) gist(&short, text, state == .running) else detail, if (kind == .thought or said != null) "rip-muted" else "rip-detail");
    if (said != null) {
        title.as(gtk.Widget).addCssClass("rip-name");
        theme.person(title.as(gtk.Widget), name);
    }
    brief.as(gtk.Widget).setHexpand(1);
    if (tool.target != .none) brief.as(gtk.Widget).addCssClass("rip-target");
    if (shell) syntax.highlight(brief, std.mem.span(brief.getText()), "bash", hooks.syntax);
    const agents = kind == .tool and eq(u8, name, "subagent");
    if (agents) brief.as(gtk.Widget).addCssClass("rip-agents");
    if (tool.target == .file) brief.setEllipsize(.start);
    if (tool.target == .web) brief.setEllipsize(.middle);
    header.append(brief.as(gtk.Widget));
    Head.set(root, .{ .sign = sign, .title = title, .brief = brief });
    var buf: [64]u8 = undefined;
    if (patch.added > 0) header.append(label(std.fmt.bufPrint(&buf, "+{d}", .{patch.added}) catch "", "rip-plus"));
    if (patch.removed > 0) header.append(label(std.fmt.bufPrint(&buf, "−{d}", .{patch.removed}) catch "", "rip-minus"));
    if (if (said) |s| s.settled else kind != .thought and kind != .compaction or state != .done) {
        const status = label(switch (state) {
            .running => "Running…",
            .done => "✓",
            .@"error" => if (said != null) "Failed" else "Error",
        }, "rip-state");
        if (state == .done) {
            status.as(gtk.Accessible).updateProperty(.label, @as([*:0]const u8, "Done"), @as(c_int, -1));
        }
        status.addCssClass(switch (state) {
            .running => "rip-running",
            .done => "rip-done",
            .@"error" => "rip-error",
        });
        status.setValign(.center);
        header.append(status);
    }
    const arrow = gtk.Image.newFromIconName("go-next-symbolic");
    arrow.setPixelSize(12);
    arrow.as(gtk.Widget).addCssClass("rip-arrow");
    header.append(arrow.as(gtk.Widget));
    button.as(gtk.Button).setChild(header.as(gtk.Widget));
    box.append(toggle_widget);

    const body = gtk.Box.new(.vertical, 6);
    body.as(gtk.Widget).addCssClass("rip-body");
    const link = opener(tool.target, detail, hooks);
    const repeat_detail = said == null and detail.len > 0 and (link != null or shell or detail.len > 48 or std.mem.indexOfScalar(u8, detail, '\n') != null);
    if (repeat_detail or kind == .thought) {
        // A selectable copy replaces the compact preview on expansion. Keep
        // the state and disclosure controls anchored to the trailing edge.
        const spacer = gtk.Box.new(.horizontal, 0);
        spacer.as(gtk.Widget).setHexpand(1);
        header.insertChildAfter(spacer.as(gtk.Widget), brief.as(gtk.Widget));
        _ = button.as(gobject.Object).bindProperty("active", brief.as(gobject.Object), "visible", .{ .sync_create = true, .invert_boolean = true });
        _ = button.as(gobject.Object).bindProperty("active", spacer.as(gobject.Object), "visible", .{ .sync_create = true });
    }
    if (repeat_detail) {
        const command = appendTextLabel(body, detail, "rip-command");
        if (link) |w| {
            // Beside the path, at the end of the first line.
            const line = gtk.Box.new(.horizontal, 8);
            const text_widget = command.as(gtk.Widget);
            _ = text_widget.as(gobject.Object).ref();
            defer text_widget.as(gobject.Object).unref();
            body.remove(text_widget);
            text_widget.setHexpand(1);
            line.append(text_widget);
            line.append(w);
            body.prepend(line.as(gtk.Widget));
        }
        if (agents) command.as(gtk.Widget).addCssClass("rip-agents");
        if (shell and (hooks.syntax_left == null or hooks.syntax_left.?.* > 0) and syntax.available("bash")) {
            if (hooks.syntax_left) |left| left.* -= 1;
            syntax.highlight(command, std.mem.span(command.getText()), "bash", hooks.syntax);
        }
    }
    if (kind == .tool) attachments(body, item, hooks, null);
    if (patch.len > 0) body.append(patch.render(detail, hooks.syntax_left, hooks.syntax));
    if ((kind == .thought or said != null) and text.len != 0) {
        body.append(markdown.renderWith(text, .{ .same_font = true, .keep_lines = said != null, .link = hooks.link, .accepts_link = hooks.accepts_link, .ctx = hooks.ctx, .syntax_left = hooks.syntax_left, .code_style = hooks.code_style, .syntax = hooks.syntax }));
    } else if (text.len != 0) {
        const prose = kind == .compaction or eq(u8, name, "subagent") or eq(u8, name, "chat") or eq(u8, name, "task") or eq(u8, name, "tasks") or eq(u8, name, "todo");
        appendText(body, text, if (prose) "rip-prose" else if (patch.len > 0) "rip-muted" else "rip-output");
    }
    if (body.as(gtk.Widget).getFirstChild() == null) body.append(label(switch (state) {
        .running => "Waiting for output…",
        .done => "No output",
        .@"error" => "No error details",
    }, "rip-muted"));
    if (json.boolean(item, "hidden") == true) body.append(label("Excluded from model context", "rip-muted"));
    if (json.boolean(item, "truncated") == true or raw.len > 64 * 1024 or patch.clipped) body.append(label("Output truncated", "rip-muted"));
    const exit = json.int(item, "exit_code");
    const ms = json.int(item, "duration_ms");
    if (exit != null or ms != null) {
        const meta = gtk.Box.new(.horizontal, 12);
        if (exit) |n| meta.append(label(std.fmt.bufPrint(&buf, "Exit {d}", .{n}) catch "", "rip-muted"));
        if (ms) |n| meta.append(label(std.fmt.bufPrint(&buf, "{d} ms", .{n}) catch "", "rip-muted"));
        body.append(meta.as(gtk.Widget));
    }
    folds(root, box, button, body.as(gtk.Widget));
    // What the agent did stays closed. The output of the user's own command is what they asked for.
    button.setActive(@intFromBool(kind == .shell));
    return root;
}

/// The button opens and closes the body below it.
fn folds(root: *gtk.Widget, box: *gtk.Box, button: *gtk.ToggleButton, body: *gtk.Widget) void {
    const reveal = fold.new(body, .slide_down);
    box.append(reveal.as(gtk.Widget));
    root.as(gobject.Object).setData("rip-toggle", button);
    root.as(gobject.Object).setData("rip-reveal", reveal);
    button.as(gtk.Accessible).updateState(.expanded, @as(c_int, 0), @as(c_int, -1));
    // A closed revealer still asks its child for its size. With long outputs
    // that takes seconds, so what is closed is hidden as well.
    body.setVisible(0);
    _ = gobject.Object.signals.notify.connect(reveal, ?*anyopaque, &revealed, null, .{ .detail = "child-revealed" });
    _ = gtk.ToggleButton.signals.toggled.connect(button, *gtk.Revealer, &toggled, reveal, .{});
}

fn revealed(reveal: *gtk.Revealer, _: *gobject.ParamSpec, _: ?*anyopaque) callconv(.c) void {
    if (reveal.getRevealChild() == 0 and reveal.getChildRevealed() == 0) if (reveal.getChild()) |body| body.setVisible(0);
}

/// What a card says in one line, for the group that it is in.
const Head = struct {
    sign: Sign,
    title: *gtk.Label,
    brief: *gtk.Label,

    fn set(root: *gtk.Widget, head: Head) void {
        const kept: *Head = @ptrCast(@alignCast(glib.malloc(@sizeOf(Head))));
        kept.* = head;
        root.as(gobject.Object).setDataFull("rip-head", kept, &glib.free);
    }

    fn of(root: *gtk.Widget) ?*Head {
        return @ptrCast(@alignCast(root.as(gobject.Object).getData("rip-head")));
    }
};

const Sign = union(enum) {
    page,
    own: icons.Kind,
    named: [:0]const u8,

    fn image(sign: Sign, near: *gtk.Widget) *gtk.Widget {
        const w = switch (sign) {
            .page => pages.icon(),
            .own => |own| icons.image(own, 16),
            .named => |name| gtk.Image.newFromIconName(
                if (gtk.IconTheme.getForDisplay(near.getDisplay()).hasIcon(name) != 0) name else "dialog-information-symbolic",
            ).as(gtk.Widget),
        };
        w.addCssClass("rip-muted");
        return w;
    }

    fn same(a: Sign, b: Sign) bool {
        if (std.meta.activeTag(a) != std.meta.activeTag(b)) return false;
        return switch (a) {
            .page => true,
            .own => |own| own == b.own,
            .named => |name| eq(u8, name, b.named),
        };
    }
};

/// A thought in a few words: its headlines, or how it begins. While it is
/// still going on, only the newest one.
fn gist(buf: []u8, text: []const u8, running: bool) []const u8 {
    var w = std.Io.Writer.fixed(buf);
    var first: []const u8 = "";
    var lines = std.mem.tokenizeAny(u8, text, "\r\n");
    while (lines.next()) |raw| {
        const said = std.mem.trim(u8, raw, " \t#>-");
        if (first.len == 0) first = said;
        const headline = raw[0] == '#' or said.len > 4 and std.mem.startsWith(u8, said, "**") and std.mem.endsWith(u8, said, "**");
        if (!headline) continue;
        if (running) w.end = 0 else if (w.end != 0) w.writeAll(" · ") catch break;
        plain(&w, said) catch break;
    }
    if (w.end == 0) plain(&w, first) catch {};
    var len = w.end;
    // A full buffer may have cut a letter in two.
    while (len > 0 and !std.unicode.utf8ValidateSlice(buf[0..len])) len -= 1;
    return buf[0..len];
}

/// Without the marks of Markdown.
fn plain(w: *std.Io.Writer, text: []const u8) !void {
    var i: usize = 0;
    while (i < text.len) : (i += 1) {
        if (text[i] == '`') continue;
        if (text[i] == '*' and i + 1 < text.len and text[i + 1] == '*') {
            i += 1;
            continue;
        }
        try w.writeByte(text[i]);
    }
}

test "a thought is told by its headlines, without their marks" {
    var buf: [64]u8 = undefined;
    const text = "**Factoring `group` tests**\n\nI should look first.\n\n**Testing the rest**";
    try std.testing.expectEqualStrings("Factoring group tests · Testing the rest", gist(&buf, text, false));
    try std.testing.expectEqualStrings("Testing the rest", gist(&buf, text, true));
    try std.testing.expectEqualStrings("Plain words", gist(&buf, "\n- Plain **words**\nmore", false));
    try std.testing.expectEqualStrings("", gist(&buf, "", false));
    try std.testing.expect(std.unicode.utf8ValidateSlice(gist(buf[0..5], "äöüß", false)));
}

/// One row for several steps, as high as a single one. It opens onto their cards.
pub const Line = struct {
    root: *gtk.Widget,
    cards: *gtk.Box,

    const Parts = struct {
        slot: *gtk.Box,
        sign: ?Sign = null,
        title: *gtk.Label,
        brief: *gtk.Label,
        added: *gtk.Label,
        removed: *gtk.Label,
        failed: *gtk.Label,
        note: *gtk.Label,
        running: *gtk.Widget,
        slack: *gtk.Revealer,
    };

    pub fn new() Line {
        const box = gtk.Box.new(.vertical, 0);
        const root = box.as(gtk.Widget);
        root.addCssClass("rip-row");
        root.addCssClass("rip-call");
        root.addCssClass("rip-steps");
        const button = gtk.ToggleButton.new();
        const w = button.as(gtk.Widget);
        w.addCssClass("rip-toggle");
        w.setFocusOnClick(0);
        w.setCursorFromName("pointer");
        const header = gtk.Box.new(.horizontal, 8);
        const p: *Parts = @ptrCast(@alignCast(glib.malloc(@sizeOf(Parts))));
        const slack = gtk.Box.new(.vertical, 0).as(gtk.Widget);
        p.* = .{
            .slot = gtk.Box.new(.horizontal, 0),
            .title = oneLine("", "rip-title"),
            .brief = oneLine("", "rip-detail"),
            .added = oneLine("", "rip-plus"),
            .removed = oneLine("", "rip-minus"),
            .failed = oneLine("", "rip-state"),
            .note = oneLine("", "rip-muted"),
            .running = label("Running…", "rip-state"),
            .slack = fold.new(slack, .slide_up),
        };
        root.as(gobject.Object).setDataFull("rip-parts", p, &glib.free);
        p.brief.as(gtk.Widget).setHexpand(1);
        p.failed.as(gtk.Widget).addCssClass("rip-error");
        p.running.addCssClass("rip-running");
        header.append(p.slot.as(gtk.Widget));
        for ([_]*gtk.Label{ p.title, p.brief, p.added, p.removed, p.failed, p.note }) |l| header.append(l.as(gtk.Widget));
        header.append(p.running);
        for ([_]*gtk.Label{ p.added, p.removed, p.failed, p.note }) |l| l.setEllipsize(.none);
        const arrow = gtk.Image.newFromIconName("go-next-symbolic");
        arrow.setPixelSize(12);
        arrow.as(gtk.Widget).addCssClass("rip-arrow");
        header.append(arrow.as(gtk.Widget));
        button.as(gtk.Button).setChild(header.as(gtk.Widget));
        box.append(w);
        const inside = gtk.Box.new(.vertical, 2);
        inside.as(gtk.Widget).addCssClass("rip-steps-cards");
        folds(root, box, button, inside.as(gtk.Widget));
        p.slack.as(gtk.Widget).setCanTarget(0);
        box.append(p.slack.as(gtk.Widget));
        root.as(gobject.Object).setData("rip-cards", inside);
        return .{ .root = root, .cards = inside };
    }

    pub fn of(root: *gtk.Widget) Line {
        return .{ .root = root, .cards = @ptrCast(@alignCast(root.as(gobject.Object).getData("rip-cards").?)) };
    }

    fn pieces(line: Line) *Parts {
        return @ptrCast(@alignCast(line.root.as(gobject.Object).getData("rip-parts").?));
    }

    pub const Told = struct {
        /// The card that speaks for all, such as the one that is running.
        card: ?*gtk.Widget = null,
        title: [:0]const u8 = "",
        brief: [:0]const u8 = "",
        note: [:0]const u8 = "",
        added: usize = 0,
        removed: usize = 0,
        failed: usize = 0,
        running: bool = false,
    };

    pub fn describe(line: Line, told: Told) void {
        const p = line.pieces();
        const head = if (told.card) |card| Head.of(card) else null;
        const sign: Sign = if (head) |h| h.sign else .{ .named = "view-list-symbolic" };
        if (p.sign == null or !p.sign.?.same(sign)) {
            p.sign = sign;
            if (p.slot.as(gtk.Widget).getFirstChild()) |old| p.slot.remove(old);
            p.slot.append(sign.image(line.root));
        }
        if (head) |h| {
            p.title.setText(h.title.getText());
            const text = std.mem.span(h.brief.getText());
            var buf: [512]u8 = undefined;
            var len = @min(std.mem.indexOfScalar(u8, text, '\n') orelse text.len, buf.len - 1);
            while (len > 0 and len < text.len and text[len] & 0xc0 == 0x80) len -= 1;
            @memcpy(buf[0..len], text[0..len]);
            buf[len] = 0;
            p.brief.setText(buf[0..len :0].ptr);
            p.brief.setAttributes(h.brief.getAttributes());
            p.brief.setEllipsize(h.brief.getEllipsize());
            if (h.brief.getEllipsize() == .none) p.brief.setEllipsize(.end);
        } else {
            p.title.setText(told.title.ptr);
            p.brief.setText(told.brief.ptr);
            p.brief.setAttributes(null);
            p.brief.setEllipsize(.end);
        }
        const target = if (head) |h| h.brief.as(gtk.Widget).hasCssClass("rip-target") != 0 else false;
        if (target) p.brief.as(gtk.Widget).addCssClass("rip-target") else p.brief.as(gtk.Widget).removeCssClass("rip-target");
        var buf: [32]u8 = undefined;
        put(p.added, if (told.added == 0) "" else std.fmt.bufPrintSentinel(&buf, "+{d}", .{told.added}, 0) catch "");
        put(p.removed, if (told.removed == 0) "" else std.fmt.bufPrintSentinel(&buf, "−{d}", .{told.removed}, 0) catch "");
        put(p.failed, if (told.failed == 0) "" else std.fmt.bufPrintSentinel(&buf, "{d} failed", .{told.failed}, 0) catch "");
        put(p.note, told.note);
        p.running.setVisible(@intFromBool(told.running));
    }

    fn put(l: *gtk.Label, text: [:0]const u8) void {
        l.setText(text.ptr);
        l.as(gtk.Widget).setVisible(@intFromBool(text.len != 0));
    }

    /// Cards that went into the line left this much less to show. Give the
    /// height back slowly, or everything above would drop in one step.
    pub fn ease(line: Line, height: c_int) void {
        const space = line.pieces().slack;
        const left = space.as(gtk.Widget).getHeight() + height;
        fold.set(space, false, false);
        if (left < 3) return;
        space.getChild().?.setSizeRequest(-1, left);
        fold.set(space, true, false);
        fold.set(space, false, true);
    }
};

fn toggled(button: *gtk.ToggleButton, reveal: *gtk.Revealer) callconv(.c) void {
    const open = button.getActive();
    button.as(gtk.Accessible).updateState(.expanded, open, @as(c_int, -1));
    if (open != 0) if (reveal.getChild()) |body| body.setVisible(1);
    fold.set(reveal, open != 0, button.as(gtk.Widget).hasVisibleFocus() == 0);
}

/// Whether the card, or the line it is in, is still opening or closing.
pub fn moving(row: *gtk.Widget) bool {
    var at: ?*gtk.Widget = row;
    while (at) |w| : (at = w.getParent()) {
        const reveal: *gtk.Revealer = @ptrCast(@alignCast(w.as(gobject.Object).getData("rip-reveal") orelse continue));
        if (reveal.getRevealChild() != reveal.getChildRevealed()) return true;
    }
    return false;
}

pub fn toggle(row: *gtk.Widget) ?*gtk.ToggleButton {
    return @ptrCast(@alignCast(row.as(gobject.Object).getData("rip-toggle")));
}

pub fn expand(row: *gtk.Widget, open: bool) void {
    if (toggle(row)) |button| button.setActive(@intFromBool(open));
}

pub fn expanded(row: *gtk.Widget) ?bool {
    const button = toggle(row) orelse return null;
    return button.getActive() != 0;
}

fn label(text: []const u8, class: [:0]const u8) *gtk.Widget {
    const valid = glib.utf8MakeValid(@ptrCast(text.ptr), @intCast(text.len));
    defer glib.free(valid);
    const l = gtk.Label.new(valid);
    l.setXalign(0);
    l.as(gtk.Widget).addCssClass(class);
    return l.as(gtk.Widget);
}

fn oneLine(text: []const u8, class: [:0]const u8) *gtk.Label {
    const l = gobject.ext.cast(gtk.Label, label(text[0..@min(512, text.len)], class)).?;
    l.setEllipsize(.end);
    l.setSingleLineMode(1);
    return l;
}

fn appendTextLabel(box: *gtk.Box, text: []const u8, class: [:0]const u8) *gtk.Label {
    // Pango has expensive worst cases for a long unbroken word or an
    // excessive number of hard breaks in one layout.
    var len: usize = @min(text.len, 64 * 1024);
    var lines = std.mem.splitScalar(u8, text[0..len], '\n');
    for (0..1024) |_| _ = lines.next() orelse break;
    if (lines.index) |end| len = end - 1;
    const l = gobject.ext.cast(gtk.Label, label(text[0..len], class)).?;
    l.setWrap(1);
    l.setWrapMode(.word_char);
    markdown.wrapLongWords(l);
    l.setSelectable(1);
    l.as(gtk.Widget).setFocusable(0);
    box.append(l.as(gtk.Widget));
    if (len < text.len) box.append(label("Text truncated", "rip-muted"));
    return l;
}

fn appendText(box: *gtk.Box, text: []const u8, class: [:0]const u8) void {
    _ = appendTextLabel(box, text, class);
}

/// The button that opens what a step was about.
fn opener(target: @FieldType(Tool, "target"), detail: []const u8, hooks: Hooks) ?*gtk.Widget {
    if (hooks.link == null or detail.len == 0 or detail.len > 4096 or std.mem.findAny(u8, detail, "\x00\r\n") != null) return null;
    switch (target) {
        .none, .search => return null,
        .file => return openLink(detail, "Open file", hooks),
        .web => {
            const url = if (std.mem.startsWith(u8, detail, "open ")) detail[5..] else detail;
            return if (@import("../web_link.zig").valid(url)) openLink(url, "Open in browser", hooks) else null;
        },
    }
}

fn openLink(path: []const u8, title: [:0]const u8, hooks: Hooks) *gtk.Widget {
    const button = gtk.Button.newWithLabel(title);
    const w = button.as(gtk.Widget);
    w.addCssClass("rip-open");
    w.setValign(.start);
    w.setFocusOnClick(0);
    w.setCursorFromName("pointer");
    button.as(gtk.Accessible).updateProperty(.label, title.ptr, @as(c_int, -1));
    const copy = glib.strndup(@ptrCast(path.ptr), path.len).?;
    const Link = struct {
        ctx: ?*anyopaque,
        link: @TypeOf(hooks.link),
        fn clicked(b: *gtk.Button, data: *@This()) callconv(.c) void {
            const target: [*:0]u8 = @ptrCast(b.as(gobject.Object).getData("rip-path").?);
            data.link.?(data.ctx, std.mem.span(target));
        }
    };
    const data: *Link = @ptrCast(@alignCast(glib.malloc(@sizeOf(Link))));
    data.* = .{ .ctx = hooks.ctx, .link = hooks.link };
    button.as(gobject.Object).setDataFull("rip-link", data, &glib.free);
    button.as(gobject.Object).setDataFull("rip-path", copy, &glib.free);
    _ = gtk.Button.signals.clicked.connect(button, *Link, &Link.clicked, data, .{});
    return w;
}

fn attachments(box: *gtk.Box, item: json.Value, hooks: Hooks, caption: ?[*:0]const u8) void {
    const images = json.array(item, "images");
    for (images[0..@min(4, images.len)]) |image| {
        if (hooks.media_left == null or hooks.media_left.?.* > 0) {
            if (thumbnail(json.str(image, "data") orelse "", caption)) |picture| {
                if (hooks.media_left) |left| left.* -= 1;
                box.append(picture);
                continue;
            }
        }
        var buf: [96]u8 = undefined;
        box.append(label(std.fmt.bufPrint(&buf, "Image attached · {s}", .{json.str(image, "mime") orelse "preview unavailable"}) catch "Image attached", "rip-muted"));
    }
    if (images.len > 4) box.append(label("More images attached", "rip-muted"));
}

// Several rows can contain compressed screenshots. Limit resident pixels as
// well as the size of one attachment; the compositor can outlive the row.
var image_pixels = std.atomic.Value(usize).init(0);
fn released(n: ?*anyopaque, _: *gobject.Object) callconv(.c) void {
    _ = image_pixels.fetchSub(@intFromPtr(n), .monotonic);
}

// Only inline raster bytes. Reject huge or malformed headers before decoding.
pub fn thumbnail(encoded: []const u8, caption: ?[*:0]const u8) ?*gtk.Widget {
    if (encoded.len == 0 or encoded.len > 4 * 1024 * 1024) return null;
    const decoder = std.base64.standard.Decoder;
    const data = std.heap.c_allocator.alloc(u8, decoder.calcSizeForSlice(encoded) catch return null) catch return null;
    defer std.heap.c_allocator.free(data);
    decoder.decode(data, encoded) catch return null;
    const size = preview.imageSize(data) orelse preview.webpSize(data) orelse return null;
    if (size[0] == 0 or size[1] == 0 or size[0] > 8192 or size[1] > 8192 or size[0] * size[1] > 4 * 1024 * 1024) return null;
    const n = size[0] * size[1];
    if (image_pixels.load(.monotonic) + n > 16 * 1024 * 1024) return null;
    const bytes = glib.Bytes.new(data.ptr, data.len);
    defer bytes.unref();
    const texture = gdk.Texture.newFromBytes(bytes, null) orelse return null;
    defer texture.as(gobject.Object).unref();
    if (texture.getWidth() != size[0] or texture.getHeight() != size[1]) return null;
    _ = image_pixels.fetchAdd(n, .monotonic);
    texture.as(gobject.Object).weakRef(&released, @ptrFromInt(n));
    const pic = media.picture(texture, caption orelse "Attached image");
    pic.addCssClass("rip-picture");
    if (caption == null) pic.setHalign(.start);
    return pic;
}
