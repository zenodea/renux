#!/usr/bin/env python3
"""Hold the host's headings to the cases that the reader's own test reads too."""
import json
from pathlib import Path
import sys
import unittest

if sys.version_info < (3, 11):
    sys.exit('This suite needs Python 3.11 or newer.')
ROOT = Path(__file__).resolve().parents[3]
sys.path.insert(0, str(ROOT / 'scripts/rex_blocks'))
from markdown import document


class OutlineTests(unittest.TestCase):
    def test_headings_are_the_ones_the_reader_shows(self):
        # The anchors in the file are the reader's alone: the host finds a heading by its title.
        cases = json.loads((ROOT / 'src/blocks/markdown/outline.json').read_text(encoding='utf-8'))
        self.assertTrue(cases)
        for case in cases:
            with self.subTest(case['name']):
                found = [(h['level'], h['heading']) for h in document._headings('\n'.join(case['markdown']))]
                self.assertEqual([(h['level'], h['text']) for h in case['headings']], found)


if __name__ == '__main__':
    unittest.main()
