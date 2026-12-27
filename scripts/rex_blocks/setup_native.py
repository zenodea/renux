#!/usr/bin/env python3
"""Opt into native blocks on a local Linux Rex. Only --enable may load or edit Lua."""
import ctypes
import errno
import fcntl
import json
import os
from pathlib import Path
import select
import shutil
import socket
import stat
import struct
import subprocess
import sys
import tempfile
import time
from typing import NamedTuple


class Refused(Exception):
    pass


LOCAL = 'Select a local Rex server running under your account.'
OTHER_REX = 'This server is not the rex installed here. Restart Rex after an upgrade, or select a local server.'
OLD_REX = 'Update Rex. Native blocks need a newer Rex server.'
CONFIG = 'Check your Rex configuration or set up native blocks manually.'
CONFLICT = 'Rex already has plugins configured. Set up native blocks manually.'
CHANGED = 'The Rex configuration changed. Check it before trying again.'
READY = 'Native blocks are available.'
MAX_CONFIG = 1024 * 1024


FLAVORS = {
    'Browser': 'dev.renux.web.browser', 'Markdown': 'dev.renux.markdown.document',
    'Nvim': 'dev.renux.nvim.editor', 'Yazi': 'dev.renux.yazi.browser',
    'Rip': 'dev.renux.rip.agent',
    'Lazygit': 'dev.renux.lazygit.repository', 'System': 'dev.renux.system.monitor',
}


def selected():
    try:
        return set(Path(__file__).with_name('blocks.txt').read_text().split())
    except FileNotFoundError:
        return set(FLAVORS)  # Running directly from a checkout.


class Rex:
    def __init__(self, url):
        self.deadline = time.monotonic() + 10
        self.url = url
        self.path = Path(url.removeprefix('unix://'))
        self.exe = shutil.which('rex')
        if not self.exe or not hasattr(socket, 'SO_PEERCRED'):
            raise Refused('Local setup requires Rex on Linux.')
        if (not url.startswith('unix:///') or url != 'unix://' + str(self.path.resolve())
                or any(c in url for c in '?#%') or not url.isprintable()):
            raise Refused(LOCAL)
        self.sock = self.path.lstat()
        if not stat.S_ISSOCK(self.sock.st_mode) or self.sock.st_uid != os.getuid():
            raise Refused(LOCAL)
        # A forwarded socket may also be owned by this user. Check the listening process.
        with socket.socket(socket.AF_UNIX) as peer:
            peer.settimeout(1)
            peer.connect(str(self.path))
            pid, uid, _ = struct.unpack('iII', peer.getsockopt(socket.SOL_SOCKET, socket.SO_PEERCRED, 12))
        if uid != os.getuid():
            raise Refused(LOCAL)
        # A server left running across an upgrade, or a rex that is a wrapper script, also ends here.
        if not os.path.samefile(f'/proc/{pid}/exe', self.exe):
            raise Refused(OTHER_REX)
        status = self.call('server', 'status')
        who = status['you']
        if (status['endpoint'] != url or status['pid'] != pid
                or who['kind'] != 'peer' or who['transport'] != 'unix' or who['uid'] != uid):
            raise Refused(LOCAL)
        if status['api_revision'] < 64:
            raise Refused(OLD_REX)
        self.instance = status['instance_id']

    def call(self, *args):
        if not os.path.samestat(self.path.lstat(), self.sock):
            raise Refused(LOCAL)
        if time.monotonic() >= self.deadline:
            raise Refused('Rex did not respond in time.')
        end = min(time.monotonic() + 2, self.deadline)
        cmd = [self.exe, '--autostart=false', '-S', self.url, *args, '--json']
        # Don't forward diagnostics, Lua output or arbitrary-size API responses to the UI.
        with subprocess.Popen(cmd, stdin=subprocess.DEVNULL, stderr=subprocess.DEVNULL,
                              stdout=subprocess.PIPE) as child:
            data = bytearray()
            try:
                while len(data) < 4 * 1024 * 1024:
                    if not select.select([child.stdout], [], [], max(0, end - time.monotonic()))[0]:
                        raise Refused('Rex did not respond in time.')
                    chunk = os.read(child.stdout.fileno(), 65536)
                    if not chunk:
                        if child.wait(timeout=end - time.monotonic()) == 0:
                            return json.loads(data)
                        break
                    data.extend(chunk)
            finally:
                if child.poll() is None:
                    child.kill()
        raise Refused(CONFIG)

    def advertised(self):
        creators = self.call('block', 'types')['creators']
        # Browser and Markdown always advertise. Others depend on host programs.
        flavors = {f['flavor'] for c in creators if c.get('plugin')
                   and (c.get('availability') or {}).get('state', 'available') == 'available'
                   for f in c['flavors'] if 'terminal' in (f.get('ui') or [])}
        blocks = selected()
        required = blocks & {'Browser', 'Markdown'}
        if required:
            return all(FLAVORS[name] in flavors for name in required)
        return any(FLAVORS[name] in flavors for name in blocks)

    def reload(self):
        if self.call('config', 'reload')['diagnostics']:
            raise Refused(CONFIG)
        until = time.monotonic() + 3
        while not self.advertised():
            if time.monotonic() >= until:
                raise Refused(CONFIG)
            time.sleep(.1)

    def config(self):
        status = self.call('server', 'status')
        if status['instance_id'] != self.instance:
            raise Refused(LOCAL)
        # Reload reconciles every plugin, including pending, disabled and crashed ones.
        if status.get('plugins') or status.get('network_plugins'):
            raise Refused(CONFLICT)
        keymap = self.call('keymap')
        config = keymap['config']
        if keymap['diagnostics'] or config['instance_id'] != self.instance:
            raise Refused(CONFIG)
        return config


