// The extension runs only in this pane's temporary Chromium home. No page or
// external extension can send commands to this worker.
importScripts('document.js', 'diagnostics.js');
let port = null;
const send = message => port?.postMessage(message);
const blank = 'about:blank';
const patience = 2000;
const stuck = Error('Page is not responding');
let windowId;
let revision = 0;
let grant = null;
const observe = new Set(['page', 'read', 'snapshot', 'links', 'forms', 'selection', 'viewport',
                         'console', 'network', 'performance']);
const history = new Map();
const inspectors = new Set();
const edited = new Map(); // One port per edited document, including subframes.
let missed = false; // DevTools closed while the host was away.
let stream = null;

function access(command) {
    grant = !inspectors.size && ['observe', 'control'].includes(command?.mode) ? command : null;
    resetDiagnostics().catch(() => {}); // Navigation can retire the target document.
}

chrome.runtime.onConnect.addListener(client => {
    if (client.name === 'edited' && client.sender?.tab) {
        edited.set(client, client.sender.tab.id);
        client.onDisconnect.addListener(() => {
            edited.delete(client);
            publish();
        });
        publish();
        return;
    }
    if (client.name !== 'inspector' || client.sender?.url !== chrome.runtime.getURL('devtools_page.html')) return;
    inspectors.add(client);
    if (inspectors.size === 1) {
        stream = null;
        access(null);
        send({event: 'inspector', active: true});
    }
    client.onDisconnect.addListener(() => {
        inspectors.delete(client);
        if (inspectors.size) return;
        missed = !port;
        send({event: 'inspector', active: false});
    });
});

// A busy page or an open dialog never answers a script.
async function within(deadline, work) {
    let timer;
    const late = new Promise((_, reject) => {
        timer = setTimeout(reject, Math.max(0, deadline - Date.now()), stuck);
    });
    try {
        return await Promise.race([work(), late]);
    } finally {
        clearTimeout(timer);
    }
}

// Chromium exposes navigation, not the native buttons' sensitivity. Track
// committed top-level visits as hints; Chromium itself always owns history.
function committed(info) {
    send({event: 'invalidate', tabId: info.tabId});
    if (info.frameId !== 0) return;
    if (grant?.tabId === info.tabId) resetDiagnostics().catch(() => {});
    const trail = history.get(info.tabId) || {slots: [], at: -1, ready: Promise.resolve()};
    history.set(info.tabId, trail);
    trail.ready = trail.ready.then(() => visited(trail, info)).then(publish);
    publish();
}

// The page knows the length of Chromium's list and a key for the current entry.
// The key survives replaceState. A new entry is always the last one in the list.
async function visited(trail, info) {
    const [reply] = await within(Date.now() + patience, () => chrome.scripting.executeScript({
        target: {tabId: info.tabId, documentIds: [info.documentId]}, injectImmediately: true,
        func: () => ({key: window.navigation?.currentEntry?.key, length: window.history.length}),
    })).catch(() => []);
    const {slots} = trail, length = reply?.result?.length;
    const key = reply?.result?.key || info.url;
    if (info.transitionQualifiers?.includes('forward_back')) {
        const index = slots.indexOf(key);
        trail.at = index !== -1 ? index : trail.at > 0 ? trail.at - 1 : 1;
        slots[trail.at] = key;
        if (length > trail.at) slots.length = length;
    } else if (slots[trail.at] !== key) {
        if (trail.at === 49) slots.shift(); // Chromium keeps 50 entries.
        trail.at = length ? length - 1 : Math.min(trail.at + 1, 49);
        slots.length = trail.at + 1;
        slots[trail.at] = key;
    }
}

// Drop half of a surrogate pair: the host cannot encode one.
const cut = (text, size) => text.slice(0, size).replace(/[\ud800-\udbff]$/, '').toWellFormed();

