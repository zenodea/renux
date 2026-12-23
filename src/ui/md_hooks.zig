//! Optional host actions for the native renderer. Callbacks borrow their arguments.
const gtk = @import("gtk");

/// One-shot source position, filled synchronously while constructing the page.
pub const SourceJump = struct {
    line: u32,
    label: ?*gtk.Label = null,
    byte: usize = 0,
};

pub const Hooks = struct {
    jump: ?*SourceJump = null,
    first_line: usize = 1,
    ctx: ?*anyopaque = null,
    media_left: ?*usize = null,
    syntax_left: ?*usize = null,
    link: ?*const fn (?*anyopaque, []const u8) void = null,
    media: ?*const fn (?*anyopaque, []const u8, []const u8, []const u8) *gtk.Widget = null,
};
