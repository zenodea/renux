# Browser

Choose **Browser** in a local Renux window or split. Renux provides the address bar, navigation buttons and Agent panel. Chromium tabs are keyboard-only. Chromium renders the pages. Enter a web address, or words to search with DuckDuckGo. Start with `?` to always search. Local and private-network addresses open over http. **File Browser** is a separate block.

## Open a link

Ctrl+click a web link in a local terminal, rip or Markdown pane to open it in a Browser to the right. If the tab already shows a Browser with Agent set to **Private**, the link opens there in a new Chromium tab. A Browser that an agent can use is left alone, because a new tab would end its access. New Browsers start **Private**.

In a pane on another computer, or in a build without Browser, the link opens in your default browser as before.

To open a new Browser at a specific address from Rex:

```sh
rex block new -b "$REX_BLOCK" dev.renux.web.browser '{"url":"https://example.org/"}'
```

The optional `url` is an HTTP(S) address, not a search query. The first local Renux browser opens it once. This does not grant Agent access: reading the page still needs Observe, and navigating an existing tab through `open` still needs Control. Don't put secrets in command-line arguments.

| Action | Shortcut |
| --- | --- |
| Focus the address bar | Ctrl+L, Ctrl+K or Alt+D |
| Move between the page, address or find field, viewport size, downloads and Agent | F6 or Shift+F6 |
| Open a tab | Ctrl+T |
| Next or previous tab | Ctrl+Tab or Ctrl+Shift+Tab, Ctrl+Page Down or Ctrl+Page Up |
| Select a tab | Ctrl+1 through Ctrl+8, Ctrl+9 for the last one |
| Close the current tab | Ctrl+W, Ctrl+Shift+W or Ctrl+F4 |
| Back or forward | Alt+Left or Alt+Right |
| Reload | Ctrl+R or F5 |
| Stop loading | Escape |
| Find on the page | Ctrl+F, then Enter for the next match, Shift+Enter for the previous one and Escape to close |
| Zoom in, out or reset | Ctrl+=, Ctrl+- or Ctrl+0 |
| Copy or paste plain text | Ctrl+C or Ctrl+V (also Ctrl+Insert, Shift+Insert and Ctrl+Shift+V) |
| Open the page in your default browser | External-link icon in the address bar |
| Open in desktop Chromium | Ctrl+Shift+Enter |
| Toggle docked Chromium Developer Tools | Toolbar button beside Open in default browser, F12, Ctrl+Shift+I or Ctrl+Shift+J |
| Switch between the native view and Kitty graphics | Ctrl+Shift+U |

Rex key bindings still take priority. Full screen (F11), new windows (Ctrl+N and Ctrl+Shift+N), the element picker (Ctrl+Shift+C) and reopening a closed tab (Ctrl+Shift+T) are blocked. If you close the last tab, click the reload button or press `Ctrl+R` to start a new session in the same pane.

Use `Ctrl+C` and `Ctrl+V` for plain text up to 1 MiB. Only the clipboard shortcuts above connect to the desktop. Renux blocks Cut shortcuts in the page and cancels Chromium's menu Cut on web pages where the extension can run. This does not cover Chromium's own UI, restricted pages or custom site commands. Copy and verify the paste before deleting the original.

`Tab` stays inside the website. Use `F6` to reach Renux controls and `Escape` to dismiss the Agent panel. The panel follows the system's reduced-motion setting. GTK exposes these controls and page loading status to accessibility tools, not the website's own accessibility tree. For full screen-reader access to the website, open it in a desktop browser.

A popup Chromium allows can open as a tab in the pane. Sign-in pages can communicate with the opening tab and close themselves, but not every provider supports embedded windows. For unsupported flows, start the sign-in in a desktop browser.

Desktop handoff opens the complete HTTP(S) address, including its query and fragment, **not** the page's cookies, fields or history. `Ctrl+Shift+Enter` also accepts a newly typed address or `?` search. Neither shortcut changes your desktop defaults. The embedded browser does not use remote debugging.

## Preview a screen size

