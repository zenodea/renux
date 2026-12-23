"""Fixed, main-document actions for an approved web page."""
import asyncio
import json
import secrets

from . import method as _method


_TARGET = dict(ref={'type': 'string', 'maxLength': 8}, revision={'type': 'string', 'maxLength': 32})
_QUERY = {'type': 'string', 'minLength': 1, 'maxLength': 256}
METHODS = {
    'snapshot': _method('List visible controls and replace the current revision and refs.'),
    'read': _method('Read bounded visible page text, excluding form values.'),
    'selection': _method('Read selected page text outside editors.'),
    'links': _method('List same-origin links with a fresh snapshot revision.'),
    'forms': _method('List safe form controls with a fresh snapshot revision.'),
    'inspect': _method('Describe a snapshot element without its value.', **_TARGET),
    'click': _method('Activate a snapshot control or same-origin link.', **_TARGET),
    'hover': _method('Send a synthetic mouseover to a snapshot element.', **_TARGET),
    'fill': _method('Replace non-sensitive plain text.', **_TARGET,
                    text={'type': 'string', 'minLength': 0, 'maxLength': 2048}),
    'select': _method('Select a unique visible option label.', **_TARGET, label=_QUERY),
    'focus': _method('Focus a snapshot element.', **_TARGET),
    'check': _method('Set a checkbox state.', **_TARGET, checked={'type': 'boolean'}),
    'press': _method('Send a synthetic navigation key to a snapshot element.', **_TARGET,
                     key={'type': 'string', 'enum': ['ArrowUp', 'ArrowDown', 'ArrowLeft',
                                                     'ArrowRight', 'Home', 'End', 'Escape']}),
    'scroll': _method('Scroll the page vertically by pixels.',
                      dy={'type': 'integer', 'minimum': -4096, 'maximum': 4096}),
    'find': _method('Check for literal visible text in the page excerpt.', text=_QUERY),
    'wait': _method('Wait up to two seconds for literal visible text in the excerpt.', text=_QUERY),
}


def validate(method, args):
    if not isinstance(method, str) or method not in METHODS or not isinstance(args, dict):
        raise ValueError('Invalid DOM request')
    props = METHODS[method]['input_schema']['properties']
    if args.keys() != props.keys():
        raise ValueError('Invalid DOM arguments')
    for key, rule in props.items():
        value = args[key]
        if rule['type'] == 'string':
            if (not isinstance(value, str)
                    or not rule.get('minLength', 1) <= len(value) <= rule.get('maxLength', 32)
                    or ('enum' in rule and value not in rule['enum'])):
                raise ValueError('Invalid DOM string')
            value.encode()
        elif rule['type'] == 'integer':
            if type(value) is not int or not rule['minimum'] <= value <= rule['maximum']:
                raise ValueError('Invalid scroll distance')
        elif type(value) is not bool:
            raise ValueError('Expected a boolean')


