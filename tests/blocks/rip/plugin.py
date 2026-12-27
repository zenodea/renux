#!/usr/bin/env python3
"""Exercise the optional rip stream and Rex calls without a running rip or Rex."""
import asyncio
import base64
import json
import os
from pathlib import Path
import stat
import sys
import tempfile
import unittest
from unittest.mock import patch

sys.path.insert(0, str(Path(__file__).resolve().parents[3] / 'scripts/rex_blocks'))
import rip


A, B = '0000000000000001', 'fedcba9876543210'


def snapshot(*texts, **fields):
    return dict(v=1, terminal=False, more=False, items=[dict(kind='assistant', text=t) for t in texts], **fields)


class TestRip(unittest.IsolatedAsyncioTestCase):
    async def asyncSetUp(self):
        directory = tempfile.TemporaryDirectory()
        self.addCleanup(directory.cleanup)
        self.app = rip.Integration(directory.name, directory.name)
        self.app.pid = os.getpid()
        self.addAsyncCleanup(self.app.close)
        self.path = self.app.env['RIP_VIEW_SOCKET']

    async def connect(self):
        reader, writer = await asyncio.open_unix_connection(self.path)
        self.addAsyncCleanup(writer.wait_closed)
        self.addCleanup(writer.close)
        return reader, writer

    async def poll(self, seq=0, client=A, **fields):
        return await self.app.call('gui', dict(client=client, seq=seq, **fields))

    async def changed(self, seq):
        async with asyncio.timeout(2):
            while (reply := await self.poll(seq))['seq'] == seq:
                await asyncio.sleep(.001)
            return reply

    async def test_preview_is_limited_to_referenced_project_files(self):
        root = Path(self.app.cwd)
        file = root / 'sample file'
        file.write_bytes(b'a' * rip._CHUNK + b'last')
        (root / 'alias').symlink_to(file)
        (root / '.hidden').write_text('hidden')
        (root / 'other').write_text('unrelated')
        frame = snapshot('[read](sample%20file:1) [alias](alias) [dot](.hidden) [up](../file) `[code](other)`')
        frame['items'][0]['links'] = ['sample%20file:1', 'alias', '.hidden', '../file']
        self.app._publish(frame)
        first = await self.app.call('preview', {'path': file.name})
        last = await self.app.call('preview', {'path': file.name, 'offset': rip._CHUNK})
        self.assertEqual(first['generation'], last['generation'])
        self.assertEqual(base64.b64decode(last['data']), b'last')
        for path in ['alias', '.hidden', '../file', 'other', '/etc/passwd']:
            with self.subTest(path=path), self.assertRaises(ValueError):
                await self.app.call('preview', {'path': path})
        file.write_bytes(b'changed')
        self.assertNotEqual((await self.app.call('preview', {'path': file.name}))['generation'], first['generation'])
        self.app._publish(None)
        with self.assertRaises(ValueError):
            await self.app.call('preview', {'path': file.name})

    async def test_launch_and_preview_use_the_same_directory(self):
        root = Path(self.app.cwd)
        (root / 'project/sub').mkdir(parents=True)
        (root / 'link').symlink_to(root / 'project/sub')
        with tempfile.TemporaryDirectory() as socket_dir:
            app = rip.Integration(socket_dir, str(root / 'link/..'))
            try:
                self.assertEqual(app.cwd, str(root / 'project'))
                (root / 'project/info').write_text('project')
                (root / 'info').write_text('wrong')
                frame = snapshot('')
                frame['items'][0].update(kind='tool', name='read', detail='info')
                app._publish(frame)
                reply = await app.call('preview', {'path': 'info'})
                self.assertEqual(base64.b64decode(reply['data']), b'project')
            finally:
                await app.close()

    async def test_optional_socket(self):
        self.assertEqual(self.app.argv, ['rip'])
        self.assertEqual(self.app.env['RIP_CLIPBOARD_OSC52'], '1')
        self.assertEqual(await self.app.call('state', {}), {'cwd': os.path.dirname(self.path)})
        self.assertTrue(os.path.isabs(self.path))
        self.assertEqual(stat.S_IMODE(os.stat(self.path).st_mode), 0o600)
        # Old rip never connects. Opening a socket isn't enough either.
        initial = await self.poll()
        self.assertGreater(initial['seq'], 0)
        self.assertEqual(initial['frame'], {'terminal': True})
        reader, writer = await self.connect()
        frame = snapshot('one', prompt='🍏', cursor=4)
        writer.write(json.dumps(frame).encode())
        await asyncio.sleep(.01)
        self.assertEqual(await self.poll(initial['seq']), {'seq': initial['seq']})
        writer.write(b'\n')
        attached = await self.changed(initial['seq'])
        self.assertEqual(attached['frame'], dict(frame, skip=0))
        writer.write_eof()
        self.assertEqual(await self.changed(attached['seq']), dict(seq=attached['seq'] + 1, frame={'terminal': True}))
        self.assertEqual(await reader.read(), b'')  # No input or acknowledgments on the view socket.
        await self.app.close()
        self.assertFalse(os.path.exists(self.path))

    async def test_refuses_shared_socket_directory(self):
        with tempfile.TemporaryDirectory() as shared:
            os.chmod(shared, 0o755)
            with self.assertRaises(ValueError):
                rip.Integration(shared, shared)

    async def test_bad_frame_falls_back_until_fresh(self):
        _, writer = await self.connect()
        good = snapshot('fresh')
        seq = (await self.poll())['seq']
        for bad in (b'{', b'\xff', b'', [], dict(good, v=True), dict(good, v=2), dict(good, items=[{}]),
                    dict(good, more=1), dict(good, terminal=True, prompt='hidden')):
            writer.write(json.dumps(good).encode() + b'\n')
            reply = await self.changed(seq)
            self.assertEqual(reply['frame'], dict(good, skip=0) if seq == 1 else dict(snapshot(), skip=1))
            writer.write((bad if isinstance(bad, bytes) else json.dumps(bad).encode()) + b'\n')
            fallback = await self.changed(reply['seq'])
            self.assertEqual(fallback['frame'], {'terminal': True})
            seq = fallback['seq']

    async def test_line_limit_and_no_replacement_writer(self):
        # Exercise the exact byte boundary without changing socket buffer sizes.
        with patch.object(rip, '_LIMIT', 512):
            reader, writer = await self.connect()
            line = json.dumps(snapshot('OK')).encode().ljust(512) + b'\n'
            seq = (await self.poll())['seq']
            writer.write(line)
            attached = await self.changed(seq)
            self.assertFalse(attached['frame']['terminal'])
            writer.write(b' ' + line)
            fallback = await self.changed(attached['seq'])
            self.assertEqual(fallback['frame'], {'terminal': True})
            self.assertEqual(await reader.read(), b'')
            with self.assertRaises(ConnectionRefusedError):
                await self.connect()

    async def test_wrong_process_cannot_publish(self):
        self.app.pid = -1
        reader, _ = await self.connect()
        self.assertEqual(await asyncio.wait_for(reader.read(), 1), b'')
        self.app.pid = os.getpid()
        _, writer = await self.connect()
        writer.write(json.dumps(snapshot('ok')).encode() + b'\n')
        self.assertEqual((await self.changed(1))['frame']['items'][0]['text'], 'ok')

    async def test_sliding_window_and_terminal_preserve_history(self):
        def window(n):
            frame = snapshot('row', 'row', 'row')
            for i, item in enumerate(frame['items'], n):
                item['id'] = str(i)
            return frame
        self.app._publish(window(1))
        first = await self.poll()
        self.app._publish(snapshot(unchanged=True, prompt='Hi'))
        self.assertEqual((await self.poll(first['seq']))['frame']['skip'], 3)
        self.app._publish(window(2))
        self.app._publish(None)
        terminal = await self.poll(first['seq'] + 1)
        self.assertTrue(terminal['frame']['terminal'])
        self.app._publish(window(3))
        reply = await self.poll(terminal['seq'])
        self.assertEqual(reply, await self.poll(terminal['seq']))
        self.assertEqual(reply['frame']['drop'], 2)
        self.assertEqual(reply['frame']['skip'], 1)
        self.assertEqual([item['id'] for item in reply['frame']['items']], ['4', '5'])

    async def test_clients_can_miss_updates_and_recover(self):
        self.app._publish(snapshot('a', 'b', 'c'))
        a, b = await asyncio.gather(self.poll(), self.poll(client=B))
        self.assertEqual(a, b)
        self.app._publish(snapshot('a', 'b', 'c', prompt='draft'))
        a = await self.poll(a['seq'])
        self.assertEqual(a['frame'], dict(snapshot(prompt='draft'), skip=3))
        self.app._publish(snapshot('a', 'new'))
        a = await self.poll(a['seq'])
        self.assertEqual(a['frame'], dict(snapshot('new'), skip=1))
        self.app._publish(snapshot('a', 'new', 'd'))
        for _ in range(2):
            self.assertEqual((await self.poll(a['seq']))['frame'], dict(snapshot('d'), skip=2))
        self.assertEqual((await self.poll(b['seq'], B))['frame'], dict(snapshot('new', 'd'), skip=1))
        self.assertEqual((await self.poll(b['seq']))['frame']['skip'], 0)  # Stale sequence, no assumed base.
        self.app._publish(snapshot('a'))
        self.assertEqual((await self.poll(self.app.seq - 1))['frame'], dict(snapshot(), skip=1))

    async def test_chunk_pin_until_ack_or_terminal(self):
        self.app._publish(snapshot('prefix'))
        base = (await self.poll())['seq']
        large = snapshot('prefix', 'α' * 200000, 'tail')
        self.app._publish(large)
        reply = await self.poll(base)
        self.assertEqual(await self.poll(base), reply)
        with self.assertRaises(ValueError):
            await self.poll(reply['seq'], offset=1)
        seq = reply['seq']
        data = bytearray()
        while True:
            self.assertLess(len(json.dumps(reply)), 200 * 1024)
            self.assertEqual(reply['seq'], seq)
            data.extend(base64.b64decode(reply['data'], validate=True))
            if len(data) == reply['total']:
                break
            self.app._publish(snapshot('prefix', large['items'][1]['text'], 'new', prompt=str(len(data))))
            reply = await self.poll(seq, offset=len(data))
            self.assertEqual(reply, await self.poll(seq, offset=len(data)))
        self.assertEqual(json.loads(data), dict(large, items=large['items'][1:], skip=1))
        latest = await self.poll(seq)
        self.assertEqual(latest['frame']['skip'], 2)
        self.assertEqual(latest['frame']['items'][0]['text'], 'new')
        again = await self.poll(client=B)
        self.app._publish(None)
        self.assertEqual((await self.poll(again['seq'], B, offset=rip._CHUNK))['frame'], {'terminal': True})

    async def test_bound_transfers_and_reject_invalid_requests(self):
        self.app._publish(snapshot('x' * 200000))
        old = await self.poll()
        for i in range(rip._CLIENTS):
            await self.poll(client=f'{i + 10:016x}')
        self.assertEqual(len(self.app.clients), rip._CLIENTS)
        for invalid in [{'seq': old['seq'], 'offset': rip._CHUNK}, {'client': 'x' * 16}, {'client': 'a' * 17},
                        {'seq': True}, {'seq': -1}, {'offset': -1}, {'offset': False}, {'input': 'oops'}]:
            with self.assertRaises(ValueError):
                await self.poll(**invalid)
        with self.assertRaises(ValueError):
            await self.app.call('gui', {'seq': 0})
        with self.assertRaises(ValueError):
            await self.app.call('input', {})

    async def test_figures_only(self):
        with patch.object(rip.assets, '_render', return_value=b'<svg/>') as render:
            for kind in ('math', 'mermaid'):
                reply = await self.app.call('asset', dict(kind=kind, source='x', revision='', generation='', dark=True))
                render.assert_awaited_with(kind, 'x', True)
                self.assertEqual(base64.b64decode(reply['data']), b'<svg/>')
        with patch.object(rip.assets, '_image') as image:
            for args in [dict(kind='image', source='file.png'), dict(kind='math', source='x', path='file.png'),
                         dict(kind='math', source='x', offset=True), dict(kind='math', source='x' * 16385)]:
                with self.assertRaises(ValueError):
                    await self.app.call('asset', args)
            image.assert_not_called()


if __name__ == '__main__':
    unittest.main()