Use **Viewport size** just to the right of the external-link icon. From the page, press `F6` twice, then Space. Choose **Desktop** (1440 × 900), **Tablet** (768 × 1024), **iPhone** (393 × 852), **Android** (360 × 800) or enter a custom width and height (240–3840 each) and press Enter. **Fit to pane** restores normal resizing.

Chromium resizes the same page without reloading it. The preview fits inside the pane without stretching, and the size applies to all tabs in that pane. For the stated CSS dimensions use normal page zoom (`Ctrl+0`) with DevTools closed. This tests responsive layout, not a mobile browser, device or touch input.

## Session lifetime

Tabs in a pane share one temporary Chromium profile. Changing the layout or switching Rex windows keeps the session alive. A separate pane or local client starts a different session. Renux doesn't open, copy or modify your desktop Chromium profile. It starts Chromium with its normal sandbox and without remote debugging.

**Renux closes without asking.** Save changes and downloads before closing a Chromium tab, pane, workspace tab or Rex session, or quitting Renux. Closing a pane ends that block for all clients. Quitting Renux discards this client's temporary profiles but leaves the Rex sessions running.

After a crash, `Ctrl+R` starts a fresh session. When available, the last web address is selected for you. Press Enter to visit it again. Renux doesn't replay requests, recover form contents or restore sign-ins. Files left in the temporary home disappear with it. If cleanup is cut short, the next browser pane removes what was left behind. This is not private browsing or protection from other programs running as your user.

If Browser can't start, Renux prints why to its own error output: the helper's errors, and the last lines of a Chromium that stopped before its first page. Start `renux` from a terminal to read them.

## Uploads

Use the native view with Agent set to **Private**. Activate the website's file button locally. The chooser starts in the temporary home. Type `/` to enter an absolute path, or press Escape to cancel. Chromium suppresses the file chooser below 400 × 300. When previewing a phone, switch to **Fit to pane** and enlarge the pane if needed. The chooser does not stream to Kitty or accept remote file selections. Once you return to the page, the site can display the filename or the file itself to attached clients.

## Downloads

A bar above the page shows the download and how much has arrived. When it is complete, choose **Save** to copy it to your download folder, or **Discard**. Discard also cancels a download that is still running. Nothing reaches your own folders until you choose Save.

- Save never overwrites a file. If `report.pdf` exists, the copy becomes `report (1).pdf`.
- The folder is the one your desktop uses for downloads (`XDG_DOWNLOAD_DIR` in `user-dirs.dirs`), normally `~/Downloads`. You must own it, and other users must not be able to write to it.
- The limit is 64 MiB for each file. Renux cancels a larger download as soon as it knows the size.
- The bar shows one download at a time. Renux keeps up to four, then refuses more until you save or discard one.
- Renux cancels downloads that Chromium marks as possibly unsafe and says so.

## Kitty view

The active tab streams automatically to the Rex block, even while Renux shows the native view. **Attached clients with Kitty graphics can see the page, and clients with terminal input can control it.** This includes remote clients connected to the same Rex server. Network connectivity alone does not grant Rex access. The Chromium owner must stay running on the Rex host with a local Unix-socket connection.

`Ctrl+Shift+U` switches only your local display. It does not interrupt other clients, restart Chromium or change the Agent mode. The stream follows tab switches and pauses for the file chooser. `F12` toggles DevTools in either view. **Attached terminals can see DevTools, including cookies and tokens. Anyone with terminal input can use the console, even when Agent access is Private.** `Ctrl+Q` also returns from the local Kitty view. Kitty supports clicks, wheel scrolling, basic US-keyboard typing, `Ctrl+L` for a full HTTP(S) URL, `Alt+Left/Right` and `Ctrl+R`.

## Agent access

The **Agent** panel at the bottom left controls the browser command API, not access to the Rex terminal. Switching tabs or opening DevTools resets it to **Private**.

**The grant follows navigation in the current tab, to any site.** An agent with Observe can keep reading if you open your webmail in the same tab. With Control it can also open any address this computer can reach, including `localhost`, your router and other devices on your network. A page can contain text that tries to talk an agent into doing that. Choose Private, or use another tab, before you open something you don't want to share.

