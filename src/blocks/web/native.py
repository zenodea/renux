#!/usr/bin/python3 -IB
"""Relay Chromium's native-messaging frames to this temporary home's owner."""
from pathlib import Path
import select
import socket
import sys


with socket.socket(socket.AF_UNIX) as channel:
    channel.connect(str(Path.home() / 'toolbar.sock'))
    while True:
        readable, _, _ = select.select([0, channel], [], [])
        if 0 in readable:
            data = sys.stdin.buffer.read1(65536)
            if not data:
                break
            channel.sendall(data)
        if channel in readable:
            data = channel.recv(65536)
            if not data:
                break
            sys.stdout.buffer.write(data)
            sys.stdout.buffer.flush()
