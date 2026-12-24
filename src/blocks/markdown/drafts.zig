//! Renux-only feedback, never serialized to Rex until the user shares it.
//! A view can disappear on tab switch long before the actual Rex block closes,
//! and Renux itself can quit: each page is also kept in the client's state folder.
const std = @import("std");
const glib = @import("glib");
const gpa = std.heap.c_allocator;
const log = std.log.scoped(.markdown);

/// Tests keep the files here instead of in the person's own state folder.
pub var test_dir: ?[]const u8 = null;

var next_id: u64 = 0;

/// Which match of a quote under its heading was meant, and how many there were then.
pub const Place = struct { occurrence: u32 = 1, occurrences: u32 = 1 };

pub const Draft = struct {
    id: u64,
    quote: []const u8,
    context: []const u8,
    text: []const u8,
    place: Place,

    pub fn init(quote: []const u8, context: []const u8, text: []const u8, place: Place) !Draft {
        const q = try gpa.dupe(u8, quote);
        errdefer gpa.free(q);
        const c = try gpa.dupe(u8, context);
        errdefer gpa.free(c);
        return .{ .id = newId(), .quote = q, .context = c, .text = try gpa.dupe(u8, text), .place = place };
    }
    pub fn newId() u64 {
        next_id +%= 1;
        return next_id;
    }
    pub fn jsonStringify(d: Draft, jw: anytype) !void {
        const note = .{ .quote = d.quote, .context = d.context, .text = d.text };
        // Older hosts refuse fields they don't know: only a repeated quote needs its place.
        if (d.place.occurrences == 1) return jw.write(note);
        try jw.write(.{ .quote = note.quote, .context = note.context, .text = note.text, .occurrence = d.place.occurrence, .occurrences = d.place.occurrences });
    }
    pub fn free(d: Draft) void {
        gpa.free(d.quote);
        gpa.free(d.context);
        gpa.free(d.text);
    }
};

pub const Editor = struct {
    note: Draft,
    draft_id: ?u64 = null,
    reply: ?[]const u8 = null,

    pub fn free(e: Editor) void {
        e.note.free();
        if (e.reply) |id| gpa.free(id);
    }
};

/// A page on disk. Fields added later need defaults, or older files stop loading.
const Saved = struct {
    const Note = struct {
        quote: []const u8,
        context: []const u8 = "",
        text: []const u8 = "",
        occurrence: u32 = 1,
        occurrences: u32 = 1,

        fn draft(n: Note) !Draft {
            return .init(n.quote, n.context, n.text, .{ .occurrence = n.occurrence, .occurrences = n.occurrences });
        }
    };
    server: []const u8,
    block: []const u8,
    path: []const u8,
    notes: []const Note = &.{},
    /// The note being typed, and the draft (its index in `notes`) or thread it belongs to.
    editor: ?Note = null,
    editing: ?usize = null,
    reply: ?[]const u8 = null,

    fn read(file: [:0]const u8) ?std.json.Parsed(Saved) {
        var contents: [*]u8 = undefined;
        var len: usize = 0;
        if (glib.fileGetContents(file.ptr, &contents, &len, null) == 0) return null;
        defer glib.free(contents);
        return std.json.parseFromSlice(Saved, gpa, contents[0..len], .{ .ignore_unknown_fields = true, .allocate = .alloc_always }) catch null;
    }
};

fn folder() ?[:0]u8 {
    if (@import("builtin").is_test and test_dir == null) return null;
    const root = test_dir orelse std.mem.span(glib.getUserStateDir());
    return std.fmt.allocPrintSentinel(gpa, "{s}/renux/markdown-drafts", .{root}, 0) catch null;
}

