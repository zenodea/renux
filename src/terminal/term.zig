//! A libghostty-vt terminal and the frame copied out of it for drawing. Main thread only.
const std = @import("std");
const c = @import("vtc");
const glib = @import("glib");

const gpa = std.heap.c_allocator;
const longest_hold_us = 1_000_000;
/// How much memory a terminal's images may take, as decoded pixels.
pub const image_storage_limit = 256 * 1024 * 1024;
// Placement generations are local to a render state, which reconnect replaces.
var next_revision: u64 = 0;

/// Copies `text` into `out`. A text that doesn't fit is cut between two characters and ends
/// in an ellipsis.
pub fn clip(out: []u8, text: []const u8) []const u8 {
    if (text.len <= out.len) {
        @memcpy(out[0..text.len], text);
        return out[0..text.len];
    }
    const dots = "…";
    if (out.len < dots.len) return out[0..0];
    var n = out.len - dots.len;
    while (n > 0 and text[n] & 0xc0 == 0x80) n -= 1;
    @memcpy(out[0..n], text[0..n]);
    @memcpy(out[n..][0..dots.len], dots);
    return out[0 .. n + dots.len];
}

/// How an underline is drawn, matching SGR 4:n and GhosttySgrUnderline. Non-exhaustive,
/// so a style a newer libghostty knows about decodes instead of tripping an assert; the
/// renderer draws anything it doesn't know as a straight line.
pub const Underline = enum(u3) {
    none = 0,
    single = 1,
    double = 2,
    curly = 3,
    dotted = 4,
    dashed = 5,
    _,
};

pub const Flags = packed struct(u16) {
    bold: bool = false,
    italic: bool = false,
    faint: bool = false,
    blink: bool = false,
    inverse: bool = false,
    invisible: bool = false,
    strike: bool = false,
    overline: bool = false,
    selected: bool = false,
    wide: bool = false,
    spacer: bool = false,
    link: bool = false,
    underline: Underline = .none,
    _: u1 = 0,
};

pub const Cell = struct {
    /// The codepoint, or 0 for an empty cell. Longer graphemes start at `extra` in the frame's extras.
    cp: u32 = 0,
    extra: u32 = 0,
    extra_len: u16 = 0,
    flags: Flags = .{},
    /// 0xRRGGBB with the top byte set, or 0 for the terminal's default.
    fg: u32 = 0,
    bg: u32 = 0,
    /// The underline's own color (SGR 58), or 0 to underline in `fg`.
    ul: u32 = 0,
};

/// The character a program fills cells with to say "an image goes here" (Kitty's Unicode
/// placeholders, as image.nvim and yazi use inside tmux and the like). The image itself comes
/// with the others in `images`; the character and the marks on it, which say which part of
/// the image the cell shows, are never drawn as text.
pub const image_placeholder: u32 = 0x10EEEE;

/// A Kitty graphics image on screen: which image, where, how big, and which part of it.
pub const Image = struct {
    id: u32 = 0,
    generation: u64 = 0,
    above_text: bool = false,
    virtual: bool = false,
    z: i32 = 0,
    col: i32 = 0,
    row: i32 = 0,
    off_x: u32 = 0,
    off_y: u32 = 0,
    width: u32 = 0,
    height: u32 = 0,
    sx: u32 = 0,
    sy: u32 = 0,
    sw: u32 = 0,
    sh: u32 = 0,
};

pub const Frame = struct {
    cols: u16 = 0,
    rows: u16 = 0,
    bg: u32 = 0,
    fg: u32 = 0,
    cursor_color: u32 = 0,
    cursor_visible: bool = false,
    cursor_x: u16 = 0,
    cursor_y: u16 = 0,
    cursor_style: c_int = 0,
    scroll_total: u64 = 0,
    scroll_offset: u64 = 0,
    scroll_len: u64 = 0,
    mouse: bool = false,
    alt_screen: bool = false,
    bracketed_paste: bool = false,
    cells: std.ArrayList(Cell) = .empty,
    extras: std.ArrayList(u32) = .empty,
    /// For each row, whether its line carries on into the next row (it was too long to fit).
    wraps: std.ArrayList(bool) = .empty,

    /// How many rows above the live screen the view is scrolled.
    pub fn rowsUp(f: *const Frame) u64 {
        return f.scroll_total -| f.scroll_len -| f.scroll_offset;
    }

    pub fn cell(f: *const Frame, x: usize, y: usize) Cell {
        return f.cells.items[y * f.cols + x];
    }

    pub fn grapheme(f: *const Frame, cl: Cell) []const u32 {
        return f.extras.items[cl.extra .. cl.extra + cl.extra_len];
    }
};

/// A search match on screen; `end` is inclusive.
pub const Match = struct { x0: u16, y0: u32, x1: u16, y1: u32, selected: bool };

