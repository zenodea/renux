//! Markdown media comes from the block's host, never from a local file or URL.
//! Only two transfers/decoders run at once, across all documents. A replacement
//! document can drop the entire queue without waiting for a control reply.
const std = @import("std");
const gtk = @import("gtk");
const adw = @import("adw");
const gdk = @import("gdk");
const glib = @import("glib");
const gio = @import("gio");
const gobject = @import("gobject");
const rsvg = @import("rsvg");
const cairo = @import("cairo");
const control = @import("../../rex/control.zig");
const json = @import("../../util/json.zig");
const TermView = @import("../../terminal/termview.zig").TermView;
const preview = @import("../../ui/preview.zig");
const math = @import("math.zig");
const gpa = std.heap.c_allocator;

const Kind = enum { image, math, mermaid };
const Mime = enum { @"image/png", @"image/jpeg", @"image/gif", @"image/webp", @"image/svg+xml" };
const max_bytes = 6 * 1024 * 1024;
const chunk = 96 * 1024;
var waiting: std.ArrayList(*Load) = .empty;
var running: usize = 0;
var scheduled = false;

pub const max_images = 32;
/// The longest address of a picture, and the longest source of a formula or a diagram, that the
/// host takes.
pub const max_address = 4096;
pub const max_source = 16384;
/// Room for a formula of one line, before its picture arrives as well.
pub const formula_height = 44;
const cache_key = "renux-md-asset";

// The picture already owns the texture. Borrow its metadata only while building
// the replacement page, so removed images and closed documents retain nothing.
const Asset = struct {
    texture: *gdk.Texture,
    kind: Kind,
    source: []u8,
    generation: [64]u8,

    fn free(data: ?*anyopaque) callconv(.c) void {
        const a: *Asset = @ptrCast(@alignCast(data.?));
        gpa.free(a.source);
        gpa.destroy(a);
    }
};

pub const Cache = struct {
    entries: [max_images]*Asset = undefined,
    len: usize = 0,

    pub fn collect(c: *Cache, root: *gtk.Widget) void {
        if (c.len == c.entries.len) return;
        if (root.as(gobject.Object).getData(cache_key)) |data| {
            c.entries[c.len] = @ptrCast(@alignCast(data));
            c.len += 1;
            return;
        }
        // A closed expander's child is not in the ordinary widget tree.
        if (gobject.ext.cast(gtk.Expander, root)) |e| {
            if (e.getChild()) |body| c.collect(body);
            return;
        }
        var child = root.getFirstChild();
        while (child) |w| : (child = w.getNextSibling()) c.collect(w);
    }

    fn find(c: *const Cache, kind: Kind, source: []const u8) ?*Asset {
        for (c.entries[0..c.len]) |a| {
            if (a.kind == kind and std.mem.eql(u8, a.source, source)) return a;
        }
        return null;
    }
};

pub fn widget(tv: *TermView, cache: *const Cache, kind: []const u8, text: []const u8, alt: []const u8) *gtk.Widget {
    const box = gtk.Box.new(.vertical, 4);
    const status = gtk.Label.new("Loading…");
    status.as(gtk.Widget).addCssClass("caption");
    status.setWrap(1);
    status.setWrapMode(.word_char);
    const shown = if (alt.len != 0 and std.mem.eql(u8, kind, "image")) alt else text;
    const valid = glib.utf8MakeValid(@ptrCast(shown.ptr), @intCast(@min(shown.len, 32 * 1024)));
    defer glib.free(valid);
    const fallback = gtk.Label.new(valid);
    fallback.setSelectable(1);
    fallback.setWrap(1);
    fallback.setWrapMode(.char);
    fallback.setXalign(0);
    box.append(status.as(gtk.Widget));
    box.append(fallback.as(gtk.Widget));
    const root = box.as(gtk.Widget);
    const k = std.meta.stringToEnum(Kind, kind) orelse return unavailable(box);
    if (text.len == 0) return unavailable(box);
    const source = if (k != .image) text else projectPath(text) orelse {
        status.setXalign(0);
        status.setText("External image blocked");
        return root;
    };
    if (k != .image) fallback.as(gtk.Widget).addCssClass("monospace");
    if (source.len > @as(usize, if (k == .image) max_address else max_source)) return unavailable(box);
    const previous = cache.find(k, source);
    if (previous) |a| if (k != .image) {
        display(box, k, a.texture, source, a.generation);
        return root;
    };
    if (waiting.items.len >= 64) return unavailable(box);
    const job = Load.create(tv, box, k, source) catch return unavailable(box);
    if (previous) |a| {
        // Project files can change independently. Keep the old layout while
        // the first reply checks the host's generation, even for same-size edits.
        display(box, k, a.texture, source, a.generation);
        job.previous = a.generation;
    }
    fallback.as(gtk.Widget).setVisible(0);
    status.as(gtk.Widget).setSizeRequest(-1, if (k == .math) formula_height else 96);
    if (k == .math and source.len <= math.max_markup) {
        // Readable until the picture is there.
        const buf = glib.String.new(null);
        defer _ = buf.free(1);
        math.preview(buf, source);
        status.as(gtk.Widget).removeCssClass("caption");
        status.setJustify(.center);
        status.setMarkup(buf.f_str.?);
    }
    job.destroy_id = gtk.Widget.signals.destroy.connect(root, *Load, &Load.destroy, job, .{});
    schedule();
    return root;
}

