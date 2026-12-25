#!/usr/bin/env python3
"""uv run --no-project --with msgpack --with python-xlib python tests/blocks/nvim/gui.py zig-out/bin/renux"""
import json
import os
from pathlib import Path
import socket
import subprocess as sp
import sys
import tempfile
import time

import msgpack
from Xlib import X, XK, display
from Xlib.ext.xtest import fake_input


def wait(label, check):
    deadline = time.monotonic() + 8
    while not (result := check()):
        if time.monotonic() > deadline:
            raise AssertionError('Timed out waiting for ' + label)
        time.sleep(.04)
    return result


def key(*names):
    codes = [x.keysym_to_keycode(XK.string_to_keysym(name)) for name in names]
    assert all(codes), names
    for code in codes:
        fake_input(x, X.KeyPress, code)
    for code in reversed(codes):
        fake_input(x, X.KeyRelease, code)
    x.sync()


def palette(text):
    key('Control_L', 'Shift_L', 'p')
    time.sleep(.3)
    for ch in text:
        key('space' if ch == ' ' else ch)
    time.sleep(.15)
    key('Return')


# Never type into an existing desktop, even if invoked directly.
if sys.argv[1:2] != ['--xvfb']:
    raise SystemExit(sp.call(['xvfb-run', '-a', sys.executable, __file__, '--xvfb', *sys.argv[1:]]))

