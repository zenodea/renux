# Local Linux packages

Build on **x86-64 Linux, on the distribution and release you intend to support**.
These are local recipes, not published packages. Use a clean checkout with the Ghostty
submodule, the [Linux build dependencies](../README.md) including wlroots 0.20, Python
3.11+, binutils and `patchelf`. From the checkout root, stage a fresh release build:

```sh
export RENUX_PREFIX="$(mktemp -d)"
zig build -Dall -Doptimize=ReleaseFast -p "$RENUX_PREFIX"
```

The packager copies only the expected files, never the entire prefix. Update the list in
`scripts/package-linux.py` when changing Browser or plugin files. Both package types
include `renux`, `renux-single`, Browser and the Rex plugin. They do not install or
configure Rex, bundle a browser profile or modify user settings. The [rip block](../docs/blocks/rip.md)
shares the Markdown rendering helpers. The `rip` executable is installed separately on
the Rex host; a version without live view support runs in the terminal.

## Extractable archive (Arch Linux)

```sh
scripts/package-linux.py "$RENUX_PREFIX" renux-linux-x86_64.tar.gz
packaging/test-linux.sh "$RENUX_PREFIX"
```

Requires GNU tar and gzip. The archive takes `libwlroots-0.20.so`, and `libliftoff.so.0`
if linked, from `/usr/lib`, with their licenses from `/usr/share/licenses`. To use unpacked
Arch packages instead, append `--deps-prefix /path/to/unpacked/usr` to the first command
and pass `/path/to/unpacked/usr` as the second argument to the test. Only the pane and
wlroots get a private `$ORIGIN` search path. The test checks relocation without starting
any programs from the archive.

This is **not** a universal Linux binary. Use a compatible Arch system with native
Chromium, Python 3.11+, the [runtime libraries](PKGBUILD) other than wlroots, and the
system dependencies of the bundled libraries (including libinput, seatd, libdisplay-info,
Mesa, Vulkan loader and XCB utilities). Check `ldd` on `bin/renux` and
`lib/renux/browser-v9/pane.so` for missing libraries on the destination.

Extract into an unused location and keep the tree together:

```sh
mkdir -p "$HOME/.local/opt"
tar -xzf renux-linux-x86_64.tar.gz -C "$HOME/.local/opt"
"$HOME/.local/opt/renux/bin/renux"
```

Choose **New Block… → Browser** on your local Rex host. If prompted, choose **Enable** to
register [the included plugin](../docs/blocks/README.md#native-blocks). Rex saves its absolute
path, so keep the installation in a stable location. Save work and close the app and plugin
panes before replacing a previous installation. Don't unpack over old files.

## Native packages

Use the staged build **from the target distribution** with system-provided wlroots.
These packages install under `/usr` and leave library resolution to the package manager.

- Arch (`base-devel`): `(cd packaging && makepkg -c)`
- Debian with native `chromium` (CPack, `dpkg-dev`, `file`): set `DEBMAINTAINER` in the
  environment to `Name <email>`, then run `cpack --config packaging/CPackConfig.cmake -G DEB`.
- Fedora (CPack, `rpm-build`): `cpack --config packaging/CPackConfig.cmake -G RPM`.

The Debian and Fedora recipes are unverified on those distributions. The CPack recipes require CMake 3.19+ and use `dpkg-shlibdeps` or RPM dependency
scanning. Before sharing, inspect the package and its dependencies (`pacman -Qip`,
`dpkg-deb -I` or `rpm -qpR`), including the wlroots ABI required by `pane.so`, and test
on a clean target machine. Don't repackage Arch binaries for Debian or Fedora.