/// The project file an image names, or null for anything outside the project.
/// As on GitHub, a query such as ?raw=true doesn't matter and a leading slash
/// is the project's root. The host still checks where the path leads.
pub fn projectPath(source: []const u8) ?[]const u8 {
    const all = std.mem.trim(u8, source, " \t\r\n");
    const path = all[0 .. std.mem.findAny(u8, all, "?#") orelse all.len];
    if (path.len == 0 or std.mem.startsWith(u8, path, "//") or std.mem.findAny(u8, path, ":\\\x00\r\n") != null) return null;
    return path;
}

fn unavailable(box: *gtk.Box) *gtk.Widget {
    const root = box.as(gtk.Widget);
    if (gobject.ext.cast(gtk.Button, root.getFirstChild().?)) |button| box.remove(button.as(gtk.Widget));
    const status = root.getFirstChild().?;
    status.setVisible(1);
    const label = gobject.ext.cast(gtk.Label, status).?;
    label.setXalign(0);
    label.setJustify(.left);
    status.addCssClass("caption");
    label.setText("Preview unavailable");
    status.setSizeRequest(-1, -1);
    root.getLastChild().?.setVisible(1);
    return root;
}

fn schedule() void {
    if (!scheduled and running < 2 and waiting.items.len != 0) {
        scheduled = true;
        _ = glib.idleAdd(&start, null);
    }
}

fn start(_: ?*anyopaque) callconv(.c) c_int {
    while (running < 2 and waiting.items.len != 0) {
        const job = waiting.orderedRemove(0);
        running += 1;
        job.timer = glib.timeoutAdd(30_000, &Load.timeout, job);
        job.request();
    }
    scheduled = false;
    return 0;
}

