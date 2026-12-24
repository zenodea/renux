// The port lifetime signals that the inspector is open. Do not inspect the page.
function connect() {
    // The worker can restart while the inspector stays open.
    chrome.runtime.connect({name: 'inspector'}).onDisconnect.addListener(() => setTimeout(connect, 1000));
}
connect();