# Keep node identities in the isolated world. Validation and dispatch happen in
# one turn, not via coordinates that could hit a replacement after a layout shift.
_ACTION = r'''function(method, args, revision, origin) {
    const fail = error => ({error});
    if (window !== top || !['http:', 'https:'].includes(location.protocol) ||
        !origin || location.origin !== origin || self.origin !== origin)
        return fail('Page changed; review the current site before continuing');
    const controls = 'input, textarea, select, button, a[href]';
    const sensitive = /pass|pwd|secret|token|credential|user\b|user.?name|login|sign.?in|auth|otp|one.?time|verification|pin\b|credit|card|cvv|cvc|api.?key|email|e-mail|security.?code/i;
    const dangerous = /delete|remove|destroy|erase|discard|clear|reset|submit|upload|download|purchase|pay|checkout|buy|send|publish|logout|sign.?out|shutdown|terminate|wipe|revoke|uninstall|drop|purge/i;
    const clean = text => text.replace(/\s+/g, ' ').trim();
    function visible(el) {
        return el && el.isConnected && el.ownerDocument === document &&
            !el.closest('[hidden],[inert],[aria-hidden="true" i],iframe,object,embed,template,script,style') &&
            el.checkVisibility({opacityProperty:true, visibilityProperty:true, contentVisibilityAuto:true});
    }
    function text(root, range = null) {
        const walker = document.createTreeWalker(root, NodeFilter.SHOW_TEXT);
        let out = '', node;
        while (out.length < 6000 && (node = walker.nextNode())) {
            const p = node.parentElement;
            if (!p || (range && !range.intersectsNode(node)) || p.isContentEditable ||
                p.closest('input,textarea,select,option,[role="textbox"]') || !visible(p)) continue;
            const label = p.closest('label');
            if (label?.control && !safeField(label.control)) continue;
            const start = range?.startContainer === node ? range.startOffset : 0;
            const end = range?.endContainer === node ? range.endOffset : node.length;
            out += ' ' + node.substringData(start, Math.min(end-start, 6000-out.length));
        }
        return clean(out).slice(0, 6000);
    }
    function safeField(el) {
        return visible(el) && (!el.matches('input') || ['text','search','checkbox'].includes(el.type)) &&
            (!el.autocomplete || ['off','on'].includes(el.autocomplete)) &&
            getComputedStyle(el).webkitTextSecurity === 'none' &&
            !sensitive.test([el.id, el.name, el.placeholder, el.ariaLabel, el.getAttribute('aria-labelledby')].join(' '));
    }
    function describe(el) {
        if (!(el instanceof HTMLElement) || !safeField(el) || el.isContentEditable ||
            el.matches(':disabled,[aria-disabled="true"],[download],[formaction],[commandfor]') ||
            el.parentElement?.closest('a,button,select') ||
            el.closest('label')?.control && el.closest('label').control !== el) return;
        let role, href;
        if (el.matches('a[href]')) {
            if (!URL.canParse(el.href)) return;
            const url = new URL(el.href);
            if (url.origin !== location.origin || url.protocol !== location.protocol || url.username ||
                url.password || el.target && el.target !== '_self') return;
            role = 'link';
            href = url.pathname.slice(0, 160);
        } else if (el.matches('button')) {
            if (el.type === 'reset' || el.type === 'submit' && el.form) return;
            role = 'button';
        } else if (el.matches('select')) role = 'combobox';
        else if (el.type === 'checkbox') role = 'checkbox';
        else role = 'textbox';
        const labelled = (el.getAttribute('aria-labelledby') || '').split(/\s+/).map(id => document.getElementById(id));
        const labels = [...labelled, ...el.labels || []].filter(visible).map(label => text(label));
        const content = text(el);
        const name = clean(el.ariaLabel || labels.join(' ') || content || el.placeholder || el.title || el.name || '');
        const meta = [name, el.id, el.name, el.title, el.href, content, ...labels].join(' ');
        if (sensitive.test(meta) || dangerous.test(meta)) return;
        return {role, name:name.slice(0, 160), ...(href ? {href} : {})};
    }
    if (['read','selection','find','wait'].includes(method)) {
        const selection = getSelection();
        if (method === 'selection' && (!selection.rangeCount || selection.isCollapsed ||
            document.activeElement?.matches('input,textarea,[contenteditable]'))) return {text:''};
        const value = text(document.body, method === 'selection' ? selection.getRangeAt(0) : null);
        return args.text ? {found:value.includes(args.text)} : {text:value};
    }
    if (method === 'scroll') {
        window.scrollBy({top:args.dy, behavior:'instant'});
        return {y:scrollY};
    }
    const slot = Symbol.for('renux.snapshot');
    const state = globalThis[slot];
    if (['snapshot','links','forms'].includes(method)) {
        state?.dispose();
        const elements = [], nodes = new Map();
        let budget = 40000;
        for (const el of document.querySelectorAll(controls)) {
            const info = describe(el);
            if (!info || (method === 'links' && info.role !== 'link') ||
                (method === 'forms' && ['link','button'].includes(info.role))) continue;
            const ref = 'e' + (elements.length + 1);
            const row = {ref, ...info};
            // Reserve separators and Python's ASCII escapes before issuing a ref.
            budget -= 16 + JSON.stringify(row).replace(/[^\x00-\x7f]/g, 'xxxxxx').length;
            if (budget < 0) break;
            elements.push(row);
            nodes.set(ref, {el, info, markup:el.outerHTML, href:el.href, form:el.form});
            if (elements.length === 100) break;
        }
        // A detached node is stale even if the page later reinserts it.
        const observer = new MutationObserver(records => {
            for (const record of records) for (const removed of record.removedNodes)
                for (const [ref, item] of nodes) if (removed.contains(item.el)) nodes.delete(ref);
        });
        observer.observe(document, {childList:true, subtree:true});
        function dispose() {
            observer.disconnect();
            nodes.clear();
            window.removeEventListener('pagehide', dispose);
            navigation.removeEventListener('navigate', dispose);
        }
        window.addEventListener('pagehide', dispose);
        navigation.addEventListener('navigate', dispose);
        globalThis[slot] = {revision, nodes, dispose, url:location.href, entry:navigation.currentEntry?.key};
        return {revision, elements};
    }
    const item = state?.nodes.get(args.ref), el = item?.el;
    if (!item || state.revision !== args.revision || state.url !== location.href ||
        state.entry !== navigation.currentEntry?.key || !el.isConnected || el.outerHTML !== item.markup ||
        el.href !== item.href || el.form !== item.form || JSON.stringify(describe(el)) !== JSON.stringify(item.info))
        return fail('Stale element; take a new snapshot');
    const options = () => Array.from(el.options).filter(o => !o.matches(':disabled') &&
        !o.closest('[hidden],[aria-hidden="true"]') && getComputedStyle(o).display !== 'none' &&
        getComputedStyle(o).visibility === 'visible');
    if (method === 'inspect') {
        const {x, y, width, height} = el.getBoundingClientRect();
        const style = getComputedStyle(el);
        const result = {ref:args.ref, ...item.info, bounds:{x, y, width, height},
            style:{display:style.display, position:style.position, fontSize:style.fontSize,
                   color:style.color, backgroundColor:style.backgroundColor}};
        if (el.matches('select')) result.options = options().slice(0, 50).map(o => o.label.slice(0, 100));
        return result;
    }
    const fire = type => el.dispatchEvent(new Event(type, {bubbles:true}));
    if (method === 'click') el.click();
    else if (method === 'focus') el.focus();
    else if (method === 'hover') el.dispatchEvent(new MouseEvent('mouseover', {bubbles:true}));
    else if (method === 'press') {
        for (const type of ['keydown','keyup'])
            el.dispatchEvent(new KeyboardEvent(type, {key:args.key, code:args.key, bubbles:true}));
    } else if (method === 'check' && item.info.role === 'checkbox') {
        if (el.checked !== args.checked) el.click();
    } else if (method === 'fill' && item.info.role === 'textbox' && !el.readOnly) {
        el.value = args.text;
        fire('input');
    } else if (method === 'select' && el.matches('select') && !el.multiple) {
        const matches = options().filter(o => o.label === args.label && !dangerous.test(o.label));
        if (matches.length !== 1) return fail('Expected one safe option label');
        el.selectedIndex = matches[0].index;
        fire('input');
        fire('change');
    } else return fail('Unsupported action for this element');
    return {ok:true};
}'''