def declaration():
    plugin = Path(__file__).with_name('plugin.py')
    python = plugin.with_name('python3')
    # Keep stable Nix profile paths rather than pinning a garbage-collectable store path.
    if not python.is_symlink() or not python.samefile(sys.executable):
        python = Path(sys.executable)
    if sys.version_info < (3, 11) or not plugin.is_file():
        raise Refused('Install Renux with its native blocks and Python 3.11 or newer.')
    if not all(p.is_absolute() and str(p).isprintable() for p in (plugin, python)):
        raise Refused(CONFIG)
    args = ', '.join(json.dumps(str(arg), ensure_ascii=False) for arg in (python, '-B', plugin))
    return ("\nrex.plugin { name = 'renux', command = { " + args + " } }\n").encode()


class File(NamedTuple):
    mode: int
    group: int
    identity: tuple
    data: bytes


def snapshot(path):
    if path.resolve() != path:
        raise Refused(CONFIG)
    try:
        info = path.lstat()
    except FileNotFoundError:
        return None
    if (not stat.S_ISREG(info.st_mode) or info.st_uid != os.getuid() or info.st_nlink != 1
            or info.st_mode & 0o7022 or not info.st_mode & 0o200 or info.st_size > MAX_CONFIG):
        raise Refused(CONFIG)
    with open(path, 'rb', opener=lambda p, flags: os.open(p, flags | os.O_NOFOLLOW | os.O_NONBLOCK)) as f:
        if os.fstat(f.fileno()) != info:
            raise Refused(CHANGED)
        if 'system.posix_acl_access' in os.listxattr(f.fileno()):
            raise Refused(CONFIG)
        return File(stat.S_IMODE(info.st_mode), info.st_gid, (info.st_dev, info.st_ino), f.read(info.st_size + 1))


def stage(path, data, original):
    f = tempfile.NamedTemporaryFile(dir=path.parent, prefix=path.name + '.renux-', suffix='.bak', delete=False)
    try:
        with f:
            if (original and os.fstat(f.fileno()).st_gid != original.group
                    or 'system.posix_acl_access' in os.listxattr(f.fileno())):
                raise Refused(CONFIG)
            f.write(data)
            f.flush()
            os.fchmod(f.fileno(), original.mode if original else 0o600)
            os.fsync(f.fileno())
        return Path(f.name)
    except Exception:
        os.unlink(f.name)
        raise