function address(tab) {
    const url = tab.url || tab.pendingUrl || blank;
    if (url === blank) return '';
    if (!/^https?:\/\//.test(url)) return 'Non-web page';
    const safe = new URL(url);
    safe.username = safe.password = '';
    return safe.href.length > 4096 ? safe.origin + '/…' : safe.href;
}

// Chromium's own zoom steps. Pages cannot intercept them as they can a key press.
const zooms = [.25, .33, .5, .67, .75, .8, .9, 1, 1.1, 1.25, 1.5, 1.75, 2, 2.5, 3, 4, 5];
async function zoom(id, step) {
    const now = await chrome.tabs.getZoom(id);
    const next = !step ? 0 : step > 0 ? zooms.find(level => level > now + .01)
                                      : zooms.findLast(level => level < now - .01);
    if (next !== undefined) await chrome.tabs.setZoom(id, next); // Zero resets.
}

async function publish() {
    const current = ++revision;
    const tabs = await chrome.tabs.query(windowId ? {windowId} : {windowType: 'normal'});
    if (current !== revision) return;
    const active = tabs.find(tab => tab.active);
    if (!active) return;
    windowId = active.windowId;
    const trail = history.get(active.id);
    const url = address(active);
    const title = tab => cut(tab.title && tab.title !== blank ? tab.title : address(tab) || 'New tab', 96);
    const changed = new Set(edited.values());
    send({event: 'state', active: active.id, url, title: title(active), blank: !url,
          edited: changed.has(active.id), anyEdits: tabs.some(tab => changed.has(tab.id)),
          loading: active.status === 'loading', back: !!trail && trail.at > 0,
          forward: !!trail && trail.at + 1 < trail.slots.length,
          tabs: tabs.map(tab => ({id: tab.id, title: title(tab)}))});
}

chrome.webNavigation.onCommitted.addListener(committed);
chrome.webNavigation.onHistoryStateUpdated.addListener(committed);
chrome.webNavigation.onReferenceFragmentUpdated.addListener(committed);
chrome.tabs.onRemoved.addListener(id => {
    if (grant?.tabId === id) access(null);
    history.delete(id);
    publish();
});
chrome.tabs.onActivated.addListener(({tabId}) => {
    if (grant && grant.tabId !== tabId) access(null);
});
for (const event of [chrome.tabs.onUpdated, chrome.tabs.onActivated, chrome.tabs.onAttached,
                     chrome.tabs.onCreated, chrome.tabs.onMoved, chrome.windows.onCreated]) {
    event.addListener(publish);
}

// Keep the actual popup tab: replaying a URL would lose the opener, POST data
// and window.close() used by sign-in flows. Chromium still decides what opens.
chrome.windows.onCreated.addListener(async win => {
    if (!windowId || win.type !== 'popup' || win.incognito) return;
    try {
        const [tab] = await chrome.tabs.query({windowId: win.id});
        if (!tab) return;
        await chrome.tabs.move(tab.id, {windowId, index: -1});
        await chrome.tabs.update(tab.id, {active: true});
    } catch {
        // The compositor closes any extra window that remains.
    }
});

// Report downloads to the local GTK bar, where only the user can save one. The host
// separately confines the filename, size and final destination.
const downloading = new Set();
let polling;
async function report(id, created = false) {
    const [item] = await chrome.downloads.search({id});
    const state = !item || item.state === 'interrupted' ? 'failed' :
        !['safe', 'accepted'].includes(item.danger) ? 'blocked' :
        item.state === 'complete' ? 'complete' : 'downloading';
    const message = {event: 'download', id, path: item?.filename || '',
                     received: item?.bytesReceived ?? 0, total: item?.totalBytes ?? -1};
    if (created) send({...message, state: 'started'});
    send({...message, state});
    if (state === 'downloading') downloading.add(id);
    else downloading.delete(id);
    if (!downloading.size) polling = clearInterval(polling);
    else polling ||= setInterval(() => downloading.forEach(id => report(id)), 500);
}
chrome.downloads.onCreated.addListener(item => report(item.id, true));
chrome.downloads.onChanged.addListener(delta => {
    if (delta.state || delta.danger) report(delta.id);
});

// The host saved or refused this file. Remove Chromium's copy, finished or not.
async function dropDownload(id) {
    downloading.delete(id);
    for (const step of ['cancel', 'removeFile']) await chrome.downloads[step](id).catch(() => {});
    await chrome.downloads.erase({id});
}

async function perform(command, issued, deadline) {
    const [tab] = await chrome.tabs.query({windowId, active: true});
    if (command.stream && command.stream !== stream) throw Error('Sharing stopped');
    if (command.request && (!issued || issued !== grant || issued.tabId !== tab?.id ||
        (issued.mode !== 'control' && !observe.has(command.op)))) throw Error('Access changed');
    if (!tab || (command.tabId !== undefined && command.tabId !== tab.id)) {
        throw Error('Tab changed');
    }
    const id = tab.id;
    const args = command.args || command;
    switch (command.op) {
        case 'newTab': await chrome.tabs.create({windowId, url: blank}); break;
        case 'selectTab': await chrome.tabs.update(command.id, {active: true}); break;
        case 'closeTab': await chrome.tabs.remove(command.id); break;
        case 'open':
        case 'navigate': {
            const url = new URL(args.url);
            if (!['http:', 'https:'].includes(url.protocol) || url.username || url.password) throw Error('Invalid address');
            await chrome.tabs.update(id, {url: url.href});
            break;
        }
        case 'reload': await chrome.tabs.reload(id); break;
        case 'back': await chrome.tabs.goBack(id); break;
        case 'forward': await chrome.tabs.goForward(id); break;
        case 'zoom': await zoom(id, command.step); break;
        case 'page': {
            const url = address(tab);
            return {url: url.split(/[?#]/)[0], blank: !url};
        }
        case 'surface': return surface(tab, issued);
        case 'console':
        case 'network': return diagnosticEntries(tab, command.op);
        case 'find': {
            const match = await documentAction(tab, 'find', args, deadline);
            send({event: 'find', text: args.text, matched: match.matched});
            break;
        }
        case 'stop':
            // A tab's first page has no document to stop until it arrives.
            if (!webPage(tab.url) && tab.pendingUrl) {
                await chrome.tabs.update(id, {url: tab.url || blank});
                break;
            }
            return documentAction(tab, 'stop', args, deadline);
        default: return documentAction(tab, command.op, args, deadline);
    }
    return {ok: true};
}

// These need only Chromium, never an answer from the page.
const tabOps = new Set(['newTab', 'selectTab', 'closeTab', 'open', 'navigate', 'reload', 'back', 'forward',
                        'zoom', 'page', 'network']);
let wanted; // The latest search text.

async function run(command, issued, deadline) {
    if (command.op === 'find' && command.text !== wanted) return;
    try {
        const work = () => perform(command, issued, deadline);
        const result = await (deadline ? within(deadline, work) : work());
        if (command.request && issued !== grant) throw Error('Access changed');
        if (command.request) send({request: command.request, result});
    } catch (error) {
        // Never forward page exceptions to the parent or Rex.
        const late = error === stuck;
        if (command.request) send({request: command.request, error: late ? 'timeout' : true});
        else if (command.op === 'find') send({event: 'find', text: command.text, matched: false});
        else send({event: 'error', message: late ? 'This page is not responding.' : 'Chromium could not complete that action.'});
    }
    publish();
}

// Keep tab operations in keypress order, even when Chromium's promises settle
// across several events. Page scripts follow earlier tab operations, but a stuck
// page never holds up a later one.
let queue = Promise.resolve();
let pages = Promise.resolve();
function receive(command) {
    // Revoke queued operations immediately, not after awaiting a slow page.
    if (command.op === 'sharing') {
        stream = inspectors.size ? null : command.stream;
        return;
    }
    if (command.op === 'agentAccess') {
        access(command);
        return;
    }
    if (command.op === 'dropDownload') {
        dropDownload(command.id).catch(() => {});
        return;
    }
    const issued = grant;
    if (tabOps.has(command.op)) {
        // Closing a tab can wait for an answer to the page's own prompt.
        const limit = queue.then(() => new Promise(resolve => setTimeout(resolve, patience)));
        queue = Promise.race([queue.then(() => run(command, issued)), limit]);
        return;
    }
    if (command.op === 'find') wanted = command.text;
    const deadline = Date.now() + patience;
    // A page action that waited must not reach a tab selected later.
    const target = queue.then(() => chrome.tabs.query({windowId, active: true})).catch(() => []);
    pages = Promise.all([target, pages]).then(([[tab]]) => run({tabId: tab?.id, ...command}, issued, deadline));
}

// Chromium restarts this worker after a crash. The host keeps the tabs and starts Private again.
function connect() {
    port = chrome.runtime.connectNative('dev.renux.browser');
    port.onMessage.addListener(receive);
    port.onDisconnect.addListener(() => {
        port = stream = null;
        access(null);
        setTimeout(connect, 1000);
    });
    if (inspectors.size || missed) send({event: 'inspector', active: inspectors.size > 0});
    missed = false;
    publish();
    chrome.downloads.search({}).then(items => items.forEach(item => report(item.id)));
}
connect();
