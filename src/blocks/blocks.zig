//! Attach one native view to a supported Rex block. Other panes keep the terminal.
const std = @import("std");
const gtk = @import("gtk");
const TermView = @import("../terminal/termview.zig").TermView;
const Look = @import("../terminal/shader.zig").Look;
const catalog = @import("catalog.zig");

pub const nvim = @import("nvim/block.zig");
pub const rip = @import("rip/block.zig");
pub const markdown = @import("markdown/block.zig");
pub const web = @import("web/block.zig");

pub fn attach(body: *gtk.Overlay, tv: *TermView) void {
    const view = tv.server.sessionView(tv.session_id) orelse return;
    const window = view.windowOf(tv.block_id) orelse return;
    const block = window.findBlock(tv.block_id) orelse return;
    switch (catalog.Kind.ofFlavor(block.flavor) orelse return) {
        .web => web.attach(body, tv),
        .nvim => nvim.attach(body, tv),
        .rip => rip.attach(body, tv),
        .markdown => markdown.attach(body, tv),
        else => {},
    }
}

/// The native view over a pane's terminal: what a pane asks of any of them. A new kind of view
/// has to answer all of it here. What only one kind can do is asked of that kind by name.
pub const View = union(enum) {
    nvim: *nvim.Editor,
    rip: *rip.Agent,
    markdown: *markdown.Document,
    web: *web.Browser,

    pub fn of(tv: *const TermView) ?View {
        return tv.view;
    }

    /// Whether the pane shows this now, and not the terminal under it.
    pub fn visible(view: View) bool {
        return switch (view) {
            .nvim => |e| e.visible(),
            .rip => |r| r.visible(),
            .markdown => |d| d.visible(),
            .web => |b| b.visible(),
        };
    }

    /// The widget that takes the keyboard, or null when the terminal does and passes keys on.
    pub fn focusTarget(view: View) ?*gtk.Widget {
        return switch (view) {
            .nvim, .markdown, .rip => null,
            .web => |b| if (b.visible()) b.focusTarget() else null,
        };
    }

    /// The pane's title, or null to go by the terminal's.
    pub fn title(view: View) ?[]const u8 {
        return switch (view) {
            .nvim => |e| if (e.title.len != 0) e.title else null,
            .markdown, .rip => null,
            .web => |b| if (b.visible()) std.mem.span(b.title()) else null,
        };
    }

    /// Whether this sized its own content.
    pub fn zoom(view: View, steps: f64) bool {
        if (!view.visible()) return false;
        switch (view) {
            inline else => |v| v.zoom(steps),
        }
        return true;
    }

    /// How to copy here instead, since copy mode reads the hidden terminal.
    pub fn copyHint(view: View) [:0]const u8 {
        return switch (view) {
            .nvim => "Use Nvim Visual mode and Ctrl+Shift+C to copy, or switch to the terminal view",
            .markdown => "Press v to select text in the document, then y to copy it",
            .rip => "Select text in rip and press Ctrl+Shift+C, or switch to the terminal with Ctrl+Shift+F12",
            .web => "Select text in Chromium and use Ctrl+C to copy",
        };
    }

    /// Finds in what is shown. False leaves it to the terminal's find bar.
    pub fn openFind(view: View) bool {
        switch (view) {
            .nvim => |e| {
                if (!e.visible()) return false;
                e.term.server.notifyMessage("Use / to search in Nvim, or switch to the terminal view");
            },
            .markdown => |d| d.search.open(false),
            .rip => |r| if (r.visible()) r.search.open(false) else return false,
            .web => |b| _ = b.key('f', 0, @import("../terminal/keys.zig").ctrl),
        }
        return true;
    }

    /// The pane became the highlighted one, or stopped being it.
    pub fn focusChanged(view: View, on: bool) void {
        switch (view) {
            .nvim => |e| e.focusChanged(on),
            .markdown => |d| d.syncCaret(),
            .rip => |r| if (on) r.wake(),
            .web => {},
        }
    }

    /// The terminal is about to draw itself. True when it must not, as it would show through
    /// this view: what the view needs drawn at that moment, it draws.
    pub fn drawInstead(view: View, sn: *gtk.Snapshot, pane: *gtk.Widget) bool {
        switch (view) {
            .rip => |r| {
                if (!r.covers()) return false;
                r.drawBlank(sn, pane);
                r.checkCursor();
            },
            .nvim => |e| {
                if (!e.visible()) return false;
                // Focus, blink and cursor preference changes invalidate the canvas.
                e.root.queueDraw();
            },
            .markdown, .web => return false,
        }
        return true;
    }

    /// The cursor's blink turned over. True when this drew its own cursor, so the terminal is
    /// not drawn again for it.
    pub fn blinked(view: View) bool {
        switch (view) {
            .rip => |r| {
                if (!r.covers()) return false;
                r.drawCursor();
                return true;
            },
            .nvim, .markdown, .web => return false,
        }
    }

    /// A shader over the pane draws the cursor with the pane's picture. A view that shows the
    /// terminal's cursor in its own text puts it in `look`, in `pane`'s points.
    pub fn lookForShader(view: View, look: *Look, pane: *gtk.Widget) void {
        switch (view) {
            .rip => |r| r.lookFor(look, pane),
            .nvim, .markdown, .web => {},
        }
    }

    /// The program wrote to the terminal. True when this view is shown in its place, so the
    /// terminal is not drawn again for it.
    pub fn programWrote(view: View) bool {
        switch (view) {
            .web => |b| {
                if (!b.visible()) return false;
                if (b.term.term()) |t| t.readModes();
            },
            .rip => |r| {
                r.hear();
                r.wake();
                if (!r.visible()) return false;
                if (r.term.term()) |t| t.readModes();
            },
            // Keep keyboard/paste modes current without drawing the hidden TUI.
            // Its output is also an early signal that a GUI redraw is ready.
            .nvim => |e| {
                if (!e.visible()) return false;
                if (e.term.term()) |t| {
                    t.readModes();
                    if (e.paint.placements != 0 or t.hasGraphics()) e.root.queueDraw();
                }
                e.wake();
            },
            .markdown => return false,
        }
        return true;
    }

    /// The terminal's font changed.
    pub fn fontChanged(view: View) void {
        switch (view) {
            .nvim => |e| e.paint.fontChanged(),
            .rip, .markdown, .web => {},
        }
    }

    pub const Grid = struct { cols: usize, rows: usize };

    /// The grid the program gets in a pane of this many pixels, when this view lays its cells
    /// out and the terminal doesn't. Null leaves it to the terminal.
    pub fn grid(view: View, width: c_int, height: c_int) ?Grid {
        switch (view) {
            // Neovim uses the smallest attached UI. Keep its TUI the same size as the native grid.
            .nvim => |e| {
                if (!e.visible()) return null;
                const size = e.size(width, height);
                return .{ .cols = size.cols, .rows = size.rows };
            },
            .rip, .markdown, .web => return null,
        }
    }

    /// The pane is about to ask the program for a new grid, the one `grid` gave.
    pub fn gridChanged(view: View) void {
        switch (view) {
            .nvim => |e| e.wake(),
            .rip, .markdown, .web => {},
        }
    }

    /// The pane is leaving the screen: stop, but stay drawn while its card fades out.
    pub fn retire(view: View) void {
        switch (view) {
            inline else => |v| v.retire(),
        }
    }

    pub fn destroy(view: View) void {
        switch (view) {
            .markdown => {}, // goes with the terminal's canvas
            inline else => |v| v.destroy(),
        }
    }
};

test {
    _ = @import("catalog.zig");
    _ = @import("web_link.zig");
    _ = @import("nvim/block.zig");
    _ = @import("nvim/chrome.zig");
    _ = @import("nvim/grid.zig");
    _ = @import("nvim/images.zig");
    _ = @import("nvim/input.zig");
    _ = @import("nvim/renderer.zig");
    _ = @import("nvim/scroll.zig");
    _ = @import("nvim/split.zig");
    _ = @import("markdown/block.zig");
    _ = @import("markdown/caret.zig");
    _ = @import("markdown/drafts.zig");
    _ = @import("markdown/flash.zig");
    _ = @import("markdown/hooks.zig");
    _ = @import("markdown/media.zig");
    _ = @import("markdown/passages.zig");
    _ = @import("markdown/renderer.zig");
    _ = @import("markdown/review.zig");
    _ = @import("shared/scroll.zig");
    _ = @import("markdown/search.zig");
    _ = @import("markdown/sections.zig");
    _ = @import("markdown/syntax.zig");
    _ = @import("shared/zoom.zig");
    _ = @import("rip/block.zig");
    _ = @import("web/block.zig");
    _ = @import("web/page.zig");
}
