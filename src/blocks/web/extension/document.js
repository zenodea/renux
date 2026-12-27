// Called by the service worker, never registered as a content script.
function webPage(address) {
    if (!/^https?:\/\//.test(address)) return false;
    const url = new URL(address);
    return !url.username && !url.password;
}

// No await between the worker's grant check and dispatching a control action.
async function documentAction(tab, method, args, deadline) {
    if (!webPage(tab.url)) throw new Error('Unsupported page URL');
    const [reply] = await chrome.scripting.executeScript({
        target: {tabId: tab.id, frameIds: [0]}, world: 'ISOLATED', injectImmediately: true,
        func: runDocumentAction, args: [new URL(tab.url).origin, method, args, deadline],
    });
    if (!reply?.result) throw new Error('Page unavailable');
    if (reply.result.error) throw new Error(reply.result.error);
    return reply.result;
}

async function surface(tab, issued) {
    const tabId = tab.id;
    if (!issued || issued.mode !== 'control' || !(tabId > 0) || !tab.active || tab.pendingUrl ||
        tab.status !== 'complete' || !webPage(tab.url)) throw Error('Expected a loaded web page');
    // An exposed Chromium toolbar or a docked inspector is not web content.
    const [win, frames] = await Promise.all([chrome.windows.get(tab.windowId),
        chrome.webNavigation.getAllFrames({tabId})]);
    if (win.state !== 'fullscreen' || win.width !== tab.width || win.height !== tab.height)
        throw Error('Page does not cover the surface');
    const main = frames?.find(frame => frame.frameId === 0);
    const origin = new URL(tab.url).origin;
    if (issued !== grant || !main?.documentId || main.url !== tab.url || frames.some(frame =>
        frame.errorOccurred || (!['about:blank', 'about:srcdoc'].includes(frame.url) &&
        (!webPage(frame.url) || new URL(frame.url).origin !== origin)))) throw Error('Unsafe frame');
    const [reply] = await chrome.scripting.executeScript({
        target: {tabId, documentIds: [main.documentId]}, world: 'ISOLATED', injectImmediately: true,
        func: safeSurface, args: [tab.url, frames.length],
    });
    if (issued !== grant || !reply?.result || reply.documentId !== main.documentId) throw Error('Unsafe surface');
    return {url: tab.url.split(/[?#]/)[0], tabId, documentId: main.documentId};
}

// Walk live documents too: a blank or sandboxed frame may have an opaque origin.
function safeSurface(address, frameCount) {
    if (window !== top || location.href !== address || self.origin !== location.origin ||
        document.visibilityState !== 'visible' || innerWidth <= 0 || innerHeight <= 0) return false;
    const roots = [document];
    let seen = 0;
    for (const root of roots) {
        if (root.nodeType === Node.DOCUMENT_NODE) {
            if (!root.body || root.designMode !== 'off' || root.defaultView.origin !== self.origin) return false;
            frameCount--;
        }
        if (root.querySelector('form,input,textarea,select,[contenteditable],[role="textbox" i],[role="searchbox" i],fencedframe,object,embed')) return false;
        for (const el of root.querySelectorAll('*')) {
            if (++seen > 50000) return false;
            const shadow = chrome.dom.openOrClosedShadowRoot(el);
            if (shadow) roots.push(shadow);
            if (el.matches('iframe,frame')) {
                if (!el.contentDocument) return false;
                roots.push(el.contentDocument);
            }
        }
    }
    return frameCount === 0;
}

// Chrome serializes this function without its surrounding scope.
function runDocumentAction(origin, method, args, deadline) {
    const fail = error => ({error});
    // The worker gave up on a page that was busy until now. Don't act late.
    if (Date.now() > deadline) return fail('Too late');
    const page = new URL(location.href);
    if (window !== top || !['http:', 'https:'].includes(page.protocol) ||
        page.origin !== origin || self.origin !== origin || page.username || page.password)
        return fail('Page changed');

    // Drop half of a surrogate pair: the host cannot encode one.
    const cut = (value, size) => value.slice(0, size).replace(/[\ud800-\udbff]$/, '').toWellFormed();
    const validText = value => typeof value === 'string' && value.length <= 8192 && [...value].length <= 4096;
    if (method === 'stop') {
        window.stop();
        return {ok: true};
    }
    if (method === 'find') {
        if (!validText(args.text) || typeof args.backward !== 'boolean')
            return fail('Invalid search');
        const last = Symbol.for('renux.find'), selection = getSelection();
        const typing = globalThis[last] !== args.text;
        globalThis[last] = args.text;
        if (!args.text) {
            selection?.removeAllRanges();
            return {matched: false};
        }
        // Typing refines the current match. Only a repeated search moves on.
        if (typing && selection?.rangeCount) selection.collapseToStart();
        return {matched: window.find(args.text, false, args.backward, true, false, false, false)};
    }
    if (method === 'scroll') {
        if (!Number.isInteger(args.dy) || !args.dy || Math.abs(args.dy) > 2000)
            return fail('Invalid scroll distance');
        window.scrollBy({top: args.dy, behavior: 'instant'});
        return {y: scrollY};
    }
    if (!document.body) return fail('Page not ready');
    if (method === 'performance') {
        const [nav] = performance.getEntriesByType('navigation');
        return {metrics: {Nodes: document.getElementsByTagName('*').length,
            Resources: performance.getEntriesByType('resource').length,
            DomContentLoaded: Math.round(nav?.domContentLoadedEventEnd || 0),
            Load: Math.round(nav?.loadEventEnd || 0)}};
    }
    if (method === 'viewport') {
        const {scrollWidth, scrollHeight} = document.scrollingElement || document.body;
        return {x: scrollX, y: scrollY, width: innerWidth, height: innerHeight, scrollWidth, scrollHeight};
    }

    function visible(el) {
        return el?.getRootNode() === document && !el.isContentEditable &&
            !el.closest('[hidden],[inert],[aria-hidden="true" i],iframe,object,embed,template,script,style,[contenteditable],[role="textbox"]') &&
            el.checkVisibility({opacityProperty: true, visibilityProperty: true, contentVisibilityAuto: true}) &&
            getComputedStyle(el).webkitTextSecurity === 'none';
    }

    // Walk text nodes even for selections: selection.toString() can include editor contents.
    function text(root, limit, range = null, budget = 10000) {
        const walker = document.createTreeWalker(root, NodeFilter.SHOW_TEXT);
        let out = '', node;
        for (let i = 0; i < budget && out.length < limit && (node = walker.nextNode()); i++) {
            const parent = node.parentElement;
            if ((range && !range.intersectsNode(node)) || !visible(parent) ||
                parent.closest('input,textarea,select,option,output')) continue;
            const start = range?.startContainer === node ? range.startOffset : 0;
            const end = range?.endContainer === node ? range.endOffset : node.length;
            const part = node.data.slice(start, end).replace(/\s+/g, ' ').trim();
            if (part) out += (out && ' ') + part;
        }
        return cut(out, limit);
    }
    if (method === 'read') {
        const offset = args.offset || 0;
        const all = text(document.body, offset + 6502, null, 100000);
        const page = cut(all.slice(offset), 6500), next = offset + page.length;
        return {text: page, ...(all.length > next ? {next} : {})};
    }
    if (method === 'selection') {
        const selection = getSelection();
        if (!selection?.rangeCount || selection.isCollapsed ||
            document.activeElement?.closest('input,textarea,select,[contenteditable],[role="textbox"]'))
            return {text: ''};
        return {text: text(document.body, 6500, selection.getRangeAt(0))};
    }

    const sensitive = /pass|pwd|secret|token|credential|user\b|user.?name|login|sign.?in|auth|otp|one.?time|verification|pin\b|credit|card|cvv|cvc|api.?key|e.?mail|security.?code|ssn/i;
    function describe(el) {
        if (!(el instanceof HTMLElement) || !visible(el) ||
            el.matches(':disabled,[aria-disabled="true" i],[download],[formaction],[commandfor]') ||
            el.parentElement?.closest('a,button,select')) return;
        const control = el.closest('label')?.control;
        if (control && control !== el) return;
        let role, href;
        if (el.matches('a[href]')) {
            if (!URL.canParse(el.href)) return;
            const url = new URL(el.href);
            if (!['http:', 'https:'].includes(url.protocol) || url.username || url.password) return;
            role = 'link';
            href = cut(url.origin + url.pathname, 240);
        } else if (el.matches('button')) {
            if (el.type === 'reset' || (el.type === 'submit' && el.form)) return;
            role = 'button';
        } else {
            if (el.autocomplete && !['on', 'off'].includes(el.autocomplete)) return;
            if (el.matches('select')) role = 'combobox';
            else if (el.type === 'checkbox') role = 'checkbox';
            else if (['text', 'search', 'textarea', 'url', 'tel', 'number'].includes(el.type)) role = 'textbox';
            else return;
        }
        const ids = (el.getAttribute('aria-labelledby') || '').split(/\s+/, 9).filter(Boolean);
        if (ids.length > 8 || el.labels?.length > 8) return;
        const labels = [...ids.map(id => document.getElementById(id)), ...(el.labels || [])]
            .filter(visible).map(label => text(label, 160)).join(' ');
        const content = text(el, 160);
        const name = cut(el.ariaLabel || labels || content || el.placeholder || el.title || '', 160);
        const options = el.type === 'select-one' && Array.from(el.options).slice(0, 20).map(option => cut(option.label, 80));
        if (sensitive.test([el.id, el.name, el.placeholder, el.title, el.ariaLabel, ...ids, labels, content, href,
            ...(options || [])].join(' '))) return;
        return {role, name, ...(href ? {href} : {}), ...(options ? {options} : {})};
    }

    // Keep node identities in this document's isolated world. A new listing
    // replaces all targets. No DOM markers, event listeners or observers are installed.
    const slot = Symbol.for('renux.targets');
    const entry = window.navigation?.currentEntry?.id;
    if (['snapshot', 'links', 'forms'].includes(method)) {
        const elements = [], nodes = new Map();
        globalThis[slot] = {nodes, entry, url: location.href};
        let budget = 40000, scanned = 0;
        for (const el of document.querySelectorAll('a[href],button,input,textarea,select')) {
            if (++scanned > 1000 || elements.length === 100) break;
            const info = describe(el);
            if (!info || (method === 'links' && info.role !== 'link') ||
                (method === 'forms' && ['link', 'button'].includes(info.role))) continue;
            const target = Array.from(crypto.getRandomValues(new Uint32Array(4)),
                n => n.toString(16).padStart(8, '0')).join('');
            const row = {target, ...info};
            // Allow even a downstream JSON encoder escaping every non-ASCII code unit.
            budget -= JSON.stringify(row).replace(/[^\x00-\x7f]/g, 'xxxxxx').length + 16;
            if (budget < 0) break;
            elements.push(row);
            nodes.set(target, {el, info, href: el.href, type: el.type, id: el.id, name: el.name, form: el.form});
        }
        return {elements};
    }
    if (!['click', 'focus', 'fill'].includes(method)) return fail('Unsupported document action');
    const state = globalThis[slot];
    const item = state?.nodes.get(args.target), el = item?.el;
    if (!el || state.entry !== entry || state.url !== location.href || el.href !== item.href ||
        el.type !== item.type || el.id !== item.id || el.name !== item.name || el.form !== item.form ||
        JSON.stringify(describe(el)) !== JSON.stringify(item.info))
        return fail('Stale target; request a new snapshot');
    if (method === 'click') el.click();
    else if (method === 'focus') el.focus();
    else if (item.info.options) {
        const option = Array.from(el.options).find(option => !option.disabled &&
            [cut(option.label, 80), option.label, option.value].includes(args.text));
        if (!option) return fail('No such option');
        el.selectedIndex = option.index;
        for (const name of ['input', 'change']) el.dispatchEvent(new Event(name, {bubbles: true}));
    } else {
        if (item.info.role !== 'textbox' || el.readOnly || !validText(args.text))
            return fail('Cannot fill this target');
        el.value = args.text;
        if (args.text && !el.value) return fail('Value not accepted');
        el.dispatchEvent(new Event('input', {bubbles: true}));
    }
    return {ok: true};
}
