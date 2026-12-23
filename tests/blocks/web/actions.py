#!/usr/bin/env python3
"""Full action transport and grant lifecycle on a disposable loopback page."""
import asyncio
import base64
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
import json
import os
from pathlib import Path
import struct
import sys
import tempfile
import threading
from unittest.mock import patch

sys.path.insert(0, str(Path(__file__).resolve().parents[3] / 'scripts/rex_blocks'))
from web import chromium, actions as web_actions

BLOCK = 'block:00000000-0000-4000-8000-000000000000'


class Fixture(BaseHTTPRequestHandler):
    def log_message(self, *args):
        pass

    def do_GET(self):
        if self.path == '/missing':
            return  # Disconnect before headers to exercise Chromium's error page.
        self.send_response(200)
        self.send_header('Content-Type', 'text/html')
        self.end_headers()
        if self.path == '/visual':
            self.wfile.write(b'''<!doctype html><style>
                body { margin:0; height:200vh }
                canvas, iframe { position:absolute; top:140vh; width:20vw; height:20vh; border:0 }
                canvas { left:15vw; background:blue } iframe { left:65vw }
                </style><canvas id=paint onclick="window.hits++"></canvas>
                <iframe src="/frame"></iframe><script>window.hits=0</script>''')
        elif self.path == '/frame':
            self.wfile.write(b'''<!doctype html><body style="margin:0;height:2000px;background:orange"
                onclick="window.hits++"><script>window.hits=0</script>''')
        elif self.path == '/next':
            self.wfile.write(b'<input placeholder="Note" oninput="document.querySelector(\'p\').textContent=this.value"><p>Ready</p>')
        else:
            self.wfile.write(b'<title>Fixture</title><button onclick="this.textContent=42">Count</button>')


async def denied(coro):
    try:
        await coro
    except (RuntimeError, ValueError):
        return
    raise AssertionError('Expected refusal')


