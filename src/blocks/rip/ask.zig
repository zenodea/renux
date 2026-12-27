//! What a question is about, above its answers: the command to allow and the lines that explain it.
//! All of it can be read, for the answer allows all of it.
const std = @import("std");
const gtk = @import("gtk");
const glib = @import("glib");
const gobject = @import("gobject");
const json = @import("../../util/json.zig");
const web_link = @import("../web_link.zig");
const TermView = @import("../../terminal/termview.zig").TermView;
const markdown = @import("../markdown/renderer.zig");
const syntax = @import("../markdown/syntax.zig");
const scrolling = @import("../shared/scroll.zig");
const SoftEnd = @import("../shared/soft.zig").SoftEnd;
const parts = @import("parts.zig");
const Agent = @import("block.zig").Agent;

const gpa = std.heap.c_allocator;
const Widget = gtk.Widget;

pub const Ask = struct {
    root: *Widget,
    scroll: *gtk.ScrolledWindow,
    motion: scrolling.Motion = .{},
    body: *gtk.Box,
    hash: u64 = 0,

    pub fn init(parent: *gtk.Box) Ask {
        const scroll = gtk.ScrolledWindow.new();
        scroll.setPolicy(.never, .automatic);
        scroll.setPropagateNaturalHeight(1);
        scroll.setMaxContentHeight(260);
        scroll.as(Widget).setFocusable(0);
        const w = SoftEnd.new(scroll);
        w.setVisible(0);
        w.addCssClass("rip-ask");
        const body = gtk.Box.new(.vertical, 8);
        scroll.setChild(body.as(Widget));
        parent.append(w);
        return .{ .root = w, .scroll = scroll, .body = body };
    }

    pub fn show(self: *Ask, tv: *TermView, menu: ?json.Value) void {
        const command = json.str(menu, "command") orelse "";
        const lines = json.array(menu, "lines");
        self.root.setVisible(@intFromBool(command.len + lines.len != 0));
        var hash = std.hash.Wyhash.init(1);
        hash.update(command);
        for (lines) |line| if (line == .string) {
            hash.update("\n");
            hash.update(line.string);
        };
        const now = hash.final();
        if (now == self.hash) return;
        self.hash = now;
        parts.clear(self.body);
        scrolling.cancel(&self.motion, self.scroll);
        self.scroll.getVadjustment().setValue(0);
        if (command.len != 0) {
            const l = self.add(command, "rip-command");
            if (!turnsAround(command) and syntax.available("bash")) syntax.highlight(l, std.mem.span(l.getText()), "bash", &Agent.of(tv).?.theme.syntax);
        }
        for (lines) |line| if (line == .string and line.string.len != 0) {
            const l = self.add(line.string, "rip-reason");
            if (web_link.valid(line.string)) link(l, line.string);
        };
    }

    fn add(self: *Ask, text: []const u8, class: [:0]const u8) *gtk.Label {
        const l = parts.label("", class, true);
        l.setWrapMode(.word_char);
        l.setSelectable(1);
        l.as(Widget).setFocusable(0);
        var plain: std.ArrayList(u8) = .empty;
        defer plain.deinit(gpa);
        // Letters that are written from right to left would swap the parts of a command around.
        const forced = turnsAround(text);
        var rows = std.mem.splitScalar(u8, text, '\n');
        while (rows.next()) |row| {
            if (plain.items.len != 0) plain.append(gpa, '\n') catch break;
            if (forced) plain.appendSlice(gpa, "\u{202d}") catch break;
            plain.appendSlice(gpa, row) catch break;
        }
        parts.setLabel(l, plain.items);
        markdown.wrapLongWords(l);
        self.body.append(l.as(Widget));
        return l;
    }

    /// How many lines are out of sight, so that nobody allows what they didn't see.
    pub fn below(self: *Ask) usize {
        const first = gobject.ext.cast(gtk.Label, self.body.as(Widget).getFirstChild() orelse return 0).?;
        const adj = self.scroll.getVadjustment();
        const rest = adj.getUpper() - adj.getPageSize() - adj.getValue();
        if (self.scroll.as(Widget).getMapped() == 0 or rest < 6) return 0;
        var height: c_int = 0;
        first.getLayout().getPixelSize(null, &height);
        const line = @as(f64, @floatFromInt(@max(1, height))) / @as(f64, @floatFromInt(@max(1, first.getLayout().getLineCount())));
        return @intFromFloat(@ceil(@max(1, rest / line - 0.4)));
    }

    /// Moves a long question, or says that this one is all in view.
    pub fn page(self: *Ask, pages: f64) bool {
        const adj = self.scroll.getVadjustment();
        if (self.scroll.as(Widget).getMapped() == 0 or adj.getUpper() <= adj.getPageSize() + 1) return false;
        scrolling.by(&self.motion, self.scroll, pages * adj.getPageSize());
        return true;
    }
};

fn link(l: *gtk.Label, url: []const u8) void {
    const z = gpa.dupeSentinel(u8, url, 0) catch return;
    defer gpa.free(z);
    const markup = glib.markupPrintfEscaped("<a href=\"%s\">%s</a>", z.ptr, z.ptr);
    defer glib.free(markup);
    l.setMarkup(markup);
}

fn turnsAround(text: []const u8) bool {
    var it = (std.unicode.Utf8View.init(text) catch return true).iterator();
    while (it.nextCodepoint()) |c| switch (c) {
        0x590...0x8ff, 0xfb1d...0xfdff, 0xfe70...0xfeff, 0x10800...0x10fff, 0x1e800...0x1efff => return true,
        else => {},
    };
    return false;
}

test "only text from right to left is held in place" {
    try std.testing.expect(!turnsAround("rm -r \"$dir\" # café 日本"));
    try std.testing.expect(turnsAround("rm \u{5d0} x"));
}
