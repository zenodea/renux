//! Private drafts belong to the local block. Only Share, Reply and Resolve send data to Rex.
const std = @import("std");
const gtk = @import("gtk");
const gdk = @import("gdk");
const glib = @import("glib");
const gobject = @import("gobject");
const Document = @import("block.zig").Document;
const passages = @import("passages.zig");
const control = @import("../../rex/control.zig");
const Server = @import("../../rex/server.zig").Server;
const json = @import("../../util/json.zig");
const keys = @import("../../terminal/keys.zig");
const gpa = std.heap.c_allocator;
const eql = std.mem.eql;

const private = @import("drafts.zig");
const Draft = private.Draft;
const Drafts = std.ArrayList(Draft);
const Thread = struct {
    id: []const u8,
    quote: []const u8,
    context: []const u8 = "",
    text: []const u8,
    occurrence: u32 = 1,
    occurrences: u32 = 1,
    resolved: bool,
    /// Unix seconds; null for a comment saved before the time was kept.
    created: ?i64 = null,
    replies: []const struct { text: []const u8, created: ?i64 = null },
};
const Shared = struct { version: []const u8, comments: []const Thread };
/// What the user asked for, named after the block's methods.
const Action = enum { publish, reply, resolve };
/// A request that the host has not answered yet.
const Request = struct {
    action: Action,
    /// The page it was made on and the drafts it carries, by id. The answer settles which of them
    /// were shared, even if the view has moved on or closed since.
    page: ?*private.Page,
    drafts: std.ArrayList(u64) = .empty,
    /// The view shows another text since: the answer is not about what is on screen.
    outdated: bool = false,

    fn carries(q: Request, id: u64) bool {
        return std.mem.indexOfScalar(u64, q.drafts.items, id) != null;
    }
};
const Editor = private.Editor;

/// A window with its own Renux process knows only its own session. A block that
/// can be in one it hasn't read may be open there, with its drafts.
const Blocks = struct {
    server: *Server,

    pub fn mayBeOpen(b: Blocks, id: []const u8) bool {
        for (b.server.sessions.items) |session| {
            const view = b.server.sessionView(session.id) orelse return true;
            if (view.windowOf(id) != null) return true;
        }
        return false;
    }
};

