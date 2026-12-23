#!/usr/bin/env python3
"""Exercise the fixed DOM surface in a disposable headless Chromium."""
import asyncio
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
import json
from pathlib import Path
import sys
import threading
from unittest.mock import patch

sys.path.insert(0, str(Path(__file__).resolve().parents[3] / 'scripts/rex_blocks'))
from web import chromium
from web.dom import DOM, METHODS


class Page(BaseHTTPRequestHandler):
    def log_message(self, *args):
        pass

    def do_GET(self):
        self.send_response(200)
        self.send_header('Content-Type', 'text/html; charset=utf-8')
        self.end_headers()
        self.wfile.write(b'''<!doctype html><p id="title">Ready now</p>
            <p hidden>PRIVATE</p><p style="opacity:0">PRIVATE</p>
            <iframe srcdoc="<button>PRIVATE</button>"></iframe>
            <a href="/next?PRIVATE">Next</a><a href="javascript:void(0)">Unsafe</a>
            <form>
              <label>Notes<input id="notes" value="PRIVATE"></label>
              <textarea aria-label="Details">PRIVATE</textarea>
              <label>Color<select><option value="PRIVATE">Red</option><option>Blue</option></select></label>
              <label>Flag<input type="checkbox"></label>
              <input type="hidden" aria-label="PRIVATE"><input type="password" aria-label="PRIVATE">
              <input type="file" aria-label="PRIVATE"><input autocomplete="username" aria-label="PRIVATE">
              <input name="api_key" aria-label="PRIVATE"><button>Submit</button>
              <input style="-webkit-text-security:disc" aria-label="PRIVATE">
              <span id="prompt">Password</span><input aria-labelledby="prompt">
            </form>
            <button id="run" onclick="document.querySelector('p').textContent='Clicked'"
                onmouseover="this.dataset.hover='yes'" onkeydown="this.dataset.key=event.key">Run</button>
            <button>Delete account</button><div style="height:3000px"></div>
            <script>document.querySelectorAll=()=>{throw Error('must be isolated')}</script>''')


async def exercise(browser, url):
    await browser.start()
    dom = DOM(browser)
    exercised = set()

    async def page(expression):
        result = await browser.call('Runtime.evaluate', browser.page, expression=expression, returnByValue=True)
        assert 'exceptionDetails' not in result, result
        return result['result'].get('value')

    async def call(method, **args):
        result = await dom.run(method, args)
        exercised.add(method)
        payload = json.dumps(result)
        assert 'PRIVATE' not in payload and len(payload) <= 40 * 1024, result
        return result

    async def reject(method, **args):
        try:
            await call(method, **args)
        except ValueError:
            return
        raise AssertionError((method, args))

    async def snapshot():
        result = await call('snapshot')
        return {row['name']: dict(ref=row['ref'], revision=result['revision']) for row in result['elements']}

    async def load():
        await browser.call('Page.navigate', browser.page, url=url)
        while not await page('document.readyState === "complete" && !!document.getElementById("run")'):
            await asyncio.sleep(.02)

    await load()
    await reject('read')
    dom.origin = 'https://other.example'
    await reject('selection')
    dom.origin = url.rstrip('/')
    assert (await call('links'))['elements'] == [dict(ref='e1', role='link', name='Next', href='/next')]
    assert len((await call('forms'))['elements']) == 4
    refs = await snapshot()
    assert set(refs) == {'Next', 'Notes', 'Details', 'Color', 'Flag', 'Run'}, refs
    assert (await call('inspect', **refs['Color']))['options'] == ['Red', 'Blue']
    assert (await call('find', text='Ready'))['found']
    assert not (await call('find', text='PRIVATE'))['found']
    await page('getSelection().selectAllChildren(document.querySelector("p"))')
    assert (await call('selection'))['text'] == 'Ready now'
    await call('focus', **refs['Notes'])
    await call('fill', **refs['Notes'], text='PRIVATE2')
    assert await page('document.activeElement.value') == 'PRIVATE2'
    await page('notes.select()')
    assert not (await call('selection'))['text']
    await call('select', **refs['Color'], label='Blue')
    await call('check', **refs['Flag'], checked=True)
    assert await page('document.querySelector("select").selectedIndex===1 && !!document.querySelector(":checked[type=checkbox]")')
    await call('hover', **refs['Run'])
    assert await page('run.dataset.hover') == 'yes'
    await reject('click', **refs['Run'])  # hover changed the target markup
    refs = await snapshot()
    await call('press', **refs['Run'], key='ArrowDown')
    assert await page('run.dataset.key') == 'ArrowDown'
    refs = await snapshot()
    await call('click', **refs['Run'])
    assert 'Clicked' in (await call('read'))['text']
    await page('setTimeout(()=>document.querySelector("p").textContent="Later",150)')
    assert (await call('wait', text='Later'))['found']
    assert (await call('scroll', dy=200))['y'] == 200
    await reject('evaluate', expression='1')
    await reject('press', **refs['Run'], key='Enter')
    await reject('fill', **refs['Run'], text='unsafe')
    await reject('scroll', dy=True)
    await reject('click', ref='e1')
    await reject('click', **refs['Run'], extra=1)
    await page('document.body.append(run)')
    await reject('click', **refs['Run'])
    refs = await snapshot()
    await page('run.replaceWith(run.cloneNode(true))')
    await reject('click', **refs['Run'])
    assert 'Later' in (await call('read'))['text']
    refs = await snapshot()
    await page('notes.type="password"')
    await reject('fill', **refs['Notes'], text='bad')
    assert await page('notes.value') == 'PRIVATE2'
    await page('location.hash="change"')
    await reject('click', **refs['Run'])
    refs = await snapshot()
    await load()
    await reject('click', **refs['Run'])
    refs = await snapshot()
    await call('snapshot')
    await reject('click', **refs['Run'])
    refs = await snapshot()
    dom.reset()
    await reject('click', **refs['Run'])
    await page('document.body.innerHTML=("<button>"+"\\u2603".repeat(160)+"</button>").repeat(100)')
    assert (await call('snapshot'))['elements']
    await call('read')
    assert exercised == METHODS.keys(), METHODS.keys() - exercised


async def main(url):
    async def emit(message):
        raise AssertionError(message)

    with patch.object(chromium.Browser, 'commands', exercise):
        async with asyncio.timeout(15):
            await chromium.run(url, emit)


if __name__ == '__main__':
    with ThreadingHTTPServer(('127.0.0.1', 0), Page) as server:
        threading.Thread(target=server.serve_forever, daemon=True).start()
        try:
            asyncio.run(main(f'http://127.0.0.1:{server.server_port}/'))
        finally:
            server.shutdown()
    print('Chromium DOM: isolation, redaction, actions, bounds and stale refs passed')
