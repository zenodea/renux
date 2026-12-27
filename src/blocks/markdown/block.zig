//! Enhance one Rex terminal flavor. The terminal stays mapped for Rex key
//! bindings, and stays visible until we have a valid document from the host.
const std = @import("std");
const gtk = @import("gtk");
const gdk = @import("gdk");
const glib = @import("glib");
const adw = @import("adw");
const control = @import("../../rex/control.zig");
const json = @import("../../util/json.zig");
const TermView = @import("../../terminal/termview.zig").TermView;
const keys = @import("../../terminal/keys.zig");
const markdown = @import("sections.zig");
const Review = @import("review.zig").Review;
const Search = @import("search.zig").Search;
const passages = @import("passages.zig");
const selection = @import("selection.zig");
const scrolling = @import("../shared/scroll.zig");
const zooming = @import("../shared/zoom.zig");
const caret = @import("caret.zig");
const flash = @import("flash.zig");
const assets = @import("media.zig");
pub var theme_generation: usize = 0;
const gpa = std.heap.c_allocator;

pub fn attach(body: *gtk.Overlay, tv: *TermView) void {
    const d = gpa.create(Document) catch return;
    const box = gtk.Box.new(.vertical, 0);
    const path = gtk.Entry.new();
    const scroller = gtk.ScrolledWindow.new();
    const clamp = adw.Clamp.new();
    d.* = .{ .term = tv, .root = box.as(gtk.Widget), .path = path, .scroll = scroller, .clamp = clamp };
    d.root.addCssClass("renux-document");
    d.root.setVisible(0);
    path.setPlaceholderText("Open a Markdown path relative to this project…");
    path.setHasFrame(0);
    path.setIconFromIconName(.primary, "document-open-symbolic");
    path.as(gtk.Widget).setMarginStart(10);
    path.as(gtk.Widget).setMarginEnd(10);
    _ = gtk.Entry.signals.activate.connect(path, *Document, &Document.open, d, .{});
    const header = gtk.Box.new(.horizontal, 2);
    path.as(gtk.Widget).setHexpand(1);
    path.as(gtk.Editable).setWidthChars(5);
    header.append(path.as(gtk.Widget));
    box.append(header.as(gtk.Widget));
    d.search = Search.create(tv, box);
    clamp.as(gtk.Widget).addCssClass("md-content");
    clamp.setMaximumSize(790);
    scroller.setPolicy(.never, .automatic);
    scroller.as(gtk.Widget).setVexpand(1);
    d.review = Review.create(d, header, box);
    scrolling.attach(d);
    // The terminal under the reader already has the zoom this block was left with.
    zooming.restore(d.root, tv.zoom);
    _ = gtk.Adjustment.signals.value_changed.connect(scroller.getVadjustment(), ?*anyopaque, &Document.scrolled, null, .{});
    body.addOverlay(d.root);
    const click = gtk.GestureClick.new();
    click.as(gtk.EventController).setPropagationPhase(.capture);
    _ = gtk.GestureClick.signals.pressed.connect(click, *Document, &Document.focus, d, .{});
    d.root.addController(click.as(gtk.EventController));
    for ([_]*gtk.Widget{ path.as(gtk.Widget), d.search.bar }) |field| {
        const focus_ctl = gtk.EventControllerFocus.new();
        _ = gtk.EventControllerFocus.signals.enter.connect(focus_ctl, *Document, &Document.enterField, d, .{});
        _ = gtk.EventControllerFocus.signals.leave.connect(focus_ctl, *Document, &Document.leaveField, d, .{});
        field.addController(focus_ctl.as(gtk.EventController));
    }
    tv.document = d;
    tv.view = .{ .markdown = d };
    _ = gtk.Widget.signals.destroy.connect(tv.widget(), *Document, &Document.destroy, d, .{});
    d.timer = glib.timeoutAdd(500, &Document.poll, d);
    d.fetch();
}

