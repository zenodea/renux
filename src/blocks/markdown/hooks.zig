//! Optional host actions for the native renderer. Callbacks borrow their arguments.
const gtk = @import("gtk");
const syntax = @import("syntax.zig");

/// One-shot source position, filled synchronously while constructing the page.
pub const SourceJump = struct {
    line: u32,
    label: ?*gtk.Label = null,
    byte: usize = 0,
};

pub const Hooks = struct {
    /// Makes the box of the page. It has room of 14 between its blocks.
    box: ?*const fn () *gtk.Box = null,
    /// The page is in the font for code already, so code inside its sentences keeps that font.
    same_font: bool = false,
    jump: ?*SourceJump = null,
    first_line: usize = 1,
    ctx: ?*anyopaque = null,
    media_left: ?*usize = null,
    syntax_left: ?*usize = null,
    link: ?*const fn (?*anyopaque, []const u8) void = null,
    /// A web page. It opens on the desktop if this returns false.
    web: ?*const fn (?*anyopaque, []const u8) bool = null,
    /// If present, the host decides which links to render and handles all of them.
    accepts_link: ?*const fn ([]const u8) bool = null,
    /// Comments are matched with a terminal's text, which shows formulas as their source.
    /// Otherwise with the Markdown host's, see `math.estimate`.
    plain_quotes: bool = false,
    /// Text that was written line by line keeps its lines.
    keep_lines: bool = false,
    media: ?*const fn (?*anyopaque, []const u8, []const u8, []const u8) *gtk.Widget = null,
    /// How inline code begins, in place of the usual gray background.
    code_style: ?[*:0]const u8 = null,
    /// Colors that go before the app's own in blocks of code.
    syntax: ?*const syntax.Colors = null,
};
