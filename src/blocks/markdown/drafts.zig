//! Renux-only feedback, never serialized to Rex until the user shares it.
//! A view can disappear on tab switch long before the actual Rex block closes,
//! and Renux itself can quit: each page is also kept in the client's state folder.
const std = @import("std");
const glib = @import("glib");
const gpa = std.heap.c_allocator;
const log = std.log.scoped(.markdown);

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

    fn read(file: [:0]const u8, stamp: *?Stamp) !?std.json.Parsed(Saved) {
        const bytes = try contents(file) orelse return null;
        defer glib.free(bytes.ptr);
        const saved = try std.json.parseFromSlice(Saved, gpa, bytes, .{ .ignore_unknown_fields = true, .allocate = .alloc_always });
        stamp.* = fingerprint(bytes);
        return saved;
    }
};

const Stamp = [32]u8;

fn setAside(file: [:0]const u8) bool {
    const kept = std.fmt.allocPrintSentinel(gpa, "{s}.unreadable", .{file}, 0) catch return false;
    defer gpa.free(kept);
    if (std.c.rename(file.ptr, kept.ptr) != 0) return false;
    log.warn("review drafts that can't be read are kept as {s}", .{kept});
    return true;
}

fn fingerprint(bytes: []const u8) Stamp {
    var hash: Stamp = undefined;
    std.crypto.hash.sha2.Sha256.hash(bytes, &hash, .{});
    return hash;
}

// Only a missing file counts as an empty page. Never overwrite one we couldn't read.
fn contents(file: [:0]const u8) !?[]u8 {
    var bytes: [*]u8 = undefined;
    var len: usize = 0;
    var err: ?*glib.Error = null;
    if (glib.fileGetContents(file.ptr, &bytes, &len, &err) != 0) return bytes[0..len];
    if (err) |e| {
        defer e.free();
        if (e.matches(glib.fileErrorQuark(), @backingInt(glib.FileError.noent)) != 0) return null;
    }
    return error.ReadFailed;
}

