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

Rex key bindings still take priority. Use tabs rather than separate popup windows. If you close the last tab, click the reload button or press `Ctrl+R` to start a new session in the same pane.

Use `Ctrl+C` and `Ctrl+V` for plain text up to 1 MiB. Only these shortcuts connect to the desktop clipboard. **Avoid Cut in Chromium's menus**: it can delete text without copying it to the desktop. Menu Copy does not update the desktop clipboard either. Renux blocks the Cut shortcuts. Copy and verify the paste before deleting the original.

## Session lifetime

Tabs in a pane share one temporary Chromium profile. Changing the layout or switching Rex windows keeps the session alive. A separate pane or local client starts a different session. Renux doesn't open, copy or modify your desktop Chromium profile. It starts Chromium with its normal sandbox and without remote debugging.

**Closing the block or quitting Renux ends the browser session.** Save work before closing: removing a pane can bypass a site's unsaved-changes prompt. Files saved inside the temporary home, including default downloads, disappear with it. This is not private browsing or protection from other programs running as your user.

The Rex block holds the pane's place in the workspace. Its terminal shows a notice, not browser pixels or keystrokes. A local Unix-socket Rex connection is required.

## Agent access

Open **Agent** at the bottom left. **Private** blocks page access. **Observe** lets Rex read page text, links, controls, selection and viewport data. **Control** also allows navigation, scrolling, clicks and filling supported fields without further prompts. Access follows navigation within the tab. Switching tabs resets access to Private. Avoid sharing sensitive pages.

Renux uses a bundled Chromium extension and a local native messaging host in the temporary profile. There is no remote debugging connection or desktop browser integration.

## Build and check

Install the [Renux plugin](README.md#native-blocks) on the local Rex host. Update the whole plugin together, not just `plugin.py`. Close any plugin panes before restarting the plugin. Install `chromium` or `chromium-browser` and Python 3.11+ on Linux. In addition to the usual Renux dependencies, the renderer requires development files for wlroots 0.20, Wayland server, xkbcommon, GIO Unix, libdrm and Pixman. Keep `bin/renux` and `lib/renux/browser-ui/` in the same prefix.

```sh
pkg-config --modversion wlroots-0.20
zig build -Dchromium=true -Doptimize=ReleaseFast -p "$HOME/.local"
uv run --no-project --with msgpack --with python-xlib python -B tests/blocks/web/gui.py "$HOME/.local/bin/renux"
```

The GUI check uses Xvfb, D-Bus, a disposable Rex server, `unshare`, `ip` and a loopback-only network. It requires Linux user and network namespaces. It tests tab navigation, keyboard and pointer input, layout changes, restart, profile isolation and cleanup without accessing your desktop session.