pub const Term = struct {
    term: c.GhosttyTerminal,
    search: c.GhosttySearch = null,
    /// Copy mode's own search, whose matches aren't highlighted.
    copy_search: c.GhosttySearch = null,
    /// The matches on screen, as of the last `matches`.
    found: std.ArrayList(Match) = .empty,
    /// Goes up whenever the contents may have changed.
    changes: u64 = 0,
    rs: c.GhosttyRenderState = null,
    rows: c.GhosttyRenderStateRowIterator = null,
    cells: c.GhosttyRenderStateRowCells = null,
    frame: Frame = .{},
    honor_hold: bool = false,
    held: bool = false,
    hold_started_us: i64 = 0,
    image_iter: c.GhosttyRenderStateImageIterator = null,
    /// Kitty graphics images on screen, as of the last render.
    images: std.ArrayList(Image) = .empty,
    images_dirty: bool = true,
    image_cell: [2]f64 = .{ 1, 1 },
    placements_generation: u64 = 0,
    image_revision: u64 = 0,

    pub fn create(cols: u16, rows: u16) ?*Term {
        var t: c.GhosttyTerminal = null;
        if (c.ghostty_terminal_new(null, &t, cols, rows) != c.GHOSTTY_SUCCESS) return null;
        return wrap(t);
    }

    /// Builds a terminal from a Ghostty snapshot, or null if it doesn't decode.
    pub fn fromSnapshot(bytes: []const u8) ?*Term {
        var d: c.GhosttySnapshotDecoder = null;
        var t: c.GhosttyTerminal = null;
        var r = c.ghostty_snapshot_decoder_new_buf(null, &d, bytes.ptr, bytes.len);
        if (r == c.GHOSTTY_SUCCESS) {
            const compress = true;
            _ = c.ghostty_snapshot_decoder_set(d, c.GHOSTTY_SNAPSHOT_DECODER_OPT_COMPRESS_HISTORY, &compress);
            r = c.ghostty_snapshot_decoder_decode(d, &t);
        }
        if (d != null) c.ghostty_snapshot_decoder_free(d);
        if (r != c.GHOSTTY_SUCCESS or t == null) return null;
        return wrap(t);
    }

    fn wrap(t: c.GhosttyTerminal) ?*Term {
        const self = gpa.create(Term) catch {
            c.ghostty_terminal_free(t);
            return null;
        };
        self.* = .{ .term = t };
        // Without any of these the pane would stay blank for good.
        if (c.ghostty_render_state_new(null, &self.rs) != c.GHOSTTY_SUCCESS or
            c.ghostty_render_state_row_iterator_new(null, &self.rows) != c.GHOSTTY_SUCCESS or
            c.ghostty_render_state_row_cells_new(null, &self.cells) != c.GHOSTTY_SUCCESS or
            c.ghostty_render_state_image_iterator_new(null, &self.image_iter) != c.GHOSTTY_SUCCESS)
        {
            self.destroy();
            return null;
        }
        // Kitty graphics stay off until there's room to keep the images.
        var limit: u64 = image_storage_limit;
        _ = c.ghostty_terminal_set(t, c.GHOSTTY_TERMINAL_OPT_KITTY_IMAGE_STORAGE_LIMIT, &limit);
        _ = c.ghostty_terminal_set(t, c.GHOSTTY_TERMINAL_OPT_USERDATA, self);
        _ = c.ghostty_terminal_set(t, c.GHOSTTY_TERMINAL_OPT_RENDER_HOLD, @ptrCast(&renderHold));
        return self;
    }

    fn renderHold(_: c.GhosttyTerminal, userdata: ?*anyopaque, held: bool) callconv(.c) void {
        const self: *Term = @ptrCast(@alignCast(userdata orelse return));
        if (held) {
            _ = c.ghostty_render_state_update(self.rs, self.term);
            self.hold_started_us = glib.getMonotonicTime();
        }
        self.held = held;
    }

    fn holding(self: *Term) bool {
        if (!self.held or !self.honor_hold) return false;
        if (glib.getMonotonicTime() - self.hold_started_us < longest_hold_us) return true;
        var mode: c.GhosttyTerminalModeConfig = std.mem.zeroes(c.GhosttyTerminalModeConfig);
        mode.mode = c.GHOSTTY_MODE_SYNC_OUTPUT;
        mode.value = false;
        _ = c.ghostty_terminal_set(self.term, c.GHOSTTY_TERMINAL_OPT_MODE, &mode);
        self.held = false;
        return false;
    }

    /// Installs the decoder for PNG images that programs send, once for every terminal.
    pub fn setPngDecoder(f: c.GhosttySysDecodePngFn) void {
        _ = c.ghostty_sys_set(c.GHOSTTY_SYS_OPT_DECODE_PNG, @ptrCast(@constCast(f)));
    }

    pub const ghosttyAlloc = c.ghostty_alloc;
    pub const SysImage = c.GhosttySysImage;
    pub const Allocator = c.GhosttyAllocator;

    /// An image's pixels, borrowed until the terminal next changes.
    pub const Pixels = struct { width: u32, height: u32, format: c_int, data: []const u8 };

    pub fn imagePixels(self: *Term, id: u32) ?Pixels {
        var graphics: c.GhosttyKittyGraphics = null;
        if (c.ghostty_terminal_get(self.term, c.GHOSTTY_TERMINAL_DATA_KITTY_GRAPHICS, @ptrCast(&graphics)) != c.GHOSTTY_SUCCESS or graphics == null) return null;
        const img = c.ghostty_kitty_graphics_image(graphics, id);
        if (img == null) return null;
        var w: u32 = 0;
        var h: u32 = 0;
        var format: c.GhosttyKittyImageFormat = 0;
        var ptr: [*c]const u8 = null;
        var len: usize = 0;
        if (c.ghostty_kitty_graphics_image_get(img, c.GHOSTTY_KITTY_IMAGE_DATA_WIDTH, &w) != c.GHOSTTY_SUCCESS) return null;
        _ = c.ghostty_kitty_graphics_image_get(img, c.GHOSTTY_KITTY_IMAGE_DATA_HEIGHT, &h);
        _ = c.ghostty_kitty_graphics_image_get(img, c.GHOSTTY_KITTY_IMAGE_DATA_FORMAT, &format);
        _ = c.ghostty_kitty_graphics_image_get(img, c.GHOSTTY_KITTY_IMAGE_DATA_DATA_PTR, @ptrCast(&ptr));
        _ = c.ghostty_kitty_graphics_image_get(img, c.GHOSTTY_KITTY_IMAGE_DATA_DATA_LEN, &len);
        if (ptr == null or w == 0 or h == 0) return null;
        return .{ .width = w, .height = h, .format = @intCast(format), .data = ptr[0..len] };
    }

    pub fn hasGraphics(self: *Term) bool {
        if (self.images.items.len != 0) return true;
        var graphics: c.GhosttyKittyGraphics = null;
        var generation: u64 = 0;
        if (c.ghostty_terminal_get(self.term, c.GHOSTTY_TERMINAL_DATA_KITTY_GRAPHICS, @ptrCast(&graphics)) == c.GHOSTTY_SUCCESS and graphics != null)
            _ = c.ghostty_kitty_graphics_get(graphics, c.GHOSTTY_KITTY_GRAPHICS_DATA_GENERATION, &generation);
        return generation != 0;
    }

    // The graphical editor needs Kitty placements, not a second copy of all text.
    pub fn refreshImages(self: *Term) void {
        if (!self.images_dirty or !self.hasGraphics()) return;
        // While a program holds its output (mode 2026) the render state keeps the last whole
        // frame, saved by `renderHold`. Read that one, and look again once the hold ends.
        const held = self.held and glib.getMonotonicTime() - self.hold_started_us < longest_hold_us;
        if (!held and c.ghostty_render_state_update(self.rs, self.term) != c.GHOSTTY_SUCCESS) return;
        self.images_dirty = held;
        var generation: u64 = 0;
        if (c.ghostty_render_state_get(self.rs, c.GHOSTTY_RENDER_STATE_DATA_IMAGE_PLACEMENTS_GENERATION, &generation) == c.GHOSTTY_SUCCESS and generation != 0 and self.placements_generation == generation) return;
        self.placements_generation = generation;
        next_revision +%= 1;
        self.image_revision = next_revision;
        self.readImages();
        if (self.images.items.len != 0) {
            // Use the server's actual cell size, including during a resize or remote zoom.
            var cols: u16 = 0;
            var rows: u16 = 0;
            var width: u32 = 0;
            var height: u32 = 0;
            _ = c.ghostty_terminal_get(self.term, c.GHOSTTY_TERMINAL_DATA_COLS, &cols);
            _ = c.ghostty_terminal_get(self.term, c.GHOSTTY_TERMINAL_DATA_ROWS, &rows);
            _ = c.ghostty_terminal_get(self.term, c.GHOSTTY_TERMINAL_DATA_WIDTH_PX, &width);
            _ = c.ghostty_terminal_get(self.term, c.GHOSTTY_TERMINAL_DATA_HEIGHT_PX, &height);
            self.image_cell = .{ @floatFromInt(@max(1, width / @max(1, cols))), @floatFromInt(@max(1, height / @max(1, rows))) };
        }
    }

    fn readImages(self: *Term) void {
        self.images.clearRetainingCapacity();
        if (self.image_iter == null) return;
        if (c.ghostty_render_state_get(self.rs, c.GHOSTTY_RENDER_STATE_DATA_IMAGE_ITERATOR, @ptrCast(&self.image_iter)) != c.GHOSTTY_SUCCESS) return;
        while (c.ghostty_render_state_image_iterator_next(self.image_iter)) {
            var im: Image = .{};
            var protocol: c.GhosttyImageProtocol = 0;
            var layer: c.GhosttyRenderStateImageLayer = 0;
            const keys = [_]c.GhosttyRenderStateImageData{
                c.GHOSTTY_RENDER_STATE_IMAGE_DATA_PROTOCOL,         c.GHOSTTY_RENDER_STATE_IMAGE_DATA_IMAGE_ID,
                c.GHOSTTY_RENDER_STATE_IMAGE_DATA_IMAGE_GENERATION, c.GHOSTTY_RENDER_STATE_IMAGE_DATA_LAYER,
                c.GHOSTTY_RENDER_STATE_IMAGE_DATA_Z,                c.GHOSTTY_RENDER_STATE_IMAGE_DATA_VIEWPORT_COL,
                c.GHOSTTY_RENDER_STATE_IMAGE_DATA_VIEWPORT_ROW,     c.GHOSTTY_RENDER_STATE_IMAGE_DATA_CELL_OFFSET_X,
                c.GHOSTTY_RENDER_STATE_IMAGE_DATA_CELL_OFFSET_Y,    c.GHOSTTY_RENDER_STATE_IMAGE_DATA_PIXEL_WIDTH,
                c.GHOSTTY_RENDER_STATE_IMAGE_DATA_PIXEL_HEIGHT,     c.GHOSTTY_RENDER_STATE_IMAGE_DATA_SOURCE_X,
                c.GHOSTTY_RENDER_STATE_IMAGE_DATA_SOURCE_Y,         c.GHOSTTY_RENDER_STATE_IMAGE_DATA_SOURCE_WIDTH,
                c.GHOSTTY_RENDER_STATE_IMAGE_DATA_SOURCE_HEIGHT,
            };
            var values = [_]?*anyopaque{
                &protocol, &im.id,    &im.generation, &layer, &im.z,  &im.col, &im.row, &im.off_x,
                &im.off_y, &im.width, &im.height,     &im.sx, &im.sy, &im.sw,  &im.sh,
            };
            _ = c.ghostty_render_state_image_get_multi(self.image_iter, keys.len, &keys, @ptrCast(&values), null);
            if (protocol != c.GHOSTTY_IMAGE_PROTOCOL_KITTY) continue;
            var kind: c.GhosttyRenderStateKittyPlacementKind = 0;
            im.virtual = c.ghostty_render_state_image_get(self.image_iter, c.GHOSTTY_RENDER_STATE_IMAGE_DATA_KITTY_KIND, &kind) == c.GHOSTTY_SUCCESS and kind == c.GHOSTTY_RENDER_STATE_KITTY_PLACEMENT_KIND_VIRTUAL;
            im.above_text = layer == c.GHOSTTY_RENDER_STATE_IMAGE_LAYER_ABOVE_TEXT;
            self.images.append(gpa, im) catch return;
        }
    }

    pub fn destroy(self: *Term) void {
        if (self.search != null) c.ghostty_search_free(self.search);
        if (self.copy_search != null) c.ghostty_search_free(self.copy_search);
        self.found.deinit(gpa);
        if (self.image_iter != null) c.ghostty_render_state_image_iterator_free(self.image_iter);
        self.images.deinit(gpa);
        c.ghostty_render_state_row_cells_free(self.cells);
        c.ghostty_render_state_row_iterator_free(self.rows);
        c.ghostty_render_state_free(self.rs);
        c.ghostty_terminal_free(self.term);
        self.frame.cells.deinit(gpa);
        self.frame.extras.deinit(gpa);
        self.frame.wraps.deinit(gpa);
        gpa.destroy(self);
    }

    pub fn write(self: *Term, data: []const u8) void {
        if (data.len == 0) return;
        self.images_dirty = true;
        self.changes +%= 1;
        c.ghostty_terminal_vt_write(self.term, data.ptr, data.len);
    }

    pub fn resize(self: *Term, cols: u16, rows: u16, cell_w: u32, cell_h: u32) void {
        self.images_dirty = true;
        self.changes +%= 1;
        _ = c.ghostty_terminal_resize(self.term, cols, rows, cell_w, cell_h);
    }

    pub fn scroll(self: *Term, delta: isize) void {
        var b: c.GhosttyTerminalScrollViewport = std.mem.zeroes(c.GhosttyTerminalScrollViewport);
        b.tag = c.GHOSTTY_SCROLL_VIEWPORT_DELTA;
        b.value.delta = delta;
        c.ghostty_terminal_scroll_viewport(self.term, b);
    }

    pub fn scrollToBottom(self: *Term) void {
        var b: c.GhosttyTerminalScrollViewport = std.mem.zeroes(c.GhosttyTerminalScrollViewport);
        b.tag = c.GHOSTTY_SCROLL_VIEWPORT_BOTTOM;
        c.ghostty_terminal_scroll_viewport(self.term, b);
    }

    /// Colors are 0xRRGGBB; 0 goes back to the built-in value. A null palette resets it too.
    pub fn setColors(self: *Term, fg: u32, bg: u32, cursor: u32, palette: ?*const [256]u32) void {
        const f = rgbOf(fg);
        const b = rgbOf(bg);
        const k = rgbOf(cursor);
        _ = c.ghostty_terminal_set(self.term, c.GHOSTTY_TERMINAL_OPT_COLOR_FOREGROUND, if (fg == 0) null else &f);
        _ = c.ghostty_terminal_set(self.term, c.GHOSTTY_TERMINAL_OPT_COLOR_BACKGROUND, if (bg == 0) null else &b);
        _ = c.ghostty_terminal_set(self.term, c.GHOSTTY_TERMINAL_OPT_COLOR_CURSOR, if (cursor == 0) null else &k);
        if (palette) |p| {
            var pal: [256]c.GhosttyColorRgb = undefined;
            for (p, 0..) |v, i| pal[i] = rgbOf(v);
            _ = c.ghostty_terminal_set(self.term, c.GHOSTTY_TERMINAL_OPT_COLOR_PALETTE, &pal);
        } else {
            _ = c.ghostty_terminal_set(self.term, c.GHOSTTY_TERMINAL_OPT_COLOR_PALETTE, null);
        }
    }

    /// The title the program set with OSC 0 or 2, copied into `buf`.
    pub fn title(self: *Term, buf: []u8) ?[]const u8 {
        var str: c.GhosttyString = std.mem.zeroes(c.GhosttyString);
        if (c.ghostty_terminal_get(self.term, c.GHOSTTY_TERMINAL_DATA_TITLE, &str) != c.GHOSTTY_SUCCESS or str.len == 0) return null;
        return clip(buf, str.ptr[0..str.len]);
    }

    /// Copy mode reads a private snapshot, so incoming output and history eviction cannot move
    /// its cursor or selection. The live terminal and its program keep running.
    pub fn freeze(self: *Term) ?*Term {
        var bytes: [*c]u8 = null;
        var len: usize = 0;
        if (c.ghostty_snapshot_encode_alloc(self.term, null, &bytes, &len) != c.GHOSTTY_SUCCESS or bytes == null) return null;
        defer c.ghostty_free(null, bytes, len);
        const frozen = Term.fromSnapshot(bytes[0..len]) orelse return null;
        _ = frozen.render(true);
        return frozen;
    }

    pub fn copyGrid(self: *Term) @import("copymode.zig").Grid {
        return .{ .ctx = self, .cols = self.frame.cols, .rows = @intCast(self.frame.scroll_total), .read = copyCell, .wrapped = copyWrapped, .find = copyFind };
    }

    /// Copy mode's search, done by libghostty as the find bar's is: reading a long history a
    /// cell at a time takes seconds. Its matches come newest first.
    fn copyFind(ctx: *anyopaque, query: []const u32, from: @import("copymode.zig").Point, backward: bool, n: usize) ?@import("copymode.zig").Point {
        const self: *Term = @ptrCast(@alignCast(ctx));
        var needle: std.ArrayList(u8) = .empty;
        defer needle.deinit(gpa);
        for (query) |cp| {
            var utf: [4]u8 = undefined;
            const len = std.unicode.utf8Encode(std.math.cast(u21, cp) orelse return null, &utf) catch return null;
            needle.appendSlice(gpa, utf[0..len]) catch return null;
        }
        if (self.copy_search == null and c.ghostty_search_new(null, &self.copy_search, self.term) != c.GHOSTTY_SUCCESS) return null;
        var text: c.GhosttyString = .{ .ptr = needle.items.ptr, .len = needle.items.len };
        if (c.ghostty_search_set(self.copy_search, c.GHOSTTY_SEARCH_OPT_NEEDLE, &text) != c.GHOSTTY_SUCCESS) return null;
        if (c.ghostty_search_run(self.copy_search) != c.GHOSTTY_SUCCESS) return null;
        var total: usize = 0;
        _ = c.ghostty_search_get(self.copy_search, c.GHOSTTY_SEARCH_DATA_TOTAL_MATCHES, &total);
        if (total == 0) return null;
        const list = gpa.alloc(c.GhosttySelection, total) catch return null;
        defer gpa.free(list);
        var buffer: c.GhosttySelectionBuffer = .{ .ptr = list.ptr, .cap = list.len, .len = 0 };
        if (c.ghostty_search_get(self.copy_search, c.GHOSTTY_SEARCH_DATA_MATCHES, &buffer) != c.GHOSTTY_SUCCESS) return null;
        // How many matches start after `from`, and whether one starts right there.
        var after: usize = 0;
        var end = total;
        while (after < end) {
            const mid = after + (end - after) / 2;
            const p = self.screenPoint(&list[mid].start) orelse return null;
            if (p.y > from.y or (p.y == from.y and p.x > from.x)) after = mid + 1 else end = mid;
        }
        const here = after < total and std.meta.eql(self.screenPoint(&list[after].start), from);
        const index = if (backward) (after + @intFromBool(here) + (n - 1)) % total else (after + total - n % total) % total;
        return self.screenPoint(&list[index].start);
    }

    fn screenPoint(self: *Term, ref: *const c.GhosttyGridRef) ?@import("copymode.zig").Point {
        var at: c.GhosttyPointCoordinate = undefined;
        if (c.ghostty_terminal_point_from_grid_ref(self.term, ref, c.GHOSTTY_POINT_TAG_SCREEN, &at) != c.GHOSTTY_SUCCESS) return null;
        return .{ .x = at.x, .y = at.y };
    }

    fn screenRef(self: *Term, p: @import("copymode.zig").Point, ref: *c.GhosttyGridRef) bool {
        var point = std.mem.zeroes(c.GhosttyPoint);
        point.tag = c.GHOSTTY_POINT_TAG_SCREEN;
        point.value.coordinate = .{ .x = @intCast(p.x), .y = @intCast(p.y) };
        ref.* = std.mem.zeroes(c.GhosttyGridRef);
        return c.ghostty_terminal_grid_ref(self.term, point, ref) == c.GHOSTTY_SUCCESS;
    }

    fn copyCell(ctx: *anyopaque, p: @import("copymode.zig").Point) @import("copymode.zig").Cell {
        const self: *Term = @ptrCast(@alignCast(ctx));
        var ref: c.GhosttyGridRef = undefined;
        var raw: c.GhosttyCell = 0;
        if (!self.screenRef(p, &ref) or c.ghostty_grid_ref_cell(&ref, &raw) != c.GHOSTTY_SUCCESS) return .{};
        var cp: u32 = 0;
        var wide: c.GhosttyCellWide = c.GHOSTTY_CELL_WIDE_NARROW;
        _ = c.ghostty_cell_get(raw, c.GHOSTTY_CELL_DATA_CODEPOINT, &cp);
        _ = c.ghostty_cell_get(raw, c.GHOSTTY_CELL_DATA_WIDE, &wide);
        return .{ .cp = cp, .spacer = wide != c.GHOSTTY_CELL_WIDE_NARROW and wide != c.GHOSTTY_CELL_WIDE_WIDE };
    }

    fn copyWrapped(ctx: *anyopaque, y: usize) bool {
        const self: *Term = @ptrCast(@alignCast(ctx));
        var ref: c.GhosttyGridRef = undefined;
        var row: c.GhosttyRow = 0;
        var wrapped = false;
        if (self.screenRef(.{ .y = y }, &ref) and c.ghostty_grid_ref_row(&ref, &row) == c.GHOSTTY_SUCCESS) _ = c.ghostty_row_get(row, c.GHOSTTY_ROW_DATA_WRAP, &wrapped);
        return wrapped;
    }

    /// The last `want` lines with text on them of the live screen, which is `cols` by `rows`,
    /// oldest first: what a glance at the pane would read. Nothing that is drawn is touched.
    /// The caller frees each line and the list with `al`.
    pub fn tailLines(self: *Term, al: std.mem.Allocator, want: usize, cols: u16, rows: u16) [][]u8 {
        var found: std.ArrayList([]u8) = .empty;
        var y: usize = rows;
        while (y > 0 and found.items.len < want) {
            y -= 1;
            var line: std.ArrayList(u8) = .empty;
            defer line.deinit(al);
            for (0..cols) |x| {
                var point = std.mem.zeroes(c.GhosttyPoint);
                point.tag = c.GHOSTTY_POINT_TAG_ACTIVE;
                point.value.coordinate = .{ .x = @intCast(x), .y = @intCast(y) };
                var ref = std.mem.zeroes(c.GhosttyGridRef);
                var raw: c.GhosttyCell = 0;
                if (c.ghostty_terminal_grid_ref(self.term, point, &ref) != c.GHOSTTY_SUCCESS or c.ghostty_grid_ref_cell(&ref, &raw) != c.GHOSTTY_SUCCESS) break;
                var cp: u32 = 0;
                var wide: c.GhosttyCellWide = c.GHOSTTY_CELL_WIDE_NARROW;
                _ = c.ghostty_cell_get(raw, c.GHOSTTY_CELL_DATA_CODEPOINT, &cp);
                _ = c.ghostty_cell_get(raw, c.GHOSTTY_CELL_DATA_WIDE, &wide);
                // The second half of a wide character has nothing of its own.
                if (wide != c.GHOSTTY_CELL_WIDE_NARROW and wide != c.GHOSTTY_CELL_WIDE_WIDE) continue;
                var utf: [4]u8 = undefined;
                const n = std.unicode.utf8Encode(std.math.cast(u21, if (cp == 0) ' ' else cp) orelse continue, &utf) catch continue;
                line.appendSlice(al, utf[0..n]) catch break;
            }
            const text = std.mem.trimEnd(u8, line.items, " ");
            if (text.len == 0) continue;
            const kept = al.dupe(u8, text) catch break;
            found.append(al, kept) catch {
                al.free(kept);
                break;
            };
        }
        std.mem.reverse([]u8, found.items);
        return found.toOwnedSlice(al) catch {
            for (found.items) |line| al.free(line);
            found.deinit(al);
            return &.{};
        };
    }

    pub fn selectGrid(self: *Term, range: @import("copymode.zig").Selection) void {
        var sel = std.mem.zeroes(c.GhosttySelection);
        if (!self.screenRef(range.start, &sel.start) or !self.screenRef(range.end, &sel.end)) return;
        sel.rectangle = range.rectangle;
        _ = c.ghostty_terminal_set(self.term, c.GHOSTTY_TERMINAL_OPT_SELECTION, &sel);
    }

    pub fn scrollToRow(self: *Term, top: usize) void {
        self.scrollToBottom();
        self.scroll(-@as(isize, @intCast((self.frame.scroll_total -| self.frame.scroll_len) -| top)));
    }

    // Selection, by viewport cell.

    fn viewportRef(self: *Term, x: u16, y: u32, ref: *c.GhosttyGridRef) bool {
        var p: c.GhosttyPoint = std.mem.zeroes(c.GhosttyPoint);
        p.tag = c.GHOSTTY_POINT_TAG_VIEWPORT;
        p.value.coordinate.x = x;
        p.value.coordinate.y = y;
        ref.* = std.mem.zeroes(c.GhosttyGridRef);
        return c.ghostty_terminal_grid_ref(self.term, p, ref) == c.GHOSTTY_SUCCESS;
    }

    pub fn selectRange(self: *Term, x1: u16, y1: u32, x2: u16, y2: u32) void {
        var sel: c.GhosttySelection = std.mem.zeroes(c.GhosttySelection);
        if (!self.viewportRef(x1, y1, &sel.start) or !self.viewportRef(x2, y2, &sel.end)) return;
        _ = c.ghostty_terminal_set(self.term, c.GHOSTTY_TERMINAL_OPT_SELECTION, &sel);
    }

    /// As `selectRange`, but the rectangle with these two cells at opposite corners.
    pub fn selectBlock(self: *Term, x1: u16, y1: u32, x2: u16, y2: u32) void {
        var sel: c.GhosttySelection = std.mem.zeroes(c.GhosttySelection);
        if (!self.viewportRef(x1, y1, &sel.start) or !self.viewportRef(x2, y2, &sel.end)) return;
        sel.rectangle = true;
        _ = c.ghostty_terminal_set(self.term, c.GHOSTTY_TERMINAL_OPT_SELECTION, &sel);
    }

    /// Selects the whole line at a row of the view, over every row it wraps onto, as copy
    /// mode's line selection does.
    pub fn selectLine(self: *Term, y: u16) void {
        const g = self.copyGrid();
        if (y >= self.frame.rows or g.rows == 0 or g.cols == 0) return;
        var line = @import("copymode.zig").Mode.init(g, .{ .y = @as(usize, @intCast(self.frame.scroll_offset)) + y }, 0, self.frame.rows);
        line.select(.line);
        if (line.selection(g)) |range| self.selectGrid(range);
    }

    /// Selects everything: the scrollback and the screen.
    pub fn selectAll(self: *Term) void {
        var sel: c.GhosttySelection = std.mem.zeroes(c.GhosttySelection);
        var first: c.GhosttyPoint = std.mem.zeroes(c.GhosttyPoint);
        first.tag = c.GHOSTTY_POINT_TAG_SCREEN;
        var last: c.GhosttyPoint = std.mem.zeroes(c.GhosttyPoint);
        last.tag = c.GHOSTTY_POINT_TAG_ACTIVE;
        last.value.coordinate.x = self.frame.cols -| 1;
        last.value.coordinate.y = self.frame.rows -| 1;
        if (c.ghostty_terminal_grid_ref(self.term, first, &sel.start) != c.GHOSTTY_SUCCESS) return;
        if (c.ghostty_terminal_grid_ref(self.term, last, &sel.end) != c.GHOSTTY_SUCCESS) return;
        _ = c.ghostty_terminal_set(self.term, c.GHOSTTY_TERMINAL_OPT_SELECTION, &sel);
    }

    pub fn selectWord(self: *Term, x: u16, y: u32) void {
        var o: c.GhosttyTerminalSelectWordOptions = std.mem.zeroes(c.GhosttyTerminalSelectWordOptions);
        o.size = @sizeOf(c.GhosttyTerminalSelectWordOptions);
        if (!self.viewportRef(x, y, &o.ref)) return;
        var sel: c.GhosttySelection = std.mem.zeroes(c.GhosttySelection);
        if (c.ghostty_terminal_select_word(self.term, &o, &sel) != c.GHOSTTY_SUCCESS) return;
        _ = c.ghostty_terminal_set(self.term, c.GHOSTTY_TERMINAL_OPT_SELECTION, &sel);
    }

    /// Moves the end of the selection, keeping its start where it is even if that scrolled away.
    pub fn extendSelection(self: *Term, x: u16, y: u32) bool {
        var sel: c.GhosttySelection = std.mem.zeroes(c.GhosttySelection);
        if (c.ghostty_terminal_get(self.term, c.GHOSTTY_TERMINAL_DATA_SELECTION, &sel) != c.GHOSTTY_SUCCESS) return false;
        if (!self.viewportRef(x, y, &sel.end)) return false;
        return c.ghostty_terminal_set(self.term, c.GHOSTTY_TERMINAL_OPT_SELECTION, &sel) == c.GHOSTTY_SUCCESS;
    }

    /// Jumps the view by `delta` shell prompts. It needs the shell to mark them (OSC 133).
    pub fn scrollPrompt(self: *Term, delta: isize) void {
        var b: c.GhosttyTerminalScrollViewport = std.mem.zeroes(c.GhosttyTerminalScrollViewport);
        b.tag = c.GHOSTTY_SCROLL_VIEWPORT_DELTA_PROMPT;
        b.value.delta_prompt = delta;
        c.ghostty_terminal_scroll_viewport(self.term, b);
    }

    /// Selects the command output at a cell. False if the shell hasn't marked output there.
    pub fn selectOutputAt(self: *Term, x: u16, y: u32) bool {
        var ref: c.GhosttyGridRef = undefined;
        if (!self.viewportRef(x, y, &ref)) return false;
        var sel: c.GhosttySelection = std.mem.zeroes(c.GhosttySelection);
        if (c.ghostty_terminal_select_output(self.term, ref, &sel) != c.GHOSTTY_SUCCESS) return false;
        return c.ghostty_terminal_set(self.term, c.GHOSTTY_TERMINAL_OPT_SELECTION, &sel) == c.GHOSTTY_SUCCESS;
    }

    pub fn clearSelection(self: *Term) void {
        _ = c.ghostty_terminal_set(self.term, c.GHOSTTY_TERMINAL_OPT_SELECTION, null);
    }

    /// The selected text, unwrapped and trimmed, or null when nothing is selected. Caller frees.
    pub fn selectionText(self: *Term) ?[:0]u8 {
        var sel: c.GhosttySelection = std.mem.zeroes(c.GhosttySelection);
        if (c.ghostty_terminal_get(self.term, c.GHOSTTY_TERMINAL_DATA_SELECTION, &sel) != c.GHOSTTY_SUCCESS) return null;
        var o: c.GhosttyTerminalSelectionFormatOptions = std.mem.zeroes(c.GhosttyTerminalSelectionFormatOptions);
        o.size = @sizeOf(c.GhosttyTerminalSelectionFormatOptions);
        o.emit = c.GHOSTTY_FORMATTER_FORMAT_PLAIN;
        o.unwrap = true;
        o.trim = true;
        o.selection = &sel;
        var out: [*c]u8 = null;
        var len: usize = 0;
        if (c.ghostty_terminal_selection_format_alloc(self.term, null, &o, &out, &len) != c.GHOSTTY_SUCCESS or out == null) return null;
        defer c.ghostty_free(null, out, len);
        if (len == 0) return null;
        return gpa.dupeSentinel(u8, out[0..len], 0) catch null;
    }

    /// The OSC 8 link target at a cell, or null. Caller frees.
    pub fn hyperlinkAt(self: *Term, x: u16, y: u32) ?[:0]u8 {
        var ref: c.GhosttyGridRef = undefined;
        if (!self.viewportRef(x, y, &ref)) return null;
        var buf: [2048]u8 = undefined;
        var len: usize = 0;
        if (c.ghostty_grid_ref_hyperlink_uri(&ref, &buf, buf.len - 1, &len) != c.GHOSTTY_SUCCESS or len == 0) return null;
        return gpa.dupeSentinel(u8, buf[0..len], 0) catch null;
    }

    // Search.

    /// Starts or changes a search, which `findMore` then does. False if it can't be done.
    pub fn find(self: *Term, needle: []const u8) bool {
        if (self.search == null and c.ghostty_search_new(null, &self.search, self.term) != c.GHOSTTY_SUCCESS) return false;
        var text: c.GhosttyString = .{ .ptr = needle.ptr, .len = needle.len };
        return c.ghostty_search_set(self.search, c.GHOSTTY_SEARCH_OPT_NEEDLE, &text) == c.GHOSTTY_SUCCESS;
    }

    /// Searches on for about `budget_us`, beginning with what the terminal printed since the
    /// last time. True once everything there is has been searched.
    pub fn findMore(self: *Term, budget_us: i64) bool {
        if (self.search == null or c.ghostty_search_feed(self.search) != c.GHOSTTY_SUCCESS) return true;
        const until = glib.getMonotonicTime() + budget_us;
        while (true) {
            var status: c.GhosttySearchStatus = c.GHOSTTY_SEARCH_STATUS_COMPLETE;
            _ = c.ghostty_search_get(self.search, c.GHOSTTY_SEARCH_DATA_STATUS, &status);
            if (status == c.GHOSTTY_SEARCH_STATUS_COMPLETE) return true;
            if (glib.getMonotonicTime() >= until) return false;
            _ = if (status == c.GHOSTTY_SEARCH_STATUS_RUNNING) c.ghostty_search_tick(self.search, null) else c.ghostty_search_feed(self.search);
        }
    }

    /// How many matches the search has found so far.
    pub fn findTotal(self: *Term) usize {
        var total: usize = 0;
        if (self.search != null) _ = c.ghostty_search_get(self.search, c.GHOSTTY_SEARCH_DATA_TOTAL_MATCHES, &total);
        return total;
    }

    /// Moves to the next older or newer match, scrolling to it. Returns its index.
    pub fn findStep(self: *Term, older: bool) ?usize {
        if (self.search == null) return null;
        if (c.ghostty_search_set(self.search, if (older) c.GHOSTTY_SEARCH_OPT_SELECT_NEXT else c.GHOSTTY_SEARCH_OPT_SELECT_PREV, null) != c.GHOSTTY_SUCCESS) return null;
        return self.findIndex();
    }

    /// Which match the search is on, counted from the newest, or null when it's on none.
    pub fn findIndex(self: *Term) ?usize {
        if (self.search == null) return null;
        var index: usize = 0;
        if (c.ghostty_search_get(self.search, c.GHOSTTY_SEARCH_DATA_SELECTED_INDEX, &index) != c.GHOSTTY_SUCCESS) return null;
        return index;
    }

    pub fn endFind(self: *Term) void {
        if (self.search != null) c.ghostty_search_free(self.search);
        self.search = null;
    }

    pub fn finding(self: *const Term) bool {
        return self.search != null;
    }

    fn matchPoints(self: *Term, m: *const c.GhosttySelection, a: *c.GhosttyPointCoordinate, b: *c.GhosttyPointCoordinate) bool {
        return c.ghostty_terminal_point_from_grid_ref(self.term, &m.start, c.GHOSTTY_POINT_TAG_VIEWPORT, a) == c.GHOSTTY_SUCCESS and
            c.ghostty_terminal_point_from_grid_ref(self.term, &m.end, c.GHOSTTY_POINT_TAG_VIEWPORT, b) == c.GHOSTTY_SUCCESS;
    }

    /// The matches on screen, good until the next call.
    pub fn matches(self: *Term) []const Match {
        self.found.clearRetainingCapacity();
        if (self.search == null or c.ghostty_search_feed(self.search) != c.GHOSTTY_SUCCESS) return &.{};
        var storage: [128]c.GhosttySelection = undefined;
        var buffer: c.GhosttySelectionBuffer = .{ .ptr = &storage, .cap = storage.len, .len = 0 };
        var r = c.ghostty_search_get(self.search, c.GHOSTTY_SEARCH_DATA_VIEWPORT_MATCHES, &buffer);
        // When there are more than fit, only their number is given and none of them.
        var many: []c.GhosttySelection = &.{};
        defer gpa.free(many);
        if (r == c.GHOSTTY_OUT_OF_SPACE) {
            many = gpa.alloc(c.GhosttySelection, buffer.len) catch return &.{};
            buffer = .{ .ptr = many.ptr, .cap = many.len, .len = 0 };
            r = c.ghostty_search_get(self.search, c.GHOSTTY_SEARCH_DATA_VIEWPORT_MATCHES, &buffer);
        }
        if (r != c.GHOSTTY_SUCCESS) return &.{};
        var sa: c.GhosttyPointCoordinate = undefined;
        var sb: c.GhosttyPointCoordinate = undefined;
        var selected: c.GhosttySelection = std.mem.zeroes(c.GhosttySelection);
        const has_selected = c.ghostty_search_get(self.search, c.GHOSTTY_SEARCH_DATA_SELECTED_MATCH, &selected) == c.GHOSTTY_SUCCESS and
            self.matchPoints(&selected, &sa, &sb);
        for (buffer.ptr[0..buffer.len]) |*m| {
            var a: c.GhosttyPointCoordinate = undefined;
            var b: c.GhosttyPointCoordinate = undefined;
            if (!self.matchPoints(m, &a, &b)) continue;
            self.found.append(gpa, .{ .x0 = a.x, .y0 = a.y, .x1 = b.x, .y1 = b.y, .selected = has_selected and a.x == sa.x and a.y == sa.y and b.x == sb.x and b.y == sb.y }) catch break;
        }
        return self.found.items;
    }

    /// Mouse routing and the multi-line paste warning must not wait for a paint.
    pub fn readModes(self: *Term) void {
        _ = c.ghostty_terminal_get(self.term, c.GHOSTTY_TERMINAL_DATA_MOUSE_TRACKING, &self.frame.mouse);
        var screen: c.GhosttyTerminalScreen = c.GHOSTTY_TERMINAL_SCREEN_PRIMARY;
        _ = c.ghostty_terminal_get(self.term, c.GHOSTTY_TERMINAL_DATA_ACTIVE_SCREEN, &screen);
        self.frame.alt_screen = screen != c.GHOSTTY_TERMINAL_SCREEN_PRIMARY;
        var bracket: c.GhosttyTerminalModeConfig = std.mem.zeroes(c.GhosttyTerminalModeConfig);
        bracket.mode = c.GHOSTTY_MODE_BRACKETED_PASTE;
        _ = c.ghostty_terminal_get(self.term, c.GHOSTTY_TERMINAL_DATA_MODE, &bracket);
        self.frame.bracketed_paste = bracket.value;
    }

    /// Restore the whole grid next time, including cells a drawing effect temporarily erased.
    pub fn invalidateFrame(self: *Term) void {
        const full: c.GhosttyRenderStateDirty = c.GHOSTTY_RENDER_STATE_DIRTY_FULL;
        _ = c.ghostty_render_state_set(self.rs, c.GHOSTTY_RENDER_STATE_OPTION_DIRTY, &full);
    }

    /// Copies the screen into `frame`. False when nothing changed since last time.
    pub fn render(self: *Term, force: bool) bool {
        if (!self.holding() and c.ghostty_render_state_update(self.rs, self.term) != c.GHOSTTY_SUCCESS) return false;
        var dirty: c.GhosttyRenderStateDirty = c.GHOSTTY_RENDER_STATE_DIRTY_FALSE;
        _ = c.ghostty_render_state_get(self.rs, c.GHOSTTY_RENDER_STATE_DATA_DIRTY, &dirty);
        if (!force and dirty == c.GHOSTTY_RENDER_STATE_DIRTY_FALSE) return false;
        self.readImages();

        const f = &self.frame;
        var cols: u16 = 0;
        var rows: u16 = 0;
        _ = c.ghostty_render_state_get(self.rs, c.GHOSTTY_RENDER_STATE_DATA_COLS, &cols);
        _ = c.ghostty_render_state_get(self.rs, c.GHOSTTY_RENDER_STATE_DATA_ROWS, &rows);
        // Keep the last complete frame if either allocation fails on resize.
        const count = @as(usize, cols) * rows;
        f.cells.ensureTotalCapacity(gpa, count) catch return false;
        f.wraps.ensureTotalCapacity(gpa, rows) catch return false;
        f.cells.items.len = count;
        f.wraps.items.len = rows;
        f.cols = cols;
        f.rows = rows;

        var colors: c.GhosttyRenderStateColors = std.mem.zeroes(c.GhosttyRenderStateColors);
        colors.size = @sizeOf(c.GhosttyRenderStateColors);
        _ = c.ghostty_render_state_get(self.rs, c.GHOSTTY_RENDER_STATE_DATA_COLORS, &colors);
        f.bg = rgb(colors.background);
        f.fg = rgb(colors.foreground);
        f.cursor_color = if (colors.cursor_has_value) rgb(colors.cursor) else 0;

        var cursor: c.GhosttyRenderStateCursor = std.mem.zeroes(c.GhosttyRenderStateCursor);
        cursor.size = @sizeOf(c.GhosttyRenderStateCursor);
        _ = c.ghostty_render_state_get(self.rs, c.GHOSTTY_RENDER_STATE_DATA_CURSOR, &cursor);
        f.cursor_visible = cursor.visible and cursor.viewport_has_value;
        f.cursor_x = cursor.viewport_x;
        f.cursor_y = cursor.viewport_y;
        f.cursor_style = @intCast(cursor.visual_style);

        var sb: c.GhosttyTerminalScrollbar = std.mem.zeroes(c.GhosttyTerminalScrollbar);
        _ = c.ghostty_terminal_get(self.term, c.GHOSTTY_TERMINAL_DATA_SCROLLBAR, &sb);
        f.scroll_total = sb.total;
        f.scroll_offset = sb.offset;
        f.scroll_len = sb.len;

        self.readModes();

        // Clean rows still point into extras. Reclaim old graphemes on a full redraw or
        // once partial edits have left more than a screenful of codepoints there.
        if (dirty == c.GHOSTTY_RENDER_STATE_DIRTY_PARTIAL and f.extras.items.len > count) {
            self.invalidateFrame();
            dirty = c.GHOSTTY_RENDER_STATE_DIRTY_FULL;
        }
        if (dirty == c.GHOSTTY_RENDER_STATE_DIRTY_FULL) f.extras.clearRetainingCapacity();

        _ = c.ghostty_render_state_get(self.rs, c.GHOSTTY_RENDER_STATE_DATA_ROW_ITERATOR, @ptrCast(&self.rows));
        var row: u16 = 0;
        while (c.ghostty_render_state_row_iterator_next_dirty(self.rows, &row)) {
            const y: usize = row;
            @memset(f.cells.items[y * cols ..][0..cols], .{});
            f.wraps.items[y] = false;
            var sel: c.GhosttyRenderStateRowSelection = std.mem.zeroes(c.GhosttyRenderStateRowSelection);
            sel.size = @sizeOf(c.GhosttyRenderStateRowSelection);
            const has_sel = c.ghostty_render_state_row_get(self.rows, c.GHOSTTY_RENDER_STATE_ROW_DATA_SELECTION, &sel) == c.GHOSTTY_SUCCESS;
            var raw_row: c.GhosttyRow = 0;
            if (c.ghostty_render_state_row_get(self.rows, c.GHOSTTY_RENDER_STATE_ROW_DATA_RAW, &raw_row) == c.GHOSTTY_SUCCESS) {
                var wrapped = false;
                _ = c.ghostty_row_get(raw_row, c.GHOSTTY_ROW_DATA_WRAP, &wrapped);
                f.wraps.items[y] = wrapped;
            }
            _ = c.ghostty_render_state_row_get(self.rows, c.GHOSTTY_RENDER_STATE_ROW_DATA_CELLS, @ptrCast(&self.cells));
            var x: usize = 0;
            while (x < cols and c.ghostty_render_state_row_cells_next(self.cells)) : (x += 1) {
                const out = &f.cells.items[y * cols + x];
                var glen: u32 = 0;
                _ = c.ghostty_render_state_row_cells_get(self.cells, c.GHOSTTY_RENDER_STATE_ROW_CELLS_DATA_GRAPHEMES_LEN, &glen);
                if (glen > 0 and glen <= 32) {
                    var buf: [32]u32 = undefined;
                    _ = c.ghostty_render_state_row_cells_get(self.cells, c.GHOSTTY_RENDER_STATE_ROW_CELLS_DATA_GRAPHEMES_BUF, &buf);
                    out.cp = buf[0];
                    if (glen > 1) {
                        out.extra = @intCast(f.extras.items.len);
                        if (f.extras.appendSlice(gpa, buf[0..glen])) |_| {
                            out.extra_len = @intCast(glen);
                        } else |_| {}
                    }
                }
                var col: c.GhosttyColorRgb = undefined;
                if (c.ghostty_render_state_row_cells_get(self.cells, c.GHOSTTY_RENDER_STATE_ROW_CELLS_DATA_BG_COLOR, &col) == c.GHOSTTY_SUCCESS) out.bg = rgb(col);
                var styled = false;
                _ = c.ghostty_render_state_row_cells_get(self.cells, c.GHOSTTY_RENDER_STATE_ROW_CELLS_DATA_HAS_STYLING, &styled);
                if (styled) {
                    if (c.ghostty_render_state_row_cells_get(self.cells, c.GHOSTTY_RENDER_STATE_ROW_CELLS_DATA_FG_COLOR, &col) == c.GHOSTTY_SUCCESS) out.fg = rgb(col);
                    var style: c.GhosttyStyle = std.mem.zeroes(c.GhosttyStyle);
                    _ = c.ghostty_render_state_row_cells_get(self.cells, c.GHOSTTY_RENDER_STATE_ROW_CELLS_DATA_STYLE, &style);
                    const s: u32 = @intCast(style.flags);
                    out.flags.bold = s & (1 << 0) != 0;
                    out.flags.italic = s & (1 << 1) != 0;
                    out.flags.faint = s & (1 << 2) != 0;
                    out.flags.blink = s & (1 << 3) != 0;
                    out.flags.inverse = s & (1 << 4) != 0;
                    out.flags.invisible = s & (1 << 5) != 0;
                    out.flags.strike = s & (1 << 6) != 0;
                    out.flags.overline = s & (1 << 7) != 0;
                    out.flags.underline = @fromBackingInt(@intCast(@as(u3, @truncate(s >> 8))));
                    out.ul = styleColor(&colors.palette, style.underline_color);
                }
                var raw: c.GhosttyCell = 0;
                if (c.ghostty_render_state_row_cells_get(self.cells, c.GHOSTTY_RENDER_STATE_ROW_CELLS_DATA_RAW, &raw) == c.GHOSTTY_SUCCESS) {
                    var wide: c.GhosttyCellWide = c.GHOSTTY_CELL_WIDE_NARROW;
                    _ = c.ghostty_cell_get(raw, c.GHOSTTY_CELL_DATA_WIDE, &wide);
                    if (wide == c.GHOSTTY_CELL_WIDE_WIDE) out.flags.wide = true else if (wide != c.GHOSTTY_CELL_WIDE_NARROW) out.flags.spacer = true;
                    var link = false;
                    _ = c.ghostty_cell_get(raw, c.GHOSTTY_CELL_DATA_HAS_HYPERLINK, &link);
                    out.flags.link = link;
                    // More marks than fit above: the character is drawn without them.
                    if (glen > 32) _ = c.ghostty_cell_get(raw, c.GHOSTTY_CELL_DATA_CODEPOINT, &out.cp);
                }
                if (has_sel and x >= sel.start_x and x <= sel.end_x) out.flags.selected = true;
            }
        }
        _ = c.ghostty_render_state_clean(self.rs);
        return true;
    }
};