const Load = struct {
    tv: *TermView,
    owner: gobject.WeakRef = undefined,
    box: ?*gtk.Box,
    destroy_id: c_ulong = 0,
    timer: c_uint = 0,
    cancel: *gio.Cancellable,
    kind: Kind,
    source: []u8,
    revision: []u8,
    generation: [64]u8 = undefined,
    previous: ?[64]u8 = null,
    unchanged: bool = false,
    dark: bool,
    mime: Mime = undefined,
    bytes: []u8 = &.{},
    offset: usize = 0,
    texture: ?*gdk.Texture = null,
    problem: ?[:0]u8 = null,

    fn create(tv: *TermView, box: *gtk.Box, kind: Kind, source: []const u8) !*Load {
        const revision = switch (tv.view orelse return error.NoDocument) {
            .markdown => |doc| blk: {
                if (doc.dead or doc.retired or doc.len == 0) return error.NoDocument;
                break :blk doc.revision[0..doc.len];
            },
            .rip => |agent| if (!agent.retired and kind != .image) "" else return error.NoDocument,
            else => return error.NoDocument,
        };
        try waiting.ensureUnusedCapacity(gpa, 1);
        const j = try gpa.create(Load);
        errdefer gpa.destroy(j);
        const copy = try gpa.dupe(u8, source);
        errdefer gpa.free(copy);
        j.* = .{
            .tv = tv,
            .box = box,
            .kind = kind,
            .source = copy,
            .revision = try gpa.dupe(u8, revision),
            .dark = adw.StyleManager.getDefault().getDark() != 0,
            .cancel = gio.Cancellable.new(),
        };
        j.owner.init(tv.widget().as(gobject.Object));
        waiting.appendAssumeCapacity(j);
        return j;
    }

    fn free(j: *Load) void {
        if (j.texture) |t| t.as(gobject.Object).unref();
        if (j.problem) |text| gpa.free(text);
        if (j.timer != 0) _ = glib.Source.remove(j.timer);
        j.owner.clear();
        j.cancel.unref();
        gpa.free(j.revision);
        gpa.free(j.source);
        gpa.free(j.bytes);
        gpa.destroy(j);
    }

    fn destroy(_: *gtk.Widget, j: *Load) callconv(.c) void {
        if (std.mem.indexOfScalar(*Load, waiting.items, j)) |i| {
            _ = waiting.orderedRemove(i);
            return j.free();
        }
        // Both Control and GTask promise one callback, even on failure.
        j.box = null;
        j.cancel.cancel();
    }

    fn timeout(data: ?*anyopaque) callconv(.c) c_int {
        const j: *Load = @ptrCast(@alignCast(data.?));
        j.timer = 0;
        j.cancel.cancel();
        return 0;
    }

    // The same block can open a different document while this job is queued.
    // Only touch the borrowed TermView while its canvas is alive.
    fn currentOwner(j: *Load) ?*gobject.Object {
        const owner = j.owner.get() orelse return null;
        if (j.tv.view) |view| switch (view) {
            .markdown => |doc| if (!doc.dead and !doc.retired and doc.dark == j.dark and std.mem.eql(u8, j.revision, doc.revision[0..doc.len]) and j.tv.server.isLive()) return owner,
            .rip => |agent| if (!agent.retired and j.kind != .image and j.tv.server.isLive()) return owner,
            else => {},
        };
        owner.unref();
        return null;
    }

    fn request(j: *Load) void {
        if (j.previous) |previous| {
            return j.send(.{ .kind = "image", .source = j.source, .revision = j.revision, .if_generation = &previous });
        }
        j.nextChunk();
    }

    fn nextChunk(j: *Load) void {
        j.send(.{
            .kind = @tagName(j.kind),
            .source = j.source,
            .dark = j.dark,
            .offset = j.offset,
            .revision = j.revision,
            .generation = @as([]const u8, if (j.offset == 0) "" else &j.generation),
        });
    }

    fn send(j: *Load, args: anytype) void {
        const owner = j.currentOwner() orelse return j.finish();
        defer owner.unref();
        const tv = j.tv;
        const c = tv.server.control orelse return j.finish();
        c.call("block.method", .{
            .session_id = tv.session_id,
            .block_id = tv.block_id,
            .method = "asset",
            .args = args,
        }, control.Callback.of(Load, j, received));
    }

    fn received(j: *Load, result: control.Result) void {
        if (j.cancel.isCancelled() != 0) return j.finish();
        if (result == .err) {
            // Typing can supersede the page before its first asset request.
            // Keep its existing picture until the next poll, not on file errors.
            // A host from before the code says it in these words.
            const stale = std.mem.eql(u8, result.err.code, "stale") or std.mem.eql(u8, result.err.message, "Document changed while loading this asset");
            j.unchanged = j.previous != null and j.offset == 0 and stale;
            // The host says whether Node, its packages or the figure's source is at fault.
            if (j.kind != .image) j.problem = gpa.dupeSentinel(u8, result.err.message, 0) catch null;
            return j.finish();
        }
        const mime = std.meta.stringToEnum(Mime, json.str(result.ok, "mime") orelse return j.finish()) orelse return j.finish();
        const total = json.int(result.ok, "total") orelse return j.finish();
        const b64 = json.str(result.ok, "data") orelse return j.finish();
        const generation = json.str(result.ok, "generation") orelse return j.finish();
        if (total <= 0 or total > max_bytes or !pin(&j.generation, generation, j.offset)) return j.finish();
        if (j.offset == 0) {
            if (j.previous) |previous| {
                if (std.mem.eql(u8, &previous, generation)) {
                    j.unchanged = true;
                    return j.finish();
                }
                const box = j.box.?;
                box.remove(box.as(gtk.Widget).getFirstChild().?);
                box.as(gtk.Widget).getFirstChild().?.setVisible(1);
            }
            j.mime = mime;
            j.bytes = gpa.alloc(u8, @intCast(total)) catch return j.finish();
        }
        if (mime != j.mime or total != j.bytes.len) return j.finish();
        const n = @min(j.bytes.len - j.offset, chunk);
        if (!unpack(j.bytes[j.offset..][0..n], b64)) return j.finish();
        j.offset += n;
        if (j.offset < j.bytes.len) return j.nextChunk();

        // Never pin a GTK widget from the worker. It sees only the completed
        // byte buffer, type, cancellable and its own output texture.
        const task = gio.Task.new(j.cancel.as(gobject.Object), j.cancel, &decoded, j);
        task.setTaskData(j, null);
        task.runInThread(&decode);
        task.unref();
    }

    fn decode(task: *gio.Task, _: *gobject.Object, ctx: ?*anyopaque, _: ?*gio.Cancellable) callconv(.c) void {
        const j: *Load = @ptrCast(@alignCast(ctx.?));
        if (j.cancel.isCancelled() == 0) j.texture = if (j.mime == .@"image/svg+xml") svg(j.bytes, j.cancel) else raster(j.bytes);
        task.returnBoolean(1);
    }

    fn decoded(_: ?*gobject.Object, result: *gio.AsyncResult, ctx: ?*anyopaque) callconv(.c) void {
        const j: *Load = @ptrCast(@alignCast(ctx.?));
        _ = @as(*gio.Task, @ptrCast(result)).propagateBoolean(null);
        j.finish();
    }

    fn finish(j: *Load) void {
        defer {
            j.free();
            running -= 1;
            schedule();
        }
        const box = j.box orelse return;
        gobject.signalHandlerDisconnect(box.as(gobject.Object), j.destroy_id);
        if (j.cancel.isCancelled() == 0) if (j.currentOwner()) |owner| {
            defer owner.unref();
            if (j.unchanged) return;
            if (j.texture) |texture| {
                if (reserve(texture)) return display(box, j.kind, texture, j.source, j.generation);
            }
        };
        const status = unavailable(box).getFirstChild().?;
        if (j.problem) |text| gobject.ext.cast(gtk.Label, status).?.setText(text);
    }
};

