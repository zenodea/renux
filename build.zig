const std = @import("std");

// Where the Browser's helper is installed. The packaging scripts and the Browser's GUI test read
// this line. A new number leaves the old folder to a Renux that is still running.
const browser_dir = "lib/renux/browser-v9";

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    const mod = b.createModule(.{
        .root_source_file = b.path("src/main.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });

    // The version, from build.zig.zon, and whether the development hooks are built in:
    // `-Ddev` adds the test script, screenshots and the frame log, which releases leave out.
    const dev = b.option(bool, "dev", "Build in the development hooks (RENUX_SCRIPT, RENUX_SHOT, RENUX_PERF)") orelse false;
    const all = b.option(bool, "all", "Install all supported Rex blocks") orelse false;
    const chromium = b.option(bool, "chromium", "Install Browser (Linux, requires wlroots 0.20)") orelse (all and target.result.os.tag == .linux);
    const markdown = b.option(bool, "markdown", "Install the Markdown block") orelse all;
    const nvim = b.option(bool, "nvim", "Install the Nvim block") orelse all;
    const yazi = b.option(bool, "yazi", "Install the Yazi block") orelse all;
    const lazygit = b.option(bool, "lazygit", "Install the Lazygit block") orelse all;
    const system = b.option(bool, "system", "Install the System block") orelse all;
    const rip = b.option(bool, "rip", "Install the rip agent block") orelse all;
    const blocks = b.fmt("{s}{s}{s}{s}{s}{s}{s}", .{
        if (chromium) "Browser " else "", if (markdown) "Markdown " else "",
        if (nvim) "Nvim " else "",        if (yazi) "Yazi " else "",
        if (lazygit) "Lazygit " else "",  if (system) "System " else "",
        if (rip) "Rip " else "",
    });
    if (chromium and target.result.os.tag != .linux) std.process.fatal("-Dchromium=true only works on Linux; leave it out to build for {t}", .{target.result.os.tag});
    const options = b.addOptions();
    options.addOption(bool, "chromium", chromium);
    options.addOption([]const u8, "browser_dir", browser_dir);
    options.addOption(bool, "markdown", markdown);
    options.addOption(bool, "rip", rip);
    options.addOption([]const u8, "blocks", std.mem.trimEnd(u8, blocks, " "));
    options.addOption([]const u8, "version", @import("build.zig.zon").version);
    options.addOption(bool, "dev", dev);
    options.addOption([]const u8, "cursor_smear", @embedFile("data/shaders/cursor-smear.glsl"));
    mod.addOptions("build_options", options);

    const gobject = b.dependency("gobject", .{ .target = target, .optimize = optimize });
    inline for (.{
        .{ "adw", "adw1" },
        .{ "gdk", "gdk4" },
        .{ "gio", "gio2" },
        .{ "glib", "glib2" },
        .{ "gobject", "gobject2" },
        .{ "gtk", "gtk4" },
        .{ "pango", "pango1" },
        .{ "pangocairo", "pangocairo1" },
        .{ "cairo", "cairo1" },
        .{ "gsk", "gsk4" },
        .{ "glibunix", "glibunix2" },
        .{ "rsvg", "rsvg2" },
        .{ "graphene", "graphene1" },
    }) |import| {
        mod.addImport(import[0], gobject.module(import[1]));
    }

    // libghostty-vt through its C API, the same one the Android app uses.
    const ghostty = b.dependency("ghostty", .{ .target = target, .optimize = .ReleaseFast });
    const vt_lib = ghostty.artifact("ghostty-vt-static");
    mod.linkLibrary(vt_lib);
    // The installed headers include a generated version.h, so read them from there.
    const vt_header = b.addTranslateC(.{
        .root_source_file = vt_lib.getEmittedIncludeTree().path(b, "ghostty/vt.h"),
        .target = target,
        .optimize = optimize,
    });
    vt_header.addIncludePath(vt_lib.getEmittedIncludeTree());
    vt_header.defineCMacro("GHOSTTY_STATIC", "");
    mod.addImport("vtc", vt_header.createModule());

    const md_header = b.addTranslateC(.{
        .root_source_file = b.path("src/blocks/markdown/md4c.h"),
        .target = target,
        .optimize = optimize,
    });
    md_header.linkSystemLibrary("md4c", .{});
    mod.addImport("md4c", md_header.createModule());
    mod.linkSystemLibrary("md4c", .{});

    const syntax_header = b.addTranslateC(.{
        .root_source_file = b.path("src/blocks/markdown/syntax.h"),
        .target = target,
        .optimize = optimize,
    });
    syntax_header.linkSystemLibrary("tree-sitter", .{});
    mod.addImport("tree_sitter", syntax_header.createModule());
    mod.linkSystemLibrary("tree-sitter", .{});

    // OpenGL through libepoxy, for custom shaders.
    const gl_header = b.addTranslateC(.{
        .root_source_file = b.path("src/terminal/gl.h"),
        .target = target,
        .optimize = optimize,
    });
    mod.addImport("gl", gl_header.createModule());
    mod.linkSystemLibrary("epoxy", .{});

    const exe = b.addExecutable(.{ .name = "renux", .root_module = mod });
    b.installArtifact(exe);

    if (target.result.os.tag == .linux) {
        if (chromium) {
            const pane = b.createModule(.{ .target = target, .optimize = optimize, .link_libc = true });
            pane.addCSourceFiles(.{
                .root = b.path("src/blocks/web"),
                .files = &.{ "pane.c", "input.c", "clipboard.c", "surface.c" },
                .flags = &.{ "-std=gnu17", "-DWLR_USE_UNSTABLE" },
            });
            const libs = [_][]const u8{ "wlroots-0.20", "gtk4", "gio-unix-2.0", "wayland-server", "wayland-protocols", "xkbcommon", "libdrm", "pixman-1", "libjpeg", "libpng" };
            const check = b.addSystemCommand(&.{ "pkg-config", "--print-errors", "--exists" });
            check.setName("check Browser dependencies (use -Dchromium=false to build without Browser)");
            check.addArgs(&libs);
            for (libs) |lib| pane.linkSystemLibrary(lib, .{});
            if (b.runFallible(&.{ "pkg-config", "--exists", "gtk4-x11", "xkbcommon-x11", "x11-xcb" }, .{}) == .success) {
                pane.addCMacro("RENUX_X11_KEYMAP", "1");
                pane.linkSystemLibrary("xkbcommon-x11", .{ .use_pkg_config = .force });
                pane.linkSystemLibrary("x11-xcb", .{ .use_pkg_config = .force });
            }
            const so = b.addLibrary(.{ .name = "pane", .linkage = .dynamic, .root_module = pane });
            so.step.dependOn(&check.step);
            const dir = browser_dir ++ "/";
            b.getInstallStep().dependOn(&b.addInstallFile(so.getEmittedBin(), dir ++ "pane.so").step);
            inline for (.{
                "tabs.py",                    "native.py",            "downloads.py",          "mirror.py",                "surface.py",
                "extension/manifest.json",    "extension/worker.js",  "extension/document.js", "extension/diagnostics.js", "extension/devtools_page.html",
                "extension/devtools_page.js", "extension/editing.js",
            }) |name|
                b.installFile("src/blocks/web/" ++ name, dir ++ name);
            inline for (.{ "__init__.py", "runtime.py", "actions.py" }) |name|
                b.installFile("scripts/rex_blocks/web/" ++ name, dir ++ "web/" ++ name);
        }

        const launcher = b.createModule(.{
            .root_source_file = b.path("src/single_launch.zig"),
            .target = target,
            .optimize = optimize,
            .link_libc = true,
        });
        launcher.addImport("gio", gobject.module("gio2"));
        launcher.addImport("glib", gobject.module("glib2"));
        b.installArtifact(b.addExecutable(.{ .name = "renux-single", .root_module = launcher }));

        const single = b.addSystemCommand(&.{ "xvfb-run", "-a", "python3", "scripts/test-single.py" });
        single.step.dependOn(b.getInstallStep());
        single.addDirectoryArg2(.{ .relative = .{ .base = .install_bin } }, .{ .suffix = "/renux", .make_absolute = true });
        b.step("test-single", "Test standalone launches against isolated Rex and D-Bus").dependOn(&single.step);
    }

    // The app icon and desktop entry, where Linux desktops look for them.
    b.installFile("data/icons/dev.renux.svg", "share/icons/hicolor/scalable/apps/dev.renux.svg");
    b.installFile("data/icons/dev.renux.png", "share/icons/hicolor/512x512/apps/dev.renux.png");
    // The entry names the program by its full path: a desktop's own PATH often leaves out
    // ~/.local/bin, where a build installed with `-p ~/.local` puts it.
    const desktop = b.addSystemCommand(&.{ "sed", "-e" });
    desktop.addDirectoryArg2(.{ .relative = .{ .base = .install_bin } }, .{ .prefix = "s|^Exec=renux$|Exec=", .suffix = "/renux|", .make_absolute = true });
    desktop.addFileArg(b.path("data/dev.renux.desktop"));
    const desktop_file = desktop.captureStdOut(.{ .basename = "dev.renux.desktop" });
    b.getInstallStep().dependOn(&b.addInstallFile(desktop_file, "share/applications/dev.renux.desktop").step);
    // What software centers show, and the license.
    b.installFile("data/dev.renux.metainfo.xml", "share/metainfo/dev.renux.metainfo.xml");
    b.installFile("LICENSE", "share/licenses/renux/LICENSE");
    // Nerd Font symbols, so icons in prompts show with any font.
    b.installFile("data/fonts/SymbolsNerdFontMono-Regular.ttf", "share/renux/fonts/SymbolsNerdFontMono-Regular.ttf");
    b.installFile("data/fonts/SymbolsNerdFont-LICENSE.txt", "share/renux/fonts/SymbolsNerdFont-LICENSE.txt");
    // The shaders that come with Renux, chosen by name in Settings.
    b.installDirectory(.{ .source_dir = b.path("data/shaders"), .install_dir = .prefix, .install_subdir = "share/renux/shaders", .include_extensions = &.{".glsl"} });
    if (blocks.len != 0) {
        const src = "scripts/rex_blocks/";
        const dest = "share/renux/rex_blocks/";
        // An older install in this prefix may still contain deselected modules.
        const manifest = b.addWriteFiles().add("blocks.txt", blocks);
        b.getInstallStep().dependOn(&b.addInstallFile(manifest, dest ++ "blocks.txt").step);
        inline for (.{ "plugin.py", "setup_native.py", "common.py", "SKILL.md" }) |name|
            b.installFile(src ++ name, dest ++ name);
        inline for (.{ "web", "markdown", "nvim" }, .{ chromium, markdown or rip, nvim }) |dir, enabled| {
            if (enabled) b.installDirectory(.{ .source_dir = b.path(src ++ dir), .install_dir = .prefix, .install_subdir = dest ++ dir, .include_extensions = &.{ ".py", "render.mjs" } });
        }
        inline for (.{ "browser.py", "yazi.py", "lazygit.py", "system.py", "rip.py", "package.json", "package-lock.json" }, .{ chromium, yazi, lazygit, system, rip, markdown or rip, markdown or rip }) |name, enabled| {
            if (enabled) b.installFile(src ++ name, dest ++ name);
        }
    }
    // Fontconfig takes the bundled font on Linux.
    if (target.result.os.tag != .macos) mod.linkSystemLibrary("fontconfig", .{});
    // Draws PDF pages for the file peek.
    if (target.result.os.tag != .macos) mod.linkSystemLibrary("poppler-glib", .{});
    // Says which parts of a see-through window the desktop blurs (`platform/wayland.zig`).
    if (target.result.os.tag != .macos) mod.linkSystemLibrary("wayland-client", .{});

    // On a Mac (only used for development) Zig's linker names a library once for every binding
    // module that links it, and dyld refuses such a binary. So there the binding modules link
    // nothing and the app links each library once.
    if (target.result.os.tag == .macos) {
        var seen: std.AutoHashMapUnmanaged(*std.Build.Module, void) = .empty;
        unlinkBindings(b.allocator, &seen, mod, gobject.builder);
        // For setting the Dock icon through the Objective-C runtime.
        mod.linkSystemLibrary("objc", .{ .use_pkg_config = .no });
        mod.linkFramework("AppKit", .{});
        // For registering the bundled font with Core Text.
        mod.linkFramework("CoreText", .{});
        mod.linkFramework("CoreFoundation", .{});
        // One pkg-config call, so a library shared by several packages appears once.
        const flags = b.run(&.{ "pkg-config", "--libs", "libadwaita-1", "gtk4", "pangocairo", "librsvg-2.0" });
        var it = std.mem.tokenizeAny(u8, flags, " \n");
        while (it.next()) |flag| {
            if (std.mem.startsWith(u8, flag, "-L")) {
                mod.addLibraryPath(.{ .cwd_relative = flag[2..] });
            } else if (std.mem.startsWith(u8, flag, "-l")) {
                mod.linkSystemLibrary(flag[2..], .{ .use_pkg_config = .no });
            }
        }
    }

    const run = b.addRunArtifact(exe);
    run.step.dependOn(b.getInstallStep());
    run.addPassthruArgs();
    b.step("run", "Run Renux").dependOn(&run.step);

    const tests = b.addTest(.{ .root_module = mod });
    b.step("test", "Run unit tests").dependOn(&b.addRunArtifact(tests).step);

    const upload_tests = b.addTest(.{ .root_module = mod, .filters = &.{"upload integration"} });
    const upload_check = b.addSystemCommand(&.{ "python3", "scripts/test-uploads.py" });
    upload_check.addArtifactArg(upload_tests);
    b.step("test-upload", "Test uploads against a disposable Rex server (needs rex and python3)").dependOn(&upload_check.step);

    const clipboard_tests = b.addTest(.{ .root_module = mod, .filters = &.{"clipboard upload integration"} });
    const clipboard_check = b.addSystemCommand(&.{ "python3", "scripts/test-uploads.py", "--clipboard" });
    clipboard_check.addArtifactArg(clipboard_tests);
    b.step("test-clipboard", "Test clipboard paste in GTK against isolated Rex (needs gtk4-broadwayd)").dependOn(&clipboard_check.step);

    const preview_tests = b.addTest(.{ .root_module = mod, .filters = &.{"preview integration"} });
    const preview_check = b.addSystemCommand(&.{ "python3", "scripts/test-uploads.py", "--preview" });
    preview_check.addArtifactArg(preview_tests);
    b.step("test-preview", "Test downloads and GTK previews against isolated Rex").dependOn(&preview_check.step);

    const fetch_tests = b.addTest(.{ .root_module = mod, .filters = &.{"fetch integration"} });
    const fetch_check = b.addSystemCommand(&.{ "python3", "scripts/test-uploads.py", "--fetch" });
    fetch_check.addArtifactArg(fetch_tests);
    b.step("test-fetch", "Test file and folder downloads against isolated Rex").dependOn(&fetch_check.step);

    const forward_tests = b.addTest(.{ .root_module = mod, .filters = &.{"forward integration"} });
    const forward_check = b.addSystemCommand(&.{ "python3", "scripts/test-forwards.py" });
    forward_check.addArtifactArg(forward_tests);
    b.step("test-forward", "Test TCP forwards against isolated Rex (needs rex, curl and python3)").dependOn(&forward_check.step);
}

/// Clears what the binding modules link. The bindings import each other, so it tracks what it saw.
fn unlinkBindings(
    gpa: std.mem.Allocator,
    seen: *std.AutoHashMapUnmanaged(*std.Build.Module, void),
    m: *std.Build.Module,
    bindings: *std.Build,
) void {
    for (m.import_table.values()) |dep| {
        if (dep.owner != bindings) continue;
        if ((seen.getOrPut(gpa, dep) catch @panic("OOM")).found_existing) continue;
        dep.link_objects.clearRetainingCapacity();
        unlinkBindings(gpa, seen, dep, bindings);
    }
}
