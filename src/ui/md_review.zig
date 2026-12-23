//! Private drafts belong to the local block. Only Share, Reply and Resolve send data to Rex.
const std = @import("std");
const gtk = @import("gtk");
const gdk = @import("gdk");
const glib = @import("glib");
const gobject = @import("gobject");
const Document = @import("document.zig").Document;
const passages = @import("md_passages.zig");
const control = @import("../rex/control.zig");
const json = @import("../util/json.zig");
const keys = @import("../terminal/keys.zig");
const gpa = std.heap.c_allocator;
const eql = std.mem.eql;

const private = @import("../rex/md_drafts.zig");
const Draft = private.Draft;
const Drafts = std.ArrayList(Draft);
const Thread = struct {
    id: []const u8,
    quote: []const u8,
    context: []const u8 = "",
    text: []const u8,
    resolved: bool,
    detached: bool,
    replies: []const struct { text: []const u8 },
};
const Shared = struct { version: []const u8, comments: []const Thread };
const Action = enum { fetch, publish, reply, resolve };
const Editor = private.Editor;

pub const Review = struct {
    doc: *Document,
    panel: *gtk.Widget,
    head: *gtk.Widget,
    reveal: *gtk.Revealer,
    menu: *gtk.Button,
    list: *gtk.Box,
    tools: *gtk.Widget,
    mode: *gtk.Widget,
    batch: *gtk.Widget,
    share: *gtk.Button,
    editor: *gtk.Widget,
    preview: *gtk.Label,
    input: *gtk.TextView,
    history: *gtk.Button,
    gutter: *gtk.Overlay,
    active: ?usize = null,
    editing: ?Editor = null,
    composing: bool = false,
    // Per-file so changing a document remotely never sends drafts to a different file.
    drafts: *private.Store,
    page: ?*private.Page = null,
    path: []const u8 = "",
    buffer: *gtk.TextBuffer,
    shared: ?std.json.Parsed(Shared) = null,
    showing_history: bool = false,
    pending: ?Action = null,
    stale: bool = false,
    dead: bool = false,
    last_poll: i64 = 0,
    supported: bool = true,

    pub fn create(doc: *Document, header: *gtk.Box, parent: *gtk.Box) *Review {
        const r = gpa.create(Review) catch @panic("out of memory");
        const overlay = gtk.Overlay.new();
        const gutter = gtk.Overlay.new();
        gutter.setChild(doc.clamp.as(gtk.Widget));
        _ = gtk.Overlay.signals.get_child_position.connect(gutter, *Review, &position, r, .{});
        doc.scroll.setChild(gutter.as(gtk.Widget));
        overlay.setChild(doc.scroll.as(gtk.Widget));
        overlay.as(gtk.Widget).setVexpand(1);
        parent.append(overlay.as(gtk.Widget));
        const panel = gtk.Box.new(.vertical, 6);
        // Hold one movable card across live document replacements.
        _ = panel.as(gobject.Object).refSink();
        panel.as(gtk.Widget).setVisible(0);
        panel.as(gtk.Widget).addCssClass("md-review");
        const head = row(panel);
        const title = label(head, "Comments", "heading");
        title.as(gtk.Widget).setHexpand(1);
        _ = button(head, "×", "Close comments", r, toggle);
        const list = gtk.Box.new(.vertical, 8);
        panel.append(list.as(gtk.Widget));
        const reveal = gtk.Revealer.new();
        reveal.setTransitionType(.slide_down);
        reveal.setTransitionDuration(180);
        _ = gobject.Object.signals.notify.connect(reveal.as(gobject.Object), *Review, &revealed, r, .{ .detail = "child-revealed" });
        reveal.as(gtk.Widget).setVisible(0);
        panel.append(reveal.as(gtk.Widget));
        const edit = gtk.Box.new(.vertical, 4);
        edit.as(gtk.Widget).addCssClass("md-editor");
        reveal.setChild(edit.as(gtk.Widget));
        const quote = label(edit, "", "dim-label");
        quote.setLines(2);
        quote.setEllipsize(.end);
        const input = gtk.TextView.new();
        input.setWrapMode(.word_char);
        input.setAcceptsTab(0);
        input.getBuffer().setEnableUndo(0);
        const field = gtk.ScrolledWindow.new();
        field.setPolicy(.never, .automatic);
        field.setMinContentHeight(38);
        field.setMaxContentHeight(180);
        field.setPropagateNaturalHeight(1);
        field.setChild(input.as(gtk.Widget));
        edit.append(field.as(gtk.Widget));
        const ctl = gtk.EventControllerKey.new();
        ctl.as(gtk.EventController).setPropagationPhase(.capture);
        _ = gtk.TextView.signals.preedit_changed.connect(input, *Review, &preeditChanged, r, .{});
        _ = gtk.EventControllerKey.signals.key_pressed.connect(ctl, *Review, &editorKey, r, .{});
        input.as(gtk.Widget).addController(ctl.as(gtk.EventController));
        const batch = row(panel);
        _ = button(batch, "Copy for chat", "Copy numbered feedback to paste into chat (Ctrl+Shift+Y)", r, copyBatch);
        const share = button(batch, "Share", "Publish all drafts to this Rex document (Ctrl+Shift+S)", r, publish);
        share.as(gtk.Widget).addCssClass("suggested-action");
        batch.as(gtk.Widget).setVisible(0);
        const history = button(panel, "Resolved", "Show or hide resolved threads", r, toggleHistory);
        history.as(gtk.Widget).setVisible(0);
        const tools = gtk.Box.new(.horizontal, 3);
        tools.as(gtk.Widget).setHalign(.center);
        tools.as(gtk.Widget).setValign(.end);
        tools.as(gtk.Widget).setMarginBottom(14);
        tools.as(gtk.Widget).addCssClass("osd");
        tools.as(gtk.Widget).addCssClass("md-selection");
        tools.as(gtk.Widget).setVisible(0);
        const mode = label(tools, "Visual", "heading").as(gtk.Widget);
        mode.setMarginStart(8);
        mode.setTooltipText("Extend with j / k or { / }. Escape clears the selection.");
        _ = button(tools, "Copy", "Copy selection (y)", r, copySelection);
        _ = button(tools, "Comment", "Add a private draft (c)", r, comment);
        overlay.addOverlay(tools.as(gtk.Widget));
        const menu = button(header, "Notes", "Review comments on this document", r, toggle);
        _ = input.getBuffer().as(gobject.Object).ref();
        r.* = .{ .doc = doc, .buffer = input.getBuffer(), .drafts = doc.term.server.markdownDrafts(doc.term.block_id), .panel = panel.as(gtk.Widget), .head = head.as(gtk.Widget), .reveal = reveal, .gutter = gutter, .tools = tools.as(gtk.Widget), .mode = mode, .share = share, .list = list, .editor = reveal.as(gtk.Widget), .input = input, .preview = quote, .menu = menu, .batch = batch.as(gtk.Widget), .history = history };
        return r;
    }

    fn row(parent: *gtk.Box) *gtk.Box {
        const box = gtk.Box.new(.horizontal, 4);
        parent.append(box.as(gtk.Widget));
        return box;
    }
    fn button(parent: *gtk.Box, name: [:0]const u8, hint: [:0]const u8, r: *Review, comptime cb: fn (*gtk.Button, *Review) callconv(.c) void) *gtk.Button {
        const b = gtk.Button.newWithLabel(name.ptr);
        b.as(gtk.Widget).setTooltipText(hint.ptr);
        b.as(gtk.Widget).setFocusOnClick(0);
        if (cb != publish) b.as(gtk.Widget).addCssClass("flat");
        _ = gtk.Button.signals.clicked.connect(b, *Review, &cb, r, .{});
        parent.append(b.as(gtk.Widget));
        return b;
    }
    fn label(parent: *gtk.Box, text: []const u8, class: [:0]const u8) *gtk.Label {
        const l = gtk.Label.new(null);
        set(l, text);
        l.setWrap(1);
        l.setWrapMode(.word_char);
        l.setXalign(0);
        l.setMaxWidthChars(25);
        if (class.len != 0) l.as(gtk.Widget).addCssClass(class.ptr);
        parent.append(l.as(gtk.Widget));
        return l;
    }
    fn set(l: *gtk.Label, text: []const u8) void {
        const z = gpa.dupeSentinel(u8, text, 0) catch return;
        defer gpa.free(z);
        l.setText(z.ptr);
    }
    fn tag(b: *gtk.Button, i: usize) void {
        b.as(gobject.Object).setData("note-index", @ptrFromInt(i + 1));
    }
    fn index(b: *gtk.Button) usize {
        return @intFromPtr(b.as(gobject.Object).getData("note-index")) - 1;
    }
    fn local(r: *Review) *Drafts {
        return &r.page.?.notes;
    }
    fn threads(r: *Review) []const Thread {
        return if (r.shared) |s| s.value.comments else &.{};
    }
    fn root(r: *Review) *gtk.Widget {
        return r.doc.clamp.getChild().?;
    }
    fn clearDrafts(d: *Drafts) void {
        for (d.items) |note| note.free();
        d.clearRetainingCapacity();
    }
    pub fn retire(r: *Review) void {
        // A fading pane can outlive its replacement. Hand off the draft now,
        // not from a late widget-destroy signal or a stale RPC callback.
        r.park();
        r.stale = true;
    }
    pub fn destroy(r: *Review) void {
        r.dead = true;
        r.park();
        if (r.shared) |s| s.deinit();
        r.buffer.as(gobject.Object).unref();
        r.panel.as(gobject.Object).unref();
        r.drafts.release();
        if (r.page != null) gpa.free(r.path);
        if (r.pending == null) gpa.destroy(r);
    }
    fn discard(r: *Review) void {
        if (r.editing) |e| {
            e.note.free();
            if (e.reply) |id| gpa.free(id);
        }
        r.editing = null;
    }
    fn park(r: *Review) void {
        var editor = r.editing orelse return;
        const page = r.page.?;
        var start: gtk.TextIter = undefined;
        var end: gtk.TextIter = undefined;
        r.buffer.getBounds(&start, &end);
        const text = r.buffer.getText(&start, &end, 0);
        defer glib.free(text);
        const owned = gpa.dupe(u8, std.mem.span(text)) catch return r.discard();
        gpa.free(editor.note.text);
        editor.note.text = owned;
        if (page.editor) |old| old.free();
        page.editor = editor;
        r.editing = null;
    }
    pub fn load(r: *Review, path: []const u8, inline_id: []const u8) void {
        const page = r.drafts.page(if (path.len != 0) path else inline_id);
        const new_file = page != r.page;
        if (new_file) {
            r.stale = r.pending != null;
            r.active = null;
            r.park();
            r.doc.followFocus(true);
            r.panel.setVisible(0);
            r.editor.setVisible(0);
            r.reveal.setRevealChild(0);
            if (r.shared) |s| s.deinit();
            r.shared = null;
            if (r.page != null) gpa.free(r.path);
            r.path = gpa.dupe(u8, path) catch @panic("out of memory");
            r.page = page;
            if (page.editor) |editor| {
                page.editor = null;
                r.compose(editor);
            }
        }
        if (!new_file and r.panel.getVisible() != 0) r.insert(r.anchor());
        passages.watch(r.root(), r, changed);
        const click = gtk.GestureClick.new();
        click.as(gtk.EventController).setPropagationPhase(.capture);
        _ = gtk.GestureClick.signals.released.connect(click, *Review, &passageClicked, r, .{});
        r.root().addController(click.as(gtk.EventController));
        r.tools.setVisible(0);
        r.refresh();
        r.last_poll = 0;
        r.poll();
    }
    pub fn poll(r: *Review) void {
        if (!r.supported or r.pending != null or r.doc.len == 0 or r.doc.clamp.getChild() == null) return;
        const now = glib.getMonotonicTime();
        if (now - r.last_poll < 2_000_000) return;
        r.last_poll = now;
        const version: []const u8 = if (r.shared) |s| s.value.version else "";
        r.send(.fetch, "comments", .{ .version = version, .revision = r.revision() });
    }
    fn revision(r: *Review) []const u8 {
        return r.doc.revision[0..r.doc.len];
    }
    fn send(r: *Review, action: Action, method: []const u8, args: anytype) void {
        const tv = r.doc.term;
        const c = tv.server.control orelse return tv.server.notifyMessage("Not connected");
        if (r.pending != null) return tv.server.notifyMessage("Comments are updating. Try again.");
        r.pending = action;
        if (action == .reply) r.input.setEditable(0);
        c.call("block.method", .{ .session_id = tv.session_id, .block_id = tv.block_id, .method = method, .args = args }, control.Callback.of(Review, r, received));
    }
    fn received(r: *Review, result: control.Result) void {
        if (r.dead) return gpa.destroy(r);
        const action = r.pending.?;
        r.pending = null;
        if (action == .reply) r.input.setEditable(1);
        if (r.stale) {
            r.stale = false;
            return;
        }
        if (result == .err) {
            if (action != .fetch) r.doc.term.server.notifyMessage(result.err.message) else if (std.mem.indexOf(u8, result.err.code, "not_found") != null) r.supported = false;
            return;
        }
        if (json.get(result.ok, "comments") == null) return;
        const parsed = std.json.parseFromValue(Shared, gpa, result.ok.?, .{ .ignore_unknown_fields = true, .allocate = .alloc_always }) catch return;
        if (r.shared) |s| s.deinit();
        r.shared = parsed;
        if (action == .publish) {
            clearDrafts(r.local());
            r.doc.term.server.notifyMessage("Notes shared on this document");
        }
        if (action == .reply) r.closeEditor();
        if (action != .fetch or (r.active != null and r.mark(r.active.?) == null)) {
            if (r.active != null and r.editor.getVisible() == 0) r.panel.setVisible(0);
            r.active = null;
        }
        r.refresh();
    }
    fn mark(r: *Review, i: usize) ?passages.Mark {
        const drafts = r.local().items;
        if (i < drafts.len) {
            const n = drafts[i];
            return .{ .quote = n.quote, .context = n.context, .number = i + 1 };
        }
        if (i - drafts.len >= r.threads().len) return null;
        const t = r.threads()[i - drafts.len];
        if (t.resolved and !r.showing_history) return null;
        return .{ .quote = t.quote, .context = t.context, .number = i + 1, .sent = true, .detached = t.detached };
    }
    const accents = [6][*:0]const u8{ "n1", "n2", "n3", "n4", "n5", "n6" };

    fn position(overlay: *gtk.Overlay, child: *gtk.Widget, rect: *gdk.Rectangle, _: *Review) callconv(.c) c_int {
        const target: *gtk.Widget = @ptrCast(@alignCast(child.as(gobject.Object).getData("passage") orelse return 0));
        var x: f64 = 0;
        var y: f64 = 0;
        const attached = target.getMapped() != 0 and target.translateCoordinates(overlay.as(gtk.Widget), 0, 0, &x, &y) != 0;
        rect.* = .{ .f_x = 2, .f_y = if (attached) @intFromFloat(y + 1) else -32, .f_width = 20, .f_height = 20 };
        return 1;
    }
    fn unref(ptr: ?*anyopaque) callconv(.c) void {
        const obj: *gobject.Object = @ptrCast(@alignCast(ptr.?));
        obj.unref();
    }
    fn placeMarkers(r: *Review, marks: []const passages.Mark) void {
        var next = r.doc.clamp.as(gtk.Widget).getNextSibling();
        while (next) |child| {
            next = child.getNextSibling();
            if (child.hasCssClass("md-pin") != 0) r.gutter.removeOverlay(child);
        }
        if (marks.len == 0) return;
        var widgets: [192]?*gtk.Widget = @splat(null);
        passages.markers(r.root(), marks, widgets[0..marks.len]);
        for (marks, 0..) |m, n| {
            const w = widgets[n] orelse continue;
            if (std.mem.indexOfScalar(?*gtk.Widget, widgets[0..n], w) != null) continue;
            const i = m.number - 1;
            var num: [8]u8 = undefined;
            const title = std.fmt.bufPrintSentinel(&num, "{d}", .{m.number}, 0) catch continue;
            const b = gtk.Button.newWithLabel(title.ptr);
            const button_widget = b.as(gtk.Widget);
            const note = if (i < r.local().items.len) r.local().items[i].text else r.threads()[i - r.local().items.len].text;
            if (gpa.dupeSentinel(u8, note, 0)) |z| {
                defer gpa.free(z);
                button_widget.setTooltipText(z.ptr);
            } else |_| {}
            tag(b, i);
            b.as(gobject.Object).setDataFull("passage", w.as(gobject.Object).ref(), &unref);
            button_widget.addCssClass("md-pin");
            button_widget.addCssClass(accents[i % 6]);
            _ = gtk.Button.signals.clicked.connect(b, *Review, &pinClicked, r, .{});
            r.gutter.addOverlay(button_widget);
        }
    }
    fn pinClicked(b: *gtk.Button, r: *Review) callconv(.c) void {
        r.show(index(b));
    }
    fn passageClicked(_: *gtk.GestureClick, n: c_int, x: f64, y: f64, r: *Review) callconv(.c) void {
        if (n != 1 or passages.selected(r.root()) != null) return;
        if (passages.hit(r.root(), &.{}, x, y)) |number| r.show(number - 1);
    }
    fn anchor(r: *Review) ?*gtk.Widget {
        if (r.editing) |e| return passages.locateEnd(r.root(), .{ .quote = e.note.quote, .context = e.note.context, .number = 1 });
        if (r.active) |i| return passages.locateEnd(r.root(), r.mark(i) orelse return null);
        return null;
    }
    // Insert after the block, never inside a table cell, list marker or code panel.
    fn insert(r: *Review, target: ?*gtk.Widget) void {
        var after = target;
        var parent = r.root();
        while (after) |child| {
            const p = child.getParent() orelse {
                after = null;
                break;
            };
            if (p == r.root() or p.hasCssClass("renux-markdown") != 0 or p.hasCssClass("md-list-item") != 0) {
                parent = p;
                break;
            }
            after = p;
        }
        // A new note or the overview can take over during the closing slide.
        if (r.editor.getVisible() != 0 and r.reveal.getRevealChild() == 0) r.finishClose();
        if (r.panel.getParent()) |old| {
            const box: *gtk.Box = @ptrCast(old);
            box.remove(r.panel);
        }
        const box: *gtk.Box = @ptrCast(parent);
        box.insertChildAfter(r.panel, after);
        for (accents) |class| r.panel.removeCssClass(class);
        if (r.editing != null) {
            r.panel.addCssClass("editing");
            const e = r.editing.?;
            const i = if (e.reply) |id| reply_index: {
                for (r.threads(), 0..) |thread, j| if (eql(u8, id, thread.id)) break :reply_index r.local().items.len + j;
                break :reply_index r.active orelse 0;
            } else for (r.local().items, 0..) |draft, j| {
                if (draft.id == e.draft_id) break j;
            } else r.local().items.len;
            r.panel.addCssClass(accents[i % accents.len]);
        } else {
            r.panel.removeCssClass("editing");
            if (r.active) |i| r.panel.addCssClass(accents[i % accents.len]);
        }
        r.panel.setVisible(1);
        r.doc.syncCaret();
        r.head.setVisible(@intFromBool(r.editing == null));
        r.list.as(gtk.Widget).setVisible(@intFromBool(r.editing == null));
    }
    fn show(r: *Review, i: ?usize) void {
        r.tools.setVisible(0);
        if (r.editing == null) {
            r.active = i;
            if (i) |index_| {
                if (index_ < r.local().items.len) {
                    const draft = r.local().items[index_];
                    return r.compose(.{ .note = Draft.init(draft.quote, draft.context, draft.text) catch return, .draft_id = draft.id });
                }
            }
            r.insert(r.anchor());
            r.refresh();
        } else {
            if (r.panel.getMapped() == 0) r.insert(r.anchor());
            _ = r.input.as(gtk.Widget).grabFocus();
        }
        r.doc.scrollTo(r.panel);
    }
    fn refresh(r: *Review) void {
        const drafts = r.local().items;
        const all = r.threads();
        var marks: [192]passages.Mark = undefined;
        var count: usize = 0;
        var history = false;
        while (r.list.as(gtk.Widget).getFirstChild()) |w| r.list.remove(w);
        for (0..@min(marks.len, all.len + drafts.len)) |i| {
            const t: ?Thread = if (i < drafts.len) null else all[i - drafts.len];
            if (t != null and t.?.resolved) history = true;
            const m = r.mark(i) orelse continue;
            marks[count] = m;
            count += 1;
            if (r.panel.getVisible() == 0 or r.editor.getVisible() != 0 or (r.active != null and r.active != i)) continue;
            const card = gtk.Box.new(.vertical, 5);
            card.as(gtk.Widget).addCssClass("md-note");
            const attached = r.active == i and !m.detached and r.panel.getPrevSibling() != null;
            r.list.append(card.as(gtk.Widget));
            var buf: [64]u8 = undefined;
            if (t == null) {
                const pick = button(card, "", "Open this note at its passage", r, pinClicked);
                tag(pick, i);
                const summary = gtk.Box.new(.horizontal, 8);
                const number = std.fmt.bufPrint(&buf, "{d}", .{i + 1}) catch unreachable;
                _ = label(summary, number, "heading");
                const body = label(summary, drafts[i].text, "");
                body.setLines(2);
                body.setEllipsize(.end);
                pick.setChild(summary.as(gtk.Widget));
                pick.as(gtk.Widget).addCssClass(accents[i % 6]);
                continue;
            }
            const status: []const u8 = if (t.?.resolved) "Resolved" else if (m.detached) "Detached" else "Shared";
            const name = std.fmt.bufPrintSentinel(&buf, "{d}   {s}", .{ i + 1, status }, 0) catch unreachable;
            const pick = button(card, name, "Jump to passage", r, jump);
            pick.as(gtk.Widget).setHalign(.start);
            pick.as(gtk.Widget).addCssClass(accents[i % 6]);
            tag(pick, i);
            if (!attached) {
                const q = label(card, m.quote, "dim-label");
                q.setLines(2);
                q.setEllipsize(.end);
            }
            const thread = t.?;
            _ = label(card, thread.text, "");
            for (thread.replies) |response| _ = label(card, response.text, "md-reply");
            const actions = row(card);
            if (!thread.resolved) tag(button(actions, "Reply", "Reply to this thread", r, reply), i);
            tag(button(actions, if (thread.resolved) "Reopen" else "Resolve", "Change thread status", r, resolve), i);
        }
        if (count == 0) _ = label(r.list, "Select a passage and press c to comment. Drafts stay in this pane until you share them.", "dim-label");
        r.history.as(gtk.Widget).setVisible(@intFromBool(history and r.editor.getVisible() == 0 and r.active == null));
        r.history.setLabel(if (r.showing_history) "Hide resolved" else "Show resolved");
        r.batch.setVisible(@intFromBool(drafts.len > 0 and r.editor.getVisible() == 0));
        var text: [32]u8 = undefined;
        const share_label = std.fmt.bufPrintSentinel(&text, "Share all ({d})", .{drafts.len}, 0) catch unreachable;
        r.share.setLabel(if (drafts.len <= 1) "Share" else share_label.ptr);
        const name = std.fmt.bufPrintSentinel(&text, "Notes · {d}", .{count}, 0) catch unreachable;
        r.menu.setLabel(if (count == 0) "Notes" else name.ptr);
        passages.paint(r.root(), marks[0..count]);
        r.placeMarkers(marks[0..count]);
        r.doc.syncCaret();
    }
    fn toggle(b: *gtk.Button, r: *Review) callconv(.c) void {
        if (r.editing != null) return r.show(null);
        if (r.panel.getVisible() != 0 and (b != r.menu or r.active == null)) {
            r.panel.setVisible(0);
            r.doc.syncCaret();
            _ = r.doc.term.widget().grabFocus();
        } else r.show(null);
    }
    fn toggleHistory(_: *gtk.Button, r: *Review) callconv(.c) void {
        r.showing_history = !r.showing_history;
        r.refresh();
    }
    fn jump(b: *gtk.Button, r: *Review) callconv(.c) void {
        r.go(index(b));
    }
    fn go(r: *Review, i: usize) void {
        const target = r.mark(i) orelse return;
        r.active = i;
        if (!target.detached) if (passages.locate(r.root(), target)) |w| {
            passages.clear(r.root());
            r.doc.ensure_visible = true;
            r.doc.scrollTo(w);
            if (r.editing == null) r.panel.setVisible(0);
            return;
        };
        r.doc.term.server.notifyMessage("This quote could not be matched unambiguously");
    }
    fn changed(ctx: ?*anyopaque) void {
        const r: *Review = @ptrCast(@alignCast(ctx.?));
        r.selectionChanged();
    }
    pub fn selectionChanged(r: *Review) void {
        r.doc.syncCaret();
        r.mode.setVisible(@intFromBool(passages.isVisual(r.root())));
        r.tools.setVisible(@intFromBool(r.editing == null and passages.selected(r.root()) != null));
    }
    fn copySelection(_: *gtk.Button, r: *Review) callconv(.c) void {
        const selection = passages.selected(r.root()) orelse return;
        r.copy(selection.quote);
        if (passages.isVisual(r.root())) {
            passages.finishYank(r.root());
            if (@import("md_caret.zig").current(r.root())) |box| r.doc.revealLine(box);
        }
        r.tools.setVisible(0);
    }
    fn copy(r: *Review, text: []const u8) void {
        const z = gpa.dupeSentinel(u8, text, 0) catch return;
        defer gpa.free(z);
        r.doc.root.getClipboard().setText(z.ptr);
    }
    fn comment(_: *gtk.Button, r: *Review) callconv(.c) void {
        const s = passages.selected(r.root()) orelse return;
        if (s.quote.len > 2048 or s.context.len > 1024) return r.doc.term.server.notifyMessage("Select a shorter quote");
        r.compose(.{ .note = Draft.init(s.quote, s.context, "") catch return });
    }
    fn reply(b: *gtk.Button, r: *Review) callconv(.c) void {
        r.active = index(b);
        const t = r.threads()[index(b) - r.local().items.len];
        const note = Draft.init(t.quote, t.context, "") catch return;
        r.compose(.{ .note = note, .reply = gpa.dupe(u8, t.id) catch return note.free() });
    }
    fn resolve(b: *gtk.Button, r: *Review) callconv(.c) void {
        const t = r.threads()[index(b) - r.local().items.len];
        r.send(.resolve, "resolve", .{ .id = t.id, .resolved = !t.resolved, .revision = r.revision() });
    }
    fn compose(r: *Review, e: Editor) void {
        r.tools.setVisible(0);
        if (r.editing != null or (r.pending == .publish and !r.stale)) {
            e.note.free();
            if (e.reply) |id| gpa.free(id);
            return r.doc.term.server.notifyMessage("Finish the current note first");
        }
        r.editing = e;
        // A just-inserted text view has no allocation yet. Let the reveal
        // finish before deciding whether the viewport needs to move at all.
        r.doc.beginEdit();
        r.composing = false;
        r.input.setEditable(1);
        const selection = passages.selected(r.root());
        r.insert(if (selection != null and e.reply == null and e.draft_id == null) selection.?.last.as(gtk.Widget) else r.anchor());
        r.history.as(gtk.Widget).setVisible(0);
        r.input.as(gtk.Widget).setTooltipText(if (e.reply != null) "Enter sends a shared reply · Shift+Enter inserts a line · Esc cancels" else "Enter saves locally · Shift+Enter inserts a line · Esc cancels");
        r.preview.as(gtk.Widget).setVisible(@intFromBool(e.reply != null or r.panel.getPrevSibling() == null));
        set(r.preview, e.note.quote);
        r.input.getBuffer().setText(@ptrCast(e.note.text.ptr), @intCast(e.note.text.len));
        r.batch.setVisible(0);
        r.editor.setCanTarget(1);
        r.editor.setVisible(1);
        r.reveal.setRevealChild(1);
        _ = r.input.as(gtk.Widget).grabFocus();
    }
    fn revealed(_: *gobject.Object, _: *gobject.ParamSpec, r: *Review) callconv(.c) void {
        if (r.dead or r.doc.retired) return;
        if (r.reveal.getChildRevealed() != 0) {
            if (r.editing != null) r.doc.scrollTo(r.panel);
        } else if (r.editing == null and r.editor.getVisible() != 0) r.finishClose();
    }
    fn finishClose(r: *Review) void {
        r.editor.setVisible(0);
        r.panel.setVisible(0);
        r.input.getBuffer().setText("", 0);
        r.doc.syncCaret();
    }
    fn closeEditor(r: *Review) void {
        _ = r.doc.term.widget().grabFocus();
        r.discard();
        r.doc.followFocus(true);
        // Keep the text and its height until the revealer has slid shut.
        r.editor.setCanTarget(0);
        r.reveal.setRevealChild(0);
        if (r.editor.getVisible() != 0 and r.reveal.getChildRevealed() == 0) r.finishClose();
        passages.restore(r.root());
    }
    fn cancel(r: *Review) void {
        if (r.pending != .reply or r.stale) r.closeEditor();
    }
    fn saveNote(r: *Review) void {
        const e = r.editing orelse return;
        const buf = r.input.getBuffer();
        var start: gtk.TextIter = undefined;
        var end: gtk.TextIter = undefined;
        buf.getBounds(&start, &end);
        const raw = buf.getText(&start, &end, 0);
        defer glib.free(raw);
        const text = std.mem.trim(u8, std.mem.span(raw), " \r\t\n");
        if (text.len > 4096) return r.doc.term.server.notifyMessage("Write a comment of up to 4096 bytes");
        if (e.reply) |id| {
            if (text.len == 0) return r.cancel();
            return r.send(.reply, "reply", .{ .id = id, .text = text, .revision = r.revision() });
        }
        const drafts = r.local();
        const existing = for (drafts.items, 0..) |draft, i| {
            if (draft.id == e.draft_id) break i;
        } else null;
        if (text.len == 0) {
            if (existing) |i| drafts.orderedRemove(i).free();
            r.active = null;
            r.closeEditor();
            return r.refresh();
        }
        if (drafts.items.len >= 64 and existing == null) return r.doc.term.server.notifyMessage("Share or delete drafts before adding more");
        const note = Draft.init(e.note.quote, e.note.context, text) catch return;
        if (existing) |i| {
            drafts.items[i].free();
            drafts.items[i] = note;
        } else drafts.append(gpa, note) catch return note.free();
        r.active = existing orelse drafts.items.len - 1;
        r.closeEditor();
        if (passages.isVisual(r.root())) passages.clear(r.root());
        r.refresh();
    }
    fn preeditChanged(_: *gtk.TextView, text: [*:0]const u8, r: *Review) callconv(.c) void {
        r.composing = text[0] != 0;
    }
    fn editorKey(_: *gtk.EventControllerKey, k: c_uint, _: c_uint, mods: gdk.ModifierType, r: *Review) callconv(.c) c_int {
        // Enter/Escape belong to the input method until composition ends.
        if (r.composing) return 0;
        if (k == gdk.KEY_Escape) {
            r.cancel();
            return 1;
        }
        if ((k == gdk.KEY_Return or k == gdk.KEY_KP_Enter) and !mods.shift_mask) {
            r.saveNote();
            return 1;
        }
        return 0;
    }
    fn publish(_: *gtk.Button, r: *Review) callconv(.c) void {
        if (r.editing != null or r.local().items.len == 0) return;
        r.send(.publish, "publish", .{ .notes = r.local().items, .revision = r.revision() });
    }
    fn copyBatch(_: *gtk.Button, r: *Review) callconv(.c) void {
        var buf: std.ArrayList(u8) = .empty;
        defer buf.deinit(gpa);
        buf.print(gpa, "Notes on {s}:", .{if (r.path.len == 0) "what you wrote" else std.fs.path.basename(r.path)}) catch return;
        for (r.local().items, 1..) |note, i| buf.print(gpa, "\n\n[{d}] \"{s}\"\n{s}", .{ i, note.quote, note.text }) catch return;
        r.copy(buf.items);
        r.doc.term.server.notifyMessage("Feedback copied");
    }
    pub fn key(r: *Review, k: c_uint, mods: u4, prefix: u16) bool {
        if (r.doc.clamp.getChild() == null) return false;
        if (mods == keys.ctrl | keys.shift and (k == 's' or k == 'S' or k == 'y' or k == 'Y')) {
            if (r.editing != null) return false;
            if (r.local().items.len == 0) {
                r.doc.term.server.notifyMessage("No drafts to share");
            } else if (k == 's' or k == 'S') publish(r.menu, r) else copyBatch(r.menu, r);
            return true;
        }
        if ((mods == keys.ctrl or mods == keys.super or mods == keys.ctrl | keys.shift) and (k == 'c' or k == 'C')) {
            copySelection(r.menu, r);
            return true;
        }
        if (mods & ~@as(u4, keys.shift) != 0) return false;
        switch (k) {
            'v', 'V' => {
                if (k == 'V') passages.visualLine(r.root()) else passages.visual(r.root());
                selectionChanged(r);
            },
            '[', ']', '{', '}' => {
                const backwards = k == '[' or k == '{';
                if (passages.motion(r.root(), backwards, k == '{' or k == '}', @max(1, prefix))) |target| {
                    if (@import("md_caret.zig").current(r.root())) |box| {
                        r.doc.revealLine(box);
                    } else r.doc.scrollTo(target);
                    selectionChanged(r);
                }
            },
            'c', 'y' => {
                if (passages.selected(r.root()) == null and passages.atCaret(r.root()) != null) selectionChanged(r);
                if (k == 'c') comment(r.menu, r) else copySelection(r.menu, r);
            },
            'n', 'N' => {
                const total = r.local().items.len + r.threads().len;
                const backwards = k == 'N' or mods == keys.shift;
                var i = r.active orelse if (backwards) @as(usize, 0) else total -| 1;
                for (0..total) |_| {
                    i = (i + if (backwards) total - 1 else @as(usize, 1)) % total;
                    if (r.mark(i) != null) {
                        r.go(i);
                        r.refresh();
                        break;
                    }
                }
            },
            gdk.KEY_Return, gdk.KEY_KP_Enter => {
                const number = if (prefix != 0) @as(usize, prefix) else passages.noteAtCaret(r.root());
                if (number) |n| {
                    if (r.mark(n - 1) != null) r.show(n - 1) else r.doc.term.server.notifyMessage("No open note with that number");
                } else r.show(r.active);
            },
            gdk.KEY_Escape => {
                if (r.editing != null) {
                    r.cancel();
                    return true;
                }
                r.panel.setVisible(0);
                r.tools.setVisible(0);
                passages.clear(r.root());
            },
            else => return false,
        }
        return true;
    }
};
