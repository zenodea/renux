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

/// Where a view's stand-in for the terminal's cursor was when this last drew, in the layer's
/// points.
var placed: ?[4]f32 = null;
var following = false;

// Markdown draws above the terminal, so it can move without a terminal snapshot.
pub fn documentChanged(root: *gtk.Widget) void {
    const tv = (current orelse return)() orelse return;
    const view = tv.view orelse return;
    if (view.content() == root) if (termview.on_drawn) |drawn| drawn(tv);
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
        const owner = if (tv.view) |b| b.cursorOwner() else .terminal;
        const hidden = switch (owner) {
            .terminal => false,
            .nobody => true,
            .view, .stand_in => blk: {
                if (owner == .stand_in) self.follow();
                canvas = tv.view.?.cursorIn(&look) orelse break :blk true;
                break :blk false;
            },
        };
        // The prompt grace period is driven by terminal snapshots; a native
        // document can cover that canvas before it ever paints a prompt.
        if (tv.cursor_suspended or (owner == .terminal and tv.cursor_starting) or hidden) {
            // This empty snapshot clears any trail. Don't connect the next pane to it.
            state.forgetCursor();
            placed = null;
            if (tick != 0) self.as(gtk.Widget).removeTickCallback(tick);
            tick = 0;
            return;
        }
        // Under a pane's shader the pane draws the cursor's effect itself, so the shader
        // bends it with the text.
        if (owner != .view and shader.cursorInPanes() and tv.shader_drawn) return;
        if (canvas.getMapped() == 0) return;
        // The pane's cursor box, moved into this layer's points.
        var at: graphene.Point = undefined;
        if (canvas.computePoint(w, &.{ .f_x = look.cursor[0], .f_y = look.cursor[1] }, &at) == 0) return;
        look.cursor[0] = at.f_x;
        look.cursor[1] = at.f_y;
        placed = if (owner == .stand_in) look.cursor else null;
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

    /// A view's text scrolls and its parts fold and slide without being drawn again. So look where
    /// its stand-in cursor is each time that something in the window has a new place.
    fn follow(self: *Self) void {
        if (following) return;
        const clock = self.as(gtk.Widget).getFrameClock() orelse return;
        following = true;
        _ = gdk.FrameClock.signals.layout.connect(clock, *Self, &laidOut, self, .{ .after = true });
    }

    fn laidOut(_: *gdk.FrameClock, self: *Self) callconv(.c) void {
        if (!shader.cursor.active()) return;
        const tv = (current orelse return)() orelse return;
        const view = tv.view orelse return;
        if (view.cursorOwner() != .stand_in) return;
        var look = tv.shader_look;
        const now: ?[4]f32 = if (view.cursorIn(&look)) |area| blk: {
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