/// The feedback on one file, or on a block's inline document (whose path is empty).
pub const Page = struct {
    store: *const Store,
    path: []const u8,
    notes: std.ArrayList(Draft) = .empty,
    editor: ?Editor = null,
    /// The editor open in a view right now, which has taken `editor`.
    open: ?*@import("review.zig").Review = null,
    unsaved: bool = false,
    adopt_from: ?[:0]u8 = null,

    /// Writes what has not been shared, or removes the file when nothing is left. False if that failed.
    pub fn save(p: *Page) bool {
        p.unsaved = !p.write();
        return !p.unsaved;
    }

    fn write(p: *Page) bool {
        const dir = folder() orelse return false;
        defer gpa.free(dir);
        const f = p.file(dir) orelse return false;
        defer gpa.free(f);
        // Move the old file first. A failed copy-and-unlink would leave a second draft to adopt later.
        if (p.adopt_from) |old| {
            if (std.c.rename(old.ptr, f.ptr) != 0) return false;
            gpa.free(old);
            p.adopt_from = null;
        }
        var typing = if (p.open) |open| open.editing orelse p.editor else p.editor;
        if (typing) |e| if (std.mem.trim(u8, e.note.text, " \r\t\n").len == 0) {
            typing = null;
        };
        if (typing == null and p.notes.items.len == 0) {
            return switch (std.c.errno(glib.unlink(f.ptr))) {
                .SUCCESS, .NOENT => true,
                else => |err| {
                    log.warn("review drafts can't be removed: {t}", .{err});
                    return false;
                },
            };
        }
        const text = std.json.Stringify.valueAlloc(gpa, .{
            .server = p.store.server,
            .block = p.store.block,
            .path = p.path,
            .notes = p.notes.items,
            .editor = if (typing) |e| e.note else null,
            .editing = if (typing) |e| p.index(e.draft_id) else null,
            .reply = if (typing) |e| e.reply else null,
        }, .{}) catch return false;
        defer gpa.free(text);
        _ = glib.mkdirWithParents(dir.ptr, 0o700);
        var err: ?*glib.Error = null;
        if (glib.fileSetContentsFull(f.ptr, text.ptr, @intCast(text.len), .{ .consistent = true }, 0o600, &err) != 0) return true;
        if (err) |e| {
            log.warn("review drafts can't be saved: {s}", .{if (e.f_message) |m| std.mem.span(m) else "unknown error"});
            e.free();
        }
        return false;
    }

    fn index(p: *const Page, id: ?u64) ?usize {
        for (p.notes.items, 0..) |note, i| if (note.id == id) return i;
        return null;
    }

    fn file(p: *const Page, dir: []const u8) ?[:0]u8 {
        var hash: std.crypto.hash.sha2.Sha256 = .init(.{});
        for ([_][]const u8{ p.store.server, p.store.block, p.path }) |part| {
            hash.update(part);
            hash.update("\x00");
        }
        const name = std.fmt.bytesToHex(hash.finalResult(), .lower);
        return std.fmt.allocPrintSentinel(gpa, "{s}/{s}.json", .{ dir, &name }, 0) catch null;
    }

    fn load(p: *Page, saved: Saved) void {
        for (saved.notes) |n| {
            const note = n.draft() catch return;
            p.notes.append(gpa, note) catch return note.free();
        }
        const n = saved.editor orelse return;
        const i = saved.editing orelse p.notes.items.len;
        p.editor = .{
            .note = n.draft() catch return,
            .draft_id = if (i < p.notes.items.len) p.notes.items[i].id else null,
            .reply = if (saved.reply) |id| gpa.dupe(u8, id) catch null else null,
        };
    }

    // The block that held this file's drafts can close, or its Rex server can restart, while
    // nobody is looking. The next reader of the same file takes them over.
    fn adopt(p: *Page, dir: [:0]const u8, blocks: anytype) void {
        const listing = glib.Dir.open(dir.ptr, 0, null) orelse return;
        defer listing.close();
        while (g_dir_read_name(listing)) |name| {
            const f = std.fmt.allocPrintSentinel(gpa, "{s}/{s}", .{ dir, std.mem.span(name) }, 0) catch return;
            defer gpa.free(f);
            const saved = Saved.read(f) orelse continue;
            defer saved.deinit();
            const v = saved.value;
            if (!std.mem.eql(u8, v.path, p.path) or !std.mem.eql(u8, v.server, p.store.server) or blocks.mayBeOpen(v.block)) continue;
            p.load(v);
            p.adopt_from = gpa.dupeSentinel(u8, f, 0) catch return;
            _ = p.save();
            return;
        }
    }
};

// The binding says it never returns null, which it does at the end.
extern fn g_dir_read_name(dir: *glib.Dir) ?[*:0]const u8;

