//! The window's one cursor, as the cursor shader draws it: a layer over every pane that follows
//! the cursor of the pane with the keyboard. When the keyboard moves to another pane, the cursor
//! moves with it, so a trail or a smear runs from one pane to the next as from one line to the
//! next. Only the region around the cursor is drawn.
const std = @import("std");
const gtk = @import("gtk");
const gdk = @import("gdk");
const gobject = @import("gobject");
const graphene = @import("graphene");
const shader = @import("../terminal/shader.zig");
const termview = @import("../terminal/termview.zig");
const TermView = termview.TermView;

/// The pane whose cursor is the window's: the one with the keyboard, or null when no pane is
/// showing, as while the board is open.
pub var current: ?*const fn () ?*TermView = null;

/// What the cursor shader was last told, and the tick that redraws it while it moves.
var state: shader.Pane = .{};
var tick: c_uint = 0;

/// Where rip's cursor was when this last drew, in the layer's points.
var placed: ?[4]f32 = null;
var following = false;

fn ripOf(tv: *TermView) @TypeOf(tv.rip) {
    const r = tv.rip orelse return null;
    return if (r.visible()) r else null;
}

// Markdown draws above the terminal, so it can move without a terminal snapshot.
pub fn documentChanged(root: *gtk.Widget) void {
    const tv = (current orelse return)() orelse return;
    const doc = tv.document orelse return;
    if (doc.clamp.getChild() == root) if (termview.on_drawn) |drawn| drawn(tv);
}

pub const CursorLayer = extern struct {
    parent_instance: Parent,

    pub const Parent = gtk.Widget;
    const Self = @This();

    pub const getGObjectType = gobject.ext.defineClass(Self, .{
        .name = "RenuxCursorLayer",
        .classInit = &Class.init,
    });

    pub fn new() *Self {
        const self = gobject.ext.newInstance(Self, .{});
        self.as(gtk.Widget).setCanTarget(0);
        return self;
    }

    pub fn as(self: *Self, comptime T: type) *T {
        return gobject.ext.as(T, self);
    }

    fn snapshot(self: *Self, sn: *gtk.Snapshot) callconv(.c) void {
        if (!shader.cursor.active()) return;
        const tv = (current orelse return)() orelse return;
        const w = self.as(gtk.Widget);
        var look = tv.shader_look;
        var canvas = tv.widget();
        const doc = if (tv.document) |d| (if (d.root.getMapped() != 0) d else null) else null;
        const editor = if (tv.editor) |e| (if (e.visible()) e else null) else null;
        const rip = ripOf(tv);
        const blank = if (tv.rip) |r| r.covers() and !r.visible() else false;
        const hidden = if (tv.browser) |b| b.visible() else if (blank) true else if (rip) |r| blk: {
            self.follow();
            canvas = r.cursor(&look) orelse break :blk true;
            break :blk false;
        } else if (editor) |e| blk: {
            canvas = e.root;
            look = e.paint.look;
            break :blk !look.cursor_visible;
        } else if (doc) |d| blk: {
            const content = d.clamp.getChild() orelse break :blk true;
            canvas = @import("../blocks/markdown/caret.zig").shaderCursor(content, &look) orelse break :blk true;
            break :blk false;
        } else false;
        // The prompt grace period is driven by terminal snapshots; a native
        // document can cover that canvas before it ever paints a prompt.
        if (tv.cursor_suspended or (doc == null and editor == null and rip == null and tv.cursor_starting) or hidden) {
            // This empty snapshot clears any trail. Don't connect the next pane to it.
            state.forgetCursor();
            placed = null;
            if (tick != 0) self.as(gtk.Widget).removeTickCallback(tick);
            tick = 0;
            return;
        }
        // Under a pane's shader the pane draws the cursor's effect itself, so the shader
        // bends it with the text.
        if (doc == null and editor == null and shader.cursorInPanes() and tv.shader_drawn) return;
        if (canvas.getMapped() == 0) return;
        // The pane's cursor box, moved into this layer's points.
        var at: graphene.Point = undefined;
        if (canvas.computePoint(w, &.{ .f_x = look.cursor[0], .f_y = look.cursor[1] }, &at) == 0) return;
        look.cursor[0] = at.f_x;
        look.cursor[1] = at.f_y;
        placed = if (rip != null) look.cursor else null;
        const native = w.getNative() orelse return;
        const scale: f32 = if (native.getSurface()) |s| @floatCast(s.getScale()) else 1;
        shader.drawCursor(&state, @floatFromInt(w.getWidth()), @floatFromInt(w.getHeight()), scale, &look, sn);
        // A rendered smear needs a clearing snapshot even if drawing took its whole lifetime.
        if (state.smear_drawn or shader.cursor.wantsFrames(&state)) {
            if (tick == 0) tick = w.addTickCallback(&ticked, null, null);
        } else if (tick != 0) {
            // A short move already cleared the old trail with this empty snapshot.
            w.removeTickCallback(tick);
            tick = 0;
        }
    }

    /// rip's text scrolls and its parts fold and slide without being drawn again. So look where the
    /// cursor is each time that something in the window has a new place.
    fn follow(self: *Self) void {
        if (following) return;
        const clock = self.as(gtk.Widget).getFrameClock() orelse return;
        following = true;
        _ = gdk.FrameClock.signals.layout.connect(clock, *Self, &laidOut, self, .{ .after = true });
    }

    fn laidOut(_: *gdk.FrameClock, self: *Self) callconv(.c) void {
        if (!shader.cursor.active()) return;
        const tv = (current orelse return)() orelse return;
        const r = ripOf(tv) orelse return;
        var look = tv.shader_look;
        const now: ?[4]f32 = if (r.cursor(&look)) |area| blk: {
            var at: graphene.Point = undefined;
            if (area.computePoint(self.as(gtk.Widget), &.{ .f_x = look.cursor[0], .f_y = look.cursor[1] }, &at) == 0) break :blk null;
            break :blk .{ at.f_x, at.f_y, look.cursor[2], look.cursor[3] };
        } else null;
        if (!std.meta.eql(now, placed)) self.as(gtk.Widget).queueDraw();
    }

    fn ticked(widget: *gtk.Widget, _: *gdk.FrameClock, _: ?*anyopaque) callconv(.c) c_int {
        widget.queueDraw();
        if (shader.cursor.wantsFrames(&state)) return 1;
        // One more frame, so a fading effect doesn't stay half done.
        tick = 0;
        return 0;
    }

    pub const Class = extern struct {
        parent_class: Parent.Class,

        pub const Instance = Self;

        fn init(class: *Class) callconv(.c) void {
            gtk.Widget.virtual_methods.snapshot.implement(class, &snapshot);
        }

        pub fn as(class: *Class, comptime T: type) *T {
            return gobject.ext.as(T, class);
        }
    };
};
