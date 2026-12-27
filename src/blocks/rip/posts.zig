//! One message of a channel, a thread or the direct messages with an agent.
const std = @import("std");
const gtk = @import("gtk");
const gobject = @import("gobject");
const TermView = @import("../../terminal/termview.zig").TermView;
const json = @import("../../util/json.zig");
const markdown = @import("../markdown/renderer.zig");
const terms = @import("terms.zig");
const links = @import("links.zig");
const cards = @import("cards.zig");
const parts = @import("parts.zig");
const Agent = @import("block.zig").Agent;
const Value = json.Value;
const Widget = gtk.Widget;
const label = parts.label;
const line = parts.line;
const append = parts.append;
const number = parts.number;
const string = parts.string;
const flag = parts.flag;
const eql = parts.eql;

/// Where the text of a message begins, beside its avatar, and how wide a message gets.
/// Longer lines are hard to read, and comments have their place beside it.
/// Both from the edge of the page, which begins a little before the avatar.
pub const indent: c_int = 56;
pub const width = indent + 788;

pub fn render(tv: *TermView, row: Value, syntax: *usize, media: *usize) *Widget {
    const box = gtk.Box.new(.vertical, 0);
    box.as(Widget).addCssClass("rip-row");
    box.as(Widget).addCssClass("team-post");
    const w = parts.capped(box.as(Widget), width);
    w.addCssClass("team-message");
    var buf: [160]u8 = undefined;
    if (flag(row, "fresh")) {
        const new = line(box);
        new.as(Widget).addCssClass("team-new");
        const rule = gtk.Separator.new(.horizontal).as(Widget);
        rule.setHexpand(1);
        rule.setValign(.center);
        new.append(rule);
        append(new, "New", "team-new-text");
    }
    const name = string(row, "title");
    const body = gtk.Box.new(.vertical, 2);
    const post = parts.pair(parts.face(name, "team-face-post"), body.as(Widget), 12);
    const by = line(body);
    by.append(parts.person(name, "team-name"));
    append(by, clock(string(row, "detail")), "team-time");

    // Rows of a channel have the number of replies. The others are the thread itself.
    const replies = json.int(row, "replies");
    const text = string(row, "text");
    const theme = &Agent.of(tv).?.theme;
    var inside = body;
    const task = json.str(row, "task");
    const state = string(row, "state");
    if (task) |title| {
        inside = gtk.Box.new(.vertical, 4);
        const card = inside.as(Widget);
        card.addCssClass("team-card");
        parts.style(card, "team-asks", eql(state, "blocked"));
        body.append(parts.capped(card, 620));
        const heading = label(title, "team-task", true);
        // A long one has the whole width, with the rest below it.
        const long = std.mem.len(heading.getText()) > 32;
        if (long) inside.append(heading.as(Widget));
        const top = line(inside);
        if (!long) {
            heading.setMaxWidthChars(32);
            heading.setNaturalWrapMode(.none);
            top.append(heading.as(Widget));
        }
        top.append(pill(state));
        if (json.str(row, "owner")) |owner| {
            const name_of = parts.person(owner, "team-owner");
            // Only a long name gives way to the title.
            if (gobject.ext.cast(gtk.Label, name_of)) |l| l.setWidthChars(@intCast(@min(std.mem.len(l.getText()), 12)));
            top.append(name_of);
        }
        // Level with the first line of the title.
        var child = top.as(Widget).getFirstChild();
        while (child) |part| : (child = part.getNextSibling()) part.setValign(.baseline_center);
    }
    if (cards.comments(row, text)) |sent| {
        inside.append(sent);
    } else if (text.len != 0) {
        const shown = markdown.renderWith(text, .{
            .box = &terms.box, .same_font = true, .ctx = tv, .link = &links.link, .accepts_link = &links.accepts, .plain_quotes = true, .syntax_left = syntax,
            .code_style = &theme.code_style, .syntax = &theme.syntax,
            .media = &@import("block.zig").Agent.media, .media_left = media,
        });
        theme.paint(shown);
        terms.mark(shown, row, theme.accent);
        inside.append(shown);
    }
    if (flag(row, "truncated")) append(inside, "Message truncated · full text in terminal", "rip-muted");
    if (flag(row, "figure")) {
        if (cards.thumbnail(string(row, "picture"), "Chat figure")) |picture| {
            inside.append(picture);
        } else append(inside, "Figure attached · preview unavailable", "rip-muted");
    }
    if (json.str(row, "decision")) |decision| {
        const chosen = line(inside);
        append(chosen, "Decision:", "team-time");
        append(chosen, decision, "team-task");
    }
    if (task != null) choices(tv, inside, row, replies != null);
    if (json.boolean(row, "open")) |open| {
        const foot = line(inside);
        foot.as(Widget).setMarginTop(4);
        const b = parts.action(tv, if (open) "cancel" else "reopen", 0);
        b.setLabel(if (open) "Cancel task" else "Reopen task");
        b.as(Widget).addCssClass("team-quiet");
        foot.append(b.as(Widget));
    }

    const count = replies orelse {
        box.append(post);
        return w;
    };
    if (count > 0 or flag(row, "draft")) {
        const b = parts.action(tv, "thread", null);
        b.as(Widget).addCssClass("team-replies");
        b.as(Widget).setHalign(.start);
        const summary = gtk.Box.new(.horizontal, 7);
        for (json.array(row, "repliers")) |who| summary.append(parts.face(string(who, "name"), "team-face-small"));
        if (count > 0) append(line(summary), std.fmt.bufPrint(&buf, "{d} {s}", .{ count, if (count == 1) @as([]const u8, "reply") else "replies" }) catch "", "team-link");
        const new = number(row, "new");
        if (new > 0) append(line(summary), std.fmt.bufPrint(&buf, "{d} new", .{new}) catch "", "team-badge");
        const last = string(row, "lastReply");
        if (last.len > 0) append(line(summary), std.fmt.bufPrint(&buf, "Last {s}{s}", .{ if (std.mem.startsWith(u8, last, "Today ")) "at " else "", clock(last) }) catch "", "team-time");
        if (flag(row, "draft")) append(line(summary), "Draft", "team-draft");
        b.setChild(summary.as(Widget));
        body.append(b.as(Widget));
        box.append(post);
        return w;
    }
    // Shown over the corner on hover, so that it needs no room of its own.
    const overlay = gtk.Overlay.new();
    overlay.setChild(post);
    const reply = parts.action(tv, "thread", null);
    reply.setLabel("Reply");
    parts.hint(reply.as(Widget), "Reply in a thread");
    reply.as(Widget).addCssClass("team-hover");
    reply.as(Widget).setHalign(.end);
    reply.as(Widget).setValign(.start);
    overlay.addOverlay(reply.as(Widget));
    box.append(overlay.as(Widget));
    return w;
}

