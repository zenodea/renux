//! Renux-only feedback, never serialized to Rex until the user shares it.
//! A view can disappear on tab switch long before the actual Rex block closes.
const std = @import("std");
const gpa = std.heap.c_allocator;

var next_id: u64 = 0;

pub const Draft = struct {
    id: u64,
    quote: []const u8,
    context: []const u8,
    text: []const u8,

    pub fn init(quote: []const u8, context: []const u8, text: []const u8) !Draft {
        const q = try gpa.dupe(u8, quote);
        errdefer gpa.free(q);
        const c = try gpa.dupe(u8, context);
        errdefer gpa.free(c);
        next_id +%= 1;
        return .{ .id = next_id, .quote = q, .context = c, .text = try gpa.dupe(u8, text) };
    }
    pub fn jsonStringify(d: Draft, jw: anytype) !void {
        try jw.write(.{ .quote = d.quote, .context = d.context, .text = d.text });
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

pub const Page = struct {
    notes: std.ArrayList(Draft) = .empty,
    editor: ?Editor = null,
};

pub const Store = struct {
    refs: usize = 1,
    pages: std.StringHashMapUnmanaged(*Page) = .empty,

    pub fn page(s: *Store, key: []const u8) *Page {
        const e = s.pages.getOrPut(gpa, key) catch @panic("out of memory");
        if (!e.found_existing) {
            e.key_ptr.* = gpa.dupe(u8, key) catch @panic("out of memory");
            e.value_ptr.* = gpa.create(Page) catch @panic("out of memory");
            e.value_ptr.*.* = .{};
        }
        return e.value_ptr.*;
    }

    pub fn release(s: *Store) void {
        s.refs -= 1;
        if (s.refs != 0) return;
        var it = s.pages.iterator();
        while (it.next()) |entry| {
            const p = entry.value_ptr.*;
            if (p.editor) |e| e.free();
            for (p.notes.items) |note| note.free();
            p.notes.deinit(gpa);
            gpa.destroy(p);
            gpa.free(entry.key_ptr.*);
        }
        s.pages.deinit(gpa);
        gpa.destroy(s);
    }
};
