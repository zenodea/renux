# Browser

Choose **Browser** in the split or new window picker. **File Browser** is still the file manager. Both have their own switch in Settings → Blocks.

Install the [Renux plugin](README.md#native-blocks) on the Rex host. The desktop running Renux needs the distribution's **WebKitGTK 6.0** runtime (`webkitgtk-6.0` on Arch, `libwebkitgtk-6.0-4` on Debian). WebKitGTK 4.1 is for GTK3 and won't work. The Nix package supplies the runtime. Keep the package up to date and restart Renux after engine updates. No browser engine is downloaded by Renux.

## Local view

Type an HTTP or HTTPS address. A bare domain uses HTTPS; `localhost:3000`, `127.0.0.1:3000` and `[::1]:3000` use HTTP. Even for a remote block, **localhost means this desktop**. Use [Forward Port](../port-forwarding.md) for a development server on a remote host and enter its local address.

| Shortcut | Action |
| --- | --- |
| Ctrl+L | Select the address |
| Alt+Left / Alt+Right | Back / forward |
| Ctrl+R | Reload (use the stop button while loading) |
| Ctrl+F | Find on the page; Enter or Shift+Enter steps through matches, Escape closes |
| Ctrl++ / Ctrl+- / Ctrl+0 | Zoom in, out or reset |
| F12 | Open WebKit Web Inspector |
| Ctrl+Shift+U | Switch between WebKit and the Rex terminal |
| Ctrl+Shift+L | Put the shared Rex address in the address bar; review it and press Enter to load |

Each block has its own temporary WebKit network session. Switching to the terminal or hiding the pane keeps the local page alive. Closing the block or quitting Renux discards the local session. The page is not streamed to other clients. This first version does not provide persistent profiles, managed downloads, pop-up windows or remote browser automation.

## Rex terminal

Without WebKitGTK the block stays in terminal mode. Type a URL and press Enter to share it with the block. If Lynx is installed on the host, `o` then Enter opens the shared URL in Lynx **on that host**, separately from WebKit. `q` then Enter closes the block. URLs entered here are visible in terminal history and through the block API. Don't share private links or tokens.

```sh
bid=$(rex block new -s "$sid" dev.renux.web.browser)
rex block call -b "$bid" navigate '{"url":"https://example.org/"}'
rex block call -b "$bid" state
```

`navigate` updates the suggested address and increments its revision. It does not fetch anything, navigate a client or start Lynx. `state` reports that suggestion, not the current local page. A client must explicitly import and confirm it. Normal browsing does not write to this state.

## Testing

With WebKitGTK 6.0, Xvfb, Rex, D-Bus, and a built Renux, run:

```sh
uv run --no-project --with msgpack --with python-xlib python tests/blocks/web/gui.py zig-out/bin/renux
```

The test starts a disposable server, desktop and HTTP fixture. It does not use an existing browser profile or navigate the public web.