/// A style's color as 0xRRGGBB, or 0 when the style chooses none and the caller should
/// fall back to the cell's foreground.
fn styleColor(palette: *const [256]c.GhosttyColorRgb, sc: c.GhosttyStyleColor) u32 {
    if (sc.tag == c.GHOSTTY_STYLE_COLOR_RGB) return rgb(sc.value.rgb);
    if (sc.tag == c.GHOSTTY_STYLE_COLOR_PALETTE) return rgb(palette[sc.value.palette]);
    return 0;
}

fn rgb(v: c.GhosttyColorRgb) u32 {
    return 0xFF000000 | (@as(u32, v.r) << 16) | (@as(u32, v.g) << 8) | v.b;
}

fn rgbOf(v: u32) c.GhosttyColorRgb {
    return .{ .r = @truncate(v >> 16), .g = @truncate(v >> 8), .b = @truncate(v) };
}

test "copy-mode snapshot keeps history stable and uses the terminal selection formatter" {
    const cm = @import("copymode.zig");
    const live = Term.create(12, 3) orelse return error.NoTerminal;
    defer live.destroy();
    live.write("alpha one\r\nbeta two\r\ngamma three\r\ndelta four");
    _ = live.render(true);
    const frozen = live.freeze() orelse return error.NoSnapshot;
    defer frozen.destroy();
    const g = frozen.copyGrid();
    try std.testing.expectEqual(@as(usize, 4), g.rows);
    try std.testing.expectEqual(@as(u32, 'a'), g.read(g.ctx, .{}).cp);
    live.write("\r\nnew output\r\nkeeps going");
    _ = live.render(true);
    try std.testing.expectEqual(@as(usize, 4), frozen.copyGrid().rows);
    var m = cm.Mode.init(g, .{ .x = 0, .y = 0 }, 0, 3);
    m.select(.rectangle);
    m.digit(3);
    m.move(g, .right);
    m.move(g, .down);
    frozen.selectGrid(m.selection(g).?);
    const rectangle = frozen.selectionText() orelse return error.NoSelection;
    defer gpa.free(rectangle);
    try std.testing.expectEqualStrings("alph\nbeta", rectangle);
    m.anchor = null;
    m.cursor = .{};
    m.select(.line);
    m.move(g, .down);
    frozen.selectGrid(m.selection(g).?);
    const lines = frozen.selectionText() orelse return error.NoSelection;
    defer gpa.free(lines);
    try std.testing.expectEqualStrings("alpha one\nbeta two", lines);
    frozen.scrollToRow(0);
    _ = frozen.render(true);
    try std.testing.expectEqual(@as(u64, 0), frozen.frame.scroll_offset);
}

