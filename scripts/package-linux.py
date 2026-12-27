#!/usr/bin/env python3
"""Package a staged Renux build for x86-64 Linux. See packaging/README.md."""
import argparse
import os
from pathlib import Path
import re
import shutil
import subprocess
import tempfile


REPO = Path(__file__).resolve().parents[1]
# build.zig names the Browser's folder.
BROWSER = Path(re.search(r'^const browser_dir = "(lib/renux/browser-v\d+)";$',
                         (REPO / 'build.zig').read_text(), re.MULTILINE)[1])
PLUGIN = Path('share/renux/rex_blocks')
PANE = BROWSER / 'pane.so'
BINARIES = ('bin/renux', 'bin/renux-single', PANE)


def files():
    # Never walk the install prefix: it may also contain user data or old builds.
    yield from BINARIES
    yield 'share/licenses/renux/LICENSE'
    yield 'share/icons/hicolor/scalable/apps/dev.renux.svg'
    yield 'share/icons/hicolor/512x512/apps/dev.renux.png'
    yield 'share/metainfo/dev.renux.metainfo.xml'
    yield 'share/renux/fonts/SymbolsNerdFontMono-Regular.ttf'
    yield 'share/renux/fonts/SymbolsNerdFont-LICENSE.txt'
    for shader in (REPO / 'data/shaders').glob('*.glsl'):
        yield Path('share/renux/shaders') / shader.name
    for name in ('tabs.py', 'native.py', 'downloads.py', 'mirror.py', 'surface.py',
                 'web/__init__.py', 'web/runtime.py', 'web/actions.py'):
        yield BROWSER / name
    for name in ('manifest.json', 'worker.js', 'document.js', 'diagnostics.js',
                 'devtools_page.html', 'devtools_page.js', 'editing.js'):
        yield BROWSER / 'extension' / name
    for name in ('plugin.py', 'setup_native.py', 'blocks.txt', 'common.py', 'browser.py', 'lazygit.py',
                 'system.py', 'yazi.py', 'rip.py', 'SKILL.md', 'package.json', 'package-lock.json',
                 'nvim/__init__.py', 'nvim/editor.py', 'nvim/ui.py', 'markdown/__init__.py',
                 'markdown/assets.py', 'markdown/document.py', 'markdown/threads.py',
                 'markdown/render.mjs', 'web/__init__.py', 'web/actions.py', 'web/runtime.py',
                 'web/terminal.py'):
        yield PLUGIN / name


def install(prefix, name, target, *, library=False):
    source = (prefix / name).resolve(strict=True)
    # Only the distro libraries may have SONAME links, confined to the library directory.
    valid = source.parent == prefix / 'lib' if library else source == prefix / name
    if not valid or not source.is_file():
        raise SystemExit(f'Not a regular file within {prefix}: {name}')
    if not source.stat().st_size and source.name != '__init__.py':
        raise SystemExit(f'Empty file: {source}')
    target.parent.mkdir(parents=True, exist_ok=True)
    shutil.copyfile(source, target)


def stage(prefix, root):
    for name in files():
        install(prefix, name, root / name)
    # The installed desktop entry has the builder's absolute prefix.
    install(REPO, 'data/dev.renux.desktop', root / 'share/applications/dev.renux.desktop')
    install(REPO, 'third_party/ghostty/LICENSE', root / 'share/licenses/renux/ghostty-LICENSE')
    for name in BINARIES:
        path = root / name
        subprocess.run(['strip', '--strip-unneeded', path], check=True)
        subprocess.run(['patchelf', '--remove-rpath', path], check=True)
        path.chmod(0o755)
    (root / BROWSER / 'native.py').chmod(0o755)
    executable = (root / 'bin/renux').read_bytes()
    if bytes(PANE) not in executable or b'RENUX_SCRIPT' in executable:
        raise SystemExit('Expected a non-development build with Browser enabled')


def bundle(deps, root):
    wlroots = root / BROWSER / 'libwlroots-0.20.so'
    install(deps, 'lib/' + wlroots.name, wlroots, library=True)
    private = {'wlroots0.20': wlroots}
    needed = subprocess.check_output(['patchelf', '--print-needed', wlroots], text=True)
    if 'libliftoff.so.0' in needed.splitlines():
        liftoff = root / BROWSER / 'libliftoff.so.0'
        install(deps, 'lib/' + liftoff.name, liftoff, library=True)
        subprocess.run(['patchelf', '--remove-rpath', liftoff], check=True)
        private['libliftoff'] = liftoff
    for package in private:
        install(deps, f'share/licenses/{package}/LICENSE',
                root / f'share/licenses/renux/{package}-LICENSE')
    # RUNPATH only covers direct dependencies. Chromium must inherit no loader overrides.
    for path in (root / PANE, wlroots):
        subprocess.run(['patchelf', '--set-rpath', '$ORIGIN', path], check=True)
    for name in BINARIES:
        listing = subprocess.check_output(['/lib64/ld-linux-x86-64.so.2', '--list', root / name],
                                          env={}, text=True)
        if name == PANE:
            for path in private.values():
                if f'{path.name} => {path} (' not in listing:
                    raise SystemExit(f'Loader did not select {path}')


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('prefix', type=Path, help='staged install prefix from zig build')
    parser.add_argument('output', type=Path, help='new .tar.gz file, or new directory with --native')
    mode = parser.add_mutually_exclusive_group()
    mode.add_argument('--deps-prefix', type=Path, default=Path('/usr'), help='Arch dependency prefix')
    mode.add_argument('--native', action='store_true', help='stage for a package manager, no private libraries')
    args = parser.parse_args()
    if os.uname().machine != 'x86_64':
        parser.error('Build on an x86-64 Linux host')
    os.umask(0o022)
    with tempfile.TemporaryDirectory(dir=args.output.parent) as tmp:
        root = Path(tmp).resolve() / 'renux'
        stage(args.prefix.resolve(strict=True), root)
        if args.native:
            if args.output.exists():
                raise SystemExit(f'Already exists: {args.output}')
            root.rename(args.output)
        else:
            bundle(args.deps_prefix.resolve(strict=True), root)
            archive = root.parent / 'renux.tar.gz'
            subprocess.run(['tar', '--sort=name', '--numeric-owner', '--owner=0', '--group=0',
                            '--mtime=@0', '-czf', archive, 'renux'], cwd=root.parent, check=True)
            os.link(archive, args.output)


if __name__ == '__main__':
    try:
        main()
    except (OSError, subprocess.CalledProcessError) as error:
        raise SystemExit(str(error))