// An image can change independently of its document, even without changing
// length. Require the host's initial generation on every subsequent reply.
fn pin(expected: *[64]u8, generation: []const u8, offset: usize) bool {
    if (generation.len != expected.len) return false;
    if (offset != 0) return std.mem.eql(u8, expected, generation);
    for (generation) |c| if (!std.ascii.isDigit(c) and !(c >= 'a' and c <= 'f')) return false;
    @memcpy(expected, generation);
    return true;
}

// The host fills every chunk except the final one. A short reply would let a
// host turn this into arbitrarily many round trips for a single figure.
fn unpack(dst: []u8, b64: []const u8) bool {
    const decoder = std.base64.standard.Decoder;
    if (b64.len > chunk / 3 * 4 or (decoder.calcSizeForSlice(b64) catch 0) != dst.len) return false;
    decoder.decode(dst, b64) catch return false;
    return true;
}

// Count the underlying textures, not widgets: an open dialog can outlive its
// document and the compositor can keep the last frame for a little longer.
var pixels = std.atomic.Value(usize).init(0);
fn reserve(t: *gdk.Texture) bool {
    const width: u32 = @intCast(t.getWidth());
    const height: u32 = @intCast(t.getHeight());
    if (!bounded(width, height)) return false;
    const n = width * height;
    if (pixels.load(.monotonic) + n > 32 * 1024 * 1024) return false;
    _ = pixels.fetchAdd(n, .monotonic);
    t.as(gobject.Object).weakRef(&released, @ptrFromInt(n));
    return true;
}

fn released(n: ?*anyopaque, _: *gobject.Object) callconv(.c) void {
    _ = pixels.fetchSub(@intFromPtr(n), .monotonic);
}

fn bounded(w: u32, h: u32) bool {
    return w > 0 and h > 0 and w <= 16384 and h <= 16384 and w * h <= 8 * 1024 * 1024;
}

fn raster(data: []const u8) ?*gdk.Texture {
    const size = preview.imageSize(data) orelse webpSize(data) orelse return null;
    if (!bounded(size[0], size[1])) return null;
    const bytes = glib.Bytes.new(data.ptr, data.len);
    defer bytes.unref();
    return gdk.Texture.newFromBytes(bytes, null);
}