test "copy mode preserves complete graphemes, wide cells and wrapped lines" {
    const cm = @import("copymode.zig");
    const t = Term.create(8, 3) orelse return error.NoTerminal;
    defer t.destroy();
    t.write("a界e\xcc\x81xyz123");
    _ = t.render(true);
    const g = t.copyGrid();
    try std.testing.expect(g.wrapped(g.ctx, 0));
    try std.testing.expect(g.read(g.ctx, .{ .x = 2 }).spacer);
    var m = cm.Mode.init(g, .{ .x = 1 }, 0, 3);
    m.select(.character);
    m.move(g, .right);
    try std.testing.expectEqual(@as(usize, 3), m.cursor.x);
    t.selectGrid(m.selection(g).?);
    const unicode = t.selectionText() orelse return error.NoSelection;
    defer gpa.free(unicode);
    try std.testing.expectEqualStrings("界e\xcc\x81", unicode);
    m.anchor = .{};
    m.move(g, .line_end);
    t.selectGrid(m.selection(g).?);
    const wrapped = t.selectionText() orelse return error.NoSelection;
    defer gpa.free(wrapped);
    try std.testing.expectEqualStrings("a界e\xcc\x81xyz123", wrapped);
    // A triple-click on its second row takes the same line.
    t.clearSelection();
    t.selectLine(1);
    const clicked = t.selectionText() orelse return error.NoSelection;
    defer gpa.free(clicked);
    try std.testing.expectEqualStrings(wrapped, clicked);
}

