"""Terminal placeholder for the local Renux browser window."""
import signal
import sys


class Integration:
    def __init__(self, directory, cwd):
        self.argv = [sys.executable, '-IB', __file__]
        self.env = {}


if __name__ == '__main__':
    print('This page runs in local Renux.\nIt cannot be shared through the terminal.', flush=True)
    signal.pause()
