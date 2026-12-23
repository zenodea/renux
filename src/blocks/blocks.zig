//! Attach one native view to a supported Rex block. Other panes keep the terminal.
const std = @import("std");
const gtk = @import("gtk");
const Server = @import("../rex/server.zig").Server;
const TermView = @import("../terminal/termview.zig").TermView;

pub const nvim = @import("nvim/block.zig");
pub const markdown = @import("markdown/block.zig");

pub fn attach(body: *gtk.Overlay, tv: *TermView) void {
    const view = tv.server.sessionView(tv.session_id) orelse return;
    const window = view.windowOf(tv.block_id) orelse return;
    const block = window.findBlock(tv.block_id) orelse return;
    if (std.mem.eql(u8, block.flavor, Server.web_flavor)) return @import("web/block.zig").attach(body, tv);
    if (std.mem.eql(u8, block.flavor, Server.nvim_flavor)) return nvim.attach(body, tv);
    if (std.mem.eql(u8, block.flavor, Server.markdown_flavor)) return markdown.attach(body, tv);
}
