//! The selected size belongs to the page, not the toolbar rebuilt after a split.
const std = @import("std");
const gtk = @import("gtk");
const Browser = @import("block.zig").Browser;

pub const Size = struct { width: c_int = 0, height: c_int = 0 };
const presets = [_]struct { name: [:0]const u8, icon: [:0]const u8, size: Size }{
    .{ .name = "Fit to pane", .icon = "zoom-fit-best-symbolic", .size = .{} },
    .{ .name = "Desktop", .icon = "video-display-symbolic", .size = .{ .width = 1440, .height = 900 } },
    .{ .name = "Tablet", .icon = "tablet-symbolic", .size = .{ .width = 768, .height = 1024 } },
    .{ .name = "iPhone", .icon = "phone-symbolic", .size = .{ .width = 393, .height = 852 } },
    .{ .name = "Android", .icon = "phone-symbolic", .size = .{ .width = 360, .height = 800 } },
};

pub const Picker = struct {
    menu: *gtk.MenuButton,
    buttons: [presets.len]*gtk.Button = undefined,
    checks: [presets.len]*gtk.Widget = undefined,
    width: *gtk.Entry,
    height: *gtk.Entry,
    apply: *gtk.Button,

    pub fn attach(p: *Picker, b: *Browser, bar: *gtk.Box) void {
        p.* = .{ .menu = gtk.MenuButton.new(), .width = gtk.Entry.new(), .height = gtk.Entry.new(), .apply = gtk.Button.newWithLabel("Apply") };
        const menu = p.menu.as(gtk.Widget);
        menu.addCssClass("flat");
        menu.setValign(.center);
        bar.append(menu);
        const pop = gtk.Popover.new();
        pop.setHasArrow(0);
        pop.as(gtk.Widget).setHalign(.end);
        @import("../../ui/popmotion.zig").attach(pop);
        p.menu.setPopover(pop);
        const list = gtk.Box.new(.vertical, 2);
        list.as(gtk.Widget).addCssClass("viewport-list");
        pop.setChild(list.as(gtk.Widget));
        heading(list, "Viewport size", "CSS pixels");
        for (presets, 0..) |preset, i| {
            const btn = gtk.Button.new();
            p.buttons[i] = btn;
            btn.as(gtk.Widget).addCssClass("flat");
            const row = gtk.Box.new(.horizontal, 10);
            row.append(gtk.Image.newFromIconName(preset.icon.ptr).as(gtk.Widget));
            const name = gtk.Label.new(preset.name.ptr);
            name.setXalign(0);
            name.as(gtk.Widget).setHexpand(1);
            row.append(name.as(gtk.Widget));
            if (preset.size.width != 0) {
                var buf: [32]u8 = undefined;
                const dimensions = std.fmt.bufPrintSentinel(&buf, "{d} × {d}", .{ preset.size.width, preset.size.height }, 0) catch unreachable;
                const label = gtk.Label.new(dimensions.ptr).as(gtk.Widget);
                label.addCssClass("dim-label");
                row.append(label);
            }
            p.checks[i] = gtk.Image.newFromIconName("object-select-symbolic").as(gtk.Widget);
            row.append(p.checks[i]);
            btn.setChild(row.as(gtk.Widget));
            _ = gtk.Button.signals.clicked.connect(btn, *Browser, &choose, b, .{});
            list.append(btn.as(gtk.Widget));
        }
        heading(list, "Custom", "240–3840 px");
        const fields = gtk.Box.new(.horizontal, 6);
        for ([_]*gtk.Entry{ p.width, p.height }, [_][*:0]const u8{ "Width", "Height" }) |entry, label| {
            if (entry == p.height) fields.append(gtk.Label.new("×").as(gtk.Widget));
            entry.setPlaceholderText(label);
            entry.as(gtk.Accessible).updateProperty(.label, label, @as(c_int, -1));
            entry.setInputPurpose(.digits);
            entry.as(gtk.Editable).setWidthChars(6);
            entry.as(gtk.Editable).setMaxWidthChars(6);
            entry.setMaxLength(5);
            entry.as(gtk.Widget).setHexpand(1);
            _ = gtk.Editable.signals.changed.connect(entry, *Picker, &changed, p, .{});
            _ = gtk.Entry.signals.activate.connect(entry, *Browser, &submit, b, .{});
            fields.append(entry.as(gtk.Widget));
        }
        p.apply.as(gtk.Widget).setSensitive(0);
        _ = gtk.Button.signals.clicked.connect(p.apply, *Browser, &choose, b, .{});
        fields.append(p.apply.as(gtk.Widget));
        list.append(fields.as(gtk.Widget));
        p.sync(b.page.viewport);
    }

    fn heading(list: *gtk.Box, title: [*:0]const u8, hint: [*:0]const u8) void {
        const row = gtk.Box.new(.horizontal, 8);
        row.as(gtk.Widget).addCssClass("viewport-heading");
        const label = gtk.Label.new(title);
        label.as(gtk.Widget).addCssClass("heading");
        label.setXalign(0);
        label.as(gtk.Widget).setHexpand(1);
        row.append(label.as(gtk.Widget));
        const unit = gtk.Label.new(hint).as(gtk.Widget);
        unit.addCssClass("dim-label");
        unit.addCssClass("caption");
        row.append(unit);
        list.append(row.as(gtk.Widget));
    }

    fn sync(p: *Picker, size: Size) void {
        var icon: [*:0]const u8 = "video-display-symbolic";
        var name: [:0]const u8 = "Custom";
        var buf: [96]u8 = undefined;
        for (presets, p.buttons, p.checks) |preset, btn, check| {
            const current = std.meta.eql(size, preset.size);
            if (current) {
                name = preset.name;
                if (size.width != 0) icon = preset.icon.ptr;
            }
            check.setOpacity(if (current) 1 else 0);
            const label = if (preset.size.width == 0)
                std.fmt.bufPrintSentinel(&buf, "{s}{s}", .{ preset.name, if (current) ", current size" else "" }, 0) catch unreachable
            else
                std.fmt.bufPrintSentinel(&buf, "{s}, {d} × {d}{s}", .{ preset.name, preset.size.width, preset.size.height, if (current) ", current size" else "" }, 0) catch unreachable;
            btn.as(gtk.Accessible).updateProperty(.label, label.ptr, @as(c_int, -1));
        }
        const tip: [:0]const u8 = if (size.width == 0) "Viewport size · Fit to pane" else std.fmt.bufPrintSentinel(&buf, "Viewport size · {s} · {d} × {d}", .{ name, size.width, size.height }, 0) catch unreachable;
        p.menu.setIconName(icon);
        p.menu.as(gtk.Widget).setTooltipText(tip.ptr);
        p.menu.as(gtk.Accessible).updateProperty(.label, tip.ptr, @as(c_int, -1));
        if (size.width == 0) p.menu.as(gtk.Widget).removeCssClass("accent") else p.menu.as(gtk.Widget).addCssClass("accent");
        for ([_]*gtk.Entry{ p.width, p.height }, [_]c_int{ size.width, size.height }) |field, value| {
            const text = std.fmt.bufPrintSentinel(&buf, "{d}", .{value}, 0) catch unreachable;
            field.as(gtk.Editable).setText(if (value == 0) "" else text.ptr);
        }
    }

    fn custom(p: *Picker) ?Size {
        return .{ .width = dimension(p.width) orelse return null, .height = dimension(p.height) orelse return null };
    }
    fn changed(_: *gtk.Entry, p: *Picker) callconv(.c) void {
        p.apply.as(gtk.Widget).setSensitive(@intFromBool(p.custom() != null));
    }
    fn submit(_: *gtk.Entry, b: *Browser) callconv(.c) void {
        choose(b.viewport.apply, b);
    }
    fn choose(btn: *gtk.Button, b: *Browser) callconv(.c) void {
        if (!b.visible() or b.page.dialog or b.page.stopped) return;
        const p = &b.viewport;
        const size = for (presets, p.buttons) |preset, row| {
            if (row == btn) break preset.size;
        } else p.custom() orelse return;
        b.page.setViewport(size);
        p.sync(size);
        b.syncViewport();
        p.menu.popdown();
        _ = b.focusTarget().grabFocus();
    }
};

fn dimension(entry: *gtk.Entry) ?c_int {
    const text = std.mem.span(entry.as(gtk.Editable).getText());
    if (text.len > 4 or std.mem.indexOfNone(u8, text, "0123456789") != null) return null;
    const n = std.fmt.parseInt(c_int, text, 10) catch return null;
    return if (n >= 240 and n <= 3840) n else null;
}
