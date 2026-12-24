# Graphical Neovim

[Host plugin setup](README.md#native-blocks)

The [native block](../../src/blocks/nvim/block.zig) manages the connection. `grid.zig` and `chrome.zig` interpret redraw events, `renderer.zig` paints the cells, `split.zig` animates layout changes, and `images.zig` composites graphics from the terminal stream. `input.zig` handles pointer events and file drops; `scroll.zig` handles trackpad and wheel gestures. The [host adapter](../../scripts/rex_blocks/nvim/ui.py) attaches to Neovim's private socket.

Run the plugin on the **Rex host** using a Python interpreter with `msgpack`. For example, from the checkout:

```sh
uv venv "$HOME/.local/share/renux/nvim-env"
uv pip install --python "$HOME/.local/share/renux/nvim-env/bin/python" msgpack
```

Use the absolute path to that environment's `bin/python` as the interpreter in the plugin declaration above. Save your edits and close affected blocks before replacing an already running plugin. Open a new **Nvim** split in Renux. No Neovide executable, forwarded editor socket or extra configuration in `init.lua` is needed. A shell running `nvim` is still a terminal, as is an Nvim block without `msgpack`.

Renux attaches a second UI to the running editor. Neovim supplies window grids, highlights, cursor modes, floats, command prompts, messages, tabs and completions. GTK draws them with the Renux font and respects the system animation preference. Click a tab or completion to select it. Ctrl+click a hyperlink to open it. Use Ctrl with the wheel, `+`, `-` or `0` for pane-local zoom; Neovim doesn't receive Ctrl+wheel. The existing terminal path handles keyboard shortcuts, input methods and paste. `Ctrl+Shift+C` copies a Visual selection using `selection` (up to 200 lines and 32 KiB).

**Closing an editor:** Closing an Nvim pane or its workspace tab ends the editor for everyone. Renux asks before doing this, even when the visible buffer is clean, because other buffers may have unsaved edits. Cancel to return to Neovim and save your work. Closing a client window without closing the Rex block leaves Neovim running.

**Images:** Renux draws Kitty graphics from the same block's terminal stream. For `snacks.nvim` the host requests direct transfers (`SNACKS_GHOSTTY=1`, `SNACKS_SSH=1` unless already configured), so the client never needs to open the host's image paths. Image conversion and when to show a hover or inline preview remain the plugin's responsibility. On the first Unicode image placeholder, Renux switches the block to a single Neovim-composed grid so the terminal receives the image positions as well as the pixels. It waits three seconds after the last placeholder disappears before switching back, so hover previews don't redraw the whole view each time.

**Input and display:** Trackpad scrolling uses Renux's scroll speed and Neovim's `mousescroll`; a flick coasts unless animations are disabled. Neovim receives pointer moves when `mousemoveevent` and mouse reporting are enabled. Drop up to 16 local files under the editor's working directory to open them (8 MiB each); dropping local files into a remote editor does not upload them. The block uses your pane font by default. `guifont` accepts fallback families, fractional `:h` size and `:w` spacing in points, `:b` and `:i` styles, and hinting and antialiasing options. For example, `:set guifont=Monospace:h13.5:w0.5`. Renux also honors `linespace` and `mousehide`. Set the Renux cursor style to **Program** to use Neovim's `guicursor` shapes and percentages. Custom blink timings apply when blinking is enabled.

With `ui2`, Noice, a custom tabline or custom completion layout (`pumheight`, `pumborder` or `completeitemalign`), Renux lets Neovim compose the screen. GTK still renders the cells and draws the Renux cursor. Renux checks for other attached Lua UI plugins at connection time; toggle the graphical view if a plugin loads later. When image placeholders have been gone for three seconds and no custom layout is needed, the editor returns to separate window grids.

Not supported: external windows (`win_external_pos`), `guifontwide`, `mousefocus`, and the `standout`, `altfont` and overline text styles. With separate window grids, the command line keeps its row when `cmdheight` is 0.

### Motion and GUI preferences

Opening, resizing or closing an editor split moves the divider and adjacent text together. This also works for a file tree such as `:Lexplore` when Neovim draws everything into one grid. The host tracks tiled window positions while the GUI is attached. It removes the redraw callback on detach. Independent floating-window motion, shadows and rounded corners require multigrid mode. Complex layout replacements, tab switches and whole-pane resizes can snap to the new layout.

Renux defaults to about 0.195 seconds for scrolling, 0.15 seconds for window movement and one line of motion for jumps beyond the viewport. It honors [Neovide's motion settings](https://neovide.dev/configuration.html#position-animation-length). Reduced motion takes precedence. No configuration changes are required. To override these values in a running editor, for example:

```vim
:let g:neovide_position_animation_length = 0.20
:let g:neovide_scroll_animation_length = 0.25
:let g:neovide_scroll_animation_far_lines = 0
```

Set either duration to zero to disable that animation. Other supported `g:neovide_` options are `scale_factor`, `padding_left`, `padding_right`, `padding_top`, `padding_bottom`, `floating_shadow`, `floating_corner_radius` and `underline_stroke_scale`. These are sampled with the editor title. `Ctrl+0` resets local zoom to the configured scale. Renux does **not** set `g:neovide`: code inside a Neovide-only conditional will not run automatically. Pane transparency, cursor effects and desktop shortcuts remain under Renux control.

### Commands and shortcuts

In multigrid mode, `Page Up` and `Page Down` scroll long messages, and `Esc` closes them. The wheel over a completion menu scrolls the menu and keeps the selected item. With `completeopt` set to include `popup`, the selected item's documentation appears beside the suggestions when space permits. If Neovim mouse input is disabled, drag to select visible text in a grid and use `Ctrl+Shift+C` to copy it.

With the editor focused, open the command palette:

- **Toggle Nvim graphical view** switches the entire block between graphical and terminal modes without closing the buffer. Neovim negotiates capabilities across attached clients, so a terminal-only client can lack prompts, messages and completion menus while a GUI is attached. Switch to terminal mode before using that client. Other Renux views show a notice when they follow a switch to the terminal. They follow a switch back within five seconds, or as soon as you focus them. A lost GUI connection expires on the host after ten seconds.
- **Preview current Markdown buffer** opens a Markdown split and calls `follow`. This explicitly shares unsaved Markdown with readers of that block. See [Markdown preview](markdown.md) for the restrictions.

The `gui` block method carries sequenced redraw batches and bounded mouse, completion and tab events over the existing Rex control connection. It is for the renderer, not for reading files or running commands. The host permits four views per editor, with a 192 KiB reply budget and a 2 MiB backlog per view. A sequence mismatch starts a fresh attachment and drops stale input. A single message, command line or tab list above the reply budget is skipped. Network latency affects redraw speed.

For a long completion menu, the host sends up to 512 completions around the selected one, and more as the selection moves. The scrollbar still shows the position in the full list.

If Neovim is busy, the last frame stays on screen. Clicks wait for Neovim to catch up; scrolling and pointer motion in the meantime are dropped. After three failures in a row, a view falls back to the terminal, shows the reason once and keeps retrying, with up to 30 seconds between attempts. Focus the pane or use the toggle to retry at once. Other views of the same editor stay graphical, so until it reconnects the terminal view can lack prompts and menus.

To exercise the host and GTK against disposable sessions (requires Nvim, Rex, Xvfb and D-Bus):

```sh
zig build
uv run --no-project --with msgpack python -B tests/blocks/nvim/host.py
uv run --no-project --with msgpack --with python-xlib python tests/blocks/nvim/gui.py zig-out/bin/renux
```
