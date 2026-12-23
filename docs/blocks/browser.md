# Browser

Install the [Renux plugin](README.md#native-blocks) on the Rex host. Keep the entire `scripts/rex_blocks/` directory together, including its `web/` package. Choose **Browser** in the picker or run `rex block new -s "$sid" dev.renux.web.browser`. File Browser is a different block.

## Choose where Chromium runs

- **Local Renux:** for a local Unix-socket connection, a build with the native renderer opens Chromium inside the block. GTK owns the toolbar. Chromium draws into a private Wayland display, and Renux presents its surfaces as GTK textures. It doesn't encode terminal frames while you're only using the graphical view.
- **Same page in Kitty:** press `Ctrl+Shift+U`. Switching back ends the automatically started stream, not the page. A terminal user can also press Enter at `URL >` to join, or `v` then Enter to join only if a live page exists. This requires the same host, user and private runtime directory. Only one terminal stream is served per block. If two Renux instances open the same block, the first one to claim the socket supplies the stream. DevTools stays in GTK.
- **Standalone terminal:** without a local view, type an HTTP(S) URL and press Enter. This starts a separate headless Chromium on the Rex host. `localhost` means that host. Enter alone opens the suggested URL or asks for one. There is no separate remote GUI protocol.

Kitty sends keyboard and mouse input to the page. The terminal receives PNG frames, so animation can use considerable bandwidth. The next image uploads off-screen before replacing the previous one. Mirroring preserves the original viewport, form contents and scroll position. In a standalone session the terminal size determines the viewport. A Rex text capture is not a screenshot.

**Anyone attached to the block can view and control the page.** Don't use it for private information. Each browser uses a temporary profile and a private debugging pipe, not a TCP debugging port or your everyday Chromium profile. Cookies and sign-ins don't persist after that browser exits, and sites can still require verification.

## Use your regular Chromium

In a local graphical Browser pane, press `Ctrl+L`, type an address or `?search terms`, then press **`Ctrl+Shift+Enter` instead of Enter**. This launches your installed `chromium` or `chromium-browser` directly, without first loading the site in the block. With the page focused, the same shortcut sends the current address. To use your system default browser instead, click the arrow at the right of the address field after the page loads.

Only the URL is sent, including its query and fragment. Check it first. Chromium chooses the window and profile as it would for a normal desktop launch. If you have multiple profiles, check which one opened. The tab stays in Chromium, outside the pane and its Rex permissions. Renux doesn't read your desktop cookies or attach a debugger to that session. A site can still require verification.

## Controls

Click the address once to select it, then click again to place the caret.

| Action | Renux | Kitty terminal |
| --- | --- | --- |
| Address | Ctrl+L; `?query` searches DuckDuckGo | Ctrl+L, then a full HTTP(S) URL |
| Open in desktop Chromium | Ctrl+Shift+Enter | — |
| Back / forward | Alt+Left / Right | Alt+Left / Right |
| Reload | Ctrl+R | Ctrl+R |
| Find | Ctrl+F, Enter / Shift+Enter, Esc | — |
| Page zoom | Ctrl++ / - / 0 | — |
| Toggle Chromium DevTools | F12 | — |
| Switch GTK / Kitty | Ctrl+Shift+U | — |
| Return to the terminal prompt | — | Ctrl+Q |

Chromium owns session history. Use the desktop handoff for your usual bookmarks, extensions and sign-ins. Renux does not manage a separate bookmark library or copy profile data. A local download requires **Save** before it appears in `~/Downloads`. One pending file up to 64 MiB is supported. Existing files aren't overwritten. Downloads are disabled for mirrored and standalone terminal browsing. Use `Ctrl+C` and `Ctrl+V` for plain text. Cut shortcuts are disabled inside the page so a cancelled clipboard transfer cannot delete your text. Copy first, then delete. File pickers, separate popup windows and persistent Chromium profiles aren't supported.

## Suggest a link without opening it

`rex block call -b "$block" navigate '{"url":"https://example.org/"}'` or `s https://example.org/` at the prompt suggests a URL without visiting it. `state` returns that URL and its revision, not the live address. Press Ctrl+Shift+L in GTK to review the suggestion and Enter to visit it. Joining an existing page doesn't load a suggestion. At the prompt `o` opens the suggestion in Lynx if installed; `q` closes the block.

## Rex actions

New panes start **Private**. Use the bottom-left **Agent** tab at any time, even on the empty start screen. **Observe** lets callers check `page` before a site is loaded (`blank: true`, empty URL). **Control** lets them use `open` to load the first HTTP or HTTPS address without a prompt.

**Access applies to the entire pane, across websites and while hidden.** It covers everyone who can call the block, not just one agent. Choose **Private** to revoke it. Closing the pane, restarting its browser or attaching a Kitty mirror ends the grant. Navigation invalidates element references and cancels pending requests. Neither Rex methods nor web content can grant access or approve requests.

Private here means the structured Rex action API is off. It does **not** restrict ordinary terminal access or other programs running as your user. Trust the host and anyone with access to the block. Use test data only: page text, titles, paths and rendered pixels may include personal information. The filters cannot tell what arbitrary application code will do. Share only pages you trust with everyone who can call the block. For example, highlight a sentence on Wikipedia, choose Observe and ask the agent to read your selection.

```sh
rex block inspect "$block" --json
rex block call -b "$block" page
rex block call -b "$block" snapshot
# Substitute the ref and revision from that response:
rex block call -b "$block" inspect '{"ref":"e1","revision":"…"}'
# Only in Control, with a text field from the current snapshot:
rex block call -b "$block" fill '{"ref":"e1","revision":"…","text":"demo"}'
```

- **Observe**: `page` (live URL without query or fragment), `snapshot`, `read`, `selection`, `links`, `forms`, `inspect`, `wait`, `viewport`, `performance`, `console`, `network` and `screenshot`. In Observe, each screenshot requires **Approve once** in GTK within nine seconds or the request expires. In both modes, screenshots return a bounded base64 JPEG and refuse forms, embedded frames and editable controls. Console and network results are metadata, not messages, headers or bodies. No general JavaScript or debugging endpoint is exposed.
- **Control** adds `open` (HTTP or HTTPS), `back`, `forward`, `reload`, `stop`, `find`, `scroll`, `focus`, `hover`, `press`, `click`, `check`, `fill`, `select` and `set_viewport`. **Control runs all allowed actions without further approval**, including screenshots, clicks and form edits. `set_viewport` accepts a width and height of 240–2560 CSS pixels, or two zeros to restore native size. Navigation or revocation also restores native size.
- **Visual fallback (Control only)**: if a canvas or an embedded page has no usable element references, `visual` returns a bounded JPEG with `width`, `height` and a single-use `revision`. Send `click_at` with `{"revision":"…","x":120,"y":80}` or `scroll_at` with the same fields plus `"dy":400`. Use pixels in that image, measured from its top left, not desktop coordinates. Positive `dy` scrolls down. Input stays inside Chromium and does not move the desktop pointer. The capture excludes Renux controls.
- Take a new `visual` after each action or after 45 seconds. A different image or viewport stops the action, so animated pages may need another approach. A matching image is not proof of what a click will do. Visual input can activate page handlers; check the result before retrying. Unlike `screenshot`, `visual` allows frames Chromium can inspect, but still refuses forms, editable controls and unverified frames. It does not read frame markup.
- `snapshot`, `links` and `forms` each issue a fresh revision with up to 100 main-document elements. Don't reuse old references. `inspect` returns a limited set of styles, bounds and option labels, not field values. `hover` and `press` dispatch synthetic events, not native pointer movement or keyboard defaults. `find` and `wait` look for literal text in a bounded excerpt. No submission, password entry, upload or download approval API is provided.

Standalone Kitty is **Private** unless the host user explicitly puts `{"block_id":"block:…","origin":"http://127.0.0.1:3000"}` in `$XDG_CONFIG_HOME/renux/browser-access.json` (normally `~/.config/renux/browser-access.json`), owner-only mode `0600`, before starting Chromium. Only that block and exact HTTP(S) origin can enter Observe. Removing the file denies subsequent requests; Ctrl+Q ends the session. No interactive approvals or Control grants are accepted over a shared terminal.

## Build and check

Use a current distribution package for `chromium` or `chromium-browser` where the browser runs, and Python 3.11 or newer. For the local renderer on Linux, install development files for `wlroots-0.20`, GTK4, Wayland server, xkbcommon, GIO Unix, libdrm and Pixman in addition to the usual Renux dependencies. Check that `pkg-config --modversion wlroots-0.20` succeeds. Keep the executable and `lib/renux/chromium-pane` in the same installation prefix. Plain `zig build` uses the terminal fallback without wlroots.

```sh
zig build -Dchromium=true -Doptimize=ReleaseFast -p "$HOME/.local"
for test in engine kitty standalone mirror_unit downloads local_engine dom diagnostics actions; do
  python3 -IB "tests/blocks/web/$test.py" || exit 1
done
uv run --no-project --with msgpack --with python-xlib python tests/blocks/web/gui.py "$HOME/.local/bin/renux"
```

The local engine test requires `kwin_wayland` and `dbus-run-session`. The GUI check uses Xvfb, a disposable Rex server, a private D-Bus session and a local HTTP fixture.
