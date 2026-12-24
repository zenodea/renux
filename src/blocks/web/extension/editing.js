// The private Wayland seat can't commit a menu Cut to the desktop clipboard.
// Cancel before Chromium or a page editor deletes the selection.
function blockCut(event) {
    if (!event.isTrusted) return;
    event.preventDefault();
    event.stopImmediatePropagation();
}
window.addEventListener('cut', blockCut, true);
window.addEventListener('beforeinput', event => {
    if (event.inputType === 'deleteByCut') blockCut(event);
}, true);