- **Private** (default) denies browser API calls. It does not hide the page from attached terminals.
- **Observe** allows reading page text, links, controls, dropdown choices, selection and viewport data. It also allows page timing and recent diagnostics. Console data is best-effort level counts and source positions, not message text. Network data includes method, type, status and timing, not URLs, headers or bodies. Collection starts with the grant and resets on navigation or revocation.
- **Control** adds navigation, scrolling, clicks, filling supported fields and images of the visible page. Visual input uses the pixel coordinates of a fresh capture. A point is valid once for up to 45 seconds and is rejected if the document or pixels changed. Capture is restricted to loaded web pages without forms, editable fields, unverified frames or popups. These checks cannot tell whether ordinary page text or images are sensitive. Grant Control only on pages you are comfortable sharing.

Some limits are deliberate. The lists agents get leave out buttons that submit a form and fields that look like passwords, email addresses, payment details, sign-ins or one-time codes. Submit forms yourself. There is no agent access to uploads or downloads. Rich-text editors can't be read or filled.

The bundled extension and local native messaging host manage tab and document actions. Pixels and pointer events use the pane's private Wayland display, not desktop capture or desktop input. Use `F12` locally for full console messages and network inspection.

## Build and check

Browser is part of the normal Linux package. Use **New Block… → Browser** in the sidebar menu. If Renux can't find `chromium` or `chromium-browser` on your PATH, Browser is grayed out. Install Chromium and reopen the picker. Choosing Browser offers [local Rex setup](README.md#native-blocks) when needed. Keep `bin/renux`, `lib/renux/browser-v9/` and `share/renux/rex_blocks/` together. Use Python 3.11 or newer. Update the entire plugin together, not just `plugin.py`. Save work and close plugin panes before restarting the plugin.

For a source build, install development files for wlroots 0.20, Wayland server and protocols, xkbcommon, GIO Unix, libdrm, Pixman, libjpeg and libpng. Install `gtk4-x11`, `xkbcommon-x11` and `x11-xcb` development files before building for live X11 keyboard layouts. See [Linux installation](../../README.md#installing).

```sh
pkg-config --modversion wlroots-0.20
zig build -Dchromium -Doptimize=ReleaseFast -p "$HOME/.local"
python3 -B tests/blocks/web/kitty.py
uv run --no-project --with msgpack --with python-xlib python -B tests/blocks/web/gui.py "$HOME/.local/bin/renux"
```

The GUI check uses Xvfb, D-Bus, a disposable Rex server, `unshare`, `ip` and a loopback-only network. It requires Linux user and network namespaces. It checks tabs, a synthetic popup and its opener, a local HTTP sign-in prompt, file selection, clipboard, keyboard focus, download save/cancel/interruption, layout changes, Agent access, DevTools, Kitty, immediate closes, crash restart and profile cleanup. Both desktop launches go to test handlers.

- Set `RENUX_TEST_X11_KEYMAP=1` with `setxkbmap` installed to switch layouts during the test. This is not an IME test.
- Set `RENUX_TEST_A11Y` to the path of `at-spi-bus-launcher` (on Arch, `/usr/lib/at-spi-bus-launcher`) to disable animations and check accessible names, keyboard focus and Agent expansion on a private accessibility bus. This needs `gdbus` and the AT-SPI bindings for `/usr/bin/python3`.
- Set `RENUX_TEST_TERMINAL_CLIENT` to the absolute path of a build without Chromium to test a second client joining mid-session.
- Append `--setup` to exercise missing Chromium, cancellation, consent, backup and opening the first live page through the installed plugin. Run `unshare -Urn -- sh -ec 'ip link set lo up; python3 -IB tests/blocks/setup_native.py'` for configuration and rollback checks.
- Append `--scale` to the GUI command for a separate test on two nested Sway outputs. It checks the toolbar at 100%, 125%, 150%, 167% and 200%. Install `sway` and `swaymsg` first.
- Append `--soak 7200` instead for at least two hours with two panes and two HTTP clients. It measures idle CPU, resident memory and time from a scroll to changed pixels, then checks reconnects and cleanup. Memory totals include shared pages more than once.

These are isolated software-rendering tests, not physical monitor, real sign-in or tailnet verification.