def rename(directory, source, dest, exchange):
    # Linux renameat2: RENAME_EXCHANGE or RENAME_NOREPLACE. No clobbering fallback.
    if ctypes.CDLL(None, use_errno=True).renameat2(directory, os.fsencode(source.name), directory,
                                                  os.fsencode(dest.name), 2 if exchange else 1):
        # Only a file that appeared or went away is someone else's change. Anything else, such
        # as a filesystem without these flags, fails the same way on every retry.
        raise Refused(CHANGED if ctypes.get_errno() in (errno.EEXIST, errno.ENOENT) else CONFIG)


def publish(directory, path, backup, before, after):
    if snapshot(path) != before or snapshot(backup) != after:
        raise Refused(CHANGED)
    if before is None:
        return rename(directory, backup, path, False)
    # An editor need not honor our lock. Preserve exactly the inode we displace, even on rollback.
    rename(directory, path, backup, after is not None)
    try:
        if snapshot(backup) == before:
            return
    except (Refused, OSError):
        pass
    if snapshot(path) == after:
        rename(directory, backup, path, after is not None)
    raise Refused(CHANGED)


def check_parent(parent):
    if not stat.S_ISDIR(parent.st_mode) or parent.st_uid != os.getuid() or parent.st_mode & 0o022:
        raise Refused(CONFIG)


def enable(rex, path, config, original, data):
    report = rex.call('config', 'check')
    if (report['path'] != str(path) or report['exists'] != config['exists'] or report['diagnostics']
            or report['plugins_incomplete'] or report['plugins']):
        raise Refused(CONFIG)
    path.parent.mkdir(mode=0o700, parents=True, exist_ok=True)
    lock = os.open(path.parent, os.O_DIRECTORY | os.O_NOFOLLOW)
    try:
        fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
        check_parent(os.fstat(lock))
        candidate = stage(path, data, original)
        staged = snapshot(candidate)
        try:
            check = rex.call('config', 'check', str(candidate))
            plugins = check['plugins']
            if (check['path'] != str(candidate) or check['diagnostics'] or check['plugins_incomplete']
                    or len(plugins) != 1 or plugins[0]['name'] != 'renux' or not plugins[0]['enabled']):
                raise Refused(CONFIG)
            if rex.config() != config or staged.data != data:
                raise Refused(CHANGED)
            publish(lock, path, candidate, original, staged)
            if snapshot(path) != staged:
                raise Refused(CHANGED)
            try:
                rex.reload()
            except Exception:
                # A delayed reply doesn't prove Rex stopped. Never reload again over a new plugin.
                publish(lock, path, candidate, staged, original)
                raise Refused('Could not verify native blocks. Configuration restored. Check Rex before retrying.')
        finally:
            if snapshot(candidate) == staged:
                candidate.unlink()
    finally:
        os.close(lock)


def main(args):
    if len(args) != 3 or args[0] != '--server' or args[2] not in ('--check', '--enable'):
        raise Refused('Specify a local Rex server and choose Check or Enable.')
    rex = Rex(args[1])
    if rex.advertised():
        return 0, READY
    config = rex.config()
    home = os.environ.get('XDG_CONFIG_HOME') or Path.home() / '.config'
    path = Path(os.environ.get('REX_CONFIG') or Path(home) / 'rex/init.lua')
    if not path.is_absolute() or path.suffix != '.lua' or str(path) != config['path']:
        raise Refused('This server uses a different Rex configuration. Set up native blocks manually.')
    if path.parent.exists():
        check_parent(path.parent.lstat())
    original = snapshot(path)
    if config['exists'] != (original is not None):
        raise Refused(CHANGED)
    data = (original.data if original else b'') + declaration()
    if len(data) > MAX_CONFIG:
        raise Refused(CONFIG)
    if args[2] == '--check':
        return 2, 'Native blocks can be enabled on this server.'
    enable(rex, path, config, original, data)
    return 0, READY


if __name__ == '__main__':
    try:
        code, message = main(sys.argv[1:])
    except Refused as error:
        code, message = 1, str(error)
    except Exception:
        code, message = 1, 'Could not verify the local Rex server or its configuration.'
    try:
        os.write(1, (message + '\n').encode())
    except OSError:
        pass  # The confirmation window may have closed.
    sys.exit(code)
