#!/usr/bin/env python3
"""Run with uv run --no-project --with msgpack python -B tests/blocks/nvim/host.py."""
import asyncio
import json
import os
from pathlib import Path
import sys
import tempfile
import unittest
from unittest.mock import patch

sys.path.insert(0, str(Path(__file__).resolve().parents[3] / 'scripts/rex_blocks'))
import plugin
from nvim import ui


@unittest.skipUnless(ui.msgpack, 'Install msgpack for graphical Nvim tests')
class GuiTests(unittest.IsolatedAsyncioTestCase):
    def setUp(self):
        tmp = self.enterContext(tempfile.TemporaryDirectory())
        self.enterContext(patch.dict(os.environ, dict(PATH=os.environ['PATH'], HOME=tmp, XDG_RUNTIME_DIR=tmp),
                                     clear=True))
        self.file = Path(tmp, 'example.txt')
        self.file.write_text('foo1 foo2 foo3\nbar\n')
        self.block = plugin.Block(dict(block_id='test', session_id='session', creator='dev.renux.nvim',
                                       flavor='editor', options={'cwd': tmp}))
        self.addAsyncCleanup(self.block.close)
        self.args = dict(client='one', seq=0, cols=80, rows=24, events=[])

    async def call(self, method, **args):
        return await self.block.call(dict(method=method, args=args), {})

    async def poll(self, **changes):
        result = await self.call('gui', **(self.args | changes))
        self.assertLess(len(json.dumps(result, separators=(',', ':'))), 224 * 1024)
        flushed = any(e[0] == 'flush' for e in result['redraw'])
        if flushed:
            self.assertEqual(result['redraw'][-1][0], 'flush')
        self.assertEqual('windows' in result, flushed and result.get('composed', False))
        self.args['seq'] = result['seq']
        return result

    async def wait_event(self, name, **changes):
        async with asyncio.timeout(2):
            while True:
                for event in (await self.poll(**changes))['redraw']:
                    if event[0] == name:
                        return event[1]
                await asyncio.sleep(.016)

    async def test_multigrid_terminal_mouse_popup_and_detach(self):
        await self.call('open', path=self.file.name)
        grid, window, *_ = await self.wait_event('win_pos')
        self.assertGreater(grid, 1)
        self.assertIsInstance(window, int)
        await self.poll(events=[['mouse', 'left', 'press', '', grid, 1, 0]])
        async with asyncio.timeout(2):
            while (await self.call('state'))['line'] != 2:
                await asyncio.sleep(.016)
        await self.poll(events=[['mouse', 'left', 'release', '', grid, 1, 0]])
        os.write(self.block.master, b'ofo\x0e')
        items = (await self.wait_event('popupmenu_show'))[0]
        index = next(i for i, item in enumerate(items) if item[0] == 'foo2')
        await self.poll(events=[['popup', index]])
        await self.wait_event('popupmenu_hide')
        self.assertEqual((await self.call('read'))['lines'][-1], 'foo2')
        self.assertEqual(self.file.read_text(), 'foo1 foo2 foo3\nbar\n')
        os.write(self.block.master, b'\x1b:echo 12345')
        self.assertEqual((await self.wait_event('cmdline_show'))[2], ':')
        os.write(self.block.master, b'\r')
        await self.wait_event('msg_show')
        async with asyncio.timeout(2):
            while (await self.poll()).get('title') != 'example.txt [+]':
                await asyncio.sleep(.016)
        os.write(self.block.master, b':tabnew\r')
        current, tabs, *_ = await self.wait_event('tabline_update')
        first = tabs[0]['tab']
        self.assertNotEqual(first, current)
        await self.poll(events=[['tab', first]])
        self.assertEqual((await self.wait_event('tabline_update'))[0], first)
        self.args.update(cols=60, rows=20)
        async with asyncio.timeout(2):
            while not any([1, 60, 20] in e[1:] for e in (await self.poll())['redraw'] if e[0] == 'grid_resize'):
                await asyncio.sleep(.016)
        self.block.pending.clear()
        await self.poll(detach=True, seq=999)
        self.assertFalse(self.block.app.views)
        # Wait for the PTY to redraw at its original size after disconnect.
        async with asyncio.timeout(2):
            while b'example.txt' not in self.block.pending:
                await asyncio.sleep(.016)
        os.write(self.block.master, b':echo 67890\r')
        async with asyncio.timeout(2):
            while b'67890' not in self.block.pending:
                await asyncio.sleep(.016)

    async def test_long_completion_menu_follows_the_selection(self):
        await self.wait_event('win_pos')
        view = self.block.app.views['one']
        words = [[f'dir/file{i}.txt', '', '', 'x' * 3000 if i < 100 else ''] for i in range(9000)]
        _, (items, selected, *place, first, total) = view.popup(['popupmenu_show', [words, -1, 4, 2, -1]])
        self.assertEqual((selected, place, first, total), (-1, [4, 2, -1], 0, 9000))
        for index in [*range(600), 8999, -1]:
            name, args = view.popup(['popupmenu_select', [index]])
            if name == 'popupmenu_show':
                items, selected, *_, first, total = args
                self.assertLess(len(json.dumps(args)), ui._REPLY_LIMIT)
            else:
                selected, = args
            self.assertEqual(items[selected] if index >= 0 else selected, words[index] if index >= 0 else -1)

    async def test_mousemove_mapping_and_composed_text(self):
        config = Path.home() / '.config/nvim'
        config.mkdir(parents=True)
        (config / 'init.lua').write_text('''
vim.o.mousemoveevent = true
vim.keymap.set('n', '<MouseMove>', function()
  local pos = vim.fn.getmousepos()
  vim.api.nvim_win_set_cursor(0, {pos.line, pos.column - 1})
end)
''')
        await self.call('open', path=self.file.name)
        grid, *_ = await self.wait_event('win_pos')
        await self.poll(events=[['mouse', 'move', '', '', grid, 1, 1]])
        async with asyncio.timeout(2):
            while (await self.call('state'))['line'] != 2:
                await asyncio.sleep(.016)
        # Committed text still arrives via the PTY, not a second GUI input path.
        os.write(self.block.master, 'ié猫\x1b'.encode())
        async with asyncio.timeout(2):
            while (await self.call('read'))['lines'][1] != 'bé猫ar':
                await asyncio.sleep(.016)

    async def test_drop_opens_literal_project_path_without_discarding_edits(self):
        await self.call('open', path=self.file.name)
        await self.wait_event('win_pos')
        os.write(self.block.master, b'ichanged\x1b')
        async with asyncio.timeout(2):
            while not (await self.call('state'))['modified']:
                await asyncio.sleep(.016)
        target = Path.home() / "a 'file' | qa! #%.txt"
        target.write_text('content')
        self.assertEqual((await self.call('open', path=str(target)))['path'], str(target))
        self.assertTrue(any(b['path'] == str(self.file) and b['modified']
                            for b in (await self.call('buffers'))['buffers']))
        link = Path.home() / 'outside'
        link.symlink_to(Path(__file__).resolve())
        with self.assertRaisesRegex(ValueError, 'under the editor cwd'):
            await self.call('open', path=str(link))
        self.assertEqual((await self.call('state'))['path'], str(target))

    async def test_slow_startup_retries_without_disabling_gui(self):
        config = Path.home() / '.config/nvim'
        config.mkdir(parents=True)
        (config / 'init.lua').write_text('vim.wait(650)')
        first = await self.poll()
        self.assertEqual(first['redraw'], [])
        self.assertFalse(self.block.app.views)
        await self.wait_event('win_pos')

    async def test_lua_widgets_own_the_composed_grid(self):
        config = Path.home() / '.config/nvim'
        config.mkdir(parents=True)
        (config / 'init.lua').write_text('''
vim.ui_attach(vim.api.nvim_create_namespace('test'), {ext_cmdline=true}, function() return true end)
''')
        self.assertEqual(await self.wait_event('grid_resize', rows=23, composed_rows=24), [1, 80, 24])
        self.assertTrue((await self.poll(client='two', seq=0))['composed'])
        self.assertTrue((await self.poll())['composed'])

    async def test_composed_split_geometry_tracks_flushed_frames(self):
        config = Path.home() / '.config/nvim'
        config.mkdir(parents=True)
        (config / 'init.lua').write_text('''
local ok, ui2 = pcall(require, 'vim._core.ui2')
if ok then ui2.enable() else vim.o.pumheight = 5 end
vim.o.laststatus = 2
''')
        self.file.write_text('abcdefghijklmnopqrstuvwxyz0123456789\n' * 200)
        await self.call('open', path=self.file.name)
        self.args.update(rows=23, composed_rows=24)
        with patch.object(ui, '_REPLY_LIMIT', 8192):
            first = await self.poll()
            self.assertTrue(first['composed'])
            self.assertNotIn('windows', first)
            async with asyncio.timeout(2):
                while 'windows' not in (reply := await self.poll()):
                    await asyncio.sleep(.016)
        original, = reply['windows']
        self.assertEqual(original[1:], [0, 0, 80, 22])
        # Updates must not rely on the periodic editor status query.
        self.block.app.views['one'].next_status = float('inf')

        async def change(command, positions):
            os.write(self.block.master, command)
            async with asyncio.timeout(2):
                while True:
                    windows = (await self.poll()).get('windows', [])
                    if [w[1:] for w in windows] == positions:
                        return [w[0] for w in windows]
                    await asyncio.sleep(.016)

        left, right = await change(b':vsplit\r', [[0, 0, 40, 22], [41, 0, 39, 22]])
        self.assertNotEqual(left, right)
        self.assertEqual(right, original[0])
        self.assertEqual(await change(b':vertical resize 25\r', [[0, 0, 25, 22], [26, 0, 54, 22]]),
                         [left, right])
        os.write(self.block.master, b'G')
        viewport = await self.wait_event('renux_viewport')
        self.assertEqual(viewport[:5], [1, 0, 0, 25, 22])
        self.assertGreater(viewport[5], 22)
        self.assertEqual(await change(b':close\r', [original[1:]]), [right])
        self.assertEqual((await self.poll(seq=0))['windows'], [original])

    async def test_live_gui_preferences_without_claiming_to_be_neovide(self):
        await self.wait_event('win_pos')
        os.write(self.block.master, b':lua vim.g.neovide_position_animation_length=0; vim.g.neovide_scale_factor=1.25; vim.g.neovide_floating_shadow=false\r')
        async with asyncio.timeout(2):
            while not (opts := (await self.poll()).get('prefs')):
                await asyncio.sleep(.02)
        self.assertEqual(opts, dict(position_animation_length=0, scale_factor=1.25, floating_shadow=False))
        os.write(self.block.master, b':unlet g:neovide_scale_factor\r')
        async with asyncio.timeout(2):
            while 'scale_factor' in (await self.poll())['prefs']:
                await asyncio.sleep(.02)

    async def test_live_tabline_and_completion_options(self):
        await self.wait_event('win_pos')
        os.write(self.block.master, b':set showtabline=2 tabline=CustomTabs completeopt=menuone,popup\r')
        async with asyncio.timeout(2):
            while not (reply := await self.poll())['composed']:
                await asyncio.sleep(.02)
        self.assertTrue(reply['popup_info'])
        self.assertTrue(any('CustomTabs' in ''.join(cell[0] for cell in row[3])
                            for e in reply['redraw'] if e[0] == 'grid_line' for row in e[1:]))
        os.write(self.block.master, b':set tabline= completeopt=menuone\r')
        await self.wait_event('win_pos')
        self.assertFalse((await self.poll())['popup_info'])

    async def test_transient_kitty_placeholder_restores_multigrid(self):
        self.enterContext(patch.object(ui, '_IMAGE_HOLD', .1))
        await self.wait_event('win_pos')
        os.write(self.block.master, 'i\U0010eeee\u0305\u0305\x1b'.encode())
        async with asyncio.timeout(2):
            while not (await self.poll())['composed']:
                await asyncio.sleep(.02)
        self.assertTrue((await self.poll())['composed'])
        os.write(self.block.master, b'dd')
        await self.wait_event('win_pos')

    async def test_custom_completion_stays_in_neovims_grid(self):
        config = Path.home() / '.config/nvim'
        config.mkdir(parents=True)
        (config / 'init.lua').write_text('''
vim.o.pumheight = 5
vim.o.completeopt = 'menuone,noselect'
vim.keymap.set('i', '<C-j>', '<Down>')
vim.keymap.set('i', '<C-k>', '<Up>')
vim.keymap.set('i', '<Tab>', '<C-y>')
''')
        await self.call('open', path=self.file.name)
        initial = await self.poll()
        self.assertTrue(initial['composed'])
        os.write(self.block.master, b'ofo\x0e')
        async with asyncio.timeout(2):
            while True:
                redraw = (await self.poll())['redraw']
                self.assertFalse(any(e[0] == 'popupmenu_show' for e in redraw))
                if any(e[0] == 'grid_line' and any(row[0] == 1 and row[1] > 1 and
                       'foo' in ''.join(cell[0] * (cell[2] if len(cell) > 2 else 1) for cell in row[3]) for row in e[1:]) for e in redraw):
                    break
                await asyncio.sleep(.016)
        os.write(self.block.master, b'\x0a\x0a\x0b\t')
        async with asyncio.timeout(2):
            while (await self.call('read'))['lines'][1] != 'foo1':
                await asyncio.sleep(.016)

    async def test_reset_idle_and_independent_clients(self):
        # The widget probe must not leave a full-height grid behind in multigrid mode.
        first = await self.poll(rows=23, composed_rows=24)
        self.assertTrue(any([1, 80, 23] in e[1:] for e in first['redraw'] if e[0] == 'grid_resize'))
        initial = self.block.app.views['one']
        other = await self.call('gui', **(self.args | dict(client='two', seq=0)))
        self.assertEqual(other['seq'], 1)
        await self.poll()
        reset = await self.poll(seq=999, events=[['mouse', 'left', 'press', '', 1, 0, 0]])
        self.assertEqual(reset['seq'], 1)
        self.assertIn('grid_resize', [e[0] for e in reset['redraw']])
        self.assertTrue(initial.writer.is_closing())
        with patch.object(ui, '_IDLE', .02):
            await self.poll()
            await asyncio.sleep(.06)
        self.assertEqual(list(self.block.app.views), ['two'])
        self.assertEqual((await self.poll())['seq'], 1)
        self.assertEqual((await self.poll(seq=0))['seq'], 1)

    async def test_terminal_toggle_restores_prompts_for_all_clients(self):
        await self.call('gui', **self.args)
        other = self.args | dict(client='two')
        await self.call('gui', **other)
        self.assertEqual(len(self.block.app.views), 2)
        await self.call('gui', **self.args, mode='terminal', detach=True)
        self.assertFalse(self.block.app.views)
        self.assertTrue((await self.call('gui', **other))['terminal'])
        self.assertFalse(self.block.app.views)
        self.assertEqual((await self.call('gui', **other, mode='graphical'))['seq'], 1)
        self.assertEqual((await self.call('gui', **self.args))['seq'], 1)

    async def test_invalid_requests_do_not_attach(self):
        for changes in [dict(seq=True), dict(seq=-1), dict(client=''), dict(cols=0), dict(rows=1.5),
                        dict(cols=1000, rows=500), dict(socket='/tmp/other'), dict(detach=1),
                        dict(composed_rows=True), dict(composed_rows=23), dict(composed_rows=501),
                        dict(cols=1000, composed_rows=201),
                        dict(events=[['popup', 1]] * 65), dict(events=[['input', ':q!']]),
                        dict(events=[['popup', 0], ['mouse', 'left', 'press', '', 1, -1, 1]]),
                        dict(events=[['mouse', 'move', 'drag', '', 1, 0, 1]]),
                        dict(events=[['popup', False]]), dict(detach=True, events=[['popup', 1]])]:
            with self.subTest(changes=changes), self.assertRaises(ValueError):
                await self.poll(**changes)
        self.assertFalse(self.block.app.views)

    async def test_large_image_before_stream_attach_keeps_header(self):
        # Begin without an attached stream, as when opening from file preview.
        payload = b'\x1b_Ga=t,f=100;' + b'a' * (1400 * 1024) + b'\x1b\\'
        block = self.block
        block.master = -1
        chunks = [payload[i:i+32768] for i in range(0, len(payload), 32768)] + [b'']
        received = bytearray()

        class Target:
            def write(self, data):
                received.extend(data)

            async def drain(self):
                pass

        with patch.object(plugin, 'ready'), patch.object(plugin.os, 'read', side_effect=chunks), patch.object(block, 'detach'):
            task = asyncio.create_task(block.pump())
            await asyncio.sleep(0)
            self.assertFalse(task.done())
            self.assertEqual(block.pending, payload[:1024 * 1024])
            received.extend(block.pending)
            block.pending.clear()
            block.stream = 'test', Target(), None, None
            block.attached.set()
            try:
                await asyncio.wait_for(task, 2)
            finally:
                block.stream = None
        self.assertEqual(received, payload)

    async def test_stalled_attach_releases_channel(self):
        closed = asyncio.Event()

        async def stall(reader, writer):
            await reader.read()
            writer.close()
            closed.set()

        app = self.block.app
        async with await asyncio.start_unix_server(stall, app.socket):
            async with asyncio.timeout(4):
                self.assertEqual((await app.call('gui', self.args))['redraw'], [])
                await closed.wait()
                closed.clear()
                app.gui_deadline = 0
                with self.assertRaisesRegex(RuntimeError, 'Neovim GUI unavailable'):
                    await app.call('gui', self.args)
                await closed.wait()
        self.assertFalse(app.views)

    async def test_redraw_limits(self):
        await self.call('state')
        with patch.object(ui, '_REPLY_LIMIT', 8192):
            first = await self.poll()
            self.assertTrue(first['redraw'])
            self.assertNotIn('flush', [e[0] for e in first['redraw']])
            await self.wait_event('flush')
        with patch.object(ui, '_BACKLOG_LIMIT', 100), self.assertRaises(RuntimeError):
            await self.poll(seq=0)
        self.assertFalse(self.block.app.views)
        self.assertEqual((await self.call('state'))['mode'], 'n')


if __name__ == '__main__':
    unittest.main()