pub fn webpSize(data: []const u8) ?[2]u32 {
    if (data.len < 30 or !std.mem.eql(u8, data[0..4], "RIFF") or !std.mem.eql(u8, data[8..12], "WEBP")) return null;
    const kind = data[12..16];
    if (std.mem.eql(u8, kind, "VP8X") and data[20] & 2 == 0) return .{
        @as(u32, std.mem.readInt(u24, data[24..27], .little)) + 1,
        @as(u32, std.mem.readInt(u24, data[27..30], .little)) + 1,
    };
    if (std.mem.eql(u8, kind, "VP8L") and data[20] == 0x2f) {
        const wh = std.mem.readInt(u32, data[21..25], .little);
        return .{ (wh & 0x3fff) + 1, ((wh >> 14) & 0x3fff) + 1 };
    }
    if (std.mem.eql(u8, kind, "VP8 ") and std.mem.eql(u8, data[23..26], "\x9d\x01\x2a")) return .{
        std.mem.readInt(u16, data[26..28], .little) & 0x3fff,
        std.mem.readInt(u16, data[28..30], .little) & 0x3fff,
    };
    return null;
}

/// Whether an address in this SVG may be a `data:` one, or hide that in a CSS escape. Words
/// between tags are only shown, unless a style sheet can be among them.
fn embedsData(text: []const u8) bool {
    const sheet = std.ascii.findIgnoreCase(text, "<style") != null or std.ascii.findIgnoreCase(text, ":style") != null;
    const scheme = "data:";
    var matched: usize = 0;
    var tag = false;
    var quote: u8 = 0;
    for (text) |c| {
        if (!tag) {
            tag = c == '<';
            if (!tag and !sheet) continue;
        } else if (quote != 0) {
            if (c == quote) quote = 0;
        } else if (c == '"' or c == '\'') {
            quote = c;
        } else if (c == '>') tag = false;
        if (c == '\\') return true;
        // As librsvg reads an address: in any case, without its tabs and line ends.
        if (c == '\t' or c == '\n' or c == '\r') continue;
        const lower = std.ascii.toLower(c);
        matched = if (lower == scheme[matched]) matched + 1 else @intFromBool(lower == scheme[0]);
        if (matched == scheme.len) return true;
    }
    return false;
}

fn svg(data: []const u8, cancel: *gio.Cancellable) ?*gdk.Texture {
    // No base URI: librsvg resolves nothing but data: addresses, which can hold another picture.
    // Allow local fragments (MathJax glyphs) but not embedded raster images or SVGZ.
    if (std.mem.startsWith(u8, data, "\x1f\x8b") or std.mem.findScalar(u8, data, 0) != null or !std.unicode.utf8ValidateSlice(data)) return null;
    // The host drops harmless extras first; see the SVG policy in markdown/assets.py. It sends no
    // declaration, comment or character reference, which could spell what is looked for here.
    for ([_][]const u8{ "<?", "<!", "&#", "<image", ":image", "feimage", "@import", "<script", "foreignobject" }) |tag| {
        if (std.ascii.findIgnoreCase(data, tag) != null) return null;
    }
    if (embedsData(data)) return null;
    const handle = rsvg.Handle.newFromData(data.ptr, data.len, null) orelse return null;
    defer handle.as(gobject.Object).unref();
    handle.setCancellableForRendering(cancel);
    var w: f64 = 0;
    var h: f64 = 0;
    if (handle.getIntrinsicSizeInPixels(&w, &h) == 0) {
        var has_viewbox: c_int = 0;
        var view: rsvg.Rectangle = undefined;
        handle.getIntrinsicDimensions(null, null, null, null, &has_viewbox, &view);
        if (has_viewbox == 0) return null;
        w = view.f_width;
        h = view.f_height;
    }
    if (!(w > 0 and h > 0 and w <= 100_000 and h <= 100_000)) return null;
    const scale = @min(2.0, 2048 / w, 1536 / h);
    const pw: c_int = @intFromFloat(@max(1, @round(w * scale)));
    const ph: c_int = @intFromFloat(@max(1, @round(h * scale)));
    const surface = cairo.Surface.imageCreate(.argb32, pw, ph);
    defer surface.destroy();
    if (surface.status() != .success) return null;
    const cr = cairo.Context.create(surface);
    defer cr.destroy();
    const viewport: rsvg.Rectangle = .{ .f_x = 0, .f_y = 0, .f_width = @floatFromInt(pw), .f_height = @floatFromInt(ph) };
    if (handle.renderDocument(cr, &viewport, null) == 0 or cr.status() != .success) return null;
    surface.flush();
    const stride: usize = @intCast(surface.imageGetStride());
    const bytes = glib.Bytes.new(surface.imageGetData() orelse return null, stride * @as(usize, @intCast(ph)));
    defer bytes.unref();
    return gdk.MemoryTexture.new(pw, ph, .b8g8r8a8_premultiplied, bytes, stride).as(gdk.Texture);
}