pub const Review = struct {
    doc: *Document,
    server: *Server,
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
    rendered_drafts: usize = 0,
    editing: ?Editor = null,
    composing: bool = false,
    // Per-file so changing a document remotely never sends drafts to a different file.
    drafts: *private.Store,
    page: ?*private.Page = null,
    path: []const u8 = "",
    // Shared threads on an inline document belong to its exact text.
    inline_id: []const u8 = "",
    buffer: *gtk.TextBuffer,
    shared: ?std.json.Parsed(Shared) = null,
    showing_history: bool = false,
    /// What the user asked the host for and has no answer to yet. One at a time.
    request: ?Request = null,
    save_timer: c_uint = 0,
    /// Drafts whose passage was not in the text at the last refresh.
    lost: usize = 0,
    /// A background fetch, which the user's own requests don't wait for. `outdated`: something
    /// newer was asked since, or the view shows another text.
    fetch: enum { none, waiting, outdated } = .none,
    /// The widgets are gone. What is left waits for the answers still on their way.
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
        _ = gtk.TextBuffer.signals.changed.connect(input.getBuffer(), *Review, &typed, r, .{});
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
        r.* = .{ .doc = doc, .server = doc.term.server, .buffer = input.getBuffer(), .drafts = doc.term.server.markdownDrafts(doc.term.block_id), .panel = panel.as(gtk.Widget), .head = head.as(gtk.Widget), .reveal = reveal, .gutter = gutter, .tools = tools.as(gtk.Widget), .mode = mode, .share = share, .list = list, .editor = reveal.as(gtk.Widget), .input = input, .preview = quote, .menu = menu, .batch = batch.as(gtk.Widget), .history = history };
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
    // A retired view can finish sharing and remove drafts before these buttons are redrawn.
    fn tag(r: *Review, b: *gtk.Button, i: usize) void {
        const drafts = r.local().items;
        if (i < drafts.len) return b.as(gobject.Object).setData("draft-id", @ptrFromInt(drafts[i].id));
        const id = r.threads()[i - drafts.len].id;
        b.as(gobject.Object).setDataFull("thread-id", glib.strndup(@ptrCast(id.ptr), id.len), &glib.free);
    }
    fn threadIndex(r: *Review, b: *gtk.Button) ?usize {
        if (r.dead or r.doc.retired) return null;
        const raw: [*:0]const u8 = @ptrCast(b.as(gobject.Object).getData("thread-id") orelse return null);
        const id = std.mem.span(raw);
        for (r.threads(), 0..) |thread, i| if (eql(u8, thread.id, id)) return i;
        return null;
    }
    fn index(r: *Review, b: *gtk.Button) ?usize {
        const drafts = r.local().items;
        if (b.as(gobject.Object).getData("draft-id")) |id| {
            for (drafts, 0..) |draft, i| if (draft.id == @intFromPtr(id)) return i;
            return null;
        }
        return drafts.len + (r.threadIndex(b) orelse return null);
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
    pub fn retire(r: *Review) void {
        // A fading pane can outlive its replacement. Hand off the draft now,
        // not from a late widget-destroy signal or a stale RPC callback.
        r.park();
    }
    pub fn destroy(r: *Review) void {
        r.dead = true;
        r.park();
        if (r.shared) |s| s.deinit();
        r.buffer.as(gobject.Object).unref();
        r.panel.as(gobject.Object).unref();
        if (r.page != null) {
            gpa.free(r.path);
            gpa.free(r.inline_id);
        }
        if (r.request == null and r.fetch == .none) r.free();
    }
    // An answer still on its way settles which drafts were shared, so it keeps the store.
    fn free(r: *Review) void {
        r.drafts.release();
        gpa.destroy(r);
    }
    fn discard(r: *Review) void {
        if (r.editing) |e| e.free();
        r.editing = null;
        r.leavePage();
    }
    // Another view of the same block can have opened its own editor since.
    fn leavePage(r: *Review) void {
        const page = r.page orelse return;
        if (page.open == r) page.open = null;
    }
    fn park(r: *Review) void {
        if (r.editing == null) return r.stopSaving();
        r.readInput();
        const page = r.page.?;
        if (page.editor) |old| old.free();
        page.editor = r.editing;
        r.editing = null;
        r.leavePage();
        r.save();
    }
    fn readInput(r: *Review) void {
        const editor = if (r.editing) |*e| e else return;
        var start: gtk.TextIter = undefined;
        var end: gtk.TextIter = undefined;
        r.buffer.getBounds(&start, &end);
        const text = r.buffer.getText(&start, &end, 0);
        defer glib.free(text);
        const owned = gpa.dupe(u8, std.mem.span(text)) catch return;
        gpa.free(editor.note.text);
        editor.note.text = owned;
    }
    fn typed(_: *gtk.TextBuffer, r: *Review) callconv(.c) void {
        const e = if (r.editing) |*editor| editor else return;
        // A restored reply can change before the old request completes, even before autosave.
        if (e.reply != null) e.note.id = Draft.newId();
        if (r.save_timer == 0) r.save_timer = glib.timeoutAdd(1000, &saveTyped, r);
    }
    fn saveTyped(data: ?*anyopaque) callconv(.c) c_int {
        const r: *Review = @ptrCast(@alignCast(data.?));
        r.save_timer = 0;
        r.save();
        return 0;
    }
    fn stopSaving(r: *Review) void {
        if (r.save_timer != 0) _ = glib.Source.remove(r.save_timer);
        r.save_timer = 0;
    }
    /// Keep the drafts and the note being typed on disk, for a restart or a crash.
    fn save(r: *Review) void {
        r.stopSaving();
        r.readInput();
        const page = r.page orelse return;
        const before = page.state;
        if (!page.save() and before != page.state and !r.dead) r.saveWarning();
    }
    fn saveWarning(r: *Review) void {
        if (r.page.?.state == .unreadable) return r.server.notifyMessage(if (r.editing != null)
            "Saved drafts can't be read. Copy your edits, then press Esc to set them aside."
        else
            "Saved drafts can't be read. Open Notes to set them aside and start again.");
        if (r.page.?.state == .conflict) return r.server.notifyMessage(if (r.editing != null)
            "Drafts changed in another window. Copy your edits, then press Esc to reload."
        else
            "Drafts changed in another window. Open Notes to reload.");
        r.server.notifyMessage(if (r.editing != null and r.editing.?.reply == null)
            "Can't save notes to disk. Press Enter to retry or copy your edits."
        else
            "Can't save notes to disk. Copy your edits before quitting.");
    }
    pub fn load(r: *Review, path: []const u8, inline_id: []const u8) void {
        const page = r.drafts.page(path, Blocks{ .server = r.doc.term.server });
        const new_file = page != r.page;
        const new_text = !new_file and !eql(u8, r.inline_id, inline_id);
        if (new_file or new_text) {
            if (r.request) |*request| request.outdated = true;
            if (r.fetch == .waiting) r.fetch = .outdated;
            r.active = null;
            if (r.shared) |s| s.deinit();
            r.shared = null;
        }
        if (new_file) {
            const previous = r.page;
            const unfinished = r.editing != null and r.buffer.getCharCount() != 0;
            r.park();
            r.doc.followFocus(true);
            r.panel.setVisible(0);
            r.editor.setVisible(0);
            r.reveal.setRevealChild(0);
            if (r.page != null) {
                gpa.free(r.path);
                gpa.free(r.inline_id);
            }
            r.path = gpa.dupe(u8, path) catch @panic("out of memory");
            r.inline_id = gpa.dupe(u8, inline_id) catch @panic("out of memory");
            r.page = page;
            if (page.editor) |editor| {
                page.editor = null;
                // A note restored in a pane beside the one in use must not take its keys.
                const window = r.doc.root.getRoot();
                const focused = if (window) |w| w.getFocus() else null;
                r.compose(editor);
                if (!r.doc.term.active_pane) if (focused) |w| {
                    _ = w.grabFocus();
                };
            } else if (unfinished and previous.?.state == .saved) r.doc.term.server.notifyMessage("Your unfinished note is kept with the previous document");
            if (page.state != .saved and !page.save()) r.saveWarning();
        } else if (new_text) {
            gpa.free(r.inline_id);
            r.inline_id = gpa.dupe(u8, inline_id) catch @panic("out of memory");
        }
        if (!new_file and r.panel.getVisible() != 0) {
            r.insert(r.anchor());
            if (r.editing) |e| r.showQuote(e);
        }
        passages.watch(r.root(), r, changed);
        const click = gtk.GestureClick.new();
        click.as(gtk.EventController).setPropagationPhase(.capture);
        _ = gtk.GestureClick.signals.released.connect(click, *Review, &passageClicked, r, .{});
        r.root().addController(click.as(gtk.EventController));
        r.tools.setVisible(0);
        const lost = r.lost;
        r.refresh();
        if (new_text and r.lost > lost) {
            var buf: [96]u8 = undefined;
            r.doc.term.server.notifyMessage(if (r.lost == 1)
                "1 draft no longer matches this text. It is still in Notes."
            else
                std.fmt.bufPrint(&buf, "{d} drafts no longer match this text. They are still in Notes.", .{r.lost}) catch unreachable);
        }
        r.last_poll = 0;
        r.poll();
    }
    pub fn poll(r: *Review) void {
        if (r.doc.clamp.getChild() == null) return;
        if (r.page != null and r.rendered_drafts != r.local().items.len) {
            r.active = null;
            r.refresh();
        }
        if (!r.supported or r.fetch != .none or r.request != null or r.doc.len == 0) return;
        const now = glib.getMonotonicTime();
        if (now - r.last_poll < 2_000_000) return;
        r.last_poll = now;
        // Nobody asked for this one, so it says nothing when there is no connection.
        const tv = r.doc.term;
        const c = tv.server.control orelse return;
        const version: []const u8 = if (r.shared) |s| s.value.version else "";
        r.fetch = .waiting;
        c.call("block.method", .{ .session_id = tv.session_id, .block_id = tv.block_id, .method = "comments", .args = .{ .version = version, .revision = r.revision() } }, control.Callback.of(Review, r, fetched));
    }
    fn fetched(r: *Review, result: control.Result) void {
        const outdated = r.fetch == .outdated;
        r.fetch = .none;
        if (r.dead) return if (r.request == null) r.free();
        if (outdated or r.doc.retired) return;
        if (result == .err) {
            if (std.mem.indexOf(u8, result.err.code, "not_found") != null) r.supported = false;
            return;
        }
        if (!r.take(result.ok)) return;
        if (r.active != null and r.mark(r.active.?) == null) r.leaveNote();
        r.refresh();
    }
    fn take(r: *Review, value: ?json.Value) bool {
        if (json.get(value, "comments") == null) return false;
        const parsed = std.json.parseFromValue(Shared, gpa, value.?, .{ .ignore_unknown_fields = true, .allocate = .alloc_always }) catch return false;
        if (r.shared) |s| s.deinit();
        r.shared = parsed;
        return true;
    }
    fn leaveNote(r: *Review) void {
        if (r.active != null and r.editor.getVisible() == 0) r.panel.setVisible(0);
        r.active = null;
    }
    fn revision(r: *Review) []const u8 {
        return r.doc.revision[0..r.doc.len];
    }
    fn send(r: *Review, action: Action, args: anytype) void {
        const tv = r.doc.term;
        const c = tv.server.control orelse return tv.server.notifyMessage("Not connected");
        if (r.request != null) return tv.server.notifyMessage("Comments are updating. Try again.");
        r.begin(action);
        c.call("block.method", .{ .session_id = tv.session_id, .block_id = tv.block_id, .method = @tagName(action), .args = args }, control.Callback.of(Review, r, received));
    }
    /// Notes what is asked, for `received` to settle.
    fn begin(r: *Review, action: Action) void {
        var request: Request = .{ .action = action, .page = r.page };
        switch (action) {
            .publish => for (r.batchNotes()) |note| request.drafts.append(gpa, note.id) catch {},
            .reply => {
                request.drafts.append(gpa, r.editing.?.note.id) catch {};
                r.input.setEditable(0);
            },
            .resolve => {},
        }
        r.request = request;
        // The answer to a background fetch is older than what comes of this.
        if (r.fetch == .waiting) r.fetch = .outdated;
    }
    /// Whether the host is still to answer this, about the text that is shown.
    fn asking(r: *Review, action: Action) bool {
        const request = r.request orelse return false;
        return request.action == action and !request.outdated and !r.doc.retired;
    }
    // What the host accepted is no longer a draft, even if this view has moved on or closed since.
    fn forgetSent(request: Request) bool {
        const page = request.page orelse return true;
        var i = page.notes.items.len;
        while (i > 0) {
            i -= 1;
            if (request.carries(page.notes.items[i].id)) page.notes.orderedRemove(i).free();
        }
        if (page.editor) |e| if (request.carries(e.note.id)) {
            e.free();
            page.editor = null;
        };
        if (page.open) |view| {
            if (request.carries(view.editing.?.note.id)) view.closeEditor() else view.readInput();
        }
        return page.save();
    }
    fn received(r: *Review, result: control.Result) void {
        var request = r.request.?;
        r.request = null;
        defer request.drafts.deinit(gpa);
        const action = request.action;
        const accepted = result == .ok;
        const saved = !accepted or action == .resolve or forgetSent(request);
        // A reply can arrive after the document widget has gone away.
        if (!r.dead or r.server.isLive()) {
            if (!saved) r.server.notifyMessage(if (request.page.?.state == .conflict)
                "Shared. Drafts changed in another window and were left untouched."
            else
                "Shared, but local drafts couldn't be updated. They may reappear after restart.");
            if (!accepted) r.server.notifyMessage(result.err.message);
        }
        if (r.dead) return if (r.fetch == .none) r.free();
        if (action == .reply) r.input.setEditable(1);
        if (request.outdated or r.doc.retired) {
            if (accepted and !r.doc.retired) r.refresh();
            return;
        }
        if (!accepted) return;
        if (action == .publish and saved) r.doc.term.server.notifyMessage("Notes shared on this document");
        _ = r.take(result.ok);
        r.leaveNote();
        r.refresh();
    }
    fn mark(r: *Review, i: usize) ?passages.Mark {
        const drafts = r.local().items;
        if (i < drafts.len) {
            const n = drafts[i];
            return .{ .quote = n.quote, .context = n.context, .place = n.place, .number = i + 1 };
        }
        if (i - drafts.len >= r.threads().len) return null;
        const t = r.threads()[i - drafts.len];
        if (t.resolved and !r.showing_history) return null;
        return .{ .quote = t.quote, .context = t.context, .place = placeIn(t), .number = i + 1, .sent = true };
    }
    fn placeIn(t: Thread) private.Place {
        return .{ .occurrence = t.occurrence, .occurrences = t.occurrences };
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
    fn placeMarkers(r: *Review, marks: []const passages.Mark, widgets: []const ?*gtk.Widget) void {
        var next = r.doc.clamp.as(gtk.Widget).getNextSibling();
        while (next) |child| {
            next = child.getNextSibling();
            if (child.hasCssClass("md-pin") != 0) r.gutter.removeOverlay(child);
        }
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
            r.tag(b, i);
            b.as(gobject.Object).setDataFull("passage", w.as(gobject.Object).ref(), &unref);
            button_widget.addCssClass("md-pin");
            button_widget.addCssClass(accents[i % 6]);
            _ = gtk.Button.signals.clicked.connect(b, *Review, &pinClicked, r, .{});
            r.gutter.addOverlay(button_widget);
        }
    }
    fn pinClicked(b: *gtk.Button, r: *Review) callconv(.c) void {
        r.show(r.index(b) orelse return);
    }
    fn passageClicked(_: *gtk.GestureClick, n: c_int, x: f64, y: f64, r: *Review) callconv(.c) void {
        if (n != 1 or passages.selected(r.root()) != null) return;
        if (passages.hit(r.root(), &.{}, x, y)) |number| r.show(number - 1);
    }
    fn anchor(r: *Review) ?*gtk.Widget {
        if (r.editing) |e| return passages.locateEnd(r.root(), .{ .quote = e.note.quote, .context = e.note.context, .place = e.note.place, .number = 1 });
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
                    return r.compose(.{ .note = Draft.init(draft.quote, draft.context, draft.text, draft.place) catch return, .draft_id = draft.id });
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
        r.rendered_drafts = drafts.len;
        const all = r.threads();
        var marks: [192]passages.Mark = undefined;
        var count: usize = 0;
        for (0..@min(marks.len, all.len + drafts.len)) |i| {
            marks[count] = r.mark(i) orelse continue;
            count += 1;
        }
        // The rendered text decides what is attached. The host only has the source,
        // and its idea of what that looks like differs from ours.
        var places: [marks.len]?*gtk.Widget = undefined;
        passages.paint(r.root(), marks[0..count]);
        passages.markers(r.root(), marks[0..count], places[0..count]);
        r.lost = 0;
        var history = false;
        for (all) |t| history = history or t.resolved;
        while (r.list.as(gtk.Widget).getFirstChild()) |w| r.list.remove(w);
        for (marks[0..count], places[0..count]) |m, place| {
            const i = m.number - 1;
            const t: ?Thread = if (i < drafts.len) null else all[i - drafts.len];
            if (t == null and place == null) r.lost += 1;
            if (r.panel.getVisible() == 0 or r.editor.getVisible() != 0 or (r.active != null and r.active != i)) continue;
            const card = gtk.Box.new(.vertical, 5);
            card.as(gtk.Widget).addCssClass("md-note");
            const attached = r.active == i and place != null and r.panel.getPrevSibling() != null;
            r.list.append(card.as(gtk.Widget));
            var buf: [128]u8 = undefined;
            var time: [64]u8 = undefined;
            if (t == null) {
                const pick = button(card, "", "Open this note at its passage", r, pinClicked);
                r.tag(pick, i);
                const summary = gtk.Box.new(.horizontal, 8);
                const number = std.fmt.bufPrint(&buf, "{d}", .{i + 1}) catch unreachable;
                _ = label(summary, number, "heading");
                const body = label(summary, drafts[i].text, "");
                body.setLines(2);
                body.setEllipsize(.end);
                if (place == null) _ = label(summary, "Detached", "dim-label");
                pick.setChild(summary.as(gtk.Widget));
                pick.as(gtk.Widget).addCssClass(accents[i % 6]);
                continue;
            }
            const status: []const u8 = if (t.?.resolved) "Resolved" else if (place == null) "Detached" else "Shared";
            const sent = when(&time, t.?.created);
            const name = std.fmt.bufPrintSentinel(&buf, "{d}   {s}{s}{s}", .{ i + 1, status, if (sent.len == 0) "" else " · ", sent }, 0) catch unreachable;
            const pick = button(card, name, "Jump to passage", r, jump);
            pick.as(gtk.Widget).setHalign(.start);
            pick.as(gtk.Widget).addCssClass(accents[i % 6]);
            r.tag(pick, i);
            if (!attached) {
                const q = label(card, m.quote, "dim-label");
                q.setLines(2);
                q.setEllipsize(.end);
            }
            const thread = t.?;
            _ = label(card, thread.text, "");
            for (thread.replies) |response| {
                const answer = label(card, response.text, "md-reply");
                const at = when(&time, response.created);
                if (at.len != 0) answer.as(gtk.Widget).setTooltipText(at.ptr);
            }
            const actions = row(card);
            if (!thread.resolved) r.tag(button(actions, "Reply", "Reply to this thread", r, reply), i);
            r.tag(button(actions, if (thread.resolved) "Reopen" else "Resolve", "Change thread status", r, resolve), i);
        }
        if (count == 0) _ = label(r.list, "Select a passage and press c to comment. Drafts stay on this computer until you share them.", "dim-label");
        r.history.as(gtk.Widget).setVisible(@intFromBool(history and r.editor.getVisible() == 0 and r.active == null));
        r.history.setLabel(if (r.showing_history) "Hide resolved" else "Show resolved");
        r.batch.setVisible(@intFromBool(drafts.len > 0 and r.editor.getVisible() == 0));
        var text: [32]u8 = undefined;
        const share_label = std.fmt.bufPrintSentinel(&text, "Share all ({d})", .{drafts.len}, 0) catch unreachable;
        r.share.setLabel(if (drafts.len <= 1) "Share" else share_label.ptr);
        const name = std.fmt.bufPrintSentinel(&text, "Notes · {d}", .{count}, 0) catch unreachable;
        r.menu.setLabel(if (count == 0) "Notes" else name.ptr);
        r.placeMarkers(marks[0..count], places[0..count]);
        r.doc.syncCaret();
    }
    /// Such as "24 Dec 14:05", in local time. Empty when it isn't known.
    fn when(buf: *[64]u8, created: ?i64) [:0]const u8 {
        const date = glib.DateTime.newFromUnixLocal(created orelse return "") orelse return "";
        defer date.unref();
        const text = date.format("%-d %b %H:%M") orelse return "";
        defer glib.free(text);
        return std.fmt.bufPrintSentinel(buf, "{s}", .{std.mem.span(text)}, 0) catch "";
    }
    fn toggle(b: *gtk.Button, r: *Review) callconv(.c) void {
        if (r.editing != null) return r.show(null);
        if (r.page.?.state == .conflict or r.page.?.state == .unreadable) return r.reloadDrafts();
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
        r.go(r.index(b) orelse return);
    }
    fn go(r: *Review, i: usize) void {
        const target = r.mark(i) orelse return;
        r.active = i;
        if (passages.locate(r.root(), target)) |w| {
            passages.clear(r.root());
            r.doc.ensure_visible = true;
            r.doc.scrollTo(w);
            if (r.editing == null) r.panel.setVisible(0);
            return;
        }
        r.doc.term.server.notifyMessage("This passage has changed, or is now in the text more than once");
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
            if (@import("caret.zig").current(r.root())) |box| r.doc.revealLine(box);
        }
        r.tools.setVisible(0);
    }
    fn copy(r: *Review, text: []const u8) void {
        const z = gpa.dupeSentinel(u8, text, 0) catch return;
        defer gpa.free(z);
        r.doc.root.getClipboard().setText(z.ptr);
    }
    fn comment(_: *gtk.Button, r: *Review) callconv(.c) void {
        var arena = std.heap.ArenaAllocator.init(gpa);
        defer arena.deinit();
        const s = passages.quoted(arena.allocator(), r.root(), passages.selected(r.root()) orelse return) catch return;
        if (s.quote.len > 2048 or s.context.len > 1024) return r.doc.term.server.notifyMessage("Select a shorter quote");
        r.compose(.{ .note = Draft.init(s.quote, s.context, "", passages.placeOf(r.root(), s)) catch return });
    }
    fn reply(b: *gtk.Button, r: *Review) callconv(.c) void {
        const i = r.threadIndex(b) orelse return;
        const t = r.threads()[i];
        if (t.resolved) return;
        r.active = r.local().items.len + i;
        const note = Draft.init(t.quote, t.context, "", placeIn(t)) catch return;
        r.compose(.{ .note = note, .reply = gpa.dupe(u8, t.id) catch return note.free() });
    }
    fn resolve(b: *gtk.Button, r: *Review) callconv(.c) void {
        const t = r.threads()[r.threadIndex(b) orelse return];
        r.send(.resolve, .{ .id = t.id, .resolved = !t.resolved });
    }
    fn compose(r: *Review, e: Editor) void {
        r.tools.setVisible(0);
        if (r.editing != null or r.asking(.publish)) {
            e.free();
            return r.doc.term.server.notifyMessage("Finish the current note first");
        }
        // Before `editing` is set: `typed` takes any change to a reply for a new one, with a new id.
        r.buffer.setText(@ptrCast(e.note.text.ptr), @intCast(e.note.text.len));
        r.editing = e;
        r.page.?.open = r;
        // A just-inserted text view has no allocation yet. Let the reveal
        // finish before deciding whether the viewport needs to move at all.
        r.doc.beginEdit();
        r.composing = false;
        r.input.setEditable(1);
        const selection = passages.selected(r.root());
        r.insert(if (selection != null and e.reply == null and e.draft_id == null) selection.?.last.as(gtk.Widget) else r.anchor());
        r.history.as(gtk.Widget).setVisible(0);
        r.input.as(gtk.Widget).setTooltipText(if (e.reply != null) "Enter sends a shared reply · Shift+Enter inserts a line · Esc cancels" else "Enter saves locally · Shift+Enter inserts a line · Esc cancels");
        r.showQuote(e);
        r.batch.setVisible(0);
        r.editor.setCanTarget(1);
        r.editor.setVisible(1);
        r.reveal.setRevealChild(1);
        _ = r.input.as(gtk.Widget).grabFocus();
    }
    // The passage right above the editor needs no copy of itself.
    fn showQuote(r: *Review, e: Editor) void {
        r.preview.as(gtk.Widget).setVisible(@intFromBool(e.reply != null or r.panel.getPrevSibling() == null));
        set(r.preview, e.note.quote);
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
        if (r.editing == null) r.buffer.setText("", 0);
        r.doc.syncCaret();
    }
    fn closeEditor(r: *Review) void {
        r.doc.returnFocus();
        r.stopSaving();
        r.discard();
        r.doc.followFocus(true);
        // Keep the text and its height until the revealer has slid shut.
        r.editor.setCanTarget(0);
        r.reveal.setRevealChild(0);
        if (r.editor.getVisible() != 0 and r.reveal.getChildRevealed() == 0) r.finishClose();
        passages.restore(r.root());
    }
    fn reloadDrafts(r: *Review) void {
        if (r.request != null) return r.server.notifyMessage("Comments are updating. Try again.");
        const page = r.page.?;
        const unreadable = page.state == .unreadable;
        if (!page.reload()) return r.server.notifyMessage("Can't reload drafts. Copy your edits and try again.");
        if (unreadable) r.server.notifyMessage("The drafts that couldn't be read were set aside. Notes starts empty.");
        if (r.editing != null) r.closeEditor();
        r.active = null;
        if (page.editor) |editor| {
            page.editor = null;
            r.compose(editor);
            r.refresh();
        } else r.show(null);
    }
    fn cancel(r: *Review) void {
        if (r.asking(.reply)) return;
        if (r.page.?.state == .conflict or r.page.?.state == .unreadable) return r.reloadDrafts();
        r.closeEditor();
        if (!r.page.?.save()) r.server.notifyMessage(if (r.page.?.state == .conflict)
            "Drafts changed in another window. Open Notes to reload."
        else
            "Can't remove the saved edit. It may reappear after restart.");
    }
    fn saveClosed(r: *Review) bool {
        r.leavePage();
        if (r.page.?.save()) return true;
        r.page.?.open = r;
        r.saveWarning();
        return false;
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
            return r.send(.reply, .{ .id = id, .text = text });
        }
        const drafts = r.local();
        const existing = for (drafts.items, 0..) |draft, i| {
            if (draft.id == e.draft_id) break i;
        } else null;
        if (text.len == 0) {
            const removed = if (existing) |i| drafts.orderedRemove(i) else null;
            if (!r.saveClosed()) {
                if (removed) |note| drafts.insertAssumeCapacity(existing.?, note);
                return;
            }
            if (removed) |note| note.free();
            r.active = null;
            r.closeEditor();
            return r.refresh();
        }
        if (drafts.items.len >= 64 and existing == null) return r.doc.term.server.notifyMessage("Share or delete drafts before adding more");
        const note = Draft.init(e.note.quote, e.note.context, text, e.note.place) catch return;
        const old = if (existing) |i| drafts.items[i] else null;
        if (existing) |i| drafts.items[i] = note else drafts.append(gpa, note) catch return note.free();
        if (!r.saveClosed()) {
            if (old) |previous| drafts.items[existing.?] = previous else _ = drafts.pop();
            return note.free();
        }
        if (old) |previous| previous.free();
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
        if (r.dead or r.doc.retired or r.editing != null or r.local().items.len == 0) return;
        if (!r.page.?.readyToShare()) return r.server.notifyMessage(if (r.page.?.state == .conflict)
            "Drafts changed in another window. Open Notes to reload before sharing."
        else
            "Can't check saved drafts. Try sharing again.");
        r.send(.publish, .{ .notes = r.batchNotes(), .revision = r.revision() });
    }
    fn batchNotes(r: *Review) []const Draft {
        return r.local().items[0..@min(r.local().items.len, 64)];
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
                    if (@import("caret.zig").current(r.root())) |box| {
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

test "Markdown keeps edits through late replies and failed disk updates" {
    if (std.c.getenv("RENUX_MARKDOWN_TEST") == null) return error.SkipZigTest;
    const adw = @import("adw");
    adw.init();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try tmp.dir.realPathFileAlloc(std.testing.io, ".", gpa);
    defer gpa.free(dir);
    const server = try gpa.create(Server);
    server.* = .{ .url = try gpa.dupe(u8, "unix:///test"), .client_label = &.{} };
    defer server.destroy();
    const window = gtk.Window.new();
    defer window.destroy();
    const box = gtk.Box.new(.vertical, 0);
    window.setChild(box.as(gtk.Widget));
    const tv = try @import("../../terminal/termview.zig").TermView.create(server, "session", "block");
    box.append(tv.widget());
    // A file in place of the state folder forces writes and removals to fail, even as root.
    const Disk = struct {
        state: [:0]u8,
        kept: [:0]u8,
        fn block(d: @This()) !void {
            try std.testing.expectEqual(0, std.c.rename(d.state.ptr, d.kept.ptr));
            try std.testing.expect(glib.fileSetContents(d.state.ptr, "", 0, null) != 0);
        }
        fn restore(d: @This()) !void {
            try std.testing.expectEqual(0, glib.unlink(d.state.ptr));
            try std.testing.expectEqual(0, std.c.rename(d.kept.ptr, d.state.ptr));
        }
    };
    const disk: Disk = .{
        .state = try std.fmt.allocPrintSentinel(gpa, "{s}/state", .{dir}, 0),
        .kept = try std.fmt.allocPrintSentinel(gpa, "{s}/kept", .{dir}, 0),
    };
    defer gpa.free(disk.state);
    defer gpa.free(disk.kept);
    try std.testing.expectEqual(0, glib.mkdirWithParents(disk.state.ptr, 0o700));
    try server.blocks.put(gpa, try gpa.dupe(u8, tv.block_id), .{ .kept = private.Store.create(server.url, tv.block_id, disk.state).kept() });
    var doc: Document = .{ .term = tv, .root = box.as(gtk.Widget), .path = undefined, .scroll = gtk.ScrolledWindow.new(), .clamp = adw.Clamp.new() };
    doc.clamp.setChild(gtk.Box.new(.vertical, 0).as(gtk.Widget));
    const r = Review.create(&doc, box, box);
    doc.review = r;
    defer r.destroy();
    r.load("/a.md", "");
    r.compose(.{ .note = try Draft.init("quote", "", "sent", .{}), .reply = try gpa.dupe(u8, "thread") });
    r.begin(.reply);
    r.load("/b.md", "");
    r.load("/a.md", "");
    r.buffer.setText("new text", -1);
    r.received(.{ .ok = null });
    try std.testing.expect(r.editing != null);
    try std.testing.expectEqualStrings("new text", r.editing.?.note.text);
    r.cancel();

    r.compose(.{ .note = try Draft.init("quote", "", "unchanged", .{}), .reply = try gpa.dupe(u8, "thread") });
    r.begin(.reply);
    r.load("/b.md", "");
    r.load("/a.md", "");
    r.received(.{ .err = .{ .code = "test", .message = "Reply rejected" } });
    try std.testing.expectEqualStrings("Reply rejected", server.message.items);
    try std.testing.expectEqualStrings("unchanged", r.editing.?.note.text);
    r.begin(.reply);
    r.load("/b.md", "");
    r.load("/a.md", "");
    r.received(.{ .ok = null });
    try std.testing.expect(r.editing == null);

    try disk.block();
    r.compose(.{ .note = try Draft.init("quote", "", "first", .{}) });
    r.saveNote();
    try std.testing.expect(r.editing != null and r.local().items.len == 0);
    try std.testing.expect(std.mem.containsAtLeast(u8, server.message.items, 1, "retry"));
    try disk.restore();
    r.saveNote();
    try std.testing.expect(r.editing == null and r.local().items.len == 1);
    r.show(0);
    try disk.block();
    r.buffer.setText("replacement", -1);
    r.saveNote();
    try std.testing.expect(r.editing != null);
    try std.testing.expectEqualStrings("first", r.local().items[0].text);
    r.buffer.setText("", 0);
    r.saveNote();
    try std.testing.expect(r.editing != null);
    try std.testing.expectEqualStrings("first", r.local().items[0].text);
    try disk.restore();
    r.cancel();

    // The host accepted the note. A failed cleanup must not invite another Share.
    r.begin(.publish);
    try disk.block();
    r.received(.{ .ok = null });
    try std.testing.expect(r.local().items.len == 0 and r.page.?.state == .failed);
    try std.testing.expect(std.mem.containsAtLeast(u8, server.message.items, 1, "reappear"));
    try disk.restore();
    r.load("/b.md", "");
    r.load("/a.md", "");
    try std.testing.expect(r.page.?.state == .saved);

    const other = private.Store.create(server.url, tv.block_id, disk.state);
    defer other.release();
    const page = other.page("/a.md", Blocks{ .server = server });
    try page.notes.append(gpa, try .init("quote", "", "other window", .{}));
    try std.testing.expect(page.save());
    r.compose(.{ .note = try Draft.init("quote", "", "my edit", .{}) });
    r.saveNote();
    try std.testing.expectEqualStrings("my edit", r.editing.?.note.text);
    try std.testing.expect(std.mem.containsAtLeast(u8, server.message.items, 1, "Esc to reload"));
    r.saveNote();
    try std.testing.expect(r.editing != null and r.local().items.len == 0);
    r.cancel();
    try std.testing.expect(r.editing == null);
    try std.testing.expectEqualStrings("other window", r.local().items[0].text);
    try std.testing.expect(page.save());

    // Both the shortcut and the button must stop before send(), even on a known conflict.
    try std.testing.expect(r.page.?.readyToShare());
    page.notes.pop().?.free();
    try page.notes.append(gpa, try .init("quote", "", "replacement", .{}));
    try std.testing.expect(page.save());
    try std.testing.expect(r.key('s', keys.ctrl | keys.shift, 0));
    try std.testing.expect(r.page.?.state == .conflict);
    try std.testing.expect(std.mem.containsAtLeast(u8, server.message.items, 1, "before sharing"));
    Review.publish(r.share, r);
    try std.testing.expect(std.mem.containsAtLeast(u8, server.message.items, 1, "before sharing"));
    r.reloadDrafts();
    try std.testing.expectEqualStrings("replacement", r.local().items[0].text);
    try std.testing.expect(r.page.?.readyToShare());
    try testRetiredShare(r, box);
}

fn testRetiredShare(old: *Review, box: *gtk.Box) !void {
    old.begin(.publish);
    old.doc.retired = true;
    old.retire();
    var doc: Document = .{ .term = old.doc.term, .root = box.as(gtk.Widget), .path = undefined, .scroll = gtk.ScrolledWindow.new(), .clamp = @import("adw").Clamp.new() };
    doc.clamp.setChild(gtk.Box.new(.vertical, 0).as(gtk.Widget));
    const r = Review.create(&doc, box, box);
    doc.review = r;
    defer r.destroy();
    r.load("/a.md", "");
    r.shared = try std.json.parseFromSlice(Shared, gpa,
        \\{"version":"1","comments":[
        \\{"id":"one","quote":"quote","text":"first","resolved":false,"replies":[]},
        \\{"id":"two","quote":"quote","text":"second","resolved":false,"replies":[]}]}
    , .{});
    r.show(null);
    const draft = r.list.as(gtk.Widget).getFirstChild().?;
    const draft_button = gobject.ext.cast(gtk.Button, draft.getFirstChild().?).?;
    const actions = draft.getNextSibling().?.getLastChild().?;
    const reply_button = gobject.ext.cast(gtk.Button, actions.getFirstChild().?).?;
    const resolve_button = gobject.ext.cast(gtk.Button, actions.getLastChild().?).?;
    old.received(.{ .ok = null });
    try std.testing.expectEqual(0, r.local().items.len);
    try std.testing.expect(r.index(draft_button) == null);
    try std.testing.expectEqual(0, r.threadIndex(resolve_button).?);
    Review.reply(reply_button, r);
    try std.testing.expectEqualStrings("one", r.editing.?.reply.?);
    r.poll();
    try std.testing.expectEqual(0, r.rendered_drafts);
}
