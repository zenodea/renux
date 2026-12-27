#!/usr/bin/env python3
"""Exercise Markdown comment methods without a live Rex server or user state."""
from concurrent.futures import ThreadPoolExecutor
import json
import os
from pathlib import Path
import sys
import tempfile
import time
import unittest
from unittest.mock import patch

if sys.version_info < (3, 11):
    sys.exit('This suite needs Python 3.11 or newer.')
sys.path.insert(0, str(Path(__file__).resolve().parents[3] / 'scripts/rex_blocks'))
from markdown import document, threads


class CommentTests(unittest.TestCase):
    def setUp(self):
        root = Path(self.enterContext(tempfile.TemporaryDirectory())).resolve()  # /var is a symlink on macOS.
        self.enterContext(patch.dict(os.environ, HOME=str(root), XDG_STATE_HOME=str(root / 'state')))
        self.state = root / 'state/renux/markdown'
        self.project = root / 'project'
        self.project.mkdir()
        self.file = self.project / 'README.md'
        self.source = '# Plan\n\nSee **the** [guide](https://example.test).\nNext step.\n'
        self.file.write_text(self.source)
        self.doc = dict(cwd=str(self.project), path=str(self.file), markdown=self.source, revision='one')
        self.block = root / 'block'
        self.other = root / 'other'
        self.block.mkdir(mode=0o700)
        self.other.mkdir(mode=0o700)
        self.api = threads.Threads(self.block, self.project)
        self.note = dict(quote='See the guide', text='Needs a link', context='Plan')

    def call(self, method='comments', **args):
        return self.api.call(method, args, self.doc)

    def test_share_reopen_retry_and_resolve(self):
        self.assertEqual(self.call()['comments'], [])
        self.assertEqual(list(self.state.iterdir()), [])
        result = self.call('comment', **self.note, revision='one')
        cid = result['comments'][0]['id']
        self.assertEqual(result['comments'], [dict(self.note, id=cid, detached=False, resolved=False, replies=[],
                                                   created=result['comments'][0]['created'])])
        self.assertEqual(self.call(version=result['version']), {'version': result['version']})
        self.assertEqual(self.call('comment', **self.note), result)
        self.assertEqual(self.call('publish', notes=[self.note, self.note]), result)
        self.api = threads.Threads(self.other, self.project)
        self.assertEqual(self.call(), result)
        now = int(time.time())
        # 16 seconds: the app gave up after 15 and the person sent the reply again.
        for later, count in ((0, 1), (1, 1), (16, 1), (60, 2)):
            with patch('time.time', return_value=now + later):
                reply = self.call('reply', id=cid, text='Added.')
            self.assertEqual([r['text'] for r in reply['comments'][0]['replies']], ['Added.'] * count)
        self.assertEqual(self.call(version=result['version']), reply)
        self.assertTrue(self.call('resolve', id=cid)['comments'][0]['resolved'])
        self.assertEqual(self.call('resolve', id=cid, resolved=False), reply)
        self.assertEqual(list(self.project.iterdir()), [self.file])
        self.assertEqual(self.file.read_text(), self.source)
        self.assertEqual(self.state.stat().st_mode & 0o777, 0o700)
        [saved] = self.state.iterdir()
        self.assertEqual(saved.stat().st_mode & 0o777, 0o600)
        self.assertNotIn('Next step', saved.read_text())

    def test_document_scope_and_inline_lifetime(self):
        result = self.call('comment', **self.note)
        cid = result['comments'][0]['id']
        outer = threads.Threads(self.other, self.project.parent)
        self.assertEqual(outer.call('comments', {}, dict(self.doc, cwd=str(self.project.parent)))['comments'],
                         result['comments'])
        for path in (str(self.project / 'other.md'), None):
            self.doc['path'] = path
            self.assertEqual(self.call()['comments'], [])
            with self.assertRaises(ValueError):
                self.call('reply', id=cid, text='Wrong document')
        inline = self.call('comment', **self.note)
        self.assertEqual(threads.Threads(self.block, self.project).call('comments', {}, self.doc), inline)
        self.assertEqual(threads.Threads(self.other, self.project).call('comments', {}, self.doc)['comments'], [])
        self.doc['path'] = str(self.file)
        self.assertEqual(self.call(), result)
        for wrong in [dict(self.doc, cwd='/'), dict(self.doc, path=str(self.project / '../other.md'))]:
            with self.assertRaises(ValueError):
                self.api.call('comment', self.note, wrong)

    def test_inline_replacements_do_not_inherit_feedback(self):
        self.doc.update(path=None, inline_id='../../first')
        saved = self.call('comment', **self.note)
        self.doc.update(inline_id='second')
        self.assertEqual(self.call()['comments'], [])
        with self.assertRaises(ValueError):
            self.call('reply', id=saved['comments'][0]['id'], text='Wrong page')
        self.call('comment', **self.note)
        self.doc.update(inline_id='../../first')
        self.assertEqual(self.call(), saved)
        files = list((self.block / 'markdown').iterdir())
        self.assertEqual(len(files), 2)
        for file in files:
            self.assertRegex(file.name, r'^[0-9a-f]{64}\.json$')

    def test_nested_heading_and_generated_footnotes(self):
        self.doc['markdown'] = ('# Unique **nested *heading***\n\n`[^a]` Body[^b] and more[^a].\n\n'
                                '```\n[^a]: code only\n```\n\n[^a]: First **definition**.\n'
                                '[^b]: Second definition\n    continued here.\n')
        title = 'Unique nested heading'
        notes = [dict(quote=q, context=h, text='Note') for h, q in [
            (title, title), (title, 'Body[1] and more[2].'), ('Footnotes', 'First definition.'),
            ('Footnotes', 'Second definition continued here.'), (title, 'First definition.'),
            ('Footnotes', 'definition'), ('Footnotes', 'code only')]]
        result = self.call('publish', notes=notes)
        self.assertEqual([c['detached'] for c in result['comments']], [False] * 4 + [True] * 3)
        self.doc.update(revision='two', markdown='# Other\nBody[1] and more[2].\nFirst definition.')
        self.assertTrue(all(c['detached'] for c in self.call()['comments']))

    def test_outline_and_comment_context_use_the_displayed_title(self):
        self.doc['markdown'] = ('\ufeff---\r\n# Not a heading\r\ntitle: Preview\r\n...\r\n'
                                'First[^b].\n\n# \\# \\*Literal\\* &#x26; `&amp;`[^a]\n\n'
                                'Body\n\n[^a]: Second\n[^b]: First\n')
        title = '# *Literal* & &amp;[2]'
        self.assertEqual(list(document._headings(self.doc['markdown'])), [dict(heading=title, level=1, line=7)])
        result = self.call('comment', quote='Body', text='Keep', context=title)
        self.assertFalse(result['comments'][0]['detached'])
        self.assertEqual(list(document._headings('---\nOrdinary text\n---\n')),
                         [dict(heading='Ordinary text', level=2, line=2)])

    def test_long_lines_do_not_stall_the_plugin(self):
        # Every pane waits while one of these runs, so none may slow down with the square of a line's length.
        for line in ('# ' + '<a ' * 33000, '# a' + ' ' * 100000 + 'b', '- ## a' + ' ' * 100000 + 'b'):
            start = time.monotonic()
            list(document._headings(line))
            threads._sections(line)
            self.assertLess(time.monotonic() - start, 1, line[:8])

    def test_inline_math_wrappers_and_comments(self):
        self.doc['markdown'] = ('<!--\n# Hidden\n-->\n# Area $x^2$\n\nVisible text.\n\n'
                                '# <span class="badge"><a href="#area">Value</a></span><!-- hidden -->\n'
                                '**$\\pi x_{12} < y^{-3}$** and `$x^2$`\n\n'
                                '# `<!-- literal -->` and `<span>`\n```html\n<!-- example -->\n```')
        self.assertEqual([(h['heading'], h['line']) for h in document._headings(self.doc['markdown'])],
                         [('Area x²', 4), ('Value', 8), ('<!-- literal --> and <span>', 11)])
        notes = [dict(quote=q, context=h, text='Note') for h, q in [
            ('Area x²', 'Visible text.'), ('Value', 'π x₁₂ < y⁻³ and $x^2$'), ('', '<!-- example -->')]]
        self.assertFalse(any(c['detached'] for c in self.call('publish', notes=notes)['comments']))

    def test_reanchor_only_unique_rendered_passages(self):
        raw = dict(self.note, quote='See **the** [guide](https://example.test).\nNext step.')
        notes = [raw, self.note, dict(quote='See the guide', text='Anywhere'),
                 dict(quote='https://example.test', text='Not visible')]
        result = self.call('publish', notes=notes)
        self.assertEqual(result['comments'][0]['quote'], 'See the guide. Next step.')
        self.assertEqual([c['detached'] for c in result['comments']], [False, False, False, True])
        self.doc.update(revision='two', markdown='Plan\n====\nSee\t the   guide. Next step.\n# Other\nSee the guide')
        changed = self.call(version=result['version'])
        self.assertEqual([c['detached'] for c in changed['comments']], [False, False, True, True])
        self.doc.update(revision='three', markdown='# Other\nSee the guide')
        self.assertEqual([c['detached'] for c in self.call()['comments']], [True, True, False, True])
        self.doc.update(revision='four', markdown=self.source)
        self.assertEqual(self.call()['comments'], result['comments'])

    def test_multi_paragraph_and_heading_boundaries(self):
        self.doc['markdown'] = '# Plan\n\nOne **two**.\n\nThree.\n\n## Costs\n\nFour.\n\n## Plan\nFive.'
        notes = [dict(quote=q, context='Plan', text='Note') for q in (
            'two.\n\nThree.', 'Three.\nCosts\nFour.', 'Costs Four.', 'Three. Plan Five.')]
        result = self.call('publish', notes=notes)
        self.assertEqual([c['detached'] for c in result['comments']], [False, False, True, True])
        self.doc.update(revision='two', markdown='# Plan\nOne two.\n\nThree.\n\nOne two. Three.')
        self.assertTrue(all(c['detached'] for c in self.call()['comments']))

    def test_literal_code_and_overlapping_matches(self):
        self.doc['markdown'] = ('# A &amp; B\n```\n# Not a heading\nx * y * z\n```\n\naaaa\n'
                                'Press <kbd>Enter</kbd><br>then `&amp;`.')
        notes = [dict(quote=q, text='Note', context='A & B')
                 for q in ['A & B', 'x * y * z', 'aaa', 'Press Enter then &amp;.']]
        self.assertEqual([c['detached'] for c in self.call('publish', notes=notes)['comments']],
                         [False, False, True, False])

    def test_stale_invalid_and_oversized_writes_are_atomic(self):
        result = self.call('comment', **self.note)
        cid = result['comments'][0]['id']
        for method, args in [('comment', self.note), ('publish', {'notes': [self.note]}), ('comments', {})]:
            with self.assertRaises(ValueError):
                self.call(method, **args, revision='old')
        self.assertEqual(self.call('resolve', id=cid, resolved=False, revision='old'), result)
        for method, args in [('unknown', {}), ('comments', {'path': 'other.md'}), ('comment', None),
                             ('comment', dict(self.note, quote=' ')), ('comment', dict(self.note, text='\udfff')),
                             ('comment', dict(self.note, text='\x1b[2J')), ('reply', dict(id=cid, text='x' * 4097)),
                             ('resolve', dict(id=cid, resolved=1)), ('publish', {'notes': [self.note] * 65}),
                             ('publish', {'notes': [dict(self.note, text='ok'), dict(self.note, id=cid)]}),
                             ('publish', {'notes': [dict(self.note, text=str(i) + '🌐' * 4094) for i in range(5)]})]:
            with self.subTest(method=method), self.assertRaises(ValueError):
                self.api.call(method, args, self.doc)
        self.assertEqual(self.call(), result)

    def test_concurrent_blocks_merge_and_deduplicate(self):
        cid = self.call('comment', **self.note)['comments'][0]['id']

        def reply(i):
            api = threads.Threads(self.other, self.project)
            api.call('reply', {'id': cid, 'text': str(i)}, self.doc)

        with ThreadPoolExecutor(max_workers=4) as pool:
            list(pool.map(reply, list(range(8)) * 2))
        self.assertCountEqual([r['text'] for r in self.call()['comments'][0]['replies']], map(str, range(8)))

    def test_repeated_quotes_keep_their_place(self):
        self.doc['markdown'] = '# A\nTODO one\n# B\nx\n# A\nTODO two\n'
        note = dict(quote='TODO', context='A', text='Which?')
        self.assertTrue(self.call('comment', **note)['comments'][0]['detached'])
        result = self.call('publish', notes=[dict(note, occurrence=2), dict(note, occurrence=1, occurrences=2)])
        self.assertEqual([(c.get('occurrence'), c.get('occurrences'), c['detached']) for c in result['comments']],
                         [(None, None, True), (2, 2, False), (1, 2, False)])
        with self.assertRaises(ValueError):
            self.call('comment', **note, occurrence=3)
        self.doc.update(revision='two', markdown='# A\nTODO one, TODO, TODO')
        self.assertTrue(all(c['detached'] for c in self.call()['comments']))
        self.doc.update(revision='three', markdown='# A\nTODO one')
        self.assertFalse(any(c['detached'] for c in self.call()['comments']))

    def test_displayed_text_of_links_code_and_breaks(self):
        self.doc['markdown'] = ('# Get [it][Site]\nSee [the docs][site] now.\nVisit <https://example.com> today\n\n'
                                'A **bold `code` here** end\\\nnext\n\n> ## Quoted\n> ```\n> # code\n> ```\n\n'
                                '- ## Item\n\n[site]: https://example.com\n')
        self.assertEqual([(h['heading'], h['line']) for h in document._headings(self.doc['markdown'])],
                         [('Get it', 1), ('Quoted', 8), ('Item', 13)])
        notes = [dict(quote=q, context='Get it', text='Note') for q in (
            'See the docs now.', 'Visit https://example.com today', 'A bold code here end next')]
        self.assertFalse(any(c['detached'] for c in self.call('publish', notes=notes)['comments']))

    def test_threads_of_older_versions_and_a_symlinked_state_folder(self):
        root = self.project.parent
        (root / 'dotfiles').mkdir()
        (root / 'state').symlink_to(root / 'dotfiles')
        result = self.call('comment', **self.note)
        [saved] = self.state.iterdir()
        old = dict(self.note, id='0' * 32, resolved=False, replies=[{'text': 'Old'}])
        legacy = self.state / threads._file([str(self.project), str(self.file)])
        legacy.write_text(json.dumps([old]))
        legacy.chmod(0o600)
        self.assertEqual(self.call()['comments'], [dict(old, detached=False), *result['comments']])
        self.call('reply', id='0' * 32, text='New')
        self.assertEqual(list(self.state.iterdir()), [saved])
        self.assertEqual([len(c['replies']) for c in self.call()['comments']], [2, 0])

    def test_failed_replace_and_unsafe_state(self):
        result = self.call('comment', **self.note)
        with patch('os.replace', side_effect=OSError('private path')), self.assertRaises(RuntimeError) as error:
            self.call('publish', notes=[dict(self.note, text='new')])
        self.assertNotIn('private path', str(error.exception))
        self.assertEqual(self.call(), result)
        [saved] = self.state.iterdir()
        saved.write_text('[{}]')
        with self.assertRaises(RuntimeError):
            self.call('comment', **self.note)
        self.assertEqual(saved.read_text(), '[{}]')
        saved.unlink()
        saved.symlink_to(self.file)
        with self.assertRaises(RuntimeError):
            self.call('comment', **self.note)
        self.assertEqual(self.file.read_text(), self.source)
        saved.unlink()
        self.state.chmod(0o755)
        with self.assertRaises(RuntimeError):
            self.call('comment', **self.note)
        self.state.rmdir()
        self.state.symlink_to(self.project)
        with self.assertRaises(RuntimeError):
            self.call('comment', **self.note)
        self.assertEqual(list(self.project.iterdir()), [self.file])


if __name__ == '__main__':
    unittest.main()
