// The port lifetime signals that the inspector is open. Do not inspect the page.
const inspector = chrome.runtime.connect({name: 'inspector'});
