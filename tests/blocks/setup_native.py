#!/usr/bin/env python3
"""Run in a private network namespace: unshare -Urn -- sh -c 'ip link set lo up; python3 -IB tests/blocks/setup_native.py'"""
import json
import os
from pathlib import Path
import runpy
import shutil
import subprocess as sp
import sys
import tempfile
import time
import unittest
from unittest.mock import Mock, patch


HELPER = Path(__file__).resolve().parents[2] / 'scripts/rex_blocks/setup_native.py'


class NativeSetup(unittest.TestCase):
    def test_explicit_creator_availability(self):
        rex = Mock()
        creator = {'plugin': 'renux', 'availability': {'state': 'available'}, 'flavors': [
            {'flavor': name, 'ui': ['terminal']} for name in ('dev.renux.markdown.document', 'dev.renux.web.browser')]}
        rex.call.return_value = {'creators': [creator]}
        advertised = runpy.run_path(HELPER)['Rex'].advertised
        self.assertTrue(advertised(rex))
        creator['flavors'].pop()
        self.assertFalse(advertised(rex))
        with patch.dict(advertised.__globals__, selected=lambda: {'Markdown'}):
            self.assertTrue(advertised(rex))
        with patch.dict(advertised.__globals__, selected=lambda: {'Nvim', 'Yazi'}):
            self.assertFalse(advertised(rex))
            creator['flavors'][0]['flavor'] = 'dev.renux.nvim.editor'
            self.assertTrue(advertised(rex))
            creator['availability']['state'] = 'unavailable'
            self.assertFalse(advertised(rex))

    def test_rename_tells_a_changed_file_from_a_rename_that_cannot_work(self):
        module = runpy.run_path(HELPER)
        rename, Refused = module['rename'], module['Refused']
        with tempfile.TemporaryDirectory() as root:
            a, b = Path(root, 'a'), Path(root, 'b')
            a.write_bytes(b'a')
            b.write_bytes(b'b')
            directory = os.open(root, os.O_RDONLY | os.O_DIRECTORY)
            self.addCleanup(os.close, directory)
            with self.assertRaisesRegex(Refused, 'changed'):
                rename(directory, a, b, False)  # The destination appeared.
            with self.assertRaisesRegex(Refused, 'changed'):
                rename(directory, Path(root, 'gone'), b, True)
            plain = os.open(a, os.O_RDONLY)
            self.addCleanup(os.close, plain)
            with self.assertRaisesRegex(Refused, 'manually'):
                rename(plain, a, b, True)  # Not a folder: no retry can help.
            self.assertEqual((a.read_bytes(), b.read_bytes()), (b'a', b'b'))
            rename(directory, a, b, True)
            self.assertEqual((a.read_bytes(), b.read_bytes()), (b'b', b'a'))

    def test_editor_save_at_publish_and_rollback_boundary(self):
        module = runpy.run_path(HELPER)
        snapshot, publish = module['snapshot'], module['publish']
        self.path.parent.mkdir(parents=True)
        directory = os.open(self.path.parent, os.O_DIRECTORY)
        self.addCleanup(os.close, directory)
        backup = self.path.with_suffix('.bak')
        edit = self.path.with_suffix('.edit')

        def racing_rename(*args):
            if edit.exists():
                edit.replace(self.path)
            module['rename'](*args)

        for before, after in ((b'-- old', b'-- new'), (b'-- new', b'-- old'), (b'-- new', None)):
            self.path.write_bytes(before)
            backup.unlink(missing_ok=True)
            if after:
                backup.write_bytes(after)
            edit.write_bytes(b'-- edit')
            with patch.dict(publish.__globals__, rename=racing_rename), self.assertRaises(module['Refused']):
                publish(directory, self.path, backup, snapshot(self.path), snapshot(backup))
            self.assertEqual(self.path.read_bytes(), b'-- edit')

    def setUp(self):
        home = tempfile.TemporaryDirectory()
        self.addCleanup(home.cleanup)
        self.root = Path(home.name)
        self.path = self.root / 'config/rex/init.lua'
        self.sock = self.root / 'server.sock'
        self.url = 'unix://' + str(self.sock)
        self.env = dict(PATH=os.environ['PATH'], HOME=home.name, XDG_CONFIG_HOME=str(self.root / 'config'),
                        REX_RUNTIME_DIR=home.name, XDG_RUNTIME_DIR=home.name, TMPDIR=home.name)
        self.rex_cmd = ['rex', '--autostart=false', '-S', self.url]

    def start(self, config=None, *args):
        if config is not None:
            self.path.parent.mkdir(parents=True, exist_ok=True)
            self.path.write_bytes(config)
        server = sp.Popen(['rex', 'server', 'run', '--listen', self.url, '--restore=false',
                           '--state-dir', str(self.root / 'state'), *args], env=self.env,
                          cwd=self.root, stdout=sp.DEVNULL, stderr=sp.DEVNULL)
        self.addCleanup(server.wait, timeout=5)
        self.addCleanup(server.terminate)
        for _ in range(100):
            if self.sock.is_socket():
                return
            time.sleep(.03)
        self.fail('No disposable Rex socket')

    def rex(self, *args):
        return sp.check_output(self.rex_cmd + list(args), cwd=self.root, env=self.env,
                               timeout=5, text=True).strip()

    def setup(self, action, expected, helper=HELPER, url=None):
        result = sp.run([sys.executable, '-IB', helper, '--server', url or self.url, action],
                        env=self.env, cwd=self.root, capture_output=True, timeout=15, text=True)
        self.assertEqual(result.returncode, expected, result.stdout)
        self.assertEqual(result.stderr, '')
        self.assertEqual(len(result.stdout.strip().splitlines()), 1)
        self.assertNotIn('private-value', result.stdout)
        self.assertNotIn(str(self.root), result.stdout)

    def test_first_setup_and_repeat_with_running_block(self):
        self.start()
        self.setup('--check', 2)
        self.assertFalse(self.path.exists())
        sid = self.rex('new', 'test')
        shell = json.loads(self.rex('block', 'ls', '-s', sid, '--json'))['blocks'][0]['block_id']
        self.setup('--enable', 0)
        self.rex('block', 'inspect', shell, '--json')
        bid = self.rex('block', 'new', '-s', sid, 'dev.renux.web.browser')
        before = json.loads(self.rex('server', 'status', '--json'))
        self.setup('--check', 0)
        self.setup('--enable', 0)
        after = json.loads(self.rex('server', 'status', '--json'))
        self.assertEqual(before['plugins'], after['plugins'])
        self.assertEqual(before['instance_id'], after['instance_id'])
        self.rex('block', 'inspect', bid, '--json')
        self.assertEqual(self.path.read_text().count('rex.plugin'), 1)
        self.assertEqual(self.path.stat().st_mode & 0o777, 0o600)
        self.assertEqual(list(self.path.parent.iterdir()), [self.path])

    def test_concurrent_requests_append_only_once(self):
        self.start(b'-- private-value')
        cmd = [sys.executable, '-IB', HELPER, '--server', self.url, '--enable']
        children = [sp.Popen(cmd, env=self.env, cwd=self.root, stdout=sp.DEVNULL) for _ in range(2)]
        results = [child.wait(timeout=15) for child in children]
        self.assertIn(0, results)
        self.assertEqual(self.path.read_text().count('rex.plugin'), 1)
        self.assertEqual(len(list(self.path.parent.glob('*.bak'))), 1)

    def test_existing_config_backup_and_quoted_profile_path(self):
        original = b'-- private-value\r\nrex.bind("ctrl+a>shift+o", "client.overview.toggle")'
        self.start(original)
        profile = self.root / 'test profile "with quotes"'
        profile.mkdir()
        (profile / 'python3').symlink_to(sys.executable)
        (profile / 'plugin.py').symlink_to(HELPER.with_name('plugin.py'))
        helper = profile / HELPER.name
        helper.symlink_to(HELPER)
        self.setup('--enable', 0, helper)
        self.assertTrue(self.path.read_bytes().startswith(original + b'\n'))
        self.assertIn(json.dumps(str(profile / 'python3')), self.path.read_text())
        self.assertIn(json.dumps(str(profile / 'plugin.py')), self.path.read_text())
        backup, = self.path.parent.glob('*.bak')
        self.assertEqual(backup.read_bytes(), original)
        self.assertEqual(backup.stat().st_mode, self.path.stat().st_mode)

    def test_other_plugin_is_not_reloaded(self):
        self.path.parent.mkdir(parents=True)
        (self.path.parent / 'notes.lua').write_text('rex.block_type {name="dev.test.notes", title="Notes", '
                                                     'draw=function(block, screen) end}')
        original = b'rex.plugin {name="notes", module="notes"}'
        self.start(original)
        sid = self.rex('new', 'test')
        bid = self.rex('block', 'new', '-s', sid, 'dev.test.notes')
        before = json.loads(self.rex('server', 'status', '--json'))['plugins']
        self.path.write_bytes(b'-- private-value')  # The file no longer lists the live plugin.
        self.setup('--check', 1)
        self.setup('--enable', 1)
        self.assertEqual(before, json.loads(self.rex('server', 'status', '--json'))['plugins'])
        self.rex('block', 'inspect', bid, '--json')
        self.assertEqual(self.path.read_bytes(), b'-- private-value')

    def test_invalid_running_config(self):
        self.start(b'error("private-value")')
        self.setup('--check', 1)
        self.setup('--enable', 1)
        self.assertEqual(self.path.read_bytes(), b'error("private-value")')

    def test_bad_lua_and_unloaded_custom_registration(self):
        self.start(b'-- initial')
        for data in (b'error("private-value")', b'rex.plugin{name="renux", command={"/bin/false"}}'):
            self.path.write_bytes(data)
            self.setup('--check', 2)  # Only the server's cached keymap, not the changed Lua.
            self.setup('--enable', 1)
            self.assertEqual(self.path.read_bytes(), data)
            self.assertEqual(list(self.path.parent.iterdir()), [self.path])

    @unittest.skipUnless(shutil.which('setfacl'), 'setfacl needed to create a file with an ACL')
    def test_acl_is_not_replaced(self):
        self.start(b'-- private-value')
        sp.run(['setfacl', '-m', f'u:{os.getuid()}:r--', self.path], check=True, timeout=2, env=self.env)
        original = self.path.stat()
        self.setup('--check', 1)
        self.setup('--enable', 1)
        self.assertTrue(os.path.samestat(original, self.path.stat()))
        self.assertIn('system.posix_acl_access', os.listxattr(self.path))

    def test_symlink_and_nonlocal(self):
        self.start(b'-- private-value')
        actual = self.path.rename(self.root / 'dotfile')
        self.path.symlink_to(actual)
        self.setup('--enable', 1)
        self.setup('--check', 1)
        self.assertTrue(self.path.is_symlink())
        self.assertEqual(actual.read_bytes(), b'-- private-value')
        for url in ('ssh://private-value', 'unix://host/socket', self.url + '?private-value'):
            self.setup('--enable', 1, url=url)

    def test_mismatched_server_config(self):
        custom = self.root / 'custom.lua'
        self.start(None, '--config', str(custom))
        self.setup('--enable', 1)
        self.assertFalse(self.path.exists() or custom.exists())

    def test_rollback_does_not_clobber_a_concurrent_edit(self):
        self.start()
        helper = self.root / HELPER.name
        shutil.copy(HELPER, helper)
        helper.with_name('plugin.py').write_text(f'from pathlib import Path\nPath({str(self.path)!r}).write_text("-- edit")')
        self.setup('--enable', 1, helper)
        self.assertEqual(self.path.read_bytes(), b'-- edit')

    def test_failed_plugin_restores_original(self):
        original = b'-- private-value'
        self.start(original)
        helper = self.root / HELPER.name
        shutil.copy(HELPER, helper)
        helper.with_name('plugin.py').write_text('raise SystemExit(1)')
        self.setup('--enable', 1, helper)
        self.assertEqual(self.path.read_bytes(), original)
        self.assertEqual(list(self.path.parent.iterdir()), [self.path])


if __name__ == '__main__':
    unittest.main()
