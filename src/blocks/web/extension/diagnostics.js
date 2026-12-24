// MAIN is the page's own world. There is no messaging bridge from it to the
// extension. Treat even the counters returned by executeScript as untrusted.
function pageConsole(action) {
    const key = Symbol.for('renux.console');
    if (action === 'read') return {entries: globalThis[key]?.entries};
    globalThis[key]?.stop();
    if (action !== 'start') return;

    const entries = [], restore = [];
    let enabled = true;
    function record(level, line = 0, column = 0) {
        if (!enabled) return;
        const last = entries.at(-1);
        if (last?.level === level && last.line === line && last.column === column) last.count++;
        else {
            if (entries.length >= 64) entries.shift();
            entries.push({level, line, column, count: 1});
        }
    }
    // Don't stringify arguments, collect stacks or retain exceptions.
    function error(event) {
        if (event.isTrusted && event instanceof ErrorEvent) record('error', event.lineno, event.colno);
    }
    function stop() {
        enabled = false;
        entries.length = 0;
        removeEventListener('error', error);
        removeEventListener('pagehide', stop);
        delete globalThis[key];
        for (const undo of restore) undo();
    }
    globalThis[key] = {entries, stop};
    addEventListener('error', error);
    addEventListener('pagehide', stop);
    for (const name of ['log', 'info', 'warn', 'error', 'debug', 'trace', 'assert']) {
        const original = console[name];
        if (typeof original !== 'function') continue;
        function wrapped(...args) {
            if (name !== 'assert' || !args[0]) record(name === 'warn' ? 'warning' : name);
            return Reflect.apply(original, this, args);
        }
        console[name] = wrapped;
        restore.push(() => { if (console[name] === wrapped) console[name] = original; });
    }
}

function watchNetwork(tabId, entries) {
    const pending = new Map();
    const verbs = new Set(['GET', 'POST', 'HEAD', 'OPTIONS', 'PUT', 'PATCH', 'DELETE']);
    const types = new Map(Object.entries({main_frame: 'Document', sub_frame: 'Document',
        stylesheet: 'Stylesheet', image: 'Image', media: 'Media', font: 'Font', script: 'Script',
        xmlhttprequest: 'XHR', websocket: 'WebSocket', ping: 'Ping'}));
    function start(info) {
        if (pending.size >= 128) pending.delete(pending.keys().next().value);
        const method = verbs.has(info.method) ? info.method : 'OTHER';
        pending.set(info.requestId, {method, time: info.timeStamp});
    }
    function finish(info) {
        const request = pending.get(info.requestId);
        if (!request) return;
        pending.delete(info.requestId);
        if (entries.length >= 64) entries.shift();
        entries.push({method: request.method, type: types.get(info.type) || 'Other',
            status: info.statusCode ?? null, duration_ms: Math.round(info.timeStamp - request.time)});
    }
    const filter = {tabId, urls: ['http://*/*', 'https://*/*']};
    const api = chrome.webRequest;
    api.onBeforeRequest.addListener(start, filter);
    api.onResponseStarted.addListener(finish, filter);
    api.onErrorOccurred.addListener(finish, filter);
    return () => {
        api.onBeforeRequest.removeListener(start);
        api.onResponseStarted.removeListener(finish);
        api.onErrorOccurred.removeListener(finish);
        pending.clear();
        entries.length = 0;
    };
}

let diagnostics;
async function resetDiagnostics() {
    diagnostics?.stop?.();
    const session = diagnostics = {network: []};
    if (!grant) return;
    const {tabId} = grant;
    const [tab, frame] = await Promise.all([chrome.tabs.get(tabId), chrome.webNavigation.getFrame({tabId, frameId: 0})]);
    if (session !== diagnostics || !tab.active || tab.windowId !== windowId || !frame?.documentId ||
        frame.errorOccurred || frame.url !== tab.url || !webPage(tab.url)) return;
    session.documentId = frame.documentId;
    const target = {tabId, documentIds: [frame.documentId]};
    session.console = action => chrome.scripting.executeScript({target, world: 'MAIN', injectImmediately: true,
        func: pageConsole, args: [action]});
    const stopNetwork = watchNetwork(tabId, session.network);
    session.stop = () => {
        stopNetwork();
        session.console('stop').catch(() => {}); // The previous document may already be gone.
    };
    await session.console('start');
}

async function diagnosticEntries(tab, method) {
    const session = diagnostics;
    const frame = await chrome.webNavigation.getFrame({tabId: tab.id, frameId: 0});
    if (!session?.console || session !== diagnostics || session.documentId !== frame?.documentId ||
        frame.url !== tab.url || !webPage(tab.url)) throw Error('Page unavailable');
    if (method === 'network') return {entries: session.network.slice()};
    const [reply] = await session.console('read');
    const rows = reply?.result?.entries;
    if (session !== diagnostics || !Array.isArray(rows)) throw Error('Console unavailable');
    const levels = new Set(['log', 'info', 'warning', 'error', 'debug', 'trace', 'assert']);
    const entries = [];
    for (const row of rows.slice(-64)) {
        if (!levels.has(row?.level)) continue;
        const {level, line, column, count} = row;
        if ([line, column, count].every(n => Number.isSafeInteger(n) && n >= 0) && count > 0)
            entries.push({level, line, column, count});
    }
    return {entries};
}