/// The answers to a question. In a channel their names carry the number of the task.
fn choices(tv: *TermView, card: *gtk.Box, row: Value, in_channel: bool) void {
    const options = json.get(row, if (in_channel) "options" else "choices") orelse return;
    if (options != .array or options.array.items.len > 32) return;
    const flow = gtk.FlowBox.new();
    flow.setSelectionMode(.none);
    flow.setColumnSpacing(8);
    flow.setRowSpacing(8);
    flow.setMaxChildrenPerLine(4);
    flow.setHomogeneous(0);
    flow.as(Widget).setMarginTop(6);
    flow.as(Widget).setHalign(.start);
    var buf: [40]u8 = undefined;
    const id = number(row, "id");
    if (options.array.items.len == 0) {
        const name = if (in_channel) std.fmt.bufPrint(&buf, "approve-{d}", .{id}) catch return else "approve";
        flow.append(choice(tv, "Approve", name, 0));
    }
    for (options.array.items, 0..) |option, i| {
        if (option != .string) continue;
        const name = if (in_channel) std.fmt.bufPrint(&buf, "decide-{d}", .{id}) catch return else "decide";
        flow.append(choice(tv, option.string, name, i));
    }
    // The buttons take the focus, not the cells around them.
    var cell = flow.as(Widget).getFirstChild();
    while (cell) |c| : (cell = c.getNextSibling()) c.setFocusable(0);
    card.append(flow.as(Widget));
}

fn choice(tv: *TermView, text: []const u8, name: []const u8, arg: usize) *Widget {
    const b = parts.action(tv, name, arg);
    const l = label(text, "team-choice-text", true);
    l.setMaxWidthChars(48);
    l.setXalign(0.5);
    b.setChild(l.as(Widget));
    b.as(Widget).addCssClass("team-choice");
    return b.as(Widget);
}

fn pill(state: []const u8) *Widget {
    const names = [_]struct { []const u8, []const u8, [:0]const u8 }{
        .{ "blocked", "Needs you", "asks" },      .{ "completed", "Done", "done" }, .{ "claimed", "In progress", "going" },
        .{ "failed", "Failed", "failed" },        .{ "ready", "Ready", "going" },   .{ "waiting", "Waiting", "idle" },
        .{ "paused", "Paused", "idle" },          .{ "canceled", "Canceled", "idle" },
    };
    const text, const class = for (names) |name| {
        if (eql(name[0], state)) break .{ name[1], name[2] };
    } else .{ state, "idle" };
    const l = label(text, "team-pill", false);
    l.setEllipsize(.none);
    l.as(Widget).addCssClass(class);
    l.as(Widget).setValign(.center);
    return l.as(Widget);
}

/// Today's times need no day.
fn clock(stamp: []const u8) []const u8 {
    return if (std.mem.startsWith(u8, stamp, "Today ")) stamp[6..] else stamp;
}
