//! A page that fades out at its lower end while more follows, rather than being cut through
//! the middle of a line.
const std = @import("std");
const gtk = @import("gtk");
const gsk = @import("gsk");
const gdk = @import("gdk");
const gobject = @import("gobject");
const graphene = @import("graphene");
const PixelGrid = @import("../../ui/workspace.zig").PixelGrid;

const size = 26;

pub const SoftEnd = extern struct {
    parent_instance: Parent,
    /// The page stays at its end while text comes in.
    follows: c_int,

    pub const Parent = gtk.Widget;
    const Self = @This();

    pub const getGObjectType = gobject.ext.defineClass(Self, .{
        .name = "RenuxSoftEnd",
        .classInit = &Class.init,
        .parent_class = &Class.parent,
    });

    pub fn new(scroll: *gtk.ScrolledWindow) *gtk.Widget {
        const w = gobject.ext.newInstance(Self, .{}).as(gtk.Widget);
        w.setLayoutManager(gtk.BinLayout.new().as(gtk.LayoutManager));
        scroll.as(gtk.Widget).setParent(w);
        return w;
    }

    /// The scrolled window in here, or `w` itself if it is one.
    pub fn within(w: *gtk.Widget) ?*gtk.ScrolledWindow {
        const inner = if (gobject.ext.cast(Self, w) != null) w.getFirstChild() orelse return null else w;
        return gobject.ext.cast(gtk.ScrolledWindow, inner);
    }

    /// While the page is on its way to a new end, the last lines are not a sign that more follows.
    /// They would turn dim and bright again with every line that an answer gets.
    pub fn follow(scroll: *gtk.ScrolledWindow, follows: bool) void {
        const self = gobject.ext.cast(Self, scroll.as(gtk.Widget).getParent() orelse return) orelse return;
        if ((self.follows != 0) == follows) return;
        self.follows = @intFromBool(follows);
        self.as(gtk.Widget).queueDraw();
    }

    pub fn as(self: *Self, comptime T: type) *T {
        return gobject.ext.as(T, self);
    }

    fn snapshot(self: *Self, sn: *gtk.Snapshot) callconv(.c) void {
        const w = self.as(gtk.Widget);
        const page = w.getFirstChild() orelse return;
        const adj = within(w).?.getVadjustment();
        const height: f64 = @floatFromInt(w.getHeight());
        // The last lines come out of the shade as the page gets to its end.
        const shade = std.math.clamp((adj.getUpper() - adj.getPageSize() - adj.getValue()) / size, 0, 1);
        if (shade == 0 or self.follows != 0 or height < 3 * size) return w.snapshotChild(page, sn);
        const drawn = gtk.Snapshot.new();
        w.snapshotChild(page, drawn);
        const node = drawn.freeToNode() orelse return;
        defer node.unref();
        // Only the strip that fades goes through a mask, which is drawn aside first. The two
        // parts meet on a whole pixel, so that no line shows between them.
        const from = PixelGrid.of(w).down(height - size, 1);
        sn.pushClip(&rect(0, 0, w.getWidth(), from));
        sn.appendNode(node);
        sn.pop();
        const strip = rect(0, from, w.getWidth(), height - from);
        const stops = [_]gsk.ColorStop{ .{ .f_offset = 0, .f_color = ink(1) }, .{ .f_offset = 1, .f_color = ink(1 - shade) } };
        sn.pushMask(.alpha);
        sn.appendLinearGradient(&strip, &.{ .f_x = 0, .f_y = @floatCast(from) }, &.{ .f_x = 0, .f_y = @floatCast(height) }, &stops, stops.len);
        sn.pop();
        sn.pushClip(&strip);
        sn.appendNode(node);
        sn.pop();
        sn.pop();
    }

    fn dispose(self: *Self) callconv(.c) void {
        if (self.as(gtk.Widget).getFirstChild()) |page| page.unparent();
        gobject.Object.virtual_methods.dispose.call(Class.parent, self.as(Parent));
    }

    fn ink(alpha: f64) gdk.RGBA {
        return .{ .f_red = 1, .f_green = 1, .f_blue = 1, .f_alpha = @floatCast(alpha) };
    }

    fn rect(x: f64, y: f64, width: c_int, height: f64) graphene.Rect {
        return .{ .f_origin = .{ .f_x = @floatCast(x), .f_y = @floatCast(y) }, .f_size = .{ .f_width = @floatFromInt(width), .f_height = @floatCast(height) } };
    }

    pub const Class = extern struct {
        parent_class: Parent.Class,

        var parent: *Parent.Class = undefined;

        pub const Instance = Self;

        fn init(class: *Class) callconv(.c) void {
            gtk.Widget.virtual_methods.snapshot.implement(class, &snapshot);
            gobject.Object.virtual_methods.dispose.implement(class, &dispose);
        }

        pub fn as(class: *Class, comptime T: type) *T {
            return gobject.ext.as(T, class);
        }
    };
};
