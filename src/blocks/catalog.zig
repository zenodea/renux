//! Every kind of block the pickers can open, described once. The pickers, their settings rows and
//! what Rex is asked to create all come from this table, in its order.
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

    pub fn info(kind: Kind) *const Block {
        return &all[@backingInt(kind)];
    }

    pub fn label(kind: Kind) [:0]const u8 {
        return kind.info().name;
    }

    /// The kind the Renux block plugin makes under this flavor.
    pub fn ofFlavor(flavor: []const u8) ?Kind {
        for (&all) |*block| if (block.flavor) |own| if (std.mem.eql(u8, own, flavor)) return block.kind;
        return null;
    }
};

pub const Icon = enum { terminal, folder, eye, monitor, markdown, program };

pub const Block = struct {
    kind: Kind,
    name: [:0]const u8,
    icon: Icon,
    /// The field in Settings that shows it in the pickers.
    setting: [:0]const u8,
    /// What the Renux block plugin calls it, for a block the plugin makes.
    flavor: ?[]const u8 = null,
    /// Only the plugin can make it. The plugin's other blocks also run in a plain terminal.
    plugin_only: bool = false,
};

pub const all = [_]Block{
    .{ .kind = .terminal, .name = "Terminal", .icon = .terminal, .setting = "picker_terminal" },
    .{ .kind = .yazi, .name = "Yazi", .icon = .program, .setting = "picker_yazi", .flavor = "dev.renux.yazi.browser" },
    .{ .kind = .nvim, .name = "Nvim", .icon = .program, .setting = "picker_nvim", .flavor = nvim_flavor },
    .{ .kind = .lazygit, .name = "Lazygit", .icon = .program, .setting = "picker_lazygit", .flavor = "dev.renux.lazygit.repository" },
    .{ .kind = .files, .name = "File Browser", .icon = .folder, .setting = "picker_files" },
    .{ .kind = .viewer, .name = "Viewer", .icon = .eye, .setting = "picker_viewer" },
    .{ .kind = .markdown, .name = "Markdown", .icon = .markdown, .setting = "picker_markdown", .flavor = markdown_flavor, .plugin_only = true },
    .{ .kind = .system, .name = "System", .icon = .monitor, .setting = "picker_system", .flavor = "dev.renux.system.monitor" },
    .{ .kind = .web, .name = "Browser", .icon = .program, .setting = "picker_web", .flavor = web_flavor, .plugin_only = true },
};

comptime {
    // `Kind.info` finds a block by its place in the table.
    for (std.enums.values(Kind), all) |kind, block| {
        if (block.kind != kind) @compileError("the block table lists " ++ @tagName(block.kind) ++ " where " ++ @tagName(kind) ++ " belongs");
    }
}