class DOM:
    def __init__(self, browser):
        self.browser = browser
        self.origin = None
        self.reset()

    def reset(self):
        self.generation = object()
        self.revision = None

    async def run(self, method, args):
        validate(method, args)
        generation = self.generation
        snapshot = method in ('snapshot', 'links', 'forms')
        revision = secrets.token_hex(12) if snapshot else self.revision
        if snapshot:
            self.revision = revision
        deadline = asyncio.get_running_loop().time() + 2
        browser = self.browser
        while True:
            tree = await browser.call('Page.getFrameTree', browser.page)
            world = await browser.call('Page.createIsolatedWorld', browser.page,
                                       frameId=tree['frameTree']['frame']['id'], worldName='renux-dom')
            if generation != self.generation or ('ref' in args and args['revision'] != self.revision):
                raise ValueError('Stale revision; take a new snapshot')
            reply = await browser.call('Runtime.callFunctionOn', browser.page,
                                       executionContextId=world['executionContextId'],
                                       functionDeclaration=_ACTION, returnByValue=True,
                                       arguments=[{'value': x} for x in (method, args, revision, self.origin)])
            result = reply.get('result', {}).get('value')
            if generation != self.generation or not isinstance(result, dict):
                raise ValueError('Page changed or unavailable; take a new snapshot')
            if 'error' in result:
                raise ValueError(result['error'])
            if method != 'wait' or result['found'] or asyncio.get_running_loop().time() >= deadline:
                break
            await asyncio.sleep(.1)
        if len(json.dumps(result)) > 40 * 1024:
            raise ValueError('DOM result too large')
        return result
