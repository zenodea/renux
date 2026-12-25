"""Read the Browser controls exposed to assistive tools in gui.py's private session."""
import os
from pathlib import Path
import socket
import time

if (os.environ.get('DBUS_SESSION_BUS_ADDRESS') != 'unix:path=' + str(Path.cwd() / 'bus')
        or Path.home() != Path.cwd() or {name for _, name in socket.if_nameindex()} != {'lo'}):
    raise SystemExit('Run through the isolated Browser GUI test')

import gi
gi.require_version('Atspi', '2.0')
from gi.repository import Atspi


def controls(node):
    yield node
    for index in range(node.get_child_count()):
        child = node.get_child_at_index(index)
        if child:
            yield from controls(child)


deadline = time.monotonic() + 5
expected = {'Address or search', 'Viewport size · Fit to pane', 'Agent access: Private', 'Private, current mode', 'Observe', 'Control', 'Browser fixture'}
while True:
    states = {obj.get_name(): obj.get_state_set() for obj in controls(Atspi.get_desktop(0))}
    if (expected <= states.keys() and states['Private, current mode'].contains(Atspi.StateType.FOCUSED)
            and states['Agent access: Private'].contains(Atspi.StateType.EXPANDED)):
        break
    if time.monotonic() > deadline:
        raise AssertionError(f'Expected expanded Agent panel with focus on Private; missing: {expected - states.keys()}')
    time.sleep(.05)
print('Browser: AT-SPI names, focus and expanded state passed')
