#!/usr/bin/env python3
"""Facts the app and the host plugin each keep a copy of. Run with python3 -IB tests/blocks/copies.py."""
from math import prod
from pathlib import Path
import re
import unittest

ROOT = Path(__file__).resolve().parents[2]


def found(path, pattern):
    match = re.search(pattern, (ROOT / path).read_text(), re.M | re.S)
    if not match:
        raise AssertionError(f'{path} no longer has the line this test reads: {pattern}')
    return match[1]


class Copies(unittest.TestCase):
    def test_which_files_are_markdown(self):
        # The app decides which links open in the reader. The host decides what the reader accepts.
        app = found('src/terminal/paths.zig', r'pub fn isMarkdown.*?for \(\[_\]\[\]const u8\{(.*?)\}\) \|ext\|')
        host = found('scripts/rex_blocks/markdown/document.py', r'^_EXTENSIONS = \((.*?)\)$')
        names = re.compile(r'''["'](\.[a-z]+)["']''')
        self.assertGreater(len(names.findall(host)), 3)
        self.assertEqual(names.findall(app), names.findall(host))

    def test_largest_file_an_nvim_block_opens(self):
        # The file peek offers "Open in Nvim" only below the size the editor accepts.
        app = found('src/ui/peek.zig', r'^const nvim_limit = ([\d *]+);$')
        host = found('scripts/rex_blocks/nvim/editor.py', r'stat\.size > (\d+)')
        self.assertEqual(prod(int(n) for n in app.split('*')), int(host))


if __name__ == '__main__':
    unittest.main()
