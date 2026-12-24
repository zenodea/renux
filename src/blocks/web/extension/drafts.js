// The port's lifetime tells the local toolbar that a document has edits.
// Never read or save the contents of a field, including after a crash.
(() => {
    let port;
    function edited() {
        port = chrome.runtime.connect({name: 'edited'});
    }
    addEventListener('input', event => {
        if (!port && event.isTrusted) edited();
    }, true);
    // A document returning from the back/forward cache has a new connection.
    addEventListener('pageshow', event => {
        if (event.persisted && port) edited();
    });
})();