pub const Document = struct {
    term: *TermView,
    root: *gtk.Widget,
    path: *gtk.Entry,
    scroll: *gtk.ScrolledWindow,
    clamp: *adw.Clamp,
    revision: [128]u8 = undefined,
    len: usize = 0,
    timer: c_uint = 0,
    pending: bool = false,
    /// Until the host has answered once, it isn't known whether the reader or the terminal is used.
    loading: bool = true,
    dead: bool = false,
    retired: bool = false,
    jump: ?*gtk.Widget = null,
    source_byte: ?usize = null,
    saved: f64 = 0,
    tick: c_uint = 0,
    review: *Review = undefined,
    search: *Search = undefined,
    count: u16 = 0,
    center_pending: bool = false,
    g_pending: bool = false,
    ensure_visible: bool = false,
    motion: scrolling.Motion = .{},
    jump_labels: flash.Flash = .{},
    page_tick: c_uint = 0,
    field_focused: bool = false,
    fragment: ?[]u8 = null,
    theme: usize = 0,
    dark: bool = false,
    media_cache: assets.Cache = .{},
    wait_frames: u8 = 0,

    fn focus(_: *gtk.GestureClick, _: c_int, x: f64, y: f64, d: *Document) callconv(.c) void {
        flash.cancel(&d.jump_labels);
        const tv = d.term;
        if (!tv.active_pane) if (tv.on_focus) |f| f.f(f.ctx, tv.block_id);
        const entry = d.path.as(gtk.Widget);
        if (d.root.pick(x, y, .{})) |hit| {
            if (hit == entry or hit.isAncestor(entry) != 0) {
                _ = entry.grabFocus();
                return;
            }
            if (hit.isAncestor(d.search.bar) != 0) return;
        }
        if (d.review.editing == null) _ = tv.widget().grabFocus();
    }

    fn enterField(_: *gtk.EventControllerFocus, d: *Document) callconv(.c) void {
        d.field_focused = true;
        d.syncCaret();
    }
    fn leaveField(_: *gtk.EventControllerFocus, d: *Document) callconv(.c) void {
        d.field_focused = false;
        d.syncCaret();
    }
    fn scrolled(adj: *gtk.Adjustment, _: ?*anyopaque) callconv(.c) void {
        const layer = @import("../../ui/cursor_layer.zig");
        const tv = (layer.current orelse return)() orelse return;
        const d = switch (tv.view orelse return) {
            .markdown => |doc| doc,
            else => return,
        };
        if (d.scroll.getVadjustment() != adj) return;
        flash.cancel(&d.jump_labels);
        if (d.clamp.getChild()) |root| layer.documentChanged(root);
    }
    pub fn syncCaret(d: *Document) void {
        if (d.dead or d.retired) return;
        if (!d.term.active_pane or d.field_focused or d.review.editing != null) flash.cancel(&d.jump_labels);
        const content = d.clamp.getChild() orelse return;
        caret.show(content, d.term.active_pane and !d.field_focused and d.review.editing == null and d.review.panel.getVisible() == 0);
    }
    pub fn retire(d: *Document) void {
        flash.cancel(&d.jump_labels);
        scrolling.cancel(&d.motion, d.scroll);
        d.retired = true;
        d.review.retire();
    }

    fn destroy(widget: *gtk.Widget, d: *Document) callconv(.c) void {
        _ = glib.Source.remove(d.timer);
        if (d.tick != 0) widget.removeTickCallback(d.tick);
        if (d.page_tick != 0) widget.removeTickCallback(d.page_tick);
        scrolling.cancel(&d.motion, d.scroll);
        d.dead = true;
        flash.cancel(&d.jump_labels);
        d.search.destroy();
        d.review.destroy();
        d.setFragment(null);
        // Control completes every request once, even on disconnect.
        if (!d.pending) gpa.destroy(d);
    }

    fn poll(data: ?*anyopaque) callconv(.c) c_int {
        const d: *Document = @ptrCast(@alignCast(data.?));
        if (!d.retired and d.shown() and !d.pending) {
            d.review.poll();
            d.fetch();
        }
        return 1;
    }

    /// Not in a tab at the back, nor in a window that is minimized or fully covered.
    fn shown(d: *Document) bool {
        const w = d.term.widget();
        if (w.getMapped() == 0) return false;
        const top = w.getAncestor(gtk.Window.getGObjectType()) orelse return true;
        return @import("gobject").ext.cast(gtk.Window, top).?.isSuspended() == 0;
    }

    /// The line to open at arrives with the reply that made the block, which can be after
    /// its first document. Ask for the whole document again then, to show the line at once.
    fn lineWaiting(d: *Document) bool {
        const info = d.term.server.blockInfo(d.term.block_id) orelse return false;
        return info.markdown_line != null;
    }

    fn fetch(d: *Document) void {
        const n = if (d.theme != theme_generation or d.dark != (adw.StyleManager.getDefault().getDark() != 0) or d.lineWaiting()) 0 else d.len;
        d.request("document", .{ .revision = d.revision[0..n] }, received);
    }

    fn request(d: *Document, method: []const u8, args: anytype, comptime callback: fn (*Document, control.Result) void) void {
        const c = d.term.server.control orelse return;
        d.pending = true;
        c.call("block.method", .{ .session_id = d.term.session_id, .block_id = d.term.block_id, .method = method, .args = args }, control.Callback.of(Document, d, callback));
    }

    fn open(entry: *gtk.Entry, d: *Document) callconv(.c) void {
        if (d.pending) return d.term.server.notifyMessage("Preview is updating. Try opening again.");
        const path = std.mem.span(entry.as(gtk.Editable).getText());
        if (path.len == 0) return;
        d.setFragment(null);
        d.request("open", .{ .path = path }, opened);
    }

    /// The heading a link asks for, kept until the file it opens is on screen.
    fn setFragment(d: *Document, text: ?[]const u8) void {
        if (d.fragment) |old| gpa.free(old);
        d.fragment = if (text) |t| gpa.dupe(u8, t) catch null else null;
    }

    fn media(ctx: ?*anyopaque, kind: []const u8, source: []const u8, alt: []const u8) *gtk.Widget {
        const d: *Document = @ptrCast(@alignCast(ctx.?));
        return assets.widget(d.term, &d.media_cache, kind, source, alt);
    }

    // Like a path in a terminal: look at the file, whatever it is.
    fn showFile(d: *Document, path: []const u8) void {
        const full = std.fs.path.join(gpa, &.{ linkFolder(d, path), path }) catch return;
        defer gpa.free(full);
        @import("../../ui/preview.zig").show(d.root, d.term.server, d.term.session_id, d.term.block_id, full);
    }

    // As on GitHub, a leading slash is the project's root, which is where the block runs.
    fn linkFolder(d: *Document, path: []const u8) []const u8 {
        return if (path[0] == '/') "." else std.fs.path.dirname(d.review.path) orelse ".";
    }

    fn web(ctx: ?*anyopaque, href: []const u8) bool {
        const d: *Document = @ptrCast(@alignCast(ctx.?));
        const browser = @import("../web/link.zig");
        return browser.held(d.term.widget()) and browser.beside(d.term, href);
    }

    fn link(ctx: ?*anyopaque, href: []const u8) void {
        const d: *Document = @ptrCast(@alignCast(ctx.?));
        const z = gpa.dupeSentinel(u8, href, 0) catch return;
        defer gpa.free(z);
        const decoded = glib.Uri.unescapeString(z.ptr, null) orelse return;
        defer glib.free(decoded);
        const full = std.mem.span(decoded);
        if (!std.unicode.utf8ValidateSlice(full)) return;
        const cut = std.mem.indexOfScalar(u8, full, '#') orelse full.len;
        if (cut == 0) {
            if (markdown.heading(d.clamp.getChild().?, full)) |target| return d.scrollTo(target);
            return d.term.server.notifyMessage("Heading not found in this document");
        }
        if (!@import("../../terminal/paths.zig").isMarkdown(full[0..cut])) return d.showFile(full[0..cut]);
        if (d.pending or d.term.server.control == null) return d.term.server.notifyMessage("Preview is updating. Try again.");
        const path = std.fs.path.join(gpa, &.{ linkFolder(d, full), full[0..cut] }) catch return;
        defer gpa.free(path);
        d.setFragment(if (cut < full.len) full[cut..] else null);
        d.request("open", .{ .path = path }, opened);
    }

    pub fn beginEdit(d: *Document) void {
        // Don't let GTK scroll toward the unallocated TextView at (0,0).
        // The revealer checks the final bounds once the field has opened.
        scrolling.cancel(&d.motion, d.scroll);
        if (d.tick != 0) {
            d.term.widget().removeTickCallback(d.tick);
            d.tick = 0;
            d.jump = null;
            d.ensure_visible = false;
        }
        d.followFocus(false);
    }

    /// Gives the keys back to the terminal view, which hands them to the reader. An answer can
    /// come late: not when the person has gone to another pane since.
    pub fn returnFocus(d: *Document) void {
        const window = d.root.getRoot() orelse return;
        const focused = window.getFocus() orelse return;
        if (focused.isAncestor(d.root) != 0) _ = d.term.widget().grabFocus();
    }

    pub fn followFocus(d: *Document, enabled: bool) void {
        if (d.scroll.getChild()) |child| {
            const viewport = @import("gobject").ext.cast(gtk.Viewport, child) orelse return;
            viewport.setScrollToFocus(@intFromBool(enabled));
        }
    }

    /// Go to a character of a label that may not have its size yet.
    pub fn scrollToByte(d: *Document, label: *gtk.Label, byte: usize) void {
        d.scrollTo(label.as(gtk.Widget));
        d.source_byte = byte;
    }

    pub fn scrollTo(d: *Document, target: *gtk.Widget) void {
        d.jump = target;
        d.source_byte = null;
        if (d.tick == 0) d.tick = d.term.widget().addTickCallback(&restore, d, null);
    }

    fn opened(d: *Document, result: control.Result) void {
        if (d.dead) return gpa.destroy(d);
        d.pending = false;
        if (d.retired) return;
        if (result == .err) {
            d.setFragment(null);
            return d.term.server.notifyMessage(result.err.message);
        }
        // A line meant for the last file says nothing about this one.
        if (d.term.server.blockInfo(d.term.block_id)) |info| info.markdown_line = null;
        d.returnFocus();
        d.len = 0;
        scrolling.cancel(&d.motion, d.scroll);
        d.scroll.getVadjustment().setValue(0);
        d.fetch();
    }

    fn navigationTarget(content: *gtk.Widget, same_revision: bool, heading: ?[]const u8) ?*gtk.Widget {
        // A theme refresh re-fetches the same revision. A repeat goto gets a new one.
        if (same_revision) return null;
        const title = heading orelse return null;
        // A literal leading # in a displayed title is not a fragment link.
        if (std.mem.startsWith(u8, title, "#")) return markdown.titled(content, title);
        return markdown.heading(content, title);
    }

    fn received(d: *Document, result: control.Result) void {
        if (d.dead) return gpa.destroy(d);
        d.pending = false;
        d.loading = false;
        if (d.retired or result != .ok) return;
        const revision = json.str(result.ok, "revision") orelse return;
        const text = json.str(result.ok, "markdown") orelse return;
        if (revision.len > d.revision.len or text.len > @import("renderer.zig").max_bytes) return;
        const same_revision = std.mem.eql(u8, d.revision[0..d.len], revision);
        @memcpy(d.revision[0..revision.len], revision);
        d.len = revision.len;
        const path = json.str(result.ok, "path") orelse "";
        if (gpa.dupeSentinel(u8, path, 0)) |z| {
            defer gpa.free(z);
            const root = d.root.getRoot();
            const focused = if (root) |r| r.getFocus() else null;
            if (focused == null or focused.?.isAncestor(d.path.as(gtk.Widget)) == 0) d.path.as(gtk.Editable).setText(z.ptr);
        } else |_| {}
        const same_file = std.mem.eql(u8, path, d.review.path);
        const dark = adw.StyleManager.getDefault().getDark() != 0;
        if (same_file and d.theme == theme_generation and d.dark == dark) {
            if (d.clamp.getChild()) |page| d.media_cache.collect(page);
        }
        d.theme = theme_generation;
        d.dark = dark;
        var images: usize = assets.max_images;
        var highlights: usize = @import("syntax.zig").max_fences;
        var source: @import("hooks.zig").SourceJump = .{ .line = 0 };
        if (d.term.server.blockInfo(d.term.block_id)) |info| {
            source.line = info.markdown_line orelse 0;
            info.markdown_line = null;
        }
        // The host names a goto's source line: its title for the heading can differ from ours.
        const to_heading = source.line == 0 and !same_revision;
        if (to_heading) source.line = std.math.cast(u32, json.int(result.ok, "heading_line") orelse 0) orelse 0;
        const content = markdown.render(text, .{ .ctx = d, .link = link, .web = web, .media = media, .media_left = &images, .syntax_left = &highlights, .jump = if (source.line > 0) &source else null }, if (same_file) d.clamp.getChild() else null);
        d.media_cache = .{};
        content.setMarginStart(24);
        content.setMarginEnd(24);
        content.setMarginTop(20);
        content.setMarginBottom(36);
        scrolling.cancel(&d.motion, d.scroll);
        d.ensure_visible = false;
        d.saved = if (same_file) d.scroll.getVadjustment().getValue() else 0;
        d.source_byte = null;
        var goto_target: ?*gtk.Widget = null;
        if (to_heading) if (source.label) |label| {
            source.label = null;
            if (label.as(gtk.Widget).hasCssClass("md-heading") != 0) {
                passages.unfold(content, label);
                goto_target = label.as(gtk.Widget);
            }
        };
        if (source.label) |label| {
            d.jump = label.as(gtk.Widget);
            d.source_byte = source.byte;
            var parent = d.jump.?.getParent();
            while (parent) |w| : (parent = w.getParent()) {
                if (@import("gobject").ext.cast(gtk.Expander, w)) |fold| fold.setExpanded(1);
            }
        } else if (d.fragment) |frag| {
            d.jump = markdown.heading(content, frag);
        } else d.jump = navigationTarget(content, same_revision, json.str(result.ok, "heading"));
        d.setFragment(null);
        // A selected label can still own keyboard focus. Release it before
        // replacing the tree so GTK never tries to restore a detached child.
        var refocus_editor = false;
        if (d.root.getRoot()) |r| if (r.getFocus()) |w| {
            refocus_editor = w.isAncestor(d.review.editor) != 0;
            if (w.isAncestor(d.clamp.as(gtk.Widget)) != 0) _ = d.term.widget().grabFocus();
        };
        if (goto_target) |w| d.jump = w;
        flash.cancel(&d.jump_labels);
        d.clamp.setChild(content);
        d.term.widget().setOpacity(0);
        d.root.setVisible(1);
        d.review.load(path, json.str(result.ok, "inline_id") orelse "");
        caret.attach(content, d.scroll);
        d.syncCaret();
        if (refocus_editor and d.review.editing != null) {
            _ = d.review.input.as(gtk.Widget).grabFocus();
            d.scrollTo(d.review.panel);
        }
        d.search.load(content);
        if (d.tick == 0) d.tick = d.term.widget().addTickCallback(&restore, d, null);
    }

    fn restore(_: *gtk.Widget, _: *gdk.FrameClock, data: ?*anyopaque) callconv(.c) c_int {
        const d: *Document = @ptrCast(@alignCast(data.?));
        if (d.dead) return 0;
        if (d.wait_frames < 8 and (d.clamp.getChild().?.getWidth() == 0 or (d.jump != null and d.jump.?.getWidth() == 0))) {
            d.wait_frames += 1;
            return 1;
        }
        d.wait_frames = 0;
        const adj = d.scroll.getVadjustment();
        const jump = d.jump;
        const minimal = d.ensure_visible;
        d.ensure_visible = false;
        d.jump = null;
        d.tick = 0;
        if (jump) |target| {
            if (d.source_byte) |byte| {
                d.source_byte = null;
                const label = @import("gobject").ext.cast(gtk.Label, target).?;
                const text = std.mem.span(label.getText());
                const content = d.clamp.getChild().?;
                if (byte < text.len and (text[byte] & 0xc0) != 0x80) {
                    if (caret.point(content, label, @intCast(byte))) |box| {
                        var x: f64 = 0;
                        var y: f64 = 0;
                        if (content.translateCoordinates(d.clamp.as(gtk.Widget), 0, box.y, &x, &y) != 0) {
                            adj.setValue(y - adj.getPageSize() / 3);
                            d.syncCaret();
                            return 0;
                        }
                    }
                }
            }
            var x: f64 = 0;
            var y: f64 = 0;
            if (target.translateCoordinates(d.clamp.as(gtk.Widget), 0, 0, &x, &y) != 0) {
                const height: f64 = @floatFromInt(target.getHeight());
                if (target == d.review.panel or minimal) {
                    if (target.getVisible() == 0) return 0;
                    const panel = target == d.review.panel;
                    const padding: f64 = if (panel) 12 else 4;
                    // A long overview opens at its beginning, not its last note.
                    const fits = @min(height, @max(1, adj.getPageSize() - padding * 2));
                    scrolling.reveal(&d.motion, d.scroll, y - padding, y + fits + padding);
                    return 0;
                }
                d.saved = y - 12;
            }
        }
        scrolling.cancel(&d.motion, d.scroll);
        adj.setValue(d.saved);
        caret.reset(d.clamp.getChild().?);
        return 0;
    }

    pub fn revealLine(d: *Document, box: caret.Box) void {
        const content = d.clamp.getChild() orelse return;
        var x: f64 = 0;
        var y: f64 = 0;
        if (content.translateCoordinates(d.clamp.as(gtk.Widget), 0, box.y, &x, &y) != 0)
            scrolling.reveal(&d.motion, d.scroll, y - 3, y + box.height + 3);
    }

    fn pageBy(d: *Document, delta: f64) void {
        scrolling.by(&d.motion, d.scroll, delta);
        if (d.page_tick == 0) d.page_tick = d.term.widget().addTickCallback(&pageDone, d, null);
    }
    fn pageDone(_: *gtk.Widget, _: *gdk.FrameClock, data: ?*anyopaque) callconv(.c) c_int {
        const d: *Document = @ptrCast(@alignCast(data.?));
        if (d.motion.tick != 0) return 1;
        d.page_tick = 0;
        if (d.clamp.getChild()) |content| caret.reset(content);
        return 0;
    }
    fn prepareMotion(d: *Document, content: *gtk.Widget) void {
        if (d.page_tick != 0) {
            d.term.widget().removeTickCallback(d.page_tick);
            d.page_tick = 0;
            caret.reset(content);
        }
    }

    fn extendSelection(d: *Document, content: *gtk.Widget) void {
        if (!selection.isVisual(content)) return;
        selection.extendToCaret(content);
        d.review.selectionChanged();
    }

    /// The reader covers the terminal, which then gets no keys, text or pastes.
    pub fn visible(d: *Document) bool {
        return d.root.getVisible() != 0;
    }

    /// Makes the text bigger or smaller by a step, or back to normal with 0.
    pub fn zoom(d: *Document, steps: f64) void {
        zooming.by(d.root, steps);
        d.term.rememberZoom(zooming.size(d.root));
    }

    pub fn key(d: *Document, k: c_uint, mods: u4) bool {
        // The terminal view takes the keys when there is no reader. While it is only shown for
        // the moment the document loads, don't let q or Ctrl+C end the block.
        if (!d.visible()) return d.loading and ((mods == 0 and k == 'q') or (mods == keys.ctrl and k == 'c'));
        if (flash.active(&d.jump_labels) and mods & ~@as(u4, keys.shift) != 0) flash.cancel(&d.jump_labels);
        if (zooming.key(d.root, k, mods)) {
            d.term.rememberZoom(zooming.size(d.root));
            return true;
        }
        if (d.len == 0) return false;
        const adj = d.scroll.getVadjustment();
        const content = d.clamp.getChild() orelse return false;
        const page = adj.getPageSize();
        const plain = mods & ~@as(u4, keys.shift) == 0;
        if (flash.active(&d.jump_labels)) {
            if (keys.isModifier(k)) return false;
            if (flash.key(&d.jump_labels, k, mods)) |target| {
                if (!selection.isVisual(content)) selection.clear(content);
                if (caret.point(content, target.label, target.byte)) |box| {
                    d.extendSelection(content);
                    d.syncCaret();
                    d.revealLine(box);
                }
            }
            return true;
        }
        if (mods == 0 and k == 'f' and d.review.editing == null) {
            d.g_pending = false;
            d.center_pending = false;
            d.count = 0;
            scrolling.cancel(&d.motion, d.scroll);
            d.prepareMotion(content);
            flash.start(&d.jump_labels, content, d.review.gutter);
            return true;
        }
        if (mods == 0 and k >= '0' and k <= '9' and (k != '0' or d.count != 0)) {
            d.count = @min(999, d.count * 10 + @as(u16, @intCast(k - '0')));
            return true;
        }
        const second_g = d.g_pending;
        d.g_pending = false;
        if (mods == 0 and k == 'g' and !second_g) {
            d.g_pending = true;
            return true;
        }
        const line_number = d.count;
        const count = @max(1, d.count);
        const n: f64 = @floatFromInt(count);
        d.count = 0;
        if (mods == keys.ctrl) {
            if (k == 'd' or k == 'u') {
                d.prepareMotion(content);
                if (caret.halfPage(content, k == 'u', page, line_number)) |box| {
                    d.extendSelection(content);
                    d.revealLine(box);
                } else {
                    // A large image can fill the entire viewport without a text line.
                    d.pageBy(if (k == 'u') -page / 2 else page / 2);
                }
                return true;
            }
            const amount: f64 = switch (k) {
                'f' => 0.9,
                'b' => -0.9,
                'e' => 24 / @max(1, page),
                'y' => -24 / @max(1, page),
                else => 0,
            };
            if (amount != 0) {
                d.pageBy(amount * page * n);
                return true;
            }
        }
        if (plain and (k == '/' or k == '?')) {
            d.review.tools.setVisible(0);
            d.search.open(k == '?');
            return true;
        }
        if (plain and (k == 'n' or k == 'N') and d.search.repeat(k == 'N' or mods == keys.shift)) return true;
        if (k == gdk.KEY_Escape and d.search.close()) return true;
        if (plain and d.center_pending) {
            d.center_pending = false;
            if (k == 'z' or k == 't' or k == 'b') {
                var x: f64 = 0;
                var y: f64 = 0;
                if (selection.selected(content)) |s| {
                    if (s.label.as(gtk.Widget).translateCoordinates(d.clamp.as(gtk.Widget), 0, 0, &x, &y) == 0) return true;
                } else if (caret.current(content)) |box| {
                    if (content.translateCoordinates(d.clamp.as(gtk.Widget), 0, box.y, &x, &y) == 0) return true;
                } else return true;
                scrolling.cancel(&d.motion, d.scroll);
                adj.setValue(y - switch (k) {
                    't' => @as(f64, 12),
                    'b' => page - 32,
                    else => page / 2,
                });
                return true;
            }
        }
        if (mods == 0 and k == 'z') {
            d.center_pending = true;
            return true;
        }
        if (d.review.key(k, mods, line_number)) return true;
        if ((mods == keys.ctrl or mods == 0) and k == 'o') {
            _ = d.path.as(gtk.Widget).grabFocus();
            d.path.as(gtk.Editable).selectRegion(0, -1);
            return true;
        }
        if (!plain) return false;
        switch (k) {
            'h', 'j', 'k', 'l', 'w', 'e', 'b', 'W', 'E', 'B', '0', '^', '$', 'g', 'G', gdk.KEY_Home, gdk.KEY_End, gdk.KEY_Left, gdk.KEY_Down, gdk.KEY_Up, gdk.KEY_Right => {
                d.prepareMotion(content);
                const motion: c_uint = switch (k) {
                    gdk.KEY_Home => 'g',
                    gdk.KEY_End => 'G',
                    else => k,
                };
                const jump = motion == 'g' or motion == 'G';
                const target = caret.move(content, motion, if (jump) line_number else count);
                if (target != null) d.extendSelection(content);
                if (jump and line_number == 0) {
                    // Also in a document of pictures only, with no text to put the cursor on.
                    scrolling.cancel(&d.motion, d.scroll);
                    adj.setValue(if (motion == 'g') 0 else adj.getUpper());
                } else if (target) |box| d.revealLine(box);
            },
            gdk.KEY_Page_Down, gdk.KEY_space => d.pageBy(0.9 * page * n),
            gdk.KEY_Page_Up => d.pageBy(-0.9 * page * n),
            else => return false,
        }
        return true;
    }
};

test "Markdown theme refresh preserves scroll but a repeat goto finds the displayed heading" {
    if (std.c.getenv("RENUX_MARKDOWN_TEST") == null) return error.SkipZigTest;
    adw.init();
    const window = gtk.Window.new();
    defer window.destroy();
    const page = markdown.render(
        \\---
        \\title: Sample
        \\---
        \\# Fish &amp; chips
        \\## Use \*[^a]
        \\## \# Literal
        \\[^a]: A note.
    , .{}, null);
    window.setChild(page);
    try std.testing.expect(markdown.heading(page, "title: Sample") == null);
    for ([_][]const u8{ "Fish & chips", "Use *[1]", "# Literal" }) |title| {
        try std.testing.expect(Document.navigationTarget(page, true, title) == null);
        try std.testing.expect(Document.navigationTarget(page, false, title) != null);
    }
}
