//! A web link that is clicked with Ctrl held opens in a Browser beside its pane.
const std = @import("std");
const gtk = @import("gtk");
const gdk = @import("gdk");
const TermView = @import("../../terminal/termview.zig").TermView;
const Browser = @import("block.zig").Browser;
const webLink = @import("../web_link.zig").valid;

/// Whether Ctrl is down, for a link of GTK's own, which doesn't say how it was clicked.
pub fn held(w: *gtk.Widget) bool {
    const seat = w.getDisplay().getDefaultSeat() orelse return false;
    const keyboard = seat.getKeyboard() orelse return false;
    return keyboard.getModifierState().control_mask;
}

/// Uses the Browser that is already in this tab, so that not every link makes the panes smaller.
/// Returns false if there can be no Browser here, or if this is no web page.
pub fn beside(tv: *TermView, url: []const u8) bool {
    if (!webLink(url) or !tv.server.canCreate(.web)) return false;
    if (near(tv)) |b| b.openLink(url) else tv.server.openBrowser(tv.session_id, tv.block_id, url);
    return true;
}

fn near(tv: *TermView) ?*Browser {
    const session = tv.server.sessionView(tv.session_id) orelse return null;
    const tab = session.windowOf(tv.block_id) orelse return null;
    for (tab.layers) |layer| for (layer.blocks) |block| {
        const pane = @import("../../ui/workspace.zig").shownView(tv.server, block.id) orelse continue;
        const b = switch (pane.view orelse continue) {
            .web => |browser| browser,
            else => continue,
        };
        if (b.takesLinks()) return b;
    };
    return null;
}