// The host returns the box before the texture arrives. Keep the width hint
// there; it affects only the preview, never loading/error labels or zoom.
const width_key = "renux-md-image-width";

pub fn limitWidth(widget_: *gtk.Widget, width: u16) void {
    widget_.as(gobject.Object).setData(width_key, @ptrFromInt(width));
}

fn display(box: *gtk.Box, kind: Kind, texture: *gdk.Texture, source: []const u8, generation: [64]u8) void {
    const root = box.as(gtk.Widget);
    const label = gobject.ext.cast(gtk.Label, root.getLastChild().?).?;
    const shown = picture(texture, label.getText());
    if (kind == .math) shown.addCssClass("md-math");
    root.getFirstChild().?.setVisible(0);
    label.as(gtk.Widget).setVisible(0);
    box.prepend(shown);
    const a = gpa.create(Asset) catch return;
    a.* = .{ .texture = texture, .kind = kind, .generation = generation, .source = gpa.dupe(u8, source) catch return gpa.destroy(a) };
    shown.as(gobject.Object).setDataFull(cache_key, a, &Asset.free);
}

/// A picture that keeps its shape in a scrolled column.
pub fn picture(texture: *gdk.Texture, alt: [*:0]const u8) *gtk.Widget {
    const pic = gtk.Picture.newForPaintable(texture.as(gdk.Paintable));
    pic.setAlternativeText(alt);
    pic.setContentFit(.contain);
    pic.setCanShrink(1);
    const box = gtk.Box.new(.horizontal, 0);
    box.append(pic.as(gtk.Widget));
    const w = box.as(gtk.Widget);
    w.setHalign(.center);
    w.setLayoutManager(gtk.CustomLayout.new(&mode, &measure, &allocate).as(gtk.LayoutManager));
    return w;
}

// A vertical viewport gives a shrinkable GtkPicture its minimum height (zero).
// Request the height that fits the column instead, even during a pane resize.
fn mode(_: *gtk.Widget) callconv(.c) gtk.SizeRequestMode {
    return .height_for_width;
}

fn naturalWidth(box: *gtk.Widget, w: c_int, h: c_int) c_int {
    // The host sets a 20 px em. Equations were rasterized at double density.
    const limit: c_int = @intCast(@intFromPtr((box.getParent() orelse return w).as(gobject.Object).getData(width_key)));
    const natural = if (box.hasCssClass("md-math") != 0) @divTrunc(w * @import("../shared/zoom.zig").percent(box), 200) else w;
    return @max(1, @min(@divTrunc(460 * w, h), natural, if (limit > 0) limit else w));
}

fn measure(box: *gtk.Widget, axis: gtk.Orientation, size: c_int, min: *c_int, nat: *c_int, mb: *c_int, nb: *c_int) callconv(.c) void {
    min.* = 0;
    nat.* = 0;
    mb.* = -1;
    nb.* = -1;
    const pic = gobject.ext.cast(gtk.Picture, box.getFirstChild() orelse return) orelse return;
    const image = pic.getPaintable() orelse return;
    const w = image.getIntrinsicWidth();
    const h = image.getIntrinsicHeight();
    const width = naturalWidth(box, w, h);
    if (axis == .horizontal) {
        nat.* = width;
    } else {
        const available = if (size < 0) width else @min(width, size);
        nat.* = std.math.clamp(@divTrunc(available * h, w), 1, 460);
        if (size >= 0) min.* = nat.*;
    }
}

fn allocate(box: *gtk.Widget, width: c_int, height: c_int, baseline: c_int) callconv(.c) void {
    const child = box.getFirstChild() orelse return;
    const image = gobject.ext.cast(gtk.Picture, child).?.getPaintable() orelse return;
    const w = @min(width, naturalWidth(box, image.getIntrinsicWidth(), image.getIntrinsicHeight()));
    child.sizeAllocate(&.{ .f_x = @divTrunc(width - w, 2), .f_y = 0, .f_width = w, .f_height = height }, baseline);
}

