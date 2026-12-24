"""Run gui.py /path/to/renux --scale with sway and swaymsg on PATH."""
import json
from pathlib import Path
import subprocess as sp
import time

from Xlib import X


BACKGROUND = bytes.fromhex('192330')


def check_edge(win, scale, wait):
    # Sample from the bottom of the address bar into the empty page, away from icons.
    top = round(60 * scale)
    previous, since = None, 0

    def settled():
        nonlocal previous, since
        raw = win.get_image(round(900 * scale), top, 1, round(50 * scale), X.ZPixmap, 0xffffffff).data
        if raw != previous:
            previous, since = raw, time.monotonic()
        if raw[-4:-1][::-1] == BACKGROUND and time.monotonic() - since > .4:
            return [raw[i:i+3][::-1] for i in range(0, len(raw), 4)]

    rows = wait(f'stable Browser start screen at {scale:.0%}', settled)
    # The shadow is darker than the page. A white Chromium frame leaking
    # through the join makes one row brighter than the toolbar just above it.
    edge = next((y for y, rgb in enumerate(rows) if sum(rgb) < sum(BACKGROUND) - 8), None)
    assert edge is not None and edge >= 4, f'No toolbar shadow at {scale:.0%}'
    bar = rows[edge - 4]
    assert sum(bar) > sum(BACKGROUND), f'No toolbar above shadow at {scale:.0%}'
    for y in range(edge - 3, edge):
        assert sum(rows[y]) <= sum(bar) + 3, (
            f'Toolbar seam at {scale:.0%}, y={top + y}: #{rows[y].hex()} brighter than #{bar.hex()}')


def check(renux, env, x, wait, ready):
    root = Path.cwd()
    theme = root / '.config/renux/theme'
    theme.write_text(f'background = #{BACKGROUND.hex()}\nforeground = #cdcecf\ncursor-color = #cdcecf\n')
    Path('.config/renux/settings.ini').write_text(
        f'[renux]\nwelcomed=true\ntheme=file:{theme}\nshow-headers=false\nsharp-gaps=true\n'
        'window-buttons=false\nfont=Berkeley Mono 14\nline-height=1.35\n'
        'window-opacity=0.7\nterminal-opacity=0.7\nblur=true\nwindow-background=true\n')
    Path('sway.config').write_text('''
xwayland disable
swaybg_command -
default_border none
focus_follows_mouse no
output X11-1 mode 1920x1200 pos 0 0 scale 1.67
output X11-2 mode 2200x1400 pos 2100 0 scale 2
for_window [app_id=".*"] floating enable, resize set width 1004 px height 628 px, move position 35 px 13 px
''')
    sway = sp.Popen(['sway', '-c', root / 'sway.config'], env=dict(
        env, WLR_BACKENDS='x11', WLR_X11_OUTPUTS='2', WLR_RENDERER='pixman'))
    app = None
    try:
        display = wait('nested Wayland socket', lambda: next(root.glob('wayland-[0-9]'), None))
        sock = wait('Sway socket', lambda: next(root.glob('sway-ipc.*.sock'), None))

        def ipc(*args):
            return json.loads(sp.check_output(['swaymsg', '-s', sock, '-r', *args], env=env, timeout=5))

        def output(width):
            for w in x.screen().root.query_tree().children:
                if w.get_attributes().map_state == X.IsViewable and w.get_geometry().width == width:
                    return w

        left = wait('first output', lambda: output(1920))
        right = wait('second output', lambda: output(2200))
        right.configure(x=1920, y=0)
        left.set_input_focus(X.RevertToParent, X.CurrentTime)
        x.sync()
        ipc('focus output X11-1')
        app = sp.Popen([renux], env=dict(env, WAYLAND_DISPLAY=display.name, GDK_BACKEND='wayland',
                                        GSK_RENDERER='gl', LP_NUM_THREADS='3', LIBGL_ALWAYS_SOFTWARE='1'))
        wait('Chromium stream', ready)
        # Exercise the original 167% startup, then move the same live window
        # between two outputs and recheck 167% after a scale change.
        for number, scale in [(1, 1.67), (2, 2), (1, 1), (2, 1.25), (1, 1.5), (2, 1.67)]:
            name = f'X11-{number}'
            ipc(f'output {name} scale {scale}')
            ipc(f'[app_id=".*"] move container to output {name}, move position 35 px 13 px')
            actual = next(o['scale'] for o in ipc('-t', 'get_outputs') if o['name'] == name)
            assert round(actual, 2) == scale, (name, scale, actual)
            check_edge(left if number == 1 else right, actual, wait)
            print(f'Browser toolbar: {name} at {actual:.0%} passed')
    finally:
        for proc in (app, sway):
            if proc and proc.poll() is None:
                proc.terminate()
                proc.wait(timeout=6)