test "a terminal takes output and renders it" {
    const t = Term.create(20, 3) orelse return error.NoTerminal;
    defer t.destroy();
    t.write("hi \x1b[1mthere\x1b[0m");
    try std.testing.expect(t.render(true));
    try std.testing.expectEqual(@as(u16, 20), t.frame.cols);
    try std.testing.expectEqual(@as(u32, 'h'), t.frame.cell(0, 0).cp);
    try std.testing.expect(t.frame.cell(3, 0).flags.bold);
}

test "one changed row keeps other graphemes, clears old styles and restores lifted cells" {
    const t = Term.create(12, 3) orelse return error.NoTerminal;
    defer t.destroy();
    t.write("e\xcc\x81\r\n\x1b[1m界\x1b[0m");
    try std.testing.expect(t.render(true));
    const f = &t.frame;
    try std.testing.expect(f.cell(0, 1).flags.bold);
    try std.testing.expect(f.cell(1, 1).flags.spacer);
    for (0..100) |i| {
        t.write("\r\x1b[2Kx\xcc\x81");
        try std.testing.expect(t.render(true));
        if (i == 1) try std.testing.expect(f.extras.items.len > 4); // Not rebuilt every frame.
        try std.testing.expectEqualSlices(u32, &.{ 'e', 0x301 }, f.grapheme(f.cell(0, 0)));
        try std.testing.expectEqualSlices(u32, &.{ 'x', 0x301 }, f.grapheme(f.cell(0, 1)));
        try std.testing.expect(!f.cell(0, 1).flags.bold and !f.cell(1, 1).flags.spacer);
    }
    try std.testing.expect(f.extras.items.len <= 40);
    f.cells.items[0] = .{};
    t.invalidateFrame();
    try std.testing.expect(t.render(true));
    try std.testing.expectEqualSlices(u32, &.{ 'e', 0x301 }, f.grapheme(f.cell(0, 0)));
}

