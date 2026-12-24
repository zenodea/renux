"""Fresh local Rex server and installed Renux prefix. Invoked from gui.py --setup."""
import json
import os
from pathlib import Path
import shlex
import shutil
import subprocess as sp
import sys
import time


def launch(g):
    assert g.flavor not in g.rex('block', 'types')
    # Simulate installing Chromium after Renux starts, without hiding it from the test runner.
    g.shim.rename('pending')
    for program in ('rex', 'sh'):
        Path(program).symlink_to(shutil.which(program))
    # A delayed check lets us dismiss the picker before the answer arrives.
    python = Path('python3')
    python.write_text(f'''#!/bin/sh
if [ "$5" = --check ]; then
    echo check >> {shlex.quote(str(g.root / 'calls'))}
    if [ -f {shlex.quote(str(g.root / 'delay'))} ]; then /usr/bin/sleep 1; fi
fi
exec {shlex.quote(sys.executable)} "$@"
''')
    python.chmod(0o700)
    return sp.Popen([g.renux], env=dict(g.env, PATH=str(g.root)))


def enable(g):
    original = g.config.read_bytes()

    def snap(name):
        time.sleep(.65)
        if prefix := os.environ.get('RENUX_TEST_SCREENSHOT'):
            sp.run(['import', '-window', str(g.win.id), prefix + '-' + name + '.png'], timeout=5, check=True)

    def windows():
        return json.loads(g.rex('window', 'ls', '-s', g.sid, '--json'))['windows']

    def picker():
        g.key('Control_L', 'b')
        g.key('n')
        snap('picker')

    def choose():
        picker()
        g.key('Right')
        g.key('Down')  # Browser is the lower-right main tile.
        g.key('Return')

    snap('welcome')
    for _ in range(4):
        g.click(px=550, py=512)  # Next, then Get Started
        time.sleep(.65)
    g.wait('initial setup', Path('calls').exists)
    g.key('Return')  # Not Now
    snap('initial')
    assert g.config.read_bytes() == original and len(windows()) == 1
    Path('calls').unlink()
    picker()
    g.click(px=660, py=325)  # disabled Browser tile, no dialog or setup
    snap('missing')
    assert g.config.read_bytes() == original and len(windows()) == 1
    assert not Path('calls').exists()
    g.key('Escape')
    time.sleep(.4)
    Path('pending').rename(g.shim)
    Path('delay').touch()
    choose()  # Reopening the picker detects Chromium.
    g.wait('checking installed plugin', Path('calls').exists)
    g.key('Escape')  # dismiss the picker during the check
    time.sleep(1.5)
    Path('delay').unlink()
    assert g.config.read_bytes() == original and len(windows()) == 1
    choose()
    snap('consent')
    g.key('Return')  # Not Now is the safe default
    snap('cancel')
    assert g.config.read_bytes() == original and len(windows()) == 1
    assert g.flavor not in g.rex('block', 'types')
    g.key('Return')
    snap('retry')
    g.key('Right')
    g.key('Return')  # Enable
    snap('enabled')
    g.wait('native block registration', lambda: g.flavor in g.rex('block', 'types'))
    assert g.config.read_bytes().startswith(original)
    assert g.config.read_text().count('rex.plugin') == 1
    backup, = g.config.parent.glob('*.bak')
    assert backup.read_bytes() == original
    g.wait('Browser opens after setup', lambda: len(windows()) == 2)
    assert any(w['focused_block_id'] == g.shell for w in windows())
    return next(w['focused_block_id'] for w in windows() if w['focused_block_id'] != g.shell)
