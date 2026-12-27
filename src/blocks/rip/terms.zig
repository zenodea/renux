//! The words in a message that the user's dictionary explains. They have the wavy line that they
//! have in the terminal, and a click opens the dictionary there. rip says which words they are.
const std = @import("std");
const gtk = @import("gtk");
const gdk = @import("gdk");
const glib = @import("glib");
const gobject = @import("gobject");
const graphene = @import("graphene");
const pango = @import("pango");
const json = @import("../../util/json.zig");
const passages = @import("../markdown/passages.zig");
const selection = @import("../markdown/selection.zig");
const TermView = @import("../../terminal/termview.zig").TermView;
const Rgb = @import("../../theme/theme.zig").Rgb;
const Agent = @import("block.zig").Agent;
const gpa = std.heap.c_allocator;
const Widget = gtk.Widget;

const Term = struct { label: *gtk.Label, start: u32, end: u32, entry: usize };
const Terms = struct { list: std.ArrayList(Term) = .empty, color: Rgb };

/// The box of a message, which draws these lines over its own text. GTK draws the wavy line of
/// Pango as a row of dots.
const Message = extern struct {
    parent_instance: Parent,
    terms: ?*Terms,

    pub const Parent = gtk.Box;
    const Self = @This();

    pub const getGObjectType = gobject.ext.defineClass(Self, .{
        .name = "RenuxRipMessage",
        .classInit = &Class.init,
        .parent_class = &Class.parent,
    });

    /// The one that this text is in.
    fn of(label: *gtk.Label) ?*Self {
        return gobject.ext.cast(Self, label.as(Widget).getAncestor(getGObjectType()) orelse return null);
    }

    pub fn as(self: *Self, comptime T: type) *T {
        return gobject.ext.as(T, self);
    }

    fn snapshot(self: *Self, sn: *gtk.Snapshot) callconv(.c) void {
        gtk.Widget.virtual_methods.snapshot.call(Class.parent, self.as(Parent), sn);
        const terms = self.terms orelse return;
        for (terms.list.items) |term| if (term.label.as(Widget).getMapped() != 0) draw(self.as(Widget), sn, term, terms.color);
    }

    fn dispose(self: *Self) callconv(.c) void {
        if (self.terms) |terms| {
            self.terms = null;
            for (terms.list.items) |term| term.label.as(gobject.Object).unref();
            terms.list.deinit(gpa);
            gpa.destroy(terms);
        }
        gobject.Object.virtual_methods.dispose.call(Class.parent, self.as(Parent));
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

/// Where a message goes, for the renderer.
pub fn box() *gtk.Box {
    const self = gobject.ext.newInstance(Message, .{});
    self.as(gtk.Orientable).setOrientation(.vertical);
    self.as(gtk.Box).setSpacing(14);
    return self.as(gtk.Box);
}

/// For a message that was just made.
pub fn mark(message: *Widget, item: json.Value, color: ?Rgb) void {
    const told = json.array(item, "terms");
    if (told.len == 0) return;
    var page: passages.Page = .{ .mode = .matching };
    defer page.arena.deinit();
    page.collect(message, null) catch return;
    for (told) |term| {
        const match = page.find(.{
            .number = 0,
            .quote = json.str(term, "quote") orelse continue,
            .place = .{ .occurrence = count(term, "occurrence") orelse 1, .occurrences = count(term, "occurrences") orelse 1 },
        }) orelse continue;
        // A term is within one paragraph.
        if (match.passages.len != 1 or match.passages[0].figure != null) continue;
        const label = match.passages[0].label;
        const self = Message.of(label) orelse continue;
        const terms = self.terms orelse blk: {
            const terms = gpa.create(Terms) catch return;
            terms.* = .{ .color = color orelse textColor(label) };
            self.terms = terms;
            break :blk terms;
        };
        terms.list.append(gpa, .{ .label = label, .start = match.start, .end = match.end, .entry = count(term, "entry") orelse continue }) catch continue;
        _ = label.as(gobject.Object).ref();
    }
}

fn textColor(label: *gtk.Label) Rgb {
    var color: gdk.RGBA = undefined;
    label.as(Widget).getColor(&color);
    return Rgb.fromRgba(&color);
}

fn count(term: json.Value, key: []const u8) ?u32 {
    return std.math.cast(u32, json.int(term, key) orelse return null);
}

fn pixels(units: c_int) f64 {
    return @as(f64, @floatFromInt(units)) / pango.SCALE;
}

fn draw(message: *Widget, sn: *gtk.Snapshot, term: Term, color: Rgb) void {
    const w = term.label.as(Widget);
    var x: c_int = 0;
    var y: c_int = 0;
    term.label.getLayoutOffsets(&x, &y);
    var at_message: graphene.Point = undefined;
    if (w.computePoint(message, &.{ .f_x = @floatFromInt(x), .f_y = @floatFromInt(y) }, &at_message) == 0) return;
    // A wide table scrolls to its side.
    const table = w.getAncestor(gtk.Viewport.getGObjectType());
    var bounds: graphene.Rect = undefined;
    const clipped = table != null and table.?.isAncestor(message) != 0 and table.?.computeBounds(message, &bounds) != 0;
    if (clipped) sn.pushClip(&bounds);
    defer if (clipped) sn.pop();

    const layout = term.label.getLayout();
    const metrics = layout.getContext().getMetrics(null, null);
    defer metrics.unref();
    const under = pixels(metrics.getUnderlineThickness()) - pixels(metrics.getUnderlinePosition()) + 1;
    const text = std.mem.span(layout.getText());
    const iter = layout.getIter();
    defer iter.free();
    while (true) {
        const part = iter.getLineReadonly() orelse break;
        const first: usize = @intCast(part.f_start_index);
        const from = @max(term.start, first);
        // Not under the space at which the line breaks.
        const to = from + std.mem.trimEnd(u8, text[from..@max(from, @min(term.end, first + @as(usize, @intCast(part.f_length))))], " \n").len;
        if (from < to) {
            var ranges: [*]c_int = undefined;
            var n: c_int = 0;
            part.getXRanges(@intCast(from), @intCast(to), &ranges, &n);
            defer glib.free(ranges);
            const level = at_message.f_y + pixels(iter.getBaseline()) + under;
            for (0..@intCast(n)) |i| wave(sn, color, at_message.f_x + pixels(ranges[2 * i]), level, pixels(ranges[2 * i + 1] - ranges[2 * i]));
        }
        if (iter.nextLine() == 0) break;
    }
}

/// As the terminal draws it, but on a finer grid.
fn wave(sn: *gtk.Snapshot, color: Rgb, x: f64, y: f64, width: f64) void {
    const high = 1.2;
    const period = 6.0;
    const cr = sn.appendCairo(&.{
        .f_origin = .{ .f_x = @floatCast(x - 1), .f_y = @floatCast(y - high - 1) },
        .f_size = .{ .f_width = @floatCast(width + 2), .f_height = 2 * high + 2 },
    });
    defer cr.destroy();
    cr.setSourceRgb(color.r, color.g, color.b);
    cr.setLineWidth(1);
    cr.setLineCap(.round);
    cr.moveTo(x, y);
    var t: f64 = 0.5;
    while (t < width) : (t += 0.5) cr.lineTo(x + t, y + high * @sin(t / period * std.math.tau));
    cr.stroke();
}

/// Clicks on the messages in `content`, of the pane `tv`.
pub fn watch(content: *Widget, tv: *TermView) void {
    // Not a gesture, which ends when the label takes the press for its selection.
    const buttons = gtk.EventControllerLegacy.new();
    buttons.as(gtk.EventController).setPropagationPhase(.capture);
    _ = gtk.EventControllerLegacy.signals.event.connect(buttons, *TermView, &clicked, tv, .{});
    content.addController(buttons.as(gtk.EventController));
    const motion = gtk.EventControllerMotion.new();
    _ = gtk.EventControllerMotion.signals.motion.connect(motion, *TermView, &moved, tv, .{});
    content.addController(motion.as(gtk.EventController));
}

fn at(content: *Widget, label: *gtk.Label, x: f64, y: f64) ?usize {
    const terms = (Message.of(label) orelse return null).terms orelse return null;
    var byte: c_int = 0;
    var trailing: c_int = 0;
    if (!passages.layoutIndex(content, label, x, y, &byte, &trailing)) return null;
    for (terms.list.items) |term| if (term.label == label and byte >= term.start and byte < term.end) return term.entry;
    return null;
}

/// Where the button went down, on the one pointer that there is.
var down: ?selection.Point = null;

fn clicked(controller: *gtk.EventControllerLegacy, event: *gdk.Event, tv: *TermView) callconv(.c) c_int {
    const kind = event.getEventType();
    if (kind != .button_press and kind != .button_release) return 0;
    const from = down;
    down = null;
    var to: selection.Point = undefined;
    if (@as(*gdk.ButtonEvent, @ptrCast(event)).getButton() != 1 or event.getPosition(&to.x, &to.y) == 0) return 0;
    if (kind == .button_press) {
        if (!event.getModifierState().shift_mask) down = to;
        return 0;
    }
    const content = controller.as(gtk.EventController).getWidget() orelse return 0;
    const start = from orelse return 0;
    const r = Agent.of(tv) orelse return 0;
    // A drag selects.
    if (r.retired or @max(@abs(to.x - start.x), @abs(to.y - start.y)) >= 4) return 0;
    const p = to.relative(content) orelse return 0;
    const label = passages.pickedLabel(content, p.x, p.y) orelse return 0;
    if (at(content, label, p.x, p.y)) |entry| r.composer.dispatch("term", entry);
    return 0;
}

fn moved(motion: *gtk.EventControllerMotion, x: f64, y: f64, _: *TermView) callconv(.c) void {
    const content = motion.as(gtk.EventController).getWidget() orelse return;
    const label = passages.pickedLabel(content, x, y) orelse return;
    const message = Message.of(label) orelse return;
    if (message.terms == null or label.getCurrentUri() != null) return;
    const name: [:0]const u8 = if (at(content, label, x, y) != null) "pointer" else "text";
    const w = label.as(Widget);
    if (w.getCursor()) |cursor| if (cursor.getName()) |now| if (std.mem.orderZ(u8, now, name) == .eq) return;
    w.setCursorFromName(name);
}
