// Single request on stdin. No browser, TeX package loader, or persistent document state.
import { readFileSync } from 'node:fs';

const {kind, source, dark} = JSON.parse(readFileSync(0, 'utf8'));
const fg = dark ? '#e5e9f0' : '#20242a';
const bg = dark ? '#24282f' : '#ffffff';

async function math() {
    const {mathjax} = await import('@mathjax/src/js/mathjax.js');
    const {TeX} = await import('@mathjax/src/js/input/tex.js');
    const {SVG} = await import('@mathjax/src/js/output/svg.js');
    const {liteAdaptor} = await import('@mathjax/src/js/adaptors/liteAdaptor.js');
    const {RegisterHTMLHandler} = await import('@mathjax/src/js/handlers/html.js');
    await import('@mathjax/src/js/input/tex/ams/AmsConfiguration.js');
    await import('@mathjax/src/js/input/tex/newcommand/NewcommandConfiguration.js');
    // MathJax 4 loads additional glyph tables on demand, including double-struck letters.
    mathjax.asyncLoad = async name => {
        if (!/^@mathjax\/mathjax-newcm-font\/js\/svg\/dynamic\/[\w-]+\.js$/.test(name)) throw Error();
        return import(name);
    };
    const adaptor = liteAdaptor();
    RegisterHTMLHandler(adaptor);
    const doc = mathjax.document('', {
        InputJax: new TeX({packages: ['base', 'ams', 'newcommand'], formatError: (_, err) => { throw err; }}),
        OutputJax: new SVG({fontCache: 'none'}),
    });
    const svg = adaptor.firstChild(await doc.convertPromise(source, {display: true}));
    // Standalone SVG has no surrounding web font to resolve MathJax's ex units.
    const [, , w, h] = adaptor.getAttribute(svg, 'viewBox').split(' ').map(Number);
    adaptor.setAttribute(svg, 'width', String(Math.ceil(w * 20 / 1000)));
    adaptor.setAttribute(svg, 'height', String(Math.ceil(h * 20 / 1000)));
    adaptor.setAttribute(svg, 'color', fg);
    return adaptor.outerHTML(svg);
}

// The library expects one statement per line and reads A-->B as a node named A--. End statements at
// ';' and space out links, but leave labels, comments and entity codes such as #59; alone.
const kept = /^[ \t]*%%.*|"[^"\n]*"|\[[^\]\n]*\]|\([^)\n]*\)|\{[^}\n]*\}|\|[^|\n]*\||(?<=\w)>[^\]\n]*\]|(?<!:\s*)#\w+;/;
const labelled = /(?<![-=])(<?(?:--|==|-\.))(?![-=.>]|[ox][ \t])([^\n]*?)(-->|---|\.->|-\.-|==>|===)/;
const link = /(?<=\w)(?:-->|---(?![->])|-\.->?)/;
const tokens = new RegExp(`(${kept.source})|${labelled.source}|(${link.source})|;`, 'gm');

function statements(text) {
    return text.replace(tokens, (_, keep, open, label, close, arrow) => {
        if (keep) return keep;
        if (open) return ` ${open} ${label.trim()} ${close}`;
        return arrow ? ` ${arrow}` : '\n';
    });
}

async function diagram() {
    const {renderMermaidSVG} = await import('beautiful-mermaid');
    const input = /^\s*(?:graph|flowchart)\s/i.test(source) ? statements(source) : source;
    const svg = renderMermaidSVG(input, {transparent: true, interactive: false});
    // Replace the library's web font import and CSS variables with standalone SVG paints.
    const muted = dark ? '#aeb8c6' : '#505865';
    const line = dark ? '#8694a7' : '#687486';
    const surface = dark ? '#343c49' : '#edf1f6';
    const colors = {
        bg, fg, _text: fg, '_text-sec': muted, '_text-muted': muted, '_text-faint': muted,
        _line: line, _arrow: fg, '_node-fill': surface, '_node-stroke': line, '_group-fill': bg,
        '_group-hdr': surface, '_inner-stroke': line, '_key-badge': surface,
    };
    return svg.replace(/<style>[^<]*<\/style>/, '')
        .replace(/var\(--([\w-]+)\)/g, (value, key) => colors[key] ?? value);
}

let output;
try {
    output = kind === 'math' ? await math() : await diagram();
} catch (error) {
    // Tell assets.py whether packages are missing (20) or the source is wrong.
    process.exit(error?.code === 'ERR_MODULE_NOT_FOUND' ? 20 : 1);
}
if (Buffer.byteLength(output) > 6 * 1024 * 1024) process.exit(1);
process.stdout.write(output);
