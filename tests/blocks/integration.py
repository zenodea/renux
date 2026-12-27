#!/usr/bin/env python3
"""Exercise the external blocks on a disposable Rex server, without a desktop."""
import asyncio
import base64
import json
import os
from pathlib import Path
import subprocess as sp
import sys
import tempfile
import time
from unittest.mock import patch


def wait(check):
    deadline = time.monotonic() + 5
    while not check():
        if time.monotonic() > deadline:
            raise AssertionError(f'timed out: {check}')
        time.sleep(.04)


plugin = Path(__file__).resolve().parents[2] / 'scripts/rex_blocks/plugin.py'
sys.path.insert(0, str(plugin.parent))
from web import actions, runtime
sys.path.pop(0)


with tempfile.TemporaryDirectory() as tmp:
    root = Path(tmp)
    env = dict(PATH=os.environ['PATH'], HOME=tmp, XDG_RUNTIME_DIR=tmp, REX_RUNTIME_DIR=tmp)
    url = 'unix://' + tmp + '/server.sock'
    config = root / 'init.lua'
    config.write_text('rex.plugin{ name="renux", command={' + ','.join(
        json.dumps(arg) for arg in (sys.executable, '-B', str(plugin))) + '} }\n')
    nvim = root / '.config/nvim'
    nvim.mkdir(parents=True)
    (nvim / 'init.lua').write_text('''
vim.api.nvim_create_autocmd('BufReadPost', {callback=function()
  vim.diagnostic.set(vim.api.nvim_create_namespace('test'), 0, {{lnum=1, col=0, message='example'}})
end})
''')
    git_config = root / '.config/lazygit'
    git_config.mkdir(parents=True)
    (git_config / 'config.yml').write_text('disableStartupPopups: true\n')
    project = root / 'my project'
    project.mkdir()
    path = project / "it's a file.txt"
    path.write_text('first\nsecond\nthird\n')
    (project / 'folder').mkdir()

    def git(*args):
        sp.run(['git', '-c', 'user.name=Test', '-c', 'user.email=test@example.invalid', *args],
               env=env, cwd=project, check=True, timeout=5)

    git('init', '-q', '-b', 'main')
    git('add', path.name)
    git('commit', '-qm', 'fixture')

    def rex(*args):
        return sp.check_output(['rex', '--autostart=false', '-S', url, *args], env=env,
                               cwd=tmp, text=True, timeout=6).strip()

    def call(block, method, **args):
        return json.loads(rex('block', 'call', '-b', block, method, json.dumps(args)))

    with (root / 'log').open('w') as log:
        server = sp.Popen(['rex', 'server', 'run', '--listen', url, '--config', str(config),
                           '--restore=false', '--state-dir', tmp + '/state'],
                          env=env, cwd=tmp, stdout=log, stderr=log)
        try:
            wait((root / 'server.sock').exists)
            sid = rex('new', 'test')
            flavor = 'dev.renux.nvim.editor'
            wait(lambda: flavor in rex('block', 'types'))
            web = 'dev.renux.web.browser'
            bad = sp.run(['rex', '--autostart=false', '-S', url, 'block', 'new', '-s', sid, web,
                          '{"url":"https://not-for-rex@example.invalid"}'], env=env, cwd=tmp, capture_output=True, timeout=5)
            assert bad.returncode != 0 and b'not-for-rex' not in bad.stderr
            browser = rex('block', 'new', '-s', sid, web, '{"url":"https://example.invalid/?not-for-rex"}')
            status = 'Waiting for the local Renux browser.'
            rex('send', '--submit', '-b', browser, 'https://example.invalid/private')
            wait(lambda: rex('capture', '-b', browser) == status)
            inspection = rex('block', 'inspect', browser, '--json')
            assert 'not-for-rex' not in inspection
            info = json.loads(inspection)
            assert info['block']['flavor'] == web
            assert info['block']['ui'] == ['terminal']
            # Rex always exposes its own terminal methods, including resize and write.
            methods = info['api']['methods'].keys()
            assert methods >= actions.METHODS.keys()
            assert not methods & {'state', 'navigate', 'surface', 'access', 'evaluate'}

            def reject(method, **args):
                bad = sp.run(['rex', '--autostart=false', '-S', url, 'block', 'call', '-b', browser,
                              method, json.dumps(args)], env=env, cwd=tmp, capture_output=True, timeout=6)
                assert bad.returncode != 0 and b'not-for-rex' not in bad.stderr

            async def browser_api():
                seen = []
                started = asyncio.Event()
                cancelled = asyncio.Event()

                async def forward(method, args):
                    seen.append((method, args))
                    if method == 'page':
                        return {'title': 'Local'}
                    if method == 'links':
                        return {'text': 'x' * 65536}
                    if method == 'forms':
                        raise ValueError('not-for-rex')
                    if method == 'read':
                        started.set()
                        try:
                            await asyncio.Future()
                        finally:
                            cancelled.set()
                    return {'ok': True}

                pane = actions.Actions(forward)
                server = asyncio.create_task(pane.serve(browser))
                await asyncio.wait_for(pane.ready.wait(), 2)
                assert pane.available and pane.mode == 'private'
                socket = runtime.endpoint(browser, '.actions.sock')
                assert socket.is_socket() and socket.stat().st_mode & 0o777 == 0o600
                other = actions.Actions(forward)
                await asyncio.wait_for(other.serve(browser), 2)
                assert other.ready.is_set() and not other.available
                await asyncio.to_thread(reject, 'page')
                await asyncio.to_thread(reject, 'access', mode='control')
                pane.access('observe')
                await asyncio.to_thread(reject, 'click', target='opaque')
                await asyncio.to_thread(reject, 'visual')
                await asyncio.to_thread(reject, 'screenshot')
                assert not seen
                assert await asyncio.to_thread(call, browser, 'page') == {'title': 'Local'}
                await asyncio.to_thread(reject, 'links')
                await asyncio.to_thread(reject, 'forms')
                pane.access('control')
                for method, args in [('open', {'url': 'file:///tmp'}), ('open', {'url': 'https://a@b'}),
                                     ('scroll', {'dy': True}), ('fill', {'target': 'x', 'text': 'x' * 4097}),
                                     ('click_at', {'revision': 'a' * 24, 'x': False, 'y': 1}),
                                     ('scroll_at', {'revision': 'a' * 24, 'x': 1, 'y': 0, 'dy': 0}),
                                     ('click', {'target': ''}), ('page', {'extra': True})]:
                    await asyncio.to_thread(reject, method, **args)
                assert len(seen) == 3
                assert await asyncio.to_thread(call, browser, 'fill', target='opaque', text='abc') == {'ok': True}
                assert seen[-1] == ('fill', {'target': 'opaque', 'text': 'abc'})
                for revoke in (pane.invalidate, lambda: pane.access('private')):
                    started.clear()
                    cancelled.clear()
                    pending = asyncio.create_task(asyncio.to_thread(reject, 'read'))
                    await asyncio.wait_for(started.wait(), 2)
                    revoke()
                    await asyncio.wait_for(cancelled.wait(), 2)
                    await pending
                server.cancel()
                await asyncio.gather(server, return_exceptions=True)
                assert not pane.available and not socket.exists()

            reject('page')  # No local pane: a call cannot launch one.
            with patch.dict(os.environ, XDG_RUNTIME_DIR=tmp):
                asyncio.run(browser_api())
            assert rex('capture', '-b', browser) == status
            rex('block', 'close', browser)
            wait(lambda: browser not in rex('block', 'ls', '-s', sid, '--json'))

            block = rex('block', 'new', '-s', sid, flavor, json.dumps({'cwd': str(project)}))
            assert 'selection' in rex('block', 'inspect', block, '--json')
            assert call(block, 'state')['cwd'] == str(project)
            assert call(block, 'open', path=path.name, line=2)['line'] == 2
            assert call(block, 'diagnostics')['diagnostics'][0]['message'] == 'example'
            call(block, 'resize', columns=70, rows=20, cell_width_px=8, cell_height_px=16)
            wait(lambda: 'second' in rex('capture', '-b', block))
            rex('send-key', '-b', block, 'i', 'h', 'i', 'esc')
            wait(lambda: call(block, 'read', line=2, count=1)['lines'] == ['hisecond'])
            assert path.read_text().splitlines()[1] == 'second'
            # Some Rex versions pass null through despite a string schema. A bad
            # creation must leave other apps and their unsaved buffers alive.
            bad = sp.run(['rex', '--autostart=false', '-S', url, 'block', 'new', '-s', sid, flavor,
                          '{"cwd":null}'], env=env, cwd=tmp, capture_output=True, timeout=5)
            assert bad.returncode != 0
            assert call(block, 'read', line=2, count=1)['lines'] == ['hisecond']
            assert any(b['modified'] for b in call(block, 'buffers')['buffers'])
            rex('send-key', '-b', block, 'shift+v')
            wait(lambda: call(block, 'selection').get('lines') == ['hisecond'])
            rex('send-key', '-b', block, 'esc')
            assert call(block, 'highlight', line=2)['end_line'] == 2
            second = rex('block', 'new', '-s', sid, flavor)
            assert call(second, 'read')['lines'] == ['']
            assert call(block, 'state')['modified']
            rex('send-key', '-b', block, 'shift+;', 'q', 'shift+1', 'enter')
            wait(lambda: block not in rex('block', 'ls', '-s', sid, '--json'))

            options = json.dumps({'cwd': str(project)})
            files = rex('block', 'new', '-s', sid, 'dev.renux.yazi.browser', options)
            call(files, 'resize', columns=90, rows=24, cell_width_px=8, cell_height_px=16)
            assert call(files, 'state')['cwd'] == str(project)
            call(files, 'reveal', path=str(path))
            wait(lambda: call(files, 'state')['hovered'] == str(path))
            call(files, 'select', paths=[str(path), str(project / 'folder')])
            expected = {str(path), str(project / 'folder')}
            wait(lambda: set(call(files, 'selected')['selected']) == expected)
            call(files, 'select', paths=[])
            call(files, 'cd', path=str(project / 'folder'))
            wait(lambda: call(files, 'state')['cwd'] == str(project / 'folder'))

            path.write_text('first\nstaged\nthird\n')
            git('add', path.name)
            path.write_text('first\nstaged\nunstaged\n')
            review = rex('block', 'new', '-s', sid, 'dev.renux.lazygit.repository', options)
            call(review, 'resize', columns=120, rows=36, cell_width_px=8, cell_height_px=16)
            assert call(review, 'state')['branch'] == 'main'
            assert call(review, 'staged')['files'][0]['path'] == path.name
            assert call(review, 'status')['files'][0]['worktree'] == 'M'
            assert '+unstaged' in call(review, 'diff', path=path.name)['diff']
            assert '+staged' in call(review, 'diff', path=path.name, staged=True)['diff']
            assert call(review, 'open_diff', path=path.name, line=1)['line'] == 1
            assert call(second, 'read')['lines'] == ['']

            readme = project / 'README.md'
            readme.write_text('---\n# Draft\ntitle: Sample\n---\n# Welcome\n\n## Details\n\nLive preview\n'
                              + 'More text\n' * 25 + '# Fish &amp; chips\n## Use \\*[^a]\n\n'
                              + 'After\n' * 25 + '\n[^a]: A note.\n')
            doc = rex('block', 'new', '-s', sid, 'dev.renux.markdown.document', options)
            call(doc, 'resize', columns=90, rows=24, cell_width_px=8, cell_height_px=16)
            initial = call(doc, 'document')
            assert initial['markdown'] == readme.read_text()
            assert 'markdown' not in call(doc, 'document', revision=initial['revision'])
            (project / 'figure.svg').write_text('<svg width="20" height="20"><circle r="5"/></svg>')
            image = call(doc, 'asset', kind='image', source='figure.svg', revision=initial['revision'])
            assert b'<circle' in base64.b64decode(image['data']) and len(image['generation']) == 64
            if (plugin.parent / 'node_modules').is_dir():
                for kind, source in [('math', r'\sqrt{2}'), ('mermaid', 'flowchart LR\nA --> B')]:
                    figure = call(doc, 'asset', kind=kind, source=source, dark=True)
                    assert b'<svg' in base64.b64decode(figure['data'])
            saved = call(doc, 'publish', notes=[{'quote': 'Live preview', 'text': 'Keep this.'}],
                         revision=initial['revision'])
            assert 'comments' not in call(doc, 'comments', version=saved['version'])
            note = saved['comments'][0]
            assert not note['detached']
            assert call(doc, 'reply', id=note['id'], text='Done')['comments'][0]['replies'][0]['text'] == 'Done'
            assert call(doc, 'resolve', id=note['id'])['comments'][0]['resolved']
            assert call(doc, 'outline')['headings'] == [
                dict(heading='Welcome', level=1, line=5), dict(heading='Details', level=2, line=7),
                dict(heading='Fish & chips', level=1, line=35), dict(heading='Use *[1]', level=2, line=36)]
            jump = call(doc, 'goto', heading='fish & chips')
            assert jump['heading'] == 'Fish & chips'
            wait(lambda: 'Fish & chips' in rex('capture', '-b', doc))
            rex('send-key', '-b', doc, 'g')
            wait(lambda: 'Welcome' in rex('capture', '-b', doc))
            assert call(doc, 'goto', heading='Fish & chips')['revision'] != jump['revision']
            wait(lambda: 'Use *[1]' in rex('capture', '-b', doc))
            assert call(doc, 'goto', heading='Use   *[1]')['heading'] == 'Use *[1]'
            readme.write_text('# Fresh\n\nPublished\n')
            wait(lambda: 'Fresh' in rex('capture', '-b', doc))
            assert call(doc, 'comments')['comments'][0]['detached']
            assert call(doc, 'document')['markdown'] == readme.read_text()
            call(second, 'open', path=str(readme), line=3)
            call(doc, 'follow', block_id=second)
            rex('send-key', '-b', second, 'i', 'h', 'i', 'esc')
            wait(lambda: 'hiPublished' in call(doc, 'document')['markdown'])
            assert 'hiPublished' not in readme.read_text()
            wait(lambda: 'hiPublished' in rex('capture', '-b', doc))
            rex('block', 'close', second)
            # No call in between: the preview goes back to watching the file by itself.
            wait(lambda: 'hiPublished' not in rex('capture', '-b', doc))
            assert call(doc, 'document')['markdown'] == readme.read_text()
            call(doc, 'render', markdown='# Shared\n\nAgent text')
            wait(lambda: 'Agent text' in rex('capture', '-b', doc))
            assert not call(doc, 'comments')['comments']
            call(doc, 'comment', quote='Agent text', text='Only for this preview')
            call(doc, 'render', markdown='# Different project\n\nAgent text')
            assert not call(doc, 'comments')['comments']
            call(doc, 'open', path='README.md')
            assert call(doc, 'comments')['comments'][0]['id'] == note['id']
            assert call(doc, 'document')['markdown'] == readme.read_text()

            monitor = rex('block', 'new', '-s', sid, 'dev.renux.system.monitor', options)
            call(monitor, 'resize', columns=120, rows=40, cell_width_px=8, cell_height_px=16)
            info = call(monitor, 'state')
            assert info['backend'] in ('overtop', 'btop', 'top')
            assert 'hardware' in info['capabilities']
            assert call(monitor, 'hardware')['hardware']['ram_total'] > 0
            assert call(monitor, 'inspect', pid=os.getpid())['process']['pid'] == os.getpid()
            rows = call(monitor, 'processes', limit=2)['processes']
            assert 0 < len(rows) <= 2
            assert all(not row.keys() & {'exe', 'user', 'cmdline', 'env'} for row in rows)
        finally:
            server.terminate()
            server.wait(timeout=5)
    assert 'plugin did not exit' not in (root / 'log').read_text()
    print('Rex Browser, Nvim, Yazi, Lazygit, Markdown and System: input, API methods, isolation and shutdown passed')