test "Markdown GTK integration: README icon uses bounded width without wrapper labels" {
    if (std.c.getenv("RENUX_MARKDOWN_TEST") == null) return error.SkipZigTest;
    adw.init();
    const window = gtk.Window.new();
    defer window.destroy();
    const Host = struct {
        fn show(_: ?*anyopaque, _: []const u8, _: []const u8, alt: []const u8) *gtk.Widget {
            const box = gtk.Box.new(.vertical, 0);
            const label = gtk.Label.new(null);
            const text = glib.strndup(@ptrCast(alt.ptr), alt.len).?;
            defer glib.free(text);
            label.setText(text);
            box.append(label.as(gtk.Widget));
            return box.as(gtk.Widget);
        }
    };
    const page = @import("renderer.zig").renderWith(
        \\<p align="center"><img src="data/icons/dev.renux.png" width="128" alt="Renux icon"></p>
        \\
        \\# Renux
    , .{ .media = Host.show });
    window.setChild(page);
    const root = page.getFirstChild().?;
    try std.testing.expectEqual(gtk.Align.center, root.getHalign());
    try std.testing.expect(root.getNextSibling().?.hasCssClass("md-heading") != 0);
    const cancel = gio.Cancellable.new();
    defer cancel.unref();
    const texture = svg("<svg xmlns='http://www.w3.org/2000/svg' width='256' height='128'/>", cancel).?;
    defer texture.as(gobject.Object).unref();
    display(gobject.ext.cast(gtk.Box, root).?, .image, texture, "data/icons/dev.renux.png", @splat('0'));
    const button = root.getFirstChild().?;
    const drawn = gobject.ext.cast(gtk.Picture, button.getFirstChild().?).?;
    try std.testing.expectEqualStrings("Renux icon", std.mem.span(drawn.getAlternativeText().?));
    for ([_]c_int{ 96, 390, 790 }) |width| {
        var height: c_int = undefined;
        page.measure(.vertical, width, &height, null, null, null);
        page.allocate(width, height, -1, null);
        const pic = drawn.as(gtk.Widget);
        try std.testing.expect(pic.getWidth() > 0 and pic.getWidth() <= width);
        if (width > 128) try std.testing.expectEqual(128, pic.getWidth());
        try std.testing.expectEqual(@divTrunc(pic.getWidth(), 2), pic.getHeight());
    }
}

test "Markdown live revisions reuse the equation texture and zoom it with the document" {
    if (std.c.getenv("RENUX_MARKDOWN_TEST") == null) return error.SkipZigTest;
    adw.init();
    const window = gtk.Window.new();
    defer window.destroy();
    const root = gtk.Box.new(.vertical, 0);
    const page = root.as(gtk.Widget);
    page.addCssClass("renux-document");
    window.setChild(page);
    const cancel = gio.Cancellable.new();
    defer cancel.unref();
    const texture = svg("<svg xmlns='http://www.w3.org/2000/svg' width='12' height='18'/>", cancel).?;
    defer texture.as(gobject.Object).unref();
    var cache: Cache = .{};
    var tv: TermView = undefined;
    tv.view = null; // No host: a cache miss can only show the fallback.
    const old = widget(&tv, &cache, "math", "x", "");
    const section = gtk.Expander.new("Closed");
    section.setChild(old);
    root.append(section.as(gtk.Widget));
    display(gobject.ext.cast(gtk.Box, old).?, .math, texture, "x", @splat('0'));
    cache.collect(page);
    try std.testing.expect(cache.find(.mermaid, "x") == null);
    try std.testing.expect(cache.find(.math, "y") == null);
    const replacement = widget(&tv, &cache, "math", "x", "");
    root.remove(section.as(gtk.Widget));
    root.append(replacement);
    const button = replacement.getFirstChild().?;
    const pic = gobject.ext.cast(gtk.Picture, button.getFirstChild().?) orelse return error.MissingImage;
    try std.testing.expect(pic.getPaintable().? == texture.as(gdk.Paintable));
    const zoom = @import("../shared/zoom.zig");
    const ctrl = @import("../../terminal/keys.zig").ctrl;
    for ([_]c_int{ 12, 24, 12 }) |expected| {
        if (expected == 24) {
            for (0..10) |_| try std.testing.expect(zoom.key(page, '+', ctrl));
        } else try std.testing.expect(zoom.key(page, '0', ctrl));
        var height: c_int = undefined;
        page.measure(.vertical, 500, &height, null, null, null);
        page.allocate(500, height, -1, null);
        try std.testing.expectEqual(expected, pic.as(gtk.Widget).getWidth());
    }
}

