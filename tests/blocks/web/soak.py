"""Opt in with python -B tests/blocks/web/gui.py /path/to/renux --soak 7200.

Uses gui.py's dependencies and isolation. Seconds are a minimum, not a timeout.
The same binary connects over HTTP for the Kitty viewers unless overridden with
RENUX_TEST_TERMINAL_CLIENT. RSS sums process resident sets, including shared pages.
"""
import os
from pathlib import Path
import subprocess as sp
import time

URL = 'http://127.0.0.1:8765'
PAGE = b'''<!doctype html><title>Scroll</title>
    <style>body {background:#275bab; height:300vh}</style>
    <script>onscroll = () => document.body.style.background = scrollY > 20 ? '#8045bc' : '#275bab'</script>'''


def tree(pid, children):
    # Include reaped child ticks. Chromium can replace workers during an idle sample.
    try:
        stat = Path('/proc', str(pid), 'stat').read_bytes().rsplit(b') ', 1)[1].split()
    except FileNotFoundError:
        return
    yield pid, sum(map(int, stat[11:15])), int(stat[21])
    for child in children(pid):
        yield from tree(child, children)


def idle(g, viewers, seconds):
    def sample():
        groups = {'owner': [g.app], 'rex': [g.server], 'viewers': viewers}
        totals = {}
        for name, procs in groups.items():
            assert all(p.poll() is None for p in procs), name
            data = [row for p in procs for row in tree(p.pid, g.children)]
            totals[name] = sum(row[1] for row in data), sum(row[2] for row in data)
        return totals

    start = time.monotonic()
    before = sample()
    time.sleep(seconds)
    after = sample()
    elapsed = time.monotonic() - start
    for name, (ticks, pages) in after.items():
        cpu = (ticks - before[name][0]) / os.sysconf('SC_CLK_TCK') / elapsed * 100
        print(f'{name} idle {elapsed:.1f}s: {cpu:.2f}% of one CPU, '
              f'{pages * os.sysconf("SC_PAGE_SIZE") / 2**20:.1f} MiB RSS', flush=True)


def run(g, seconds):
    g.navigate('soak')
    g.wait('scroll fixture', lambda: g.color('275bab'))
    second = g.rex('block', 'new', '-b', g.shell, '--split=below', g.flavor)
    g.wait('second Browser', lambda: 'Ctrl+L URL' in g.rex('capture', '-b', second))
    time.sleep(1)
    g.navigate('visual')
    g.wait('second fixture', lambda: g.color('178167', 450, 500))
    homes = set(g.root.glob('renux-tabs-*'))
    assert len(homes) == 2 and g.home in homes
    g.rex('block', 'focus', g.block)
    viewers = []
    windows = [g.win]

    def attach(color):
        viewer = os.environ.get('RENUX_TEST_TERMINAL_CLIENT', g.renux)
        viewers.append(sp.Popen([viewer], env=dict(g.env, RENUX_SERVER=URL)))
        win = g.wait('late client', lambda: g.window(*windows))
        win.configure(x=len(windows) * 1100, y=0, width=1100, height=680)
        g.x.sync()
        windows.append(win)
        g.wait('late Kitty frames', lambda: g.color(color, target=win) and g.color('178167', 450, 500, win))

    def disconnect():
        proc = viewers.pop()
        proc.terminate()
        try:
            proc.wait(timeout=5)
        except sp.TimeoutExpired:
            proc.kill()
            proc.wait(timeout=5)
            raise
        windows.pop()

    def wheel(down, source=0):
        expected = '8045bc' if down else '275bab'
        if source:
            # Some Xvfb builds clamp the pointer to x < 1280.
            g.win.configure(x=1100 * source)
            windows[source].configure(x=0)
            windows[source].set_input_focus(g.X.RevertToParent, g.X.CurrentTime)
            g.click()
            time.sleep(.4)
        start = time.monotonic()
        g.click(5 if down else 4)
        times = []
        for win in windows:
            g.wait('scroll repaint', lambda: g.color(expected, target=win), interval=.005)
            times.append((time.monotonic() - start) * 1000)
        time.sleep(.3)  # Let the wheel animation settle before reversing direction.
        if source:
            windows[source].configure(x=1100 * source)
            g.win.configure(x=0)
            g.x.sync()
        return times[0], times[-1]

    try:
        attach('275bab')
        attach('275bab')
        start = time.monotonic()
        while time.monotonic() - start < seconds:
            time.sleep(2)
            idle(g, viewers, min(60, max(1, seconds // 2)))
            samples = [wheel(i % 2 == 0) for i in range(20)]
            for label, values in zip(('native', 'all clients'), zip(*samples)):
                values = sorted(values)
                print(f'wheel to {label} pixels (ms, n=20): p50={values[9]:.1f}, p95={values[18]:.1f}', flush=True)
            g.click(px=450, py=500)
            time.sleep(.4)
            for key, color in [('b', '275bab'), ('g', '178167')]:
                g.key(key)
                g.wait('second Browser repaint', lambda: all(g.color(color, 450, 500, win) for win in windows))
            g.click()
            disconnect()
            wheel(True, source=1)
            attach('8045bc')
            wheel(False, source=2)
            g.win.set_input_focus(g.X.RevertToParent, g.X.CurrentTime)
            g.x.sync()
            assert g.requests.count('/soak') == g.requests.count('/visual') == 1
            assert set(g.root.glob('renux-tabs-*')) == homes
            print(f'{time.monotonic() - start:.1f}s: reconnect passed', flush=True)
    finally:
        while viewers:
            disconnect()

    start = time.monotonic()
    descendants = [Path('/proc', str(pid)) for pid, _, _ in tree(g.app.pid, g.children) if pid != g.app.pid]
    for block in (second, g.block):
        g.rex('block', 'close', block)
    g.wait('Browser processes and profiles removed', lambda: not any(p.exists() for p in descendants)
           and not list(g.root.glob('renux-tabs-*')) and not list((g.root / 'renux-browser').glob('*.sock')))
    assert g.app.poll() is None
    print(f'Browser cleanup: {time.monotonic() - start:.2f}s')