async def visual_actions(browser, request):
    async def page(expression):
        reply = await browser.call('Runtime.evaluate', browser.page, expression=expression, returnByValue=True)
        assert 'exceptionDetails' not in reply, reply
        return reply['result'].get('value')

    async def wait_for(expression):
        for _ in range(100):
            if await page(expression):
                return
            await asyncio.sleep(.02)
        raise AssertionError(expression)

    async def point(column=1):
        image = await request('visual')
        assert image['format'] == 'jpeg' and image['revision']
        jpeg = base64.b64decode(image['data'], validate=True)
        assert jpeg.startswith(b'\xff\xd8')
        height, width = struct.unpack_from('>HH', jpeg, jpeg.index(b'\xff\xc0') + 5)
        assert (width, height) == (image['width'], image['height'])
        return dict(revision=image['revision'], x=column * width // 4, y=height // 2)

    await wait_for('document.readyState === "complete" && frames[0]?.hits === 0')
    assert not (await request('snapshot'))['elements']
    await denied(request('screenshot'))  # The original screenshot still refuses frames.
    before_resize = await point()
    await request('set_viewport', width=1600, height=800)
    await denied(request('click_at', **before_resize))
    # Scroll to the bottom so image coordinates differ from both page and CSS coordinates.
    assert await request('scroll_at', **await point(), dy=1000) == {'ok': True}
    await wait_for('scrollY === 800')
    stale = await point()
    await page('paint.getContext("2d").fillRect(0, 0, paint.width, paint.height)')
    await denied(request('click_at', **stale))
    assert await page('hits') == 0
    await denied(request('click_at', **await point(4)))  # x == image width
    canvas = await point()
    for invalid in (-1, True, 0.5):
        await denied(request('click_at', **dict(canvas, y=invalid)))
    await denied(request('scroll_at', **canvas, dy=2001))
    assert await request('click_at', **canvas) == {'ok': True}
    await denied(request('click_at', **canvas))
    await wait_for('hits === 1')
    # Same pixels, different iframe document: the old click must not land.
    stale_child = await point(3)
    await page('window.oldDoc = frames[0].document; frames[0].location.reload()')
    while not await page('frames[0].document !== oldDoc && frames[0].hits === 0'):
        await asyncio.sleep(.02)
    await denied(request('click_at', **stale_child))
    assert await page('frames[0].hits') == 0
    assert await request('click_at', **await point(3)) == {'ok': True}
    await wait_for('frames[0].hits === 1')
    assert await request('scroll_at', **await point(3), dy=120) == {'ok': True}
    await wait_for('frames[0].scrollY > 0')
    await page('frames[0].document.body.innerHTML = "<input type=password>"')
    await denied(request('visual'))


async def exercise(browser, origin):
    await browser.start()
    notices = asyncio.Queue()

    async def emit(msg):
        if msg.get('id'):
            notices.put_nowait(msg)

    browser.emit = emit

    def request(method, **args):
        return web_actions.request(BLOCK, method, args)

    async def loaded(path, site=origin):
        while True:
            frame = (await browser.call('Page.getFrameTree', browser.page))['frameTree']['frame']
            if frame['url'] == site + path:
                return
            await asyncio.sleep(.02)

    async with web_actions.serve(browser) as actions:
        assert actions.enabled
        browser.actions = actions
        async with web_actions.serve(browser) as other:
            assert not other.enabled
        await denied(request('page'))
        await denied(request('screenshot'))
        await denied(request('agentAccess', mode='control'))
        await actions.access('observe')
        assert (await request('page'))['blank']
        await denied(request('open', url=origin + '/start'))
        await denied(request('read'))
        await actions.access('control')
        assert (await request('stop'))['requested']
        await request('open', url=origin + '/start')
        await loaded('/start')
        assert (await request('page'))['mode'] == 'control'
        await actions.access('observe')
        epoch = actions.epoch
        await browser.call('Page.navigate', browser.page, url=origin + '/start#history')
        while actions.epoch == epoch:
            await asyncio.sleep(.01)
        assert (await request('page'))['mode'] == 'observe'
        await browser.call('Runtime.evaluate', browser.page,
                           expression='getSelection().selectAllChildren(document.querySelector("button"))')
        assert (await request('selection'))['text'] == 'Count'
        await denied(request('reload'))
        await denied(request('visual'))
        await denied(request('snapshot', extra=True))
        await denied(request('set_viewport', width=320, height=640))
        pending = asyncio.create_task(request('screenshot'))
        first = await notices.get()
        pending.cancel()
        await asyncio.gather(pending, return_exceptions=True)
        while actions.current:
            await asyncio.sleep(.01)
        assert actions.pending is None
        pending = asyncio.create_task(request('screenshot'))
        message = await notices.get()
        assert message['activity'] == 'screenshot' and origin in message['summary']
        actions.decide(first['id'], True)
        assert not actions.pending[1].done()
        actions.decide(message['id'], True)
        assert (await pending)['format'] == 'jpeg'
        await actions.access('control')
        assert (await request('screenshot'))['format'] == 'jpeg'
        for invalid in ('file:///tmp/example', 'javascript:void(0)', 'https://user@example.invalid/'):
            await denied(request('open', url=invalid))
        await denied(request('set_viewport', width=True, height=640))
        viewport = await request('viewport')
        resized = await request('set_viewport', width=375, height=640)
        assert (resized['width'], resized['height']) == (375, 640), resized
        await actions.access('private')
        await actions.access('control')
        for _ in range(30):
            restored = await request('viewport')
            if restored['width'] == viewport['width']:
                break
            await asyncio.sleep(.03)
        assert restored['width'] == viewport['width'], (viewport, restored)
        snap = await request('snapshot')
        target = dict(ref=snap['elements'][0]['ref'], revision=snap['revision'])
        assert 'bounds' in await request('inspect', **target)
        assert 'Count' in (await request('read'))['text']
        await request('click', **target)
        assert '42' in (await request('read'))['text']
        await denied(request('click', **target))
        await request('open', url=origin + '/next')
        await loaded('/next')
        assert (await request('wait', text='Ready'))['found']
        snap = await request('forms')
        await request('fill', ref=snap['elements'][0]['ref'], revision=snap['revision'], text='demo')
        assert 'demo' in (await request('read'))['text']
        await denied(request('screenshot'))
        await request('back')
        await loaded('/start')
        await request('forward')
        await loaded('/next')
        other_site = origin.replace('wiki.localhost', 'localhost')
        await request('open', url=other_site + '/start')
        await loaded('/start', other_site)
        assert (await request('page'))['mode'] == 'control'
        await denied(request('click', **target))
        assert 'Count' in (await request('read'))['text']
        await request('back')
        await loaded('/next')
        failed = origin + '/missing'
        await request('open', url=failed)
        while (await actions.frame()).get('unreachableUrl') != failed:
            await asyncio.sleep(.02)
        page = await request('page')
        assert page['failed'] and not page['blank'] and page['back']
        await denied(request('read'))
        await request('back')
        await loaded('/next')
        await request('open', url=origin + '/start')
        await loaded('/start')
        before_navigation = await request('visual')
        await request('open', url=origin + '/visual')
        await loaded('/visual')
        await denied(request('click_at', revision=before_navigation['revision'], x=10, y=10))
        await visual_actions(browser, request)
        assert notices.empty(), 'Control must not prompt for individual actions'
        await actions.access('private')
        await denied(request('open', url=other_site + '/'))
        await denied(request('page'))
        browser.actions = None
    await denied(request('page'))


async def standalone(root, origin):
    config = root / '.config/renux/browser-access.json'
    config.parent.mkdir(parents=True)
    config.write_text(json.dumps(dict(block_id=BLOCK, origin=origin)))
    config.chmod(0o600)
    proc = await asyncio.create_subprocess_exec(
        sys.executable, '-IB', chromium.__file__, cwd=root,
        env=dict(XDG_RUNTIME_DIR=str(root), HOME=str(root), REX_BLOCK=BLOCK, PATH=os.environ['PATH']),
        stdin=asyncio.subprocess.PIPE, stdout=asyncio.subprocess.PIPE)
    try:
        proc.stdin.write(json.dumps(dict(op='navigate', url=origin + '/test?q=private')).encode() + b'\n')
        while raw := await proc.stdout.readline():
            if json.loads(raw).get('mode') == 'observe':
                break
        page = await web_actions.request(BLOCK, 'page', {})
        assert page['url'] == origin + '/test'
        await denied(web_actions.request(BLOCK, 'reload', {}))
        await denied(web_actions.request(BLOCK, 'screenshot', {}))
        config.unlink()
        await denied(web_actions.request(BLOCK, 'page', {}))
    finally:
        proc.stdin.close()
        await asyncio.wait_for(proc.wait(), 5)
        assert not list((root / 'renux-browser').glob('*.sock'))


async def main(origin):
    with tempfile.TemporaryDirectory(dir='/tmp') as tmp, patch.dict(os.environ, XDG_RUNTIME_DIR=tmp, REX_BLOCK=BLOCK):
        os.environ.pop('RENUX_BROWSER_BLOCK', None)
        async with asyncio.timeout(25):
            with patch.object(chromium.Browser, 'commands', exercise):
                await chromium.run(origin.replace('127.0.0.1', 'wiki.localhost'), None)
            await standalone(Path(tmp), origin)


if __name__ == '__main__':
    with ThreadingHTTPServer(('127.0.0.1', 0), Fixture) as server:
        threading.Thread(target=server.serve_forever, daemon=True).start()
        try:
            asyncio.run(main(f'http://127.0.0.1:{server.server_port}'))
        finally:
            server.shutdown()
    print('Rex actions: Observe approval, cancellation, prompt-free Control, visual input, history and revocation passed')