/// The feedback on one file, or on a block's inline document (whose path is empty).
pub const Page = struct {
    store: *const Store,
    path: []const u8,
    notes: std.ArrayList(Draft) = .empty,
    editor: ?Editor = null,
    /// The editor open in a view right now, which has taken `editor`.
    open: ?*@import("review.zig").Review = null,
    /// `unreadable`: the file is there, but not in a form this version understands.
    state: enum { saved, failed, conflict, unreadable } = .saved,
    stamp: ?Stamp = null,
    adopt_from: ?[:0]u8 = null,

    /// Writes what has not been shared, or removes the file when nothing is left. False if that failed.
    pub fn save(p: *Page) bool {
        if (p.state == .conflict or p.state == .unreadable) return false;
        p.state = .failed;
        if (!p.sync(.save)) return false;
        p.state = .saved;
        return true;
    }

    fn unchanged(p: *Page, file_name: [:0]const u8, expected: ?Stamp) bool {
        const bytes = contents(file_name) catch return false;
        defer if (bytes) |b| glib.free(b.ptr);
        const actual: ?Stamp = if (bytes) |b| fingerprint(b) else null;
        if (std.meta.eql(expected, actual)) return true;
        p.state = .conflict;
        return false;
    }

    /// Check before sending private text, not just when cleaning up after the host accepts it.
    pub fn readyToShare(p: *Page) bool {
        return switch (p.state) {
            .conflict, .unreadable => false,
            .failed => p.save(),
            .saved => p.sync(.check),
        };
    }

    fn sync(p: *Page, mode: enum { check, save }) bool {
        const dir = p.store.folder;
        const f = p.file() orelse return false;
        defer gpa.free(f);
        // Lock the directory, not the file: the atomic write replaces its inode. Never wait in GTK.
        if (glib.mkdirWithParents(dir.ptr, 0o700) != 0) return false;
        const fd = std.c.open(dir.ptr, .{ .ACCMODE = .RDONLY, .CLOEXEC = true, .DIRECTORY = true });
        if (fd < 0) return false;
        defer _ = std.c.close(fd);
        if (std.c.flock(fd, std.c.LOCK.EX | std.c.LOCK.NB) != 0) return false;
        if (!p.unchanged(f, if (p.adopt_from == null) p.stamp else null)) return false;
        if (mode == .check) return true;
        // Move the old file first. A failed copy-and-unlink would leave a second draft to adopt later.
        if (p.adopt_from) |old| {
            if (!p.unchanged(old, p.stamp) or std.c.rename(old.ptr, f.ptr) != 0) return false;
            gpa.free(old);
            p.adopt_from = null;
        }
        var typing = if (p.open) |open| open.editing orelse p.editor else p.editor;
        if (typing) |e| if (std.mem.trim(u8, e.note.text, " \r\t\n").len == 0) {
            typing = null;
        };
        if (typing == null and p.notes.items.len == 0) {
            if (p.stamp == null) return true;
            switch (std.c.errno(glib.unlink(f.ptr))) {
                .SUCCESS, .NOENT => p.stamp = null,
                else => |err| {
                    log.warn("review drafts can't be removed: {t}", .{err});
                    return false;
                },
            }
            return true;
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
        var err: ?*glib.Error = null;
        if (glib.fileSetContentsFull(f.ptr, text.ptr, @intCast(text.len), .{ .consistent = true }, 0o600, &err) != 0) {
            p.stamp = fingerprint(text);
            return true;
        }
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

    fn file(p: *const Page) ?[:0]u8 {
        var hash: std.crypto.hash.sha2.Sha256 = .init(.{});
        for ([_][]const u8{ p.store.server, p.store.block, p.path }) |part| {
            hash.update(part);
            hash.update("\x00");
        }
        const name = std.fmt.bytesToHex(hash.finalResult(), .lower);
        return std.fmt.allocPrintSentinel(gpa, "{s}/{s}.json", .{ p.store.folder, &name }, 0) catch null;
    }

    fn clear(p: *Page) void {
        if (p.adopt_from) |old| gpa.free(old);
        p.adopt_from = null;
        if (p.editor) |e| e.free();
        p.editor = null;
        for (p.notes.items) |note| note.free();
        p.notes.clearRetainingCapacity();
    }

    /// Reads the page from disk again. A file that was already found unreadable is kept under
    /// another name, and the page starts empty.
    pub fn reload(p: *Page) bool {
        const f = p.file() orelse return false;
        defer gpa.free(f);
        var stamp: ?Stamp = null;
        const saved = Saved.read(f, &stamp) catch |err| unreadable: {
            if (err == error.ReadFailed) return false;
            if (p.state != .unreadable or !setAside(f)) {
                p.state = .unreadable;
                return false;
            }
            break :unreadable null;
        };
        p.clear();
        p.stamp = stamp;
        p.state = .saved;
        if (saved) |s| {
            defer s.deinit();
            p.load(s.value);
        }
        return true;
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
    fn adopt(p: *Page, blocks: anytype) void {
        const dir = p.store.folder;
        const listing = glib.Dir.open(dir.ptr, 0, null) orelse return;
        defer listing.close();
        while (g_dir_read_name(listing)) |name| {
            const f = std.fmt.allocPrintSentinel(gpa, "{s}/{s}", .{ dir, std.mem.span(name) }, 0) catch return;
            defer gpa.free(f);
            if (!std.mem.endsWith(u8, f, ".json")) continue;
            var stamp: ?Stamp = null;
            const saved = (Saved.read(f, &stamp) catch continue) orelse continue;
            defer saved.deinit();
            const v = saved.value;
            if (!std.mem.eql(u8, v.path, p.path) or !std.mem.eql(u8, v.server, p.store.server) or blocks.mayBeOpen(v.block)) continue;
            p.adopt_from = gpa.dupeSentinel(u8, f, 0) catch return;
            p.stamp = stamp;
            p.load(v);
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
    /// Where the pages are kept.
    folder: [:0]u8,
    /// The Rex block is gone, not only its view.
    closed: bool = false,
    pages: std.StringHashMapUnmanaged(*Page) = .empty,

    /// `state`: the person's state folder.
    pub fn create(server: []const u8, block: []const u8, state: []const u8) *Store {
        const s = gpa.create(Store) catch @panic("out of memory");
        s.* = .{
            .server = gpa.dupe(u8, server) catch @panic("out of memory"),
            .block = gpa.dupe(u8, block) catch @panic("out of memory"),
            .folder = std.fmt.allocPrintSentinel(gpa, "{s}/renux/markdown-drafts", .{state}, 0) catch @panic("out of memory"),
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
            if (!p.reload()) {
                if (p.state == .saved) p.state = .failed;
            } else if (path.len != 0 and p.stamp == null) p.adopt(blocks);
            return p;
        }
        return e.value_ptr.*;
    }

    /// For the server's model, which holds the store for as long as its block lives.
    pub fn kept(s: *Store) @import("../../rex/server.zig").BlockInfo.Kept {
        return .{ .ptr = s, .release = &struct {
            fn release(ptr: *anyopaque, closed: bool) void {
                const drafts: *Store = @ptrCast(@alignCast(ptr));
                if (closed) drafts.closed = true;
                drafts.release();
            }
        }.release };
    }

    pub fn release(s: *Store) void {
        s.refs -= 1;
        if (s.refs != 0) return;
        var it = s.pages.iterator();
        while (it.next()) |entry| {
            const p = entry.value_ptr.*;
            if (p.state == .failed and !(s.closed and p.path.len == 0)) _ = p.save();
            p.clear();
            // An inline document can't be opened again once its block has closed.
            if (s.closed and p.path.len == 0) _ = p.save();
            p.notes.deinit(gpa);
            gpa.destroy(p);
            gpa.free(entry.key_ptr.*);
        }
        s.pages.deinit(gpa);
        gpa.free(s.server);
        gpa.free(s.block);
        gpa.free(s.folder);
        gpa.destroy(s);
    }
};

test "Markdown stale windows cannot overwrite, remove or resurrect another writer's drafts" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(std.testing.io, ".", gpa);
    defer gpa.free(root);
    const Blocks = struct {
        open: bool,
        pub fn mayBeOpen(b: @This(), _: []const u8) bool {
            return b.open;
        }
    };
    const blocks: Blocks = .{ .open = true };
    const a = Store.create("unix:///test", "block", root);
    defer a.release();
    const b = Store.create("unix:///test", "block", root);
    defer b.release();
    const first = a.page("/same.md", blocks);
    const second = b.page("/same.md", blocks);
    try std.testing.expect(first.save() and second.save());
    try first.notes.append(gpa, try .init("q", "", "alpha", .{}));
    try std.testing.expect(first.save());
    try second.notes.append(gpa, try .init("q", "", "beta", .{}));
    try std.testing.expect(!second.save() and second.state == .conflict);
    try std.testing.expectEqualStrings("beta", second.notes.items[0].text);
    try std.testing.expect(second.reload());
    try std.testing.expectEqualStrings("alpha", second.notes.items[0].text);
    second.notes.pop().?.free();
    try second.notes.append(gpa, try .init("q", "", "beta", .{}));

    // Neither contention nor a failed write should advance our snapshot.
    const adopter = Store.create("unix:///test", "new-block", root);
    defer adopter.release();
    const dir = a.folder;
    {
        const fd = std.c.open(dir.ptr, .{ .ACCMODE = .RDONLY, .CLOEXEC = true });
        try std.testing.expect(fd >= 0);
        defer _ = std.c.close(fd);
        try std.testing.expectEqual(0, std.c.flock(fd, std.c.LOCK.EX | std.c.LOCK.NB));
        try std.testing.expect(!first.readyToShare());
        try std.testing.expect(!second.save() and second.state == .failed);
        const moved = adopter.page("/same.md", Blocks{ .open = false });
        try std.testing.expect(moved.state == .failed and moved.adopt_from != null);
    }
    if (std.c.geteuid() != 0) {
        try std.testing.expectEqual(0, std.c.chmod(dir.ptr, 0o500));
        defer _ = std.c.chmod(dir.ptr, 0o700);
        try std.testing.expect(!second.save() and second.state == .failed);
        first.notes.pop().?.free();
        try std.testing.expect(!first.save() and first.state == .failed);
        try std.testing.expect(first.reload());
        try std.testing.expectEqualStrings("alpha", first.notes.items[0].text);
    }
    try std.testing.expect(second.save());
    const moved = adopter.page("/same.md", blocks);
    try std.testing.expect(!moved.save() and moved.state == .conflict);
    first.notes.pop().?.free(); // delayed Share of alpha
    try std.testing.expect(!first.save() and first.state == .conflict);
    try std.testing.expect(first.reload());
    try std.testing.expectEqualStrings("beta", first.notes.items[0].text);
    second.notes.pop().?.free();
    try std.testing.expect(second.save());
    try std.testing.expect(!first.readyToShare() and first.state == .conflict);
    try std.testing.expect(!first.save() and first.state == .conflict);
    try std.testing.expect(first.reload());
    try std.testing.expectEqual(0, first.notes.items.len);
}

test "Markdown drafts that can't be read are set aside, not called another window's" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(std.testing.io, ".", gpa);
    defer gpa.free(root);
    const Blocks = struct {
        pub fn mayBeOpen(_: @This(), _: []const u8) bool {
            return true;
        }
    };
    const s = Store.create("unix:///test", "block", root);
    defer s.release();
    try std.testing.expectEqual(0, glib.mkdirWithParents(s.folder.ptr, 0o700));
    const f = (Page{ .store = s, .path = "/a.md" }).file().?;
    defer gpa.free(f);
    try std.testing.expect(glib.fileSetContents(f.ptr, "{\"notes\": 1", -1, null) != 0);

    const p = s.page("/a.md", Blocks{});
    try std.testing.expect(p.state == .unreadable);
    // Nothing is written over it, and nothing is shared from it.
    try p.notes.append(gpa, try .init("q", "", "new", .{}));
    try std.testing.expect(!p.save() and !p.readyToShare() and p.state == .unreadable);

    try std.testing.expect(p.reload());
    try std.testing.expect(p.state == .saved and p.notes.items.len == 0);
    const kept = try std.fmt.allocPrintSentinel(gpa, "{s}.unreadable", .{f}, 0);
    defer gpa.free(kept);
    const bytes = (try contents(kept)).?;
    defer glib.free(bytes.ptr);
    try std.testing.expectEqualStrings("{\"notes\": 1", bytes);
    try p.notes.append(gpa, try .init("q", "", "new", .{}));
    try std.testing.expect(p.save());
}

test "Markdown drafts survive a restart, and move on when their block has closed" {
    const root = glib.Dir.makeTmp("renux-drafts-XXXXXX", null) orelse return error.SkipZigTest;
    defer glib.free(root);
    const state = std.mem.span(root);
    const Blocks = struct {
        open: []const u8,
        fn mayBeOpen(b: @This(), id: []const u8) bool {
            return std.mem.eql(u8, b.open, id);
        }
    };
    const blocks: Blocks = .{ .open = "one" };
    {
        const s = Store.create("unix:///rex", "one", state);
        defer s.release();
        const p = s.page("/a.md", blocks);
        try p.notes.append(gpa, try .init("the API", "Usage", "First", .{ .occurrence = 2, .occurrences = 3 }));
        try p.notes.append(gpa, try .init("other", "", "Second", .{}));
        p.editor = .{ .note = try .init("other", "", "Half a no", .{}), .draft_id = p.notes.items[1].id };
        try std.testing.expect(p.save());
    }
    {
        // Another block on the file starts empty while the first one is open.
        const s = Store.create("unix:///rex", "two", state);
        defer s.release();
        try std.testing.expectEqual(0, s.page("/a.md", blocks).notes.items.len);
    }
    for ([_][]const u8{ "one", "three", "three" }) |block| {
        const s = Store.create("unix:///rex", block, state);
        defer s.release();
        const p = s.page("/a.md", Blocks{ .open = "" });
        try std.testing.expectEqual(2, p.notes.items.len);
        try std.testing.expectEqual(Place{ .occurrence = 2, .occurrences = 3 }, p.notes.items[0].place);
        try std.testing.expectEqualStrings("Half a no", p.editor.?.note.text);
        try std.testing.expectEqual(p.notes.items[1].id, p.editor.?.draft_id.?);
    }
    const s = Store.create("unix:///rex", "three", state);
    defer s.release();
    const p = s.page("/a.md", blocks);
    for (p.notes.items) |note| note.free();
    p.notes.clearRetainingCapacity();
    p.editor.?.free();
    p.editor = null;
    // With everything shared or discarded, no file is left behind.
    try std.testing.expect(p.save());
    try std.testing.expectEqual(0, glib.rmdir(s.folder.ptr));
}
