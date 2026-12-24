# Browser

Choose **Browser** in a local Renux window or split. Renux provides the address bar, navigation buttons and Agent panel. Chromium tabs are keyboard-only. Chromium renders the pages. Enter a web address or start a search with `?`. **File Browser** is a separate block.

| Action | Shortcut |
| --- | --- |
| Focus the address bar | Ctrl+L |
| Open a tab | Ctrl+T |
| Next or previous tab | Ctrl+Tab or Ctrl+Shift+Tab |
| Select a tab | Ctrl+1 through Ctrl+9 |
| Close the current tab | Ctrl+W |
| Back or forward | Alt+Left or Alt+Right |
| Reload or find | Ctrl+R or Ctrl+F |
| Copy or paste plain text | Ctrl+C or Ctrl+V |
| Open the page in your default browser | External-link icon in the address bar |
| Open in desktop Chromium | Ctrl+Shift+Enter |
| Toggle docked Chromium Developer Tools | F12 |
| Switch between the native view and Kitty graphics | Ctrl+Shift+U |

Rex key bindings still take priority. Use tabs rather than separate popup windows. If you close the last tab, click the reload button or press `Ctrl+R` to start a new session in the same pane.

Use `Ctrl+C` and `Ctrl+V` for plain text up to 1 MiB. Only these shortcuts connect to the desktop clipboard. **Avoid Cut in Chromium's menus**: it can delete text without copying it to the desktop. Menu Copy does not update the desktop clipboard either. Renux blocks the Cut shortcuts. Copy and verify the paste before deleting the original.

Desktop handoff opens the complete HTTP(S) address, including its query and fragment, **not** the page's cookies, fields or history. `Ctrl+Shift+Enter` also accepts a newly typed address or `?` search. Neither shortcut changes your desktop defaults. The embedded browser does not use remote debugging.

## Session lifetime

Tabs in a pane share one temporary Chromium profile. Changing the layout or switching Rex windows keeps the session alive. A separate pane or local client starts a different session. Renux doesn't open, copy or modify your desktop Chromium profile. It starts Chromium with its normal sandbox and without remote debugging.

**Closing the block or quitting Renux ends the browser session.** Save work before closing: removing a pane can bypass a site's unsaved-changes prompt. Files left in the temporary home disappear with it. When Renux offers a completed download, choose **Save** to copy it to your Downloads folder or **Discard**. The limit is 64 MiB, one offer at a time. Save never overwrites an existing file. This is not private browsing or protection from other programs running as your user.

## Kitty view

The active tab streams automatically to the Rex block, even while Renux shows the native view. **Attached clients with Kitty graphics can see the page, and clients with terminal input can control it.** This includes remote clients connected to the same Rex server. Network connectivity alone does not grant Rex access. The Chromium owner must stay running on the Rex host with a local Unix-socket connection.

`Ctrl+Shift+U` switches only your local display. It does not interrupt other clients, restart Chromium or change the Agent mode. The stream follows tab switches and pauses while DevTools is open. `Ctrl+Q` also returns from the local Kitty view. Kitty supports clicks, wheel scrolling, basic US-keyboard typing, `Ctrl+L` for a full HTTP(S) URL, `Alt+Left/Right` and `Ctrl+R`.

## Agent access

The **Agent** panel at the bottom left controls the browser command API, not access to the Rex terminal. The grant follows navigation in the current tab. Switching tabs or opening DevTools resets it to **Private**.

- **Private** (default) denies browser API calls. It does not hide the page from attached terminals.
- **Observe** allows reading page text, links, controls, selection and viewport data. It also allows page timing and recent diagnostics. Console data is best-effort level counts and source positions, not message text. Network data includes method, type, status and timing, not URLs, headers or bodies. Collection starts with the grant and resets on navigation or revocation.
- **Control** adds navigation, scrolling, clicks, filling supported fields and images of the visible page. Visual input uses the pixel coordinates of a fresh capture. A point is valid once for up to 45 seconds and is rejected if the document or pixels changed. Capture is restricted to loaded web pages without forms, editable fields, unverified frames or popups. These checks cannot tell whether ordinary page text or images are sensitive. Grant Control only on pages you are comfortable sharing.

The bundled extension and local native messaging host manage tab and document actions. Pixels and pointer events use the pane's private Wayland display, not desktop capture or desktop input. Use `F12` locally for full console messages and network inspection.

## Build and check

Install the [Renux plugin](README.md#native-blocks) on the local Rex host. Update the whole plugin together, not just `plugin.py`. Close any plugin panes before restarting the plugin. Install `chromium` or `chromium-browser` and Python 3.11+ on Linux. In addition to the usual Renux dependencies, the renderer requires development files for wlroots 0.20, Wayland server, xkbcommon, GIO Unix, libdrm, Pixman, libjpeg and libpng. Keep `bin/renux` and `lib/renux/browser-v5/` in the same prefix.

```sh
pkg-config --modversion wlroots-0.20
zig build -Dchromium=true -Doptimize=ReleaseFast -p "$HOME/.local"
python3 -B tests/blocks/web/kitty.py
uv run --no-project --with msgpack --with python-xlib python -B tests/blocks/web/gui.py "$HOME/.local/bin/renux"
```

The GUI check uses Xvfb, D-Bus, a disposable Rex server, `unshare`, `ip` and a loopback-only network. It requires Linux user and network namespaces. It tests tabs, clipboard, layout changes, Agent permissions and visual actions, diagnostics, DevTools, Kitty, restart and profile cleanup. Both desktop launches go to test handlers. Set `RENUX_TEST_TERMINAL_CLIENT` to the absolute path of a Renux build without Chromium to also check that a second client joining later sees the live page without a local view switch. This does not verify physical Wayland setups, upload dialogs, downloads, complex popup workflows or recovery of unsaved state after a crash.
