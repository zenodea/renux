#!/usr/bin/env python3
"""uv run --no-project --with python-xlib --with pillow python tests/blocks/rip/gui.py zig-out/bin/renux /path/to/rip [screenshots]"""
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
import json
import os
from pathlib import Path
import shlex
import subprocess as sp
import sys
import tempfile
import threading
import time

from PIL import Image, ImageChops
from Xlib import X, XK, display
from Xlib.ext.xtest import fake_input


def wait(label, check):
    deadline = time.monotonic() + 8
    while not (result := check()):
        if time.monotonic() >= deadline:
            raise AssertionError('Timed out waiting for ' + label)
        time.sleep(.05)
    return result


def key(*names):
    codes = [x.keysym_to_keycode(XK.string_to_keysym(name)) for name in names]
    assert all(codes), names
    for code in codes:
        fake_input(x, X.KeyPress, code)
    for code in reversed(codes):
        fake_input(x, X.KeyRelease, code)
    x.sync()


def click_at(px, py):
    fake_input(x, X.MotionNotify, x=px, y=py)
    fake_input(x, X.ButtonPress, 1)
    fake_input(x, X.ButtonRelease, 1)
    x.sync()


def type_text(text):
    for ch in text:
        if ch == '!':
            key('Shift_L', '1')
        else:
            key({' ': 'space', '/': 'slash', '-': 'minus'}.get(ch, ch))


class Model(BaseHTTPRequestHandler):
    # Hold a real turn open across both switches. No external model or credentials.
    resume_stream = threading.Event()
    turns = []

    def do_POST(self):
        body = json.loads(self.rfile.read(int(self.headers['Content-Length'])))
        self.turns.append(body['model'])
        self.send_response(200)
        self.send_header('Content-Type', 'text/event-stream')
        self.end_headers()

        def send(delta, reason=None):
            data = dict(id='test', object='chat.completion.chunk', created=0, model=body['model'],
                        choices=[dict(index=0, delta=delta, finish_reason=reason)])
            self.wfile.write(('data: ' + json.dumps(data) + '\n\n').encode())
            self.wfile.flush()
        send(dict(role='assistant', content='Streaming **first**'))
        self.resume_stream.wait(20)
        send(dict(content=' and last.'))
        send({}, 'stop')
        self.wfile.write(b'data: [DONE]\n\n')


def fixture(path, port):
    timestamp = '2026-01-01T12:00:00.000Z'
    history = ''.join(f'### Milestone {n}\n\nLocal checks for **phase {n}**: `hello` and `world`.\n\n'
                      for n in range(1, 26))
    patch = '--- a/sample.py\n+++ b/sample.py\n@@ -1 +1 @@\n-print(42)\n+print(21 * 2)\n'
    markdown = r'''**Fixture ready**

| Stage | Result |
| --- | --- |
| Parse | OK |
| Run | Done |

$$
\int_0^1 x^2\,dx=\frac{1}{3}
$$

```mermaid
flowchart LR
    Parse --> Run --> Check
```

[View sample.py](sample.py:1)

```c
int answer = 21 * 2;
```
'''
    user = dict(role='user', content='Check the local fixture')
    assistant = dict(role='assistant', api='openai-completions', provider='fake', model='fake-model',
                     usage=dict(input=1, output=1))
    call = dict(type='toolCall', id='call1', name='edit', arguments=dict(path='sample.py'))
    tool = dict(role='toolResult', toolCallId='call1', toolName='edit', isError=False,
                details=dict(patch=patch), content=[dict(type='text', text='Updated sample.py')])
    messages = [user, dict(assistant, stopReason='toolUse', content=[dict(type='text', text=history), call]),
                tool, dict(assistant, stopReason='stop', content=[dict(type='text', text=markdown)])]
    entries = [dict(type='session', version=3, id='12345678-1234-4000-8000-123456789abc',
                    timestamp=timestamp, cwd=str(path.parent))]
    for i, message in enumerate(messages, 1):
        entries.append(dict(type='message', timestamp=timestamp, id=f'{i:08x}', parentId=None if i == 1 else f'{i-1:08x}',
                            message=dict(message, timestamp=1767268800000 + i)))
    Path('sample.py').write_text('print(21 * 2)\n')
    Path('.rip').mkdir()
    fake = dict(baseUrl=f'http://127.0.0.1:{port}/v1', api='openai-completions', apiKey='offline-fixture',
                models=[dict(id='fake-model'), dict(id='other-model')])
    Path('.rip/models.json').write_text(json.dumps(dict(providers=dict(fake=fake))))
    path.write_text(''.join(json.dumps(entry) + '\n' for entry in entries))