test "Markdown image references stay on the host and chunks have exact bounds" {
    try std.testing.expectEqualStrings("../images/a%20b.png", projectPath("../images/a%20b.png").?);
    try std.testing.expectEqualStrings("/docs/a.png", projectPath("/docs/a.png?raw=true#top").?);
    for ([_][]const u8{ "HTTPS://example.com/a.png?raw=true", " //example.com", "data:image/png;base64,AA==", "file:///tmp/abc", "?raw=true", "\\\\server", "x\x00.png" }) |src| {
        try std.testing.expect(projectPath(src) == null);
    }
    var expected: [64]u8 = undefined;
    try std.testing.expect(!pin(&expected, "a", 0));
    const invalid: [64]u8 = @splat('x');
    const first: [64]u8 = @splat('a');
    const other: [64]u8 = @splat('b');
    try std.testing.expect(!pin(&expected, &invalid, 0));
    try std.testing.expect(pin(&expected, &first, 0));
    try std.testing.expect(!pin(&expected, &other, chunk));
    try std.testing.expect(pin(&expected, &first, chunk));
    var bytes: [2]u8 = undefined;
    try std.testing.expect(unpack(&bytes, "AQI="));
    try std.testing.expectEqualSlices(u8, &.{ 1, 2 }, &bytes);
    try std.testing.expect(!unpack(&bytes, "AQ=="));
    try std.testing.expect(!unpack(&bytes, "AQID"));
    try std.testing.expect(!unpack(&bytes, "!!I="));
}

test "Markdown rejects huge images before allocation, including WebP and SVG" {
    try std.testing.expect(bounded(3840, 2160));
    try std.testing.expect(!bounded(0, 1));
    try std.testing.expect(!bounded(4096, 4096));
    const extended = "RIFF....WEBPVP8X\x0a\x00\x00\x00\x00\x00\x00\x00\xff\xff\xff\x00\x00\x00";
    const size = webpSize(extended).?;
    try std.testing.expectEqual(@as(u32, 1 << 24), size[0]);
    try std.testing.expect(raster(extended) == null);
    try std.testing.expect(webpSize(extended[0..29]) == null);
    const cancel = gio.Cancellable.new();
    defer cancel.unref();
    try std.testing.expect(svg("<svg width='99999999' height='20'/>", cancel) == null);
    try std.testing.expect(svg("<svg width='20' height='20'><image href='file:///x'/></svg>", cancel) == null);
    const texture = svg("<svg xmlns='http://www.w3.org/2000/svg' viewBox='0 0 50 20'><rect width='50' height='20'/></svg>", cancel) orelse return error.MissingImage;
    defer texture.as(gobject.Object).unref();
    try std.testing.expectEqual(@as(c_int, 100), texture.getWidth());
    try std.testing.expectEqual(@as(c_int, 40), texture.getHeight());
}

test "Markdown SVG pictures cannot bring another picture in a data: address" {
    const cancel = gio.Cancellable.new();
    defer cancel.unref();
    const open = "<svg xmlns='http://www.w3.org/2000/svg' width='4' height='4'>";
    const nested = "image/svg+xml;base64,PHN2ZyB4bWxucz0naHR0cDovL3d3dy53My5vcmcvMjAwMC9zdmcnLz4=#x";
    inline for (.{
        "<use href=\" data:" ++ nested ++ "\"/>",
        "<use href=\" data:;base64,PHN2Zy8+\"/>",
        "<use href=\"&#100;ata:" ++ nested ++ "\"/>",
        "<rect width='4' height='4' fill=\"url( DATA:" ++ nested ++ ")\"/>",
        "<rect width='4' height='4' fill=\"url(\\64 ata:" ++ nested ++ ")\"/>",
        "<style>rect{fill:url(\"da\tta:" ++ nested ++ "\")}</style>",
        "<style>rect{fill:url(da<![CDATA[ta:" ++ nested ++ ")]]>}</style>",
        "<s:style xmlns:s='http://www.w3.org/2000/svg'>rect{fill:url(\\64 ata:" ++ nested ++ ")}</s:style>",
    }) |body| try std.testing.expect(svg(open ++ body ++ "</svg>", cancel) == null);
    // Another encoding could spell any of it in bytes that say nothing here.
    try std.testing.expect(svg("<?xml version='1.0' encoding='ISO-2022-JP'?>" ++ open ++ "</svg>", cancel) == null);
    // The words of a label are only shown.
    const plain = svg(open ++ "<rect id='a' width='4' height='4'/><use href='#a'/><text>data: C:\\tmp</text></svg>", cancel) orelse return error.MissingImage;
    plain.as(gobject.Object).unref();
}