renux = str(Path(sys.argv[2]).absolute())
plugin = Path(__file__).resolve().parents[3] / 'scripts/rex_blocks/plugin.py'
x = display.Display()
with tempfile.TemporaryDirectory() as tmp:
    root = Path(tmp)
    os.chdir(root)
    env = {k: os.environ[k] for k in ('PATH', 'DISPLAY', 'XAUTHORITY')}
    bus = 'unix:path=' + tmp + '/bus'
    env.update(HOME=tmp, TMPDIR=tmp, XDG_RUNTIME_DIR=tmp, REX_RUNTIME_DIR=tmp,
               GDK_BACKEND='x11', GSK_RENDERER='cairo', GTK_A11Y='none', GSETTINGS_BACKEND='memory',
               DBUS_SESSION_BUS_ADDRESS=bus, DBUS_SYSTEM_BUS_ADDRESS='unix:path=' + tmp + '/unused')
    url = 'unix://' + tmp + '/server.sock'
    Path('init.lua').write_text('rex.plugin{ name="renux", command={' + ','.join(
        json.dumps(arg) for arg in (sys.executable, '-B', str(plugin))) + '} }\n'
        'rex.bind("ctrl+shift+p", "client.palette.toggle")\n'
        'rex.bind("ctrl+shift+e", "pane.close")\n'
        'rex.bind("ctrl+shift+w", "session.close_window")\n')
    Path('.config/renux').mkdir(parents=True)
    Path('.config/renux/settings.ini').write_text(
        '[renux]\npadding-x=10\npadding-y=1\ncursor-style=bar\ncursor-width=4\ncursor-blink=false\ncopy-on-select=false\n')
    Path('.config/nvim').mkdir(parents=True)
    Path('.config/nvim/init.lua').write_text('''
vim.o.mouse = 'a'
vim.g.inputs, vim.g.focus = '', ''
for _, name in ipairs({'<C-j>', '<M-j>', '<D-LeftMouse>'}) do
  vim.keymap.set('n', name, function() vim.g.inputs = vim.g.inputs .. name end)
end
vim.api.nvim_create_autocmd({'FocusLost', 'FocusGained'}, {callback=function(ev)
  vim.g.focus = ev.event
end})
vim.keymap.set('n', '<F6>', function()
  vim.api.nvim_set_hl(0, 'Normal', {fg='#ffffff', bg='#bd16ac'})
  vim.api.nvim_set_hl(0, 'Fixture', {bg='#426391'})
  vim.fn.matchadd('Fixture', 'click here')
end)
vim.keymap.set('i', '<F7>', function()
  vim.api.nvim_set_hl(0, 'Pmenu', {bg='#325c45'})
  vim.fn.complete(vim.fn.col('.'), {'firstcandidate','secondcandidate','thirdcandidate'})
end)
vim.api.nvim_create_autocmd('VimEnter', {callback=function()
  vim.fn.writefile({vim.v.servername}, vim.env.HOME .. '/address')
end})
''')
    fixture = root / 'editor.md'
    fixture.write_text('first\n' + 'click here\n' * 100)
    Path('bus.conf').write_text('''<busconfig><type>session</type><listen>unix:tmpdir=.</listen>
        <policy context="default"><allow own="*"/><allow send_destination="*"/>
        <allow receive_sender="*"/></policy></busconfig>''')

    def rex(*args):
        return sp.check_output(['rex', '--autostart=false', '-S', url, *args], env=env,
                               text=True, timeout=6).strip()

    def window():
        for w in x.screen().root.query_tree().children:
            if w.get_attributes().map_state == X.IsViewable and w.get_geometry().width > 300:
                return w

    def query(expr):
        rpc.sendall(msgpack.packb([0, 1, 'nvim_eval', [expr]]))
        _, _, error, value = next(responses)
        assert not error, error
        return value

    def gui():
        uis = query('nvim_list_uis()')
        if len(uis) == 2:
            return next((ui for ui in uis if ui['ext_multigrid']), None)

    server = app = None
    daemon = sp.Popen(['dbus-daemon', '--config-file=bus.conf', '--nofork', '--address=' + bus], env=env)
    try:
        wait('session bus', Path('bus').exists)
        server = sp.Popen(['rex', 'server', 'run', '--listen', url, '--config', str(root / 'init.lua'),
                           '--restore=false', '--state-dir', tmp + '/state'], env=env, stderr=sp.DEVNULL)
        wait('server socket', Path('server.sock').exists)
        flavor = 'dev.renux.nvim.editor'
        wait('Nvim plugin', lambda: flavor in rex('block', 'types'))
        sid = rex('new', 'test')
        wid, = json.loads(rex('window', 'ls', '-s', sid, '--json'))['windows']
        block = rex('block', 'new', '-s', sid, flavor, json.dumps({'cwd': tmp}))
        rex('block', 'call', '-b', block, 'open', json.dumps({'path': str(fixture)}))
        wait('Neovim', Path('address').exists)
        app = sp.Popen([renux, '--single', wid['window_id']], env=env)
        win = wait('GTK window', window)
        win.set_input_focus(X.RevertToParent, X.CurrentTime)
        x.sync()
        with socket.socket(socket.AF_UNIX) as rpc:
            rpc.settimeout(3)
            rpc.connect(Path('address').read_text().strip())
            responses = msgpack.Unpacker(rpc.makefile('rb', buffering=0))
            ui = wait('multigrid UI alongside TUI', gui)
            assert ui['rgb'] and ui['ext_linegrid'] and ui['ext_popupmenu'], ui
            for ch in ('i', 'h', 'i', 'Escape'):
                key(ch)
            wait('key input', lambda: query('getline(1)') == 'hifirst')
            for ch in ('0', 'v', 'l'):
                key(ch)
            wait('Visual region', lambda: query('mode()') == 'v' and query('col(".")') == 2)
            key('Control_L', 'Shift_L', 'c')
            wait('Visual copy', lambda: x.get_selection_owner(x.intern_atom('CLIPBOARD')) != X.NONE)
            key('Escape')
            key('0')
            key('i')
            key('Control_L', 'Shift_L', 'v')
            wait('clipboard paste', lambda: query('getline(1)') == 'hihifirst')
            key('Escape')
            key('u')
            wait('undo paste', lambda: query('getline(1)') == 'hifirst')
            win.configure(x=0, y=0, width=1040, height=680)
            x.sync()
            wait('resize', lambda: gui()['width'] != ui['width'])

            # Send the click and Normal-mode deletion in one XTest burst. Keys
            # travel over the PTY; the click waits for the next graphical poll.
            fake_input(x, X.MotionNotify, x=540, y=178)
            fake_input(x, X.ButtonPress, 1)
            fake_input(x, X.ButtonRelease, 1)
            key('x')
            wait('click and deletion', lambda: query('line(".") == 7 && (getline(1) != "hifirst" || getline(7) != "click here")'))
            lines = query('[getline(1), getline(7)]')
            assert lines == ['hifirst', 'lick here'], lines
            for ch in ('u', 'g', 'g', '0'):
                key(ch)
            wait('undo clicked deletion', lambda: query('[line("."), col("."), getline(7)]') == [1, 1, 'click here'])

            # Observe the actual pointer, not the editor's text caret.
            x.xfixes_query_version()
            def pointer_visible():
                return any(x.xfixes_get_cursor_image(win).cursor_image)

            fake_input(x, X.MotionNotify, x=580, y=95)
            x.sync()
            wait('pointer in editor', pointer_visible)
            key('l')
            wait('mousehide', lambda: not pointer_visible())
            fake_input(x, X.MotionNotify, x=590, y=95)
            x.sync()
            wait('pointer motion', pointer_visible)
            key('l')
            wait('typing again', lambda: not pointer_visible())
            query("execute('set nomousehide')")
            wait('nomousehide', pointer_visible)
            key('0')
            wait('typing with the pointer visible', lambda: query('col(".")') == 1 and pointer_visible())
            query("execute('set mousehide')")
            key('Control_L', 'j')
            key('Alt_L', 'j')
            wait('PTY key modifiers', lambda: query('g:inputs') == '<C-j><M-j>')
            other = x.screen().root.create_window(0, 0, 25, 25, 0, X.CopyFromParent)
            other.map()
            other.set_input_focus(X.RevertToParent, X.CurrentTime)
            x.sync()
            wait('focus loss', lambda: query('g:focus') == 'FocusLost' and pointer_visible())
            win.set_input_focus(X.RevertToParent, X.CurrentTime)
            x.sync()
            wait('focus gain', lambda: query('g:focus') == 'FocusGained')
            other.destroy()

            super_key = x.keysym_to_keycode(XK.string_to_keysym('Super_L'))
            fake_input(x, X.KeyPress, super_key)
            fake_input(x, X.ButtonPress, 1)
            fake_input(x, X.ButtonRelease, 1)
            fake_input(x, X.KeyRelease, super_key)
            x.sync()
            wait('Super click', lambda: query('g:inputs') == '<C-j><M-j><D-LeftMouse>')
            # A fast drag can arrive entirely between GUI polls. The press
            # still sets the Visual anchor, not the final mouse position.
            fake_input(x, X.MotionNotify, x=549, y=120)
            fake_input(x, X.ButtonPress, 1)
            fake_input(x, X.MotionNotify, x=604, y=166)
            fake_input(x, X.ButtonRelease, 1)
            x.sync()
            wait('Visual drag', lambda: query('mode() == "v" && line("v") < line(".")'))
            key('Escape')
            key('g')
            key('g')
            key('0')
            wait('back at start', lambda: query('[mode(), line("."), col(".")]') == ['n', 1, 1])

            # Trigger a fresh redraw and verify actual Xvfb pixels, not only editor state.
            query("execute('set mouse=')")
            key('F6')

            def painted(bgra):
                pixels = win.get_image(520, 0, 520, 680, X.ZPixmap, 0xffffffff).data
                return pixels.count(bytes.fromhex(bgra)) > 1000

            wait('painted editor highlights', lambda: painted('916342ff'))
            # Normal must expose the pane, while explicit highlights stay painted.
            # Sample empty text cells away from floating messages and the cursor.
            blank = win.get_image(690, 120, 80, 120, X.ZPixmap, 0xffffffff).data
            assert bytes.fromhex('ac16bdff') not in blank, 'Nvim painted a solid editor background'
            # Renux's four-pixel bar overrides Nvim's normal-mode block cursor.
            # Check the first glyph after the resize has settled.
            def bar_cursor():
                strip = win.get_image(535, 53, 5, 15, X.ZPixmap, 0xffffffff).data
                color = strip[:4]
                return all(strip[i:i+16] == color * 4 for i in range(0, len(strip), 20)) and any(
                    strip[i+16:i+20] != color for i in range(0, len(strip), 20))

            wait('Renux bar cursor', bar_cursor)
            # With 'mouse' disabled a drag copies the displayed cells locally;
            # Nvim stays in Normal mode with the cursor on the first line.
            fake_input(x, X.MotionNotify, x=536, y=80)
            fake_input(x, X.ButtonPress, 1)
            fake_input(x, X.MotionNotify, x=628, y=80)
            fake_input(x, X.ButtonRelease, 1)
            x.sync()
            key('Control_L', 'Shift_L', 'c')
            assert query('[mode(), line(".")]') == ['n', 1]
            key('i')
            key('Control_L', 'Shift_L', 'v')
            wait('local grid copy', lambda: 'click' in query('getline(1)'))
            key('Escape')
            key('u')
            wait('undo local paste', lambda: query('getline(1)') == 'hifirst')

            query("execute('set mouse=a')")

            # A single lost channel shouldn't expose and resize the fallback TUI.
            # Wait for the debounced PTY resize too, not just the smaller GUI.
            size = query('[&lines, &columns]')
            wait('matching terminal dimensions', lambda: all(
                [ui['height'], ui['width']] == size for ui in query('nvim_list_uis()')))
            channel = gui()['chan']
            query(f'chanclose({channel})')

            def reconnected():
                assert query('[&lines, &columns]') == size
                assert painted('916342ff')
                return (gui() or {}).get('chan', channel) != channel

            wait('reconnect after channel loss', reconnected)

            # Track the original buffer's highlight, not just Nvim's final
            # logical window position. Opening and closing must both slide.
            def marker_x():
                row = win.get_image(520, 190, 520, 1, X.ZPixmap, 0xffffffff).data
                return row.find(bytes.fromhex('916342ff') * 2) // 4

            def split_motion(command):
                start = time.monotonic()
                seen = [marker_x()]
                query(f"execute('{command}')")
                while time.monotonic() - start < .45:
                    seen.append(marker_x())
                    time.sleep(.004)
                assert min(seen) >= 0 and len(set(seen)) > 2, (command, set(seen))
                return seen[0], seen[-1]

            left, right = split_motion('topleft 18vnew')
            assert right > left and split_motion('close') == (right, left)
            # A Kitty image travels over the TUI stream, not the GUI's text grid.
            # Exercise single-grid text and highlighted Cairo rows together.
            # Scrolling must move the cached glyphs off screen and back again.
            query("execute('set pumheight=5 | highlight RowTest guifg=#f13379 gui=bold')")
            match_id = query("matchadd('RowTest', 'hifirst')")
            wait('composed grid', lambda: len(query('nvim_list_uis()')) == 2 and not gui())

            def first_row_visible():
                pixels = win.get_image(520, 0, 520, 680, X.ZPixmap, 0xffffffff).data
                return pixels.count(bytes.fromhex('7933f1ff')) > 4

            wait('composed text and highlights', lambda: first_row_visible() and painted('916342ff'))
            query("execute('normal! G')")
            wait('scrolled text clears', lambda: not first_row_visible())
            query("execute('normal! gg')")
            wait('scrolled text returns', first_row_visible)
            query(f'matchdelete({match_id})')
            query("execute('set pumheight=0')")
            wait('multigrid restored', gui)
            # Multigrid has a shorter PTY than the composed grid. Sending
            # the image before that pending resize can immediately clear it.
            wait('multigrid terminal resize', lambda: all(
                [ui['height'], ui['width']] == size for ui in query('nvim_list_uis()')))
            if query("exists('*nvim_ui_send')"):
                import base64
                pixels = base64.b64encode(bytes.fromhex('17cfea') * 64).decode()
                def kitty(command):
                    query(f'nvim_ui_send("\\e_G{command}\\e\\\\")')
                kitty('a=T,f=24,s=8,v=8,c=8,r=4,i=91,C=1,q=2;' + pixels)
                wait('Kitty image in graphical editor', lambda: painted('eacf17ff'))
                kitty('a=d,d=I,i=91,q=2;')
                wait('Kitty image removed', lambda: not painted('eacf17ff'))

            key('i')
            key('F7')
            wait('completion menu', lambda: query('pumvisible()') and painted('455c32ff'))
            fake_input(x, X.MotionNotify, x=595, y=110)
            fake_input(x, X.ButtonPress, 1)
            fake_input(x, X.ButtonRelease, 1)
            x.sync()
            wait('completion selection', lambda: not query('pumvisible()') and 'candidate' in query('getline(1)'))
            key('Escape')
            key('u')
            wait('undo completion', lambda: query('getline(1)') == 'hifirst')
            key('Shift_L', 'semicolon')
            for ch in 'tabnew':
                key(ch)
            wait('command line', lambda: query('getcmdline()') == 'tabnew')
            key('Return')
            wait('new tab', lambda: query('tabpagenr()') == 2 and not painted('916342ff'))
            fake_input(x, X.MotionNotify, x=555, y=65)
            fake_input(x, X.ButtonPress, 1)
            fake_input(x, X.ButtonRelease, 1)
            x.sync()
            wait('tab click', lambda: query('tabpagenr()') == 1 and painted('916342ff'))
            fake_input(x, X.MotionNotify, x=800, y=320)
            fake_input(x, X.ButtonPress, 1)
            fake_input(x, X.ButtonRelease, 1)
            x.sync()
            wait('mouse input', lambda: query('line(".")') > 1)
            fake_input(x, X.ButtonPress, 5)
            fake_input(x, X.ButtonRelease, 5)
            x.sync()
            wait('wheel scroll', lambda: query('line("w0")') > 1)
            width = gui()['width']
            key('Control_L', 'equal')
            wait('text zoom', lambda: gui()['width'] < width)
            palette('toggle nvim')
            wait('GUI detach', lambda: len(query('nvim_list_uis()')) == 1)
            assert not query('nvim_list_uis()')[0]['ext_multigrid']
            key('g')
            key('g')
            wait('TUI input', lambda: query('line(".")') == 1)
            palette('toggle nvim')
            wait('GUI reattach', gui)
            assert query('getline(1)') == 'hifirst' and fixture.read_text().startswith('first\n')

            rows = gui()['height']
            query("execute('set guifont=Monospace:h18 linespace=5')")
            wait('GUI font and line spacing', lambda: gui()['height'] < rows)
            query("execute('set guifont= linespace=0')")
            wait('restore Renux metrics', lambda: gui()['height'] == rows)
            query("execute('let g:neovide_scale_factor = 1.25')")
            wait('GUI scale factor', lambda: gui()['height'] < rows)
            query("execute('unlet g:neovide_scale_factor')")
            wait('restore local zoom', lambda: gui()['height'] == rows)
            if query("exists('*nvim_ui_send')"):
                # Snacks uses virtual placements. The foreground encodes the
                # image ID, combining marks the row and column.
                query("execute('call clearmatches() | set termguicolors | highlight ImageTest guifg=#123456 guisp=#000011 guibg=#426391 gui=nocombine')")
                kitty('a=t,f=24,s=8,v=8,i=1193046,q=2;' + pixels)
                kitty('a=p,U=1,c=8,r=4,i=1193046,p=17,C=1,q=2;')
                marks = '\u0305\u030d\u030e\u0310\u0312\u033d\u033e\u033f'
                for row in range(4):
                    strip = ''.join('\U0010eeee' + marks[row] + col for col in marks)
                    query(f"nvim_buf_set_extmark(0,nvim_create_namespace('images'),{row+3},0,"
                          f"{{'virt_text':[['{strip}','ImageTest']],'virt_text_pos':'overlay'}})")
                wait('image above cell backgrounds', lambda: painted('eacf17ff'))
                assert len(query('nvim_list_uis()')) == 2 and not gui()
                kitty('a=d,d=I,i=1193046,q=2;')
                wait('image cleared with placeholder still present', lambda: not painted('eacf17ff'))
                query("nvim_buf_clear_namespace(0,nvim_create_namespace('images'),0,-1)")

            def preview():
                blocks = json.loads(rex('block', 'ls', '-s', sid, '--json'))['blocks']
                for item in blocks:
                    if item['flavor'] == 'dev.renux.markdown.document':
                        doc = rex('block', 'call', '-b', item['block_id'], 'document')
                        return json.loads(doc)['markdown'].startswith('hifirst\n')

            palette('preview current')
            wait('unsaved Markdown preview', preview)
            time.sleep(.4)  # Let the palette finish dismissing before the next shortcut.
            wait('preview focus', lambda: query('g:focus') == 'FocusLost')
            rex('block', 'focus', block)
            wait('editor focus', lambda: query('g:focus') == 'FocusGained')
            Path('clean.md').write_text('clean\n')
            query("execute('edit clean.md')")
            assert query("[&modified, getbufvar('#', '&modified')]") == [0, 1]

            def blocks():
                return {b['block_id'] for b in json.loads(rex('block', 'ls', '-s', sid, '--json'))['blocks']}

            key('Control_L', 'Shift_L', 'e')
            wait('immediate editor pane close', lambda: block not in blocks())
            assert fixture.read_text().startswith('first\n')
            assert wid['focused_block_id'] in blocks()

        # A workspace containing another editor closes without a prompt too.
        Path('address').unlink()
        rex('block', 'new', '-s', sid, flavor, json.dumps({'cwd': tmp}))
        wait('second Neovim', Path('address').exists)
        rex('window', 'new', '-s', sid, '--focus=false')
        time.sleep(.4)
        key('Control_L', 'Shift_L', 'w')
        assert app.wait(timeout=5) == 0
        sibling, = json.loads(rex('window', 'ls', '-s', sid, '--json'))['windows']
        assert sibling['window_id'] != wid['window_id']

        # The palette closes only its own session, not another running on this server.
        target = rex('new', 'close')
        tab, = json.loads(rex('window', 'ls', '-s', target, '--json'))['windows']
        rex('window', 'new', '-s', target, '--focus=false')
        app = sp.Popen([renux, '--single', tab['window_id']], env=env)
        win = wait('new GTK window', window)
        win.set_input_focus(X.RevertToParent, X.CurrentTime)
        x.sync()
        time.sleep(.4)
        palette('close session')
        assert app.wait(timeout=5) == 0
        sessions = {s['session_id'] for s in json.loads(rex('ls', '--json'))['sessions']}
        assert target not in sessions and sid in sessions
        print('Nvim GUI: multigrid, keys, clipboard, resize, completion, tabs, mouse, scrolling, zoom, TUI round trip, reconnect, live preview and immediate pane/tab/session close passed')
    finally:
        for process in (app, server, daemon):
            if process and process.poll() is None:
                process.terminate()
                process.wait(timeout=5)
        x.close()
