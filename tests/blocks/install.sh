#!/usr/bin/env bash
# Run from the checkout; no Chromium or running Rex required.
set -euo pipefail
root=$(mktemp -d)
trap 'rm -rf "$root"' EXIT
plugin=share/renux/rex_blocks
zig build -p "$root/base"
[[ ! -e $root/base/$plugin && ! -e $root/base/lib/renux/browser-v9 ]]

zig build -Dnvim -Dyazi -p "$root/pair"
[[ ! -e $root/pair/$plugin/markdown && ! -e $root/pair/$plugin/browser.py ]]
(cd "$root/pair/$plugin" && python3 -B -c 'import plugin; assert set(plugin.APPS) == {"dev.renux.nvim", "dev.renux.yazi"}')

zig build -Drip -p "$root/agent"
(cd "$root/agent/$plugin" && python3 -B -c 'import plugin; assert set(plugin.APPS) == {"dev.renux.rip"}')

zig build -Dall -Dchromium=false -p "$root/full"
(cd "$root/full/$plugin" && python3 -B -c 'import plugin; assert len(plugin.APPS) == 6 and plugin.browser is None')
# Reinstall over stale modules: only the new selection should be advertised.
zig build -Dmarkdown -p "$root/full"
(cd "$root/full/$plugin" && python3 -B -c 'import plugin; assert [c["name"] for c in plugin.creators()] == ["dev.renux.markdown"]')
