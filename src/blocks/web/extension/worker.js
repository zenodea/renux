// The extension runs only in this pane's temporary Chromium home. No page or
// external extension can send commands to this worker.
importScripts('document.js');
const port = chrome.runtime.connectNative('dev.renux.browser');
const send = message => port.postMessage(message);
const blank = 'about:blank';
let windowId;
let revision = 0;
let grant = null;
const observe = new Set(['page', 'read', 'snapshot', 'links', 'forms', 'selection', 'viewport']);
const history = new Map();

// Chromium exposes navigation, not the native buttons' sensitivity. Track
// committed top-level visits as hints; Chromium itself always owns history.
function committed(info) {
    if (info.frameId !== 0) return;
    const trail = history.get(info.tabId) || {entries: [], at: -1};
    const entries = trail.entries;
    if (info.transitionQualifiers?.includes('forward_back')) {
        const index = entries.indexOf(info.url);
        if (index !== -1) trail.at = index;
    } else if (entries[trail.at] !== info.url) {
        entries.splice(trail.at + 1, entries.length, info.url);
        if (entries.length > 128) entries.shift();
        trail.at = entries.length - 1;
    }
    history.set(info.tabId, trail);
    publish();
}

function address(tab) {
    const url = tab.url || tab.pendingUrl || blank;
    if (url === blank) return '';
    if (!/^https?:\/\//.test(url)) return 'Non-web page';
    const safe = new URL(url);
    safe.username = safe.password = '';
    return safe.href.length > 4096 ? safe.origin + '/…' : safe.href;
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
    const title = tab => (tab.title && tab.title !== blank ? tab.title : address(tab) || 'New tab').slice(0, 96);
    send({event: 'state', active: active.id, url, title: title(active), blank: !url,
          loading: active.status === 'loading', back: !!trail && trail.at > 0,
          forward: !!trail && trail.at + 1 < trail.entries.length,
          tabs: tabs.map(tab => ({id: tab.id, title: title(tab)}))});
}

chrome.webNavigation.onCommitted.addListener(committed);
chrome.webNavigation.onHistoryStateUpdated.addListener(committed);
chrome.webNavigation.onReferenceFragmentUpdated.addListener(committed);
chrome.tabs.onRemoved.addListener(id => { history.delete(id); publish(); });
chrome.tabs.onActivated.addListener(({tabId}) => {
    if (grant?.tabId !== tabId) grant = null;
});
for (const event of [chrome.tabs.onUpdated, chrome.tabs.onActivated, chrome.tabs.onAttached,
                     chrome.tabs.onCreated, chrome.tabs.onMoved, chrome.windows.onCreated]) {
    event.addListener(publish);
}

// Only offer completed files to the local GTK Save button. The host separately
// confines the filename, size and final destination to the two Downloads dirs.
chrome.downloads.onChanged.addListener(async delta => {
    if (delta.state?.current !== 'complete') return;
    const [item] = await chrome.downloads.search({id: delta.id});
    if (item?.exists && item.danger === 'safe') {
        send({event: 'download', path: item.filename, received: item.bytesReceived});
    }
});

async function perform(command, issued) {
    const [tab] = await chrome.tabs.query({windowId, active: true});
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
        case 'page': {
            const url = address(tab);
            return {url: url.split(/[?#]/)[0], blank: !url};
        }
        case 'find': {
            const match = await documentAction(id, 'find', args);
            send({event: 'find', text: args.text, matched: match.matched});
            break;
        }
        default: return documentAction(id, command.op, args);
    }
    return {ok: true};
}

// Keep tab operations in keypress order, even when Chromium's promises settle
// across several events. Never forward page exceptions to the parent or Rex.
let queue = Promise.resolve();
port.onMessage.addListener(command => {
    // Revoke queued operations immediately, not after awaiting a slow page.
    if (command.op === 'agentAccess') {
        grant = ['observe', 'control'].includes(command.mode) ? command : null;
        return;
    }
    const issued = grant;
    queue = queue.then(async () => {
        try {
            const result = await perform(command, issued);
            if (command.request) send({request: command.request, result});
        } catch {
            if (command.request) send({request: command.request, error: true});
            else if (command.op === 'find') send({event: 'find', text: command.text, matched: false});
            else send({event: 'error', message: 'Chromium could not complete that action.'});
        }
        publish();
    });
});
publish();