# Create a fresh X server unconditionally. Never send XTest events to the host desktop.
renux, rip = (str(Path(arg).resolve(strict=True)) for arg in sys.argv[1:3])
plugin = Path(__file__).resolve().parents[3] / 'scripts/rex_blocks/plugin.py'
with tempfile.TemporaryDirectory() as tmp:
    root = Path(tmp)
    shots = Path(sys.argv[3]).absolute() if len(sys.argv) > 3 else root
    shots.mkdir(parents=True, exist_ok=True)
    os.chdir(root)
    bus = 'unix:path=' + tmp + '/bus'
    url = 'unix://' + tmp + '/server.sock'
    env = dict(PATH=tmp + '/bin:' + os.environ['PATH'], HOME=tmp, TMPDIR=tmp, XDG_RUNTIME_DIR=tmp,
               REX_RUNTIME_DIR=tmp, RIP_HOME=tmp + '/.rip', RIP_OFFLINE='1', LANG='C.UTF-8',
               GDK_BACKEND='x11', GDK_DISABLE='gl', GSK_RENDERER='cairo', GTK_A11Y='none', GSETTINGS_BACKEND='memory',
               DBUS_SESSION_BUS_ADDRESS=bus, DBUS_SYSTEM_BUS_ADDRESS='unix:path=' + tmp + '/unused')
    model = ThreadingHTTPServer(('127.0.0.1', 0), Model)
    threading.Thread(target=model.serve_forever, daemon=True).start()
    fixture(root / 'fixture.jsonl', model.server_port)
    Path('bin').mkdir()
    Path('bin/rip').write_text('#!/bin/sh\nexec ' + shlex.quote(rip) +
                               ' --offline --no-approve --session "$HOME/fixture.jsonl" "$@"\n')
    Path('bin/rip').chmod(0o700)
    Path('init.lua').write_text('rex.plugin{ name="renux", command={' + ','.join(
        json.dumps(arg) for arg in (sys.executable, '-B', str(plugin))) + '} }\n')
    Path('bus.conf').write_text('''<busconfig><type>session</type><listen>unix:tmpdir=.</listen>
        <policy context="default"><allow own="*"/><allow send_destination="*"/>
        <allow receive_sender="*"/></policy></busconfig>''')

    def rex(*args):
        return sp.check_output(['rex', '--autostart=false', '-S', url, *args], env=env,
                               text=True, timeout=6).strip()

    def window(exclude=None):
        for w in x.screen().root.query_tree().children:
            if w.id != exclude and w.get_attributes().map_state == X.IsViewable and w.get_geometry().width > 300:
                return w

    def frame():
        return json.loads(rex('block', 'call', '-b', block, 'gui',
                              '{"seq":0,"client":"1111111111111111"}'))['frame']

    def terminal():
        return rex('capture', '-b', block)

    def shot(name=None, source=None):
        source = source or win
        size = source.get_geometry()
        pixels = source.get_image(0, 0, size.width, size.height, X.ZPixmap, 0xffffffff).data
        image = Image.frombytes('RGB', (size.width, size.height), pixels, 'raw', 'BGRX')
        if name:
            image.save(shots / (name + '.png'))
        return image

    def changed(before, source=None):
        # Compare the transcript, not the blinking cursor or Vim mode label.
        delta = ImageChops.difference(before, shot(source=source)).crop((20, 20, 1000, 510))
        return sum(delta.convert('L').histogram()[30:])

    def has_item(text):
        return any(text in item['text'] for item in frame().get('items', ()))

    def draft(text):
        wait('live draft: ' + text, lambda: frame().get('prompt') == text)
        wait('same draft on PTY', lambda: text in terminal().splitlines()[-2])

    daemon = server = app = other = x = None
    # Xvfb reads this cookie before reporting the display it allocated.
    os.environ['XAUTHORITY'] = env['XAUTHORITY'] = str(root / 'auth')
    Path('auth').touch(mode=0o600)
    cookie = os.urandom(16).hex()
    sp.run(['xauth', 'add', ':0', '.', cookie], env=env, check=True)
    xvfb = sp.Popen(['Xvfb', '-displayfd', '1', '-auth', 'auth', '-nolisten', 'tcp', '-screen', '0', '1280x900x24'],
                    env=env, stdout=sp.PIPE)
    try:
        env['DISPLAY'] = ':' + str(int(xvfb.stdout.readline()))
        sp.run(['xauth', 'add', env['DISPLAY'], '.', cookie], env=env, check=True)
        x = display.Display(env['DISPLAY'])
        daemon = sp.Popen(['dbus-daemon', '--config-file=bus.conf', '--nofork', '--address=' + bus], env=env)
        wait('private session bus', Path('bus').exists)
        server = sp.Popen(['rex', 'server', 'run', '--listen', url, '--config', str(root / 'init.lua'),
                           '--restore=false', '--state-dir', tmp + '/state'], env=env, stderr=sp.DEVNULL)
        wait('private Rex server', Path('server.sock').exists)
        flavor = 'dev.renux.rip.agent'
        wait('rip plugin', lambda: flavor in rex('block', 'types'))
        sid = rex('new', 'test')
        wid, = json.loads(rex('window', 'ls', '-s', sid, '--json'))['windows']
        block = rex('block', 'new', '-s', sid, flavor, json.dumps({'cwd': tmp}))
        rex('block', 'zoom', '--on', block)
        app = sp.Popen([renux, '--single', wid['window_id']], env=env)
        win = wait('GTK window', window)
        win.set_input_focus(X.RevertToParent, X.CurrentTime)
        win.configure(x=0, y=0, width=1024, height=720)
        x.sync()
        wait('rip terminal', lambda: 'Fixture ready' in terminal())
        wait('live conversation', lambda: has_item('Fixture ready'))
        assert frame()['mode'] == 'normal'
        time.sleep(1.5)  # Initial layout, local math and Mermaid renderers.
        initial = shot('gui')
        # Search the native transcript, not the hidden text grid.
        key('Control_L', 'Shift_L', 'f')
        time.sleep(.2)
        type_text('milestone')
        wait('search preview', lambda: changed(initial) > 2000)
        time.sleep(.3)
        first_hit = shot('find')
        key('Return')
        wait('next match', lambda: ImageChops.difference(first_hit, shot()).crop((60, 110, 205, 242)).getbbox())
        shot('find-next')
        key('Escape')
        key('Control_L', 'End')
        # A diagram above the last code block can finish loading during search.
        wait('dismiss find', lambda: ImageChops.difference(initial, shot()).crop((90, 532, 290, 602)).getbbox() is None)
        assert not frame()['terminal'] and not frame()['prompt']

        # Both picker choices use the isolated loopback provider.
        assert any(i.get('diff') for i in frame()['items'] if i['kind'] == 'tool')
        click_at(190, 667)
        wait('model picker', lambda: (frame().get('menu') or {}).get('kind') == 'model')
        time.sleep(.2)
        shot('models')
        click_at(145, 558)  # Select the second row; keyboard focus stays with rip.
        wait('model choice', lambda: frame().get('model') == 'other-model')
        time.sleep(.25)
        if frame()['mode'] == 'normal':
            key('i')
        type_text('/resume')
        key('Return')
        wait('session picker', lambda: (frame().get('menu') or {}).get('kind') == 'session')
        time.sleep(.25)
        shot('resume')
        key('Escape')
        wait('session list closed', lambda: frame().get('menu') is None)
        key('Control_L', 'o')
        wait('expanded tool results', lambda: frame().get('calls'))
        time.sleep(.4)
        bottom = shot('expanded')
        desktop = shot(source=x.screen().root)
        # GtkLabel tracks the hovered link on motion, before the press.
        fake_input(x, X.MotionNotify, x=122, y=383)
        x.sync()
        time.sleep(.15)
        click_at(122, 383)
        def preview_delta():
            popup = (0, 389, 650, 798)
            delta = ImageChops.difference(desktop, shot(source=x.screen().root)).crop(popup)
            return sum(delta.convert('L').histogram()[30:])

        wait('file preview', lambda: preview_delta() > 5000)
        time.sleep(.4)
        preview = shot('preview', x.screen().root)
        # The file name also appears if Rex rejects the read. Look for the
        # highlighted source line, not just the popover's frame.
        assert sum(preview.crop((68, 436, 210, 466)).convert('L').histogram()[165:]) > 130
        key('Escape')
        wait('dismiss file preview', lambda: preview_delta() < 1500)
        # /resume was typed in Insert mode. Only the preview may take the Escape.
        assert frame()['mode'] == 'insert' and not frame()['prompt']
        key('Escape')
        wait('Normal mode before the click', lambda: frame().get('mode') == 'normal')

        def wheel(button):
            fake_input(x, X.MotionNotify, x=620, y=310)
            for _ in range(12):
                fake_input(x, X.ButtonPress, button)
                fake_input(x, X.ButtonRelease, button)
            x.sync()
            time.sleep(.45)

        key('Page_Up')
        wait('native page up', lambda: changed(bottom) > 2000)
        time.sleep(.25)
        assert not frame()['terminal'], 'page up unexpectedly switched to the terminal'
        wheel(4)
        wait('older messages', lambda: changed(bottom) > 2000)
        middle = shot('middle')
        click_at(102, 614)
        wait('click to insert', lambda: frame().get('mode') == 'insert')
        type_text('draft')
        draft('draft')
        time.sleep(.25)
        assert changed(middle) < 500, 'typing jumped to the bottom'
        wheel(5)
        key('Control_L', 'End')
        wait('latest messages', lambda: changed(bottom) < 500)
        click_at(98, 614)
        wait('click to move caret', lambda: frame().get('cursor') == 0)
        type_text('a')
        draft('adraft')
        key('Escape')
        type_text('dd')
        wait('cleared draft', lambda: frame().get('prompt') == '')

        # Drag-select native code, copy, and paste into the actual rip editor.
        key('i')
        fake_input(x, X.MotionNotify, x=97, y=482)
        fake_input(x, X.ButtonPress, 1)
        for px in range(99, 285, 18):
            fake_input(x, X.MotionNotify, x=px, y=482)
            x.sync()
            time.sleep(.02)
        fake_input(x, X.ButtonRelease, 1)
        x.sync()
        time.sleep(.2)
        shot('selection')
        key('Control_L', 'Shift_L', 'c')
        time.sleep(.2)
        key('Control_L', 'Shift_L', 'v')
        time.sleep(.25)
        shot('pasted')
        draft('int answer = 21 * 2;')
        key('Control_L', 'u')
        draft('')
        # /help is not a rip command. Never submit it as a model prompt.
        type_text('/help')
        draft('/help')
        time.sleep(.2)
        gui = shot('draft')
        key('Control_L', 'Shift_L', 'F12')
        wait('terminal painted', lambda: changed(gui) > 2000)
        tui = shot('terminal')
        key('BackSpace')
        draft('/hel')
        key('Control_L', 'Shift_L', 'F12')
        wait('GUI restored', lambda: changed(gui) < 500)
        key('p')
        draft('/help')

        # Vim selection belongs to the running prompt, even in the graphical view.
        key('Escape')
        key('v')
        wait('Visual mode', lambda: frame().get('mode') == 'visual' and 'VISUAL' in terminal())
        assert frame()['selection']['end'] > frame()['selection']['start']
        assert not frame()['terminal']
        shot('visual')
        key('Escape')
        wait('Normal mode', lambda: frame().get('mode') == 'normal')
        wait('visual selection cleared', lambda: frame().get('selection') is None)
        type_text('ddi/session')
        draft('/session')
        wait('completion menu', lambda: frame().get('menu'))
        time.sleep(.2)
        shot('completion')
        key('Return')
        wait('session info', lambda: 'Session Info' in terminal() and has_item('Session Info'))
        for command, menu in [('tree', 'tree'), ('settings', 'settings'), ('scoped-models', 'scope'), ('fork', 'fork')]:
            type_text('/' + command)
            key('Return')
            wait(menu, lambda: (frame().get('menu') or {}).get('kind') == menu)
            time.sleep(.25)
            shot(menu)
            if menu == 'settings':
                type_text('theme')
                wait('filter settings', lambda: frame()['menu']['rows'][0]['label'] == 'Theme')
                key('Return')
                wait('theme picker', lambda: frame()['menu']['title'] == 'Theme')
                time.sleep(.25)
                shot('themes')
                key('Escape')
                wait('back to settings', lambda: frame()['menu']['kind'] == 'settings')
            key('Escape')
            wait('dismiss ' + menu, lambda: not frame()['terminal'] and not frame().get('menu'))
        type_text('!echo localtest')
        draft('!echo localtest')
        key('Return')
        wait('shell output', lambda: terminal().count('localtest') == 2 and any(
            item['kind'] == 'shell' and 'localtest' in item['text'] for item in frame().get('items', ())))
        time.sleep(.25)
        shot('session-shell')
        type_text('/hotkeys')
        draft('/hotkeys')
        key('Return')
        wait('keyboard help', lambda: 'Run bash command' in terminal() and has_item('Run bash command'))
        time.sleep(.25)
        shot('hotkeys')
        # A second client on the same block can choose its view independently.
        win.configure(x=0, y=0, width=625, height=810)
        other = sp.Popen([renux, '--single', wid['window_id']], env=env)
        peer = wait('second GTK window', lambda: window(win.id))
        peer.configure(x=645, y=0, width=625, height=810)
        peer.set_input_focus(X.RevertToParent, X.CurrentTime)
        x.sync()
        wait('two clients', lambda: len(json.loads(rex('block', 'call', '-b', block, 'size'))['desired']) == 2)
        time.sleep(.55)
        left, right = shot(), shot(source=peer)
        key('Control_L', 'Shift_L', 'F12')
        wait('only peer switches', lambda: changed(right, peer) > 2000)
        type_text('second')
        draft('second')
        time.sleep(.3)
        assert changed(left) < 500, 'second client switched the first client to terminal'
        shot('two-clients', x.screen().root)
        # Keep the first window's Send pressed while the peer changes the draft.
        # The button's release must not submit the new text.
        fake_input(x, X.MotionNotify, x=568, y=760)
        fake_input(x, X.ButtonPress, 1)
        x.sync()
        time.sleep(.1)
        peer.set_input_focus(X.RevertToParent, X.CurrentTime)
        x.sync()
        type_text('f')
        draft('secondf')
        time.sleep(.35)
        fake_input(x, X.ButtonRelease, 1)
        x.sync()
        time.sleep(.25)
        assert not Model.turns and frame()['prompt'] == 'secondf', 'stale click sent a replacement draft'
        win.set_input_focus(X.RevertToParent, X.CurrentTime)
        x.sync()
        type_text('irst')
        draft('secondfirst')
        time.sleep(.25)
        click_at(568, 760)  # Native send must submit once, not once per attached window.
        wait('streaming response', lambda: frame().get('busy') and has_item('Streaming **first**'))
        time.sleep(.3)
        running = shot('streaming')
        key('Control_L', 'Shift_L', 'F12')
        wait('terminal during stream', lambda: changed(running) > 2000)
        type_text('next')
        draft('next')
        key('Control_L', 'Shift_L', 'F12')
        wait('GUI during stream', lambda: changed(running) < 500)
        assert frame()['busy']
        Model.resume_stream.set()
        wait('final response', lambda: not frame().get('busy') and has_item('Streaming **first** and last.'))
        draft('next')
        assert Model.turns == ['other-model'], Model.turns
        time.sleep(.35)
        shot('finished')
        # Close and reattach a client. Neither the pending draft nor the turn is local UI state.
        other.terminate()
        other.wait(timeout=5)
        wait('one window', lambda: window(win.id) is None)
        other = sp.Popen([renux, '--single', wid['window_id']], env=env)
        peer = wait('reattached window', lambda: window(win.id))
        peer.configure(x=645, y=0, width=625, height=810)
        peer.set_input_focus(X.RevertToParent, X.CurrentTime)
        x.sync()
        wait('restored native transcript', lambda: changed(shot(), peer) < 500)
        type_text('one')
        draft('nextone')
        assert has_item('Streaming **first** and last.') and Model.turns == ['other-model']
        shot('reattached', x.screen().root)
        type_text('a' * 400 + 'end')
        wait('long draft', lambda: frame().get('prompt') == 'nextone' + 'a' * 400 + 'end')
        win.configure(width=405, height=690)
        x.sync()
        time.sleep(.6)
        narrow = shot('narrow')
        key('BackSpace')
        # If the resize hid the last line, BackSpace scrolls to it and every line changes.
        def last_line():
            box = ImageChops.difference(narrow, shot()).crop((36, 436, 410, 584)).getbbox()
            return box and box[1] > 122
        wait('last character visible after resize', last_line)
        assert frame()['prompt'].endswith('en') and Model.turns == ['other-model']
        # A binary that doesn't publish any frames must still get a working PTY.
        other.terminate()
        other.wait(timeout=5)
        wait('peer closed', lambda: window(win.id) is None)
        Path('old.jsonl').write_bytes(Path('fixture.jsonl').read_bytes())
        wrapper = Path('bin/rip')
        wrapper.write_text(wrapper.read_text().replace('exec ', 'unset RIP_VIEW_SOCKET\nexec ').replace('fixture.jsonl', 'old.jsonl'))
        sid = rex('new', 'old')
        wid, = json.loads(rex('window', 'ls', '-s', sid, '--json'))['windows']
        block = rex('block', 'new', '-s', sid, flavor, json.dumps({'cwd': tmp}))
        rex('block', 'zoom', '--on', block)
        other = sp.Popen([renux, '--single', wid['window_id']], env=env)
        peer = wait('terminal-only client', lambda: window(win.id))
        peer.set_input_focus(X.RevertToParent, X.CurrentTime)
        x.sync()
        wait('terminal-only agent', lambda: 'Fixture ready' in terminal() or 'Streaming' in terminal())
        time.sleep(.35)
        type_text('idraft')
        wait('terminal-only edit', lambda: 'draft' in terminal())
        assert frame() == {'terminal': True} and Model.turns == ['other-model']
        shot('terminal-only', peer)
        print('rip GUI: search, file preview, mouse controls, menus, clipboard, scrolling, fallback, shell, streaming, reattach and resize passed')
    finally:
        Model.resume_stream.set()
        model.shutdown()
        model.server_close()
        if x:
            x.close()
        for process in (other, app, server, daemon, xvfb):
            if process and process.poll() is None:
                process.terminate()
                process.wait(timeout=5)