test "selection, cursor and synchronized output survive incremental updates" {
    const t = Term.create(12, 3) orelse return error.NoTerminal;
    defer t.destroy();
    t.honor_hold = true;
    t.write("first\r\nsecond");
    try std.testing.expect(t.render(true));
    t.selectRange(0, 0, 2, 0);
    try std.testing.expect(t.render(true));
    try std.testing.expect(t.frame.cell(1, 0).flags.selected);
    t.clearSelection();
    t.write("\x1b[?25l\x1b[?2004h");
    try std.testing.expect(t.render(true));
    try std.testing.expect(!t.frame.cell(1, 0).flags.selected);
    try std.testing.expect(!t.frame.cursor_visible and t.frame.bracketed_paste);
    t.write("\x1b[?2004l\x1b[?1000h");
    t.readModes(); // Another pane may be typing, so no paint yet.
    try std.testing.expect(!t.frame.bracketed_paste and t.frame.mouse);
    t.write("\r\nA\x1b[?2026hB");
    try std.testing.expect(t.render(true));
    try std.testing.expectEqual(@as(u32, 'A'), t.frame.cell(0, 2).cp);
    try std.testing.expectEqual(@as(u32, 0), t.frame.cell(1, 2).cp);
    t.write("\x1b[?2026l");
    try std.testing.expect(t.render(true));
    try std.testing.expectEqual(@as(u32, 'B'), t.frame.cell(1, 2).cp);
}

