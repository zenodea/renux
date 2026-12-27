#!/usr/bin/env bash
# Exercise a real staged build without starting Renux, Rex or Chromium.
set -euo pipefail
package=$(realpath "$(dirname "$0")/../scripts/package-linux.py")
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
"$package" "${1:?pass a staged prefix}" "$tmp/release.tar.gz" --deps-prefix "${2:-/usr}"
cd "$tmp"
tar -xzf release.tar.gz
mv renux 'relocated prefix'
root="$tmp/relocated prefix"
# build.zig names the Browser's folder.
browser=$(sed -n 's|^const browser_dir = "\(lib/renux/browser-v[0-9]*\)";$|\1|p' "$(dirname "$package")/../build.zig")
[[ -n $browser ]] || { echo 'build.zig no longer names the Browser folder' >&2; exit 1; }
plugin=share/renux/rex_blocks
[[ -x $root/bin/renux && -x $root/bin/renux-single && -x $root/$browser/native.py ]]
[[ -s $root/$plugin/plugin.py && -s $root/$plugin/setup_native.py ]]
[[ -z $(find "$root" -type l -print -quit) ]]
grep -Fxq 'Exec=renux' "$root/share/applications/dev.renux.desktop"
env -i /lib64/ld-linux-x86-64.so.2 --list "$root/$browser/pane.so" > deps
grep -Fq "libwlroots-0.20.so => $root/$browser/libwlroots-0.20.so " deps
if grep -Fq libliftoff deps; then
    grep -Fq "libliftoff.so.0 => $root/$browser/libliftoff.so.0 " deps
    [[ -s $root/share/licenses/renux/libliftoff-LICENSE ]]
fi
[[ -s $root/share/licenses/renux/wlroots0.20-LICENSE ]]

# Native packaging must not pick up private libraries, old launchers or unrelated files.
touch "$root/bin/personal" "$root/$plugin/local.py" "$root/$browser/extension/private.json"
"$package" --native "$root" usr
[[ ! -e usr/bin/personal && ! -e usr/$plugin/local.py && ! -e usr/$browser/extension/private.json ]]
[[ ! -e usr/$browser/libwlroots-0.20.so && ! -e usr/$browser/libliftoff.so.0 ]]
[[ -z $(patchelf --print-rpath "usr/$browser/pane.so") ]]

mv "$root/$plugin/setup_native.py" outside
if "$package" --native "$root" bad 2>error; then exit 1; fi
grep -Fq setup_native.py error
ln -s "$tmp/outside" "$root/$plugin/setup_native.py"
if "$package" --native "$root" bad 2>error; then exit 1; fi
grep -Fq 'Not a regular file within' error
[[ ! -e bad ]]
