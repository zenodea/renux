//! Attach one native view to a supported Rex block. Other panes keep the terminal.
const std = @import("std");
const gtk = @import("gtk");
const gdk = @import("gdk");
const gio = @import("gio");
const keys = @import("../terminal/keys.zig");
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

/// The styles of the native views, for the app's one style sheet.
pub const css = @embedFile("markdown/style.css") ++ rip.css;

/// The terminals' font or its features changed: views that set their text in it follow.
pub fn useFont() void {
    rip.useFont();
}

/// The window took new colors: views that colored their text from the old ones do it again.
pub fn themeChanged() void {
    markdown.theme_generation +%= 1;
}

/// Opens a web page in a Browser beside the pane. False when the link is no web page, or there
/// can be no Browser here.
pub fn openBeside(tv: *TermView, url: []const u8) bool {
    return @import("web/link.zig").beside(tv, url);
}

/// The native view over a pane's terminal: all that a pane asks of any of them. A new kind of
/// view answers every question here. What only one kind does is still a question, which the
/// others answer with nothing.
pub const View = union(enum) {
    nvim: *nvim.Editor,
    rip: *rip.Agent,
    markdown: *markdown.Document,
    web: *web.Browser,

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
            .markdown => |d| if (d.visible()) d.search.open(false) else return false,
            .rip => |r| if (r.visible()) r.search.open(false) else return false,
            .web => |b| {
                if (!b.visible()) return false;
                _ = b.key('f', 0, keys.ctrl);
            },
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

    /// Whose cursor the window's cursor layer shows for the pane.
    pub const CursorOwner = enum {
        /// The terminal's, which the terminal draws.
        terminal,
        /// Nobody's: this view is over the terminal and shows no cursor.
        nobody,
        /// This view's own.
        view,
        /// This view's, standing in for the terminal's: a shader over the pane draws it as it
        /// does the terminal's, and it moves when the view's text scrolls or folds, with nothing
        /// drawn again.
        stand_in,
    };

    pub fn cursorOwner(view: View) CursorOwner {
        return switch (view) {
            .web => |b| if (b.visible()) .nobody else .terminal,
            .rip => |r| if (r.visible()) .stand_in else if (r.covers()) .nobody else .terminal,
            .nvim => |e| if (e.visible()) .view else .terminal,
            .markdown => |d| if (d.root.getMapped() != 0) .view else .terminal,
        };
    }

    /// Where the cursor of a view that shows one is: fills `look` with it and returns the widget
    /// whose points it is in. Null when there is none to show now.
    pub fn cursorIn(view: View, look: *Look) ?*gtk.Widget {
        switch (view) {
            .rip => |r| return r.cursor(look),
            .nvim => |e| {
                look.* = e.paint.look;
                return if (look.cursor_visible) e.root else null;
            },
            .markdown => |d| {
                const page = d.clamp.getChild() orelse return null;
                return @import("markdown/caret.zig").shaderCursor(page, look);
            },
            .web => return null,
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

    /// Where what is typed in the pane goes while this view is there.
    pub const Typing = enum {
        /// To the program in the terminal.
        program,
        /// Not to the program, which this view covers. A key bound in Rex still reaches it.
        bindings,
        /// To this view, which has the keyboard. Nothing reaches the program.
        view,
    };

    pub fn typing(view: View) Typing {
        return switch (view) {
            .web => |b| if (b.visible()) .view else .program,
            .markdown => |d| if (d.visible()) .bindings else .program,
            .nvim, .rip => .program,
        };
    }

    /// Something was typed in the pane: a key that Rex has no binding for, or text from the
    /// input method.
    pub fn keyed(view: View) void {
        switch (view) {
            .nvim => |e| e.wake(),
            .rip, .markdown, .web => {},
        }
    }

    /// A key pressed in the pane, offered to this view. True when the view took it.
    pub fn key(view: View, keyval: c_uint, mods: u4) bool {
        switch (view) {
            .nvim => |e| {
                if (mods != 0 or e.chrome.page_size == 0) return false;
                const page: i32 = @intCast(e.chrome.page_size);
                const delta: i32 = switch (keyval) {
                    gdk.KEY_Page_Up => -page,
                    gdk.KEY_Page_Down => page,
                    else => 0,
                };
                return e.pageMessages(delta) and (delta != 0 or keyval == gdk.KEY_Escape);
            },
            .markdown => |d| return d.key(keyval, mods),
            .rip => |r| return r.key(keyval, mods),
            .web => return false,
        }
    }

    /// Text that came with no key press behind it, as from an input method. True when this view
    /// took it as a key of its own.
    pub fn text(view: View, typed: []const u8) bool {
        switch (view) {
            .rip => |r| return typed.len == 1 and r.key(typed[0], 0),
            .markdown => |d| {
                // A jump target can be one non-ASCII character committed by GTK.
                const n = std.unicode.utf8ByteSequenceLength(typed[0]) catch 0;
                if (n != typed.len) return false;
                // Text that is no character goes nowhere.
                const cp = std.unicode.utf8Decode(typed) catch return true;
                return d.key(gdk.unicodeToKeyval(cp), 0);
            },
            .nvim, .web => return false,
        }
    }

    /// The input method's unfinished text changed.
    pub fn composing(view: View) void {
        switch (view) {
            .rip => |r| if (r.visible()) r.composer.preedit(),
            .nvim, .markdown, .web => {},
        }
    }

    /// Something is on its way from the pane to the program.
    pub fn sending(view: View, what: enum { key, paste, files }) void {
        switch (view) {
            .nvim => |e| if (what == .key) e.typing(),
            .rip => |r| r.wake(),
            .markdown, .web => {},
        }
    }

    /// Takes a key that is for the program, to send it in order with the view's own input.
    /// False sends it now.
    pub fn holdKey(view: View, held: keys.Key) bool {
        switch (view) {
            .nvim => |e| return e.queue.hold(held) catch {
                e.term.server.notifyMessage("Not enough memory to queue Nvim input");
                return true;
            },
            .rip, .markdown, .web => return false,
        }
    }

    /// Whether the program under this is an agent, which takes Ctrl+V to attach what was copied.
    pub fn isAgent(view: View) bool {
        return view == .rip;
    }

    /// A paste's place among the keys that a view holds for the program.
    pub const Paste = @import("nvim/input.zig").Queue.Paste;

    /// Text for the program is about to be read from the clipboard: keeps its place among the
    /// keys this view holds. Null when it holds none.
    pub fn reservePaste(view: View) !?Paste {
        return switch (view) {
            .nvim => |e| e.queue.reservePaste(),
            .rip, .markdown, .web => null,
        };
    }

    /// The text of a paste with a place arrived. False leaves it to the terminal to send.
    pub fn completePaste(view: View, paste: Paste, pasted: []const u8) !bool {
        return switch (view) {
            .nvim => |e| e.queue.completePaste(paste, pasted),
            .rip, .markdown, .web => false,
        };
    }

    /// Files were dropped on the pane. Null leaves them to the terminal, which gives the program
    /// their paths; otherwise whether this view took them.
    pub fn drop(view: View, files: []const *gio.File) ?bool {
        switch (view) {
            .nvim => |e| {
                const v = e.term;
                if (v.onRemoteHost()) {
                    v.server.notifyMessage("Open a file on the remote host instead of dropping a local file");
                    return false;
                }
                if (!e.openDropped(files)) return false;
                if (!v.active_pane) if (v.on_focus) |f| f.f(f.ctx, v.block_id);
                return true;
            },
            .rip, .markdown, .web => return null,
        }
    }

    /// Copies what is selected in this view. False when the selection to copy is the terminal's.
    pub fn copy(view: View) bool {
        switch (view) {
            .nvim => |e| {
                if (!e.visible()) return false;
                e.copySelection();
            },
            .rip => |r| {
                if (!r.visible()) return false;
                _ = r.copy();
            },
            .markdown, .web => return false,
        }
        return true;
    }

    /// The keyboard left the pane's terminal.
    pub fn keyboardLeft(view: View) void {
        switch (view) {
            .nvim => |e| e.root.setCursor(null),
            .rip, .markdown, .web => {},
        }
    }

    /// Whether this view takes the keyboard itself while it shows. The others leave it with the
    /// terminal, which passes them its keys.
    pub fn ownsKeyboard(view: View) bool {
        return view == .web;
    }

    /// Whether `w`, which has the keyboard, is a widget of this view that the keyboard may stay
    /// on: anywhere in a view that owns the keyboard, a link or a button of a document.
    pub fn holdsFocus(view: View, w: *gtk.Widget) bool {
        return switch (view) {
            .web => |b| w.isAncestor(b.root) != 0,
            .markdown => |d| w.isAncestor(d.root) != 0,
            .nvim, .rip => false,
        };
    }

    /// A key pressed while the keyboard is elsewhere in the window, for a view that owns the
    /// keyboard. True when it was one of this view's shortcuts.
    pub fn shortcut(view: View, keyval: c_uint, keycode: c_uint, mods: u4) bool {
        return switch (view) {
            .web => |b| b.key(keyval, keycode, mods),
            .nvim, .rip, .markdown => false,
        };
    }

    /// `field`, a text field, has the keyboard. Null when it isn't this view's; otherwise
    /// whether it has nothing to lose, so the pointer may take the keyboard to another pane.
    pub fn idleField(view: View, field: *gtk.Widget) ?bool {
        switch (view) {
            // A new browser pane puts the keyboard in its empty address field.
            .web => |b| return if (field.isAncestor(b.address.as(gtk.Widget)) != 0) b.address.as(gtk.Editable).getText()[0] == 0 else null,
            .nvim, .rip, .markdown => return null,
        }
    }

    /// Whether find in the pane is always this view's, so the pane gets no find bar for the
    /// terminal.
    pub fn ownsFind(view: View) bool {
        return view == .markdown or view == .web;
    }

    /// Whether this view paints the pane's background, so the card doesn't take the program's.
    pub fn ownBackground(view: View) bool {
        return switch (view) {
            .nvim => |e| e.visible(),
            .rip, .markdown, .web => false,
        };
    }

    /// The widget this view's text and cursor are laid out in, above the terminal: it can move
    /// without the terminal being drawn again.
    pub fn content(view: View) ?*gtk.Widget {
        return switch (view) {
            .markdown => |d| d.clamp.getChild(),
            .nvim, .rip, .web => null,
        };
    }

    /// Whether the window's cursor stays hidden while the pane's card slides to a new place: one
    /// that is laid out with the card would travel across the window with it.
    pub fn cursorWaitsForCard(view: View) bool {
        return view == .markdown;
    }

    /// Whether the pane is put away as it is while another tab is shown. rip's page belongs to
    /// the pane, and a new one would first have to ask rip for the whole conversation.
    pub fn keptAway(view: View) bool {
        return view == .rip;
    }

    /// A command that a view adds to the palette while its pane has the keyboard.
    pub const Command = struct {
        title: []const u8,
        category: []const u8,
        keys: []const u8 = "",
        /// Its short name and more words, to find it by.
        name: []const u8,
        words: []const u8,
        /// What to say if the pane lost the keyboard before the command ran, when anything.
        gone: []const u8 = "",
    };

    pub fn commands(view: View) []const Command {
        return switch (view) {
            .rip => &.{.{ .title = "Toggle rip graphical view", .category = "rip", .keys = "Ctrl+Shift+F12", .name = "toggle-rip", .words = "agent terminal gui fallback" }},
            .nvim => &.{
                .{ .title = "Toggle Nvim graphical view", .category = "Neovim", .name = "toggle", .words = "terminal gui fallback", .gone = "Focus the Nvim pane first" },
                .{ .title = "Preview current Markdown buffer", .category = "Neovim", .name = "preview", .words = "nvim follow unsaved split", .gone = "Focus the Nvim pane first" },
            },
            .markdown, .web => &.{},
        };
    }

    /// Runs one of `commands`, by its place among them.
    pub fn run(view: View, command: usize) void {
        switch (view) {
            .rip => |r| r.toggle(),
            .nvim => |e| switch (command) {
                0 => e.toggle(),
                else => e.term.server.previewNvim(e.term.session_id, e.term.block_id),
            },
            .markdown, .web => {},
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

test "Nvim rejects local drops on a remote host instead of uploading or typing a path" {
    var url = "ssh://example".*;
    var server: @import("../rex/server.zig").Server = .{ .url = &url, .client_label = &.{} };
    defer server.message.deinit(std.heap.c_allocator);
    var v: TermView = .{ .canvas = undefined, .server = &server, .session_id = "", .block_id = "" };
    var editor: nvim.Editor = .{ .term = &v, .root = undefined };
    const file = gio.File.newForPath("/tmp/local-file");
    defer file.unref();
    const view: View = .{ .nvim = &editor };
    try std.testing.expectEqual(false, view.drop(&.{file}).?);
    try std.testing.expect(std.mem.indexOf(u8, server.message.items, "remote host") != null);
}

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