test "a frame says which rows wrapped onto the next" {
    const t = Term.create(10, 5) orelse return error.NoTerminal;
    defer t.destroy();
    t.write("0123456789abc\r\nshort\r\n0123456789\r\nnext");
    try std.testing.expect(t.render(true));
    try std.testing.expectEqual(@as(usize, 5), t.frame.wraps.items.len);
    try std.testing.expect(t.frame.wraps.items[0]);
    try std.testing.expect(!t.frame.wraps.items[1]);
    try std.testing.expect(!t.frame.wraps.items[2]);
    // A line that exactly fills the row and is followed by a new line hasn't wrapped.
    try std.testing.expect(!t.frame.wraps.items[3]);
    try std.testing.expect(!t.frame.wraps.items[4]);
}

test "select a word, copy it, and find text" {
    const t = Term.create(30, 3) orelse return error.NoTerminal;
    defer t.destroy();
    t.write("hello brave world\r\nworld again");
    t.selectWord(7, 0);
    const text = t.selectionText() orelse return error.NoSelection;
    defer gpa.free(text);
    try std.testing.expectEqualStrings("brave", text);
    t.clearSelection();
    try std.testing.expect(t.selectionText() == null);
    try std.testing.expect(t.find("world"));
    while (!t.findMore(100_000)) {}
    try std.testing.expectEqual(@as(usize, 2), t.findTotal());
    try std.testing.expectEqual(@as(?usize, 0), t.findStep(true));
    try std.testing.expectEqual(@as(usize, 2), t.matches().len);
    // What is printed after the search is found too, and the match picked stays picked.
    t.write("\r\nWORLD");
    while (!t.findMore(100_000)) {}
    try std.testing.expectEqual(@as(usize, 3), t.findTotal());
    try std.testing.expectEqual(@as(?usize, 1), t.findIndex());
    try std.testing.expect(t.hyperlinkAt(0, 0) == null);
    t.endFind();
}

