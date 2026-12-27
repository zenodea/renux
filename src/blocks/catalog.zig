//! Blocks Rex can open and the subset offered in the split and window pickers.
const std = @import("std");

pub const nvim_flavor = "dev.renux.nvim.editor";
pub const markdown_flavor = "dev.renux.markdown.document";
pub const web_flavor = "dev.renux.web.browser";

/// `files` is Rex's file browser. `web` is the Chromium pane, which people know as Browser.
pub const Kind = enum {
    terminal,
    yazi,
    nvim,
    lazygit,
    files,
    viewer,
    markdown,
    system,
    web,
    rip,

    pub fn info(kind: Kind) *const Block {
        return &all[@backingInt(kind)];
    }

    pub fn label(kind: Kind) [:0]const u8 {
        return kind.info().name;
    }

    pub fn pickerSetting(comptime kind: Kind) [:0]const u8 {
        return "picker_" ++ @tagName(kind);
    }

    /// The kind the Renux block plugin makes under this flavor.
    pub fn ofFlavor(flavor: []const u8) ?Kind {
        for (&all) |*block| if (block.flavor) |own| if (std.mem.eql(u8, own, flavor)) return block.kind;
        return null;
    }
};

/// The first four visible entries are the main tiles. Markdown opens from a
/// document or preview request, not as an empty pane.
pub const picker = [_]Kind{ .terminal, .rip, .nvim, .web, .yazi, .files, .viewer, .lazygit, .system };

pub const Icon = enum { terminal, folder, eye, monitor, program };

pub const Block = struct {
    kind: Kind,
    name: [:0]const u8,
    icon: Icon = .program,
    /// What the Renux block plugin calls it, for a block the plugin makes.
    flavor: ?[]const u8 = null,
    /// Only the plugin can make it. The plugin's other blocks also run in a plain terminal.
    plugin_only: bool = false,
};

pub const all = [_]Block{
    .{ .kind = .terminal, .name = "Terminal", .icon = .terminal },
    .{ .kind = .yazi, .name = "Yazi", .flavor = "dev.renux.yazi.browser" },
    .{ .kind = .nvim, .name = "Nvim", .flavor = nvim_flavor },
    .{ .kind = .lazygit, .name = "Lazygit", .flavor = "dev.renux.lazygit.repository" },
    .{ .kind = .files, .name = "File Browser", .icon = .folder },
    .{ .kind = .viewer, .name = "Viewer", .icon = .eye },
    .{ .kind = .markdown, .name = "Markdown", .flavor = markdown_flavor, .plugin_only = true },
    .{ .kind = .system, .name = "System", .icon = .monitor, .flavor = "dev.renux.system.monitor" },
    .{ .kind = .web, .name = "Browser", .flavor = web_flavor, .plugin_only = true },
    .{ .kind = .rip, .name = "rip", .flavor = "dev.renux.rip.agent" },
};

comptime {
    // `Kind.info` finds a block by its place in the table.
    for (std.enums.values(Kind), all) |kind, block| {
        if (block.kind != kind) @compileError("the block table lists " ++ @tagName(block.kind) ++ " where " ++ @tagName(kind) ++ " belongs");
    }
}
