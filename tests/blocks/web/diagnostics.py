#!/usr/bin/env python3
"""python3 tests/blocks/web/diagnostics.py — private Chromium pipe and loopback fixture."""
import asyncio
import base64
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
import json
from pathlib import Path
import struct
import sys
import threading
from unittest.mock import patch

sys.path.insert(0, str(Path(__file__).resolve().parents[3] / 'scripts/rex_blocks'))
from web import chromium
from web.diagnostics import Diagnostics


class Fixture(BaseHTTPRequestHandler):
    def log_message(self, *args):
        pass

    def do_GET(self):
        self.send_response(200)
        self.send_header('Content-Type', 'text/html')
        self.end_headers()
        self.wfile.write(b'''<link rel="icon" href="data:,">
            <script>
            for (let i=0; i<2; i++) console.warn('fixture-message');
            fetch('/fixture-url', {method:'POST', body:'fixture-body',
                                  headers:{'X-Example':'fixture-header'}});
            </script>''')

    def do_POST(self):
        self.send_response(204)
        self.end_headers()


class Probe(Diagnostics):
    def event(self, method, params):
        super().event(method, params)
        if method == 'Page.loadEventFired':
            self.loaded.set()


async def exercise(browser, url):
    await browser.start()
    d = browser.actions = Probe(browser)
    d.loaded = asyncio.Event()

    async def navigate():
        d.loaded.clear()
        reply = await browser.call('Page.navigate', browser.page, url=url)
        await d.loaded.wait()
        return reply['frameId']

    await navigate()
    assert not d.console and not d.network and not d.pending
    await d.enable()
    assert not d.console, 'Replayed logs from before approval'
    frame = await navigate()
    while not any(entry['method'] == 'POST' for entry in d.network):
        await asyncio.sleep(.01)
    console = (await d.run('console', {}))['entries']
    assert any(e['level'] == 'warning' and e['line'] and e['count'] == 2 for e in console)
    network = (await d.run('network', {}))['entries']
    assert any(e['method'] == 'POST' and e['status'] == 204 and e['type'] == 'Fetch'
               and e['duration_ms'] >= 0 for e in network)
    assert 'fixture-' not in json.dumps([network, console])
    assert (await d.run('performance', {}))['metrics']['Nodes'] > 0

    async def document(html):
        await browser.call('Page.setDocumentContent', browser.page, frameId=frame, html=html)

    # A noisy viewport exceeds the initial budget and must be scaled, not resized.
    await document('''<style>body{margin:0;overflow:hidden}</style>
        <canvas width=1200 height=900 id=c></canvas><script>
        const ctx=c.getContext('2d'), a=ctx.createImageData(1200,900);
        for(let i=0; i<a.data.length; i++) a.data[i]=Math.random()*255;
        ctx.putImageData(a,0,0)</script>''')
    viewport = await d.run('viewport', {})
    image = await d.run('screenshot', {})
    assert image['format'] == 'jpeg' and len(image['data']) <= 42 * 1024
    jpeg = base64.b64decode(image['data'], validate=True)
    assert jpeg.startswith(b'\xff\xd8')
    height, width = struct.unpack_from('>HH', jpeg, jpeg.index(b'\xff\xc0') + 5)
    assert 0 < width < viewport['width'] and 0 < height < viewport['height']
    assert viewport == await d.run('viewport', {})
    for html in ('<input type=password>', '<iframe></iframe>', '<p contenteditable>',
                 '''<div id=host></div><script>
                 host.attachShadow({mode:'closed'}).innerHTML='<input>'</script>'''):
        await document(html)
        try:
            await d.run('screenshot', {})
        except RuntimeError as error:
            assert 'forms' in str(error)
        else:
            raise AssertionError('Captured restricted content')
    for method, args in [('Runtime.evaluate', {}), ('screenshot', {'clip': {}})]:
        try:
            await d.run(method, args)
        except ValueError:
            continue
        raise AssertionError('Accepted an arbitrary command or parameters')
    d.reset()
    assert not d.console and not d.network and not d.pending
    for _ in range(200):
        d.event('Runtime.consoleAPICalled', {'type': 'fixture-custom'})
        d.event('Network.requestWillBeSent', {'requestId': _, 'timestamp': 0,
                                              'request': {'method': 'fixture-custom'}})
    assert len(d.pending) <= 128 and d.console[-1]['count'] == 200
    assert 'fixture-' not in str([d.pending, d.console])
    await d.disable()
    d.event('Runtime.consoleAPICalled', {'type': 'log'})
    assert not d.console and not d.network and not d.pending
    try:
        await d.run('viewport', {})
    except RuntimeError:
        return
    raise AssertionError('Read the page after disable')


if __name__ == '__main__':
    with ThreadingHTTPServer(('127.0.0.1', 0), Fixture) as server:
        threading.Thread(target=server.serve_forever, daemon=True).start()
        try:
            with patch.object(chromium.Browser, 'commands', exercise):
                url = f'http://127.0.0.1:{server.server_port}/fixture-page'
                asyncio.run(asyncio.wait_for(chromium.run(url, None), 15))
        finally:
            server.shutdown()
    print('Chromium diagnostics: opt-in, metadata, bounded viewport capture and refusal passed')