test "more matches on screen than the usual buffer holds are all given" {
    const t = Term.create(100, 4) orelse return error.NoTerminal;
    defer t.destroy();
    const line: [100]u8 = @splat('a');
    t.write(&line);
    t.write(&line);
    try std.testing.expect(t.find("a"));
    while (!t.findMore(100_000)) {}
    try std.testing.expectEqual(@as(usize, 200), t.matches().len);
}

test "copy mode's search ignores ASCII case and goes around both ends" {
    const cm = @import("copymode.zig");
    const t = Term.create(20, 2) orelse return error.NoTerminal;
    defer t.destroy();
    t.write("Error one\r\nfine\r\nan ERROR\r\nerror last");
    _ = t.render(true);
    const g = t.copyGrid();
    const error_cps = [_]u32{ 'e', 'r', 'r', 'o', 'r' };
    const middle: cm.Point = .{ .x = 3, .y = 2 };
    try std.testing.expectEqual(@as(?cm.Point, middle), g.find.?(g.ctx, &error_cps, .{}, false, 1));
    try std.testing.expectEqual(@as(?cm.Point, .{ .y = 3 }), g.find.?(g.ctx, &error_cps, middle, false, 1));
    try std.testing.expectEqual(@as(?cm.Point, .{}), g.find.?(g.ctx, &error_cps, middle, false, 2));
    try std.testing.expectEqual(@as(?cm.Point, .{}), g.find.?(g.ctx, &error_cps, middle, true, 1));
    try std.testing.expectEqual(@as(?cm.Point, .{ .y = 3 }), g.find.?(g.ctx, &error_cps, middle, true, 2));
    try std.testing.expectEqual(@as(?cm.Point, null), g.find.?(g.ctx, &[_]u32{'z'}, middle, true, 1));
}

test "long titles end between characters, and piled-up marks and indexed underlines are kept" {
    const t = Term.create(20, 3) orelse return error.NoTerminal;
    defer t.destroy();
    var buf: [8]u8 = undefined;
    try std.testing.expectEqualStrings("abéd", clip(&buf, "abéd"));
    try std.testing.expectEqualStrings("abcd…", clip(&buf, "abcdéfgh"));
    try std.testing.expectEqualStrings("", clip(buf[0..2], "abc"));
    t.write("e");
    for (0..40) |_| t.write("\xcc\x81");
    t.write("\r\n\x1b[4;58;5;1mu");
    try std.testing.expect(t.render(true));
    try std.testing.expectEqual(@as(u32, 'e'), t.frame.cell(0, 0).cp);
    try std.testing.expect(t.frame.cell(0, 1).ul != 0);
}

test "the last lines belong to the caller" {
    const t = Term.create(10, 3) orelse return error.NoTerminal;
    defer t.destroy();
    t.write("one\r\ntwo\r\n");
    const lines = t.tailLines(std.testing.allocator, 2, 10, 3);
    defer {
        for (lines) |line| std.testing.allocator.free(line);
        std.testing.allocator.free(lines);
    }
    try std.testing.expectEqual(@as(usize, 2), lines.len);
    try std.testing.expectEqualStrings("one", lines[0]);
}