pub const Store = struct {
    refs: usize = 1,
    server: []const u8,
    block: []const u8,
    /// The Rex block is gone, not only its view.
    closed: bool = false,
    pages: std.StringHashMapUnmanaged(*Page) = .empty,

    pub fn create(server: []const u8, block: []const u8) *Store {
        const s = gpa.create(Store) catch @panic("out of memory");
        s.* = .{
            .server = gpa.dupe(u8, server) catch @panic("out of memory"),
            .block = gpa.dupe(u8, block) catch @panic("out of memory"),
        };
        return s;
    }

    /// `blocks` tells which blocks may still be open, and so keep their own drafts.
    pub fn page(s: *Store, path: []const u8, blocks: anytype) *Page {
        const e = s.pages.getOrPut(gpa, path) catch @panic("out of memory");
        if (!e.found_existing) {
            e.key_ptr.* = gpa.dupe(u8, path) catch @panic("out of memory");
            const p = gpa.create(Page) catch @panic("out of memory");
            e.value_ptr.* = p;
            p.* = .{ .store = s, .path = e.key_ptr.* };
            const dir = folder() orelse return p;
            defer gpa.free(dir);
            const f = p.file(dir) orelse return p;
            defer gpa.free(f);
            if (Saved.read(f)) |saved| {
                defer saved.deinit();
                p.load(saved.value);
            } else if (path.len != 0) p.adopt(dir, blocks);
            return p;
        }
        return e.value_ptr.*;
    }

    pub fn release(s: *Store) void {
        s.refs -= 1;
        if (s.refs != 0) return;
        var it = s.pages.iterator();
        while (it.next()) |entry| {
            const p = entry.value_ptr.*;
            if (p.unsaved and !(s.closed and p.path.len == 0)) _ = p.save();
            if (p.adopt_from) |old| gpa.free(old);
            if (p.editor) |e| e.free();
            p.editor = null;
            for (p.notes.items) |note| note.free();
            p.notes.clearRetainingCapacity();
            // An inline document can't be opened again once its block has closed.
            if (s.closed and p.path.len == 0) _ = p.save();
            p.notes.deinit(gpa);
            gpa.destroy(p);
            gpa.free(entry.key_ptr.*);
        }
        s.pages.deinit(gpa);
        gpa.free(s.server);
        gpa.free(s.block);
        gpa.destroy(s);
    }
};

test "Markdown drafts survive a restart, and move on when their block has closed" {
    const root = glib.Dir.makeTmp("renux-drafts-XXXXXX", null) orelse return error.SkipZigTest;
    defer glib.free(root);
    test_dir = std.mem.span(root);
    defer test_dir = null;
    const Blocks = struct {
        open: []const u8,
        fn mayBeOpen(b: @This(), id: []const u8) bool {
            return std.mem.eql(u8, b.open, id);
        }
    };
    const blocks: Blocks = .{ .open = "one" };
    {
        const s = Store.create("unix:///rex", "one");
        defer s.release();
        const p = s.page("/a.md", blocks);
        try p.notes.append(gpa, try .init("the API", "Usage", "First", .{ .occurrence = 2, .occurrences = 3 }));
        try p.notes.append(gpa, try .init("other", "", "Second", .{}));
        p.editor = .{ .note = try .init("other", "", "Half a no", .{}), .draft_id = p.notes.items[1].id };
        try std.testing.expect(p.save());
    }
    {
        // Another block on the file starts empty while the first one is open.
        const s = Store.create("unix:///rex", "two");
        defer s.release();
        try std.testing.expectEqual(0, s.page("/a.md", blocks).notes.items.len);
    }
    for ([_][]const u8{ "one", "three", "three" }) |block| {
        const s = Store.create("unix:///rex", block);
        defer s.release();
        const p = s.page("/a.md", Blocks{ .open = "" });
        try std.testing.expectEqual(2, p.notes.items.len);
        try std.testing.expectEqual(Place{ .occurrence = 2, .occurrences = 3 }, p.notes.items[0].place);
        try std.testing.expectEqualStrings("Half a no", p.editor.?.note.text);
        try std.testing.expectEqual(p.notes.items[1].id, p.editor.?.draft_id.?);
    }
    {
        const s = Store.create("unix:///rex", "three");
        defer s.release();
        const p = s.page("/a.md", blocks);
        for (p.notes.items) |note| note.free();
        p.notes.clearRetainingCapacity();
        p.editor.?.free();
        p.editor = null;
        // With everything shared or discarded, no file is left behind.
        try std.testing.expect(p.save());
    }
    const dir = folder().?;
    defer gpa.free(dir);
    try std.testing.expectEqual(0, glib.rmdir(dir.ptr));
}
