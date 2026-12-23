# Authoring Rex blocks with callable methods

Verified on Linux with `rex 1.1.0-snapshot.3642` (server API revision 64) using disposable Rex servers, temporary configuration directories and Renux on a private X display. The examples below describe this build, not a stable protocol. No live configuration is required for the tests.

Rex announced [external block plugins in preview.1](https://www.superlogical.com/rex/changelog#server-1.1.0-preview.1) and [Lua blocks in preview.2](https://www.superlogical.com/rex/changelog#server-1.1.0-preview.2). Both work in this snapshot. The [CLI reference](https://www.superlogical.com/rex/docs/reference/cli) and [server API](https://www.superlogical.com/rex/docs/reference/api) cover discovery and invocation. The following authoring details come from local tests.

## Working Lua example

Use a separate configuration directory for testing. Its `init.lua` declares a module, **not** the block itself:

```lua
rex.plugin{ name = 'notes', module = 'notes' }
```

The module name is not a filename. Rex looks for `notes.lua` or `notes/init.lua` relative to this config. `rex.block_type` and `rex.tui` were available in the plugin module, not directly in `init.lua`. `rex config check /path/to/init.lua` resolves the module but does not prove the block runs.

Put this in `notes.lua` beside `init.lua`:

```lua
local function state(block)
  return { text = block.state.text or 'Hello from Rex' }
end

rex.block_type {
  name = 'dev.renux.notes',
  title = 'Notes',
  draw = function(block, screen)
    screen:print(1, 1, state(block).text)
  end,
  methods = {
    state = { description = 'Read the displayed note.', run = state },
    set_text = {
      description = 'Replace the displayed note.',
      args = { text = 'string' },
      run = function(block, args)
        block.state.text = args.text
        return state(block)
      end,
    },
  },
}
```

With the test server running this config and an existing test session, set `url` to its private server address and `sid` to that session's ID:

```sh
rex -S "$url" block types --json
bid=$(rex -S "$url" block new -s "$sid" dev.renux.notes)
rex -S "$url" block inspect "$bid" --json
rex -S "$url" block call -b "$bid" set_text '{"text":"Updated by rex block call"}'
rex -S "$url" block call -b "$bid" state
```

Both calls returned `{"text":"Updated by rex block call"}`. The already-open Renux pane redrew with that text. `block inspect` exposed `set_text`. An empty object failed validation with `bad_request` and left the note unchanged.

- `draw` made the flavor advertise `ui: ["terminal"]`; `ui = {"terminal"}` alone did not in the Lua test.
- Use `args` to declare method inputs. Without it the test handler received an empty arguments table. Rex turned `args = { text = 'string' }` into an input schema requiring a string.
- `block.state` carried the value from one call to the next. This test did not check restart persistence.

## External process: verified control messages

A second test used `rex.plugin{ name = 'notes', command = { '/usr/bin/python3', '/path/to/plugin.py' } }`. On this Linux build `REX_PLUGIN_PIPES` supplied comma-separated read and write descriptors (`3,4` in the test), not stdin and stdout. Each message was one newline-terminated JSON object. Flush after writing.

1. Rex sent `hello` with `api_revision`, `rex_version`, `name`, `state_dir`, `scratch_dir`, `host_id` and `data_endpoint`.
2. The process replied with `welcome`, `api_revision: 64`, its own `version`, and a `creators` array. Each test creator had `name`, `title`, `description`, `flavors` and `api.methods`. The creator `dev.renux.notes` plus the short flavor `page` appeared as `dev.renux.notes.page` in `rex block types`. The method entry held `description`, `input_schema` and `output_schema`.
3. Rex sent `block.create` with a request `id`, `session_id`, `block_id`, `creator`, `flavor`, `timeout_ms` and `caller`. Replying with `{"type":"reply","id":1,"result":{}}` for request 1 created a real block.
4. `rex block call -b "$bid" state` sent `block.call` with `id`, `block_id`, `method`, `args` and `caller`. A `reply` with the matching ID and `result: {"text":"hello from notes"}` reached the CLI. Separate `block.event` messages reported lifecycle changes.
5. Opening the terminal UI produced `terminal.open` with a stream ID, size, environment and a per-stream token. The plugin connects to the Unix socket at `hello.data_endpoint`, writes byte `1` and the decoded 16-byte base64url token for that stream, then writes raw terminal output. Never log these tokens. Rex sends input with a one-byte kind and a four-byte big-endian payload length. Kind `1` carries bytes; kind `2` carries four big-endian 32-bit values: columns, rows, cell width and cell height. The control pipe carries event acknowledgments (`ack` with block ID and sequence), cancellation, `data.closed` and shutdown. `data.closed` counts terminal output bytes, not the header. `terminal_result: "done"` closes the block when the program exits.

## Native blocks

[`scripts/rex_blocks/plugin.py`](../scripts/rex_blocks/plugin.py) runs each program on its own pseudo-terminal. Each block has a private temporary directory and targets its own running app. Only the optional graphical Nvim view needs an extra Python package (`msgpack`). Tested on Linux with Python 3.14, Nvim 0.13, Yazi and ya 26.9.1, Lazygit 0.68 and Git. The code uses Python 3.11+ and Nvim 0.11+ APIs. Use the tested tool versions or newer for the app-specific controls. Run `python3 scripts/test-rex-blocks.py` to exercise the methods in a disposable server with a temporary home and test repository.

This is opt-in. Use only on a trusted Rex server: clients with block access can read unsaved text, paths, selections and diagnostics and can open files. This is a new block creator, not a way to add methods to existing shells. Plugin restart and server snapshot restoration of editor contents are **not** implemented. Save changes before restarting the plugin or server. Prefer a disposable session for evaluation.

To try it, point the test server's `init.lua` at a stable, trusted checkout on the Rex host. Replace the absolute path below, keep all `scripts/rex_blocks/` modules together, and use a Python 3.11+ interpreter:

```lua
rex.plugin {
  name = 'renux',
  command = { '/usr/bin/python3', '-B', '/absolute/path/to/renux/scripts/rex_blocks/plugin.py' },
}
```

`rex config check` checks the declaration; `rex config reload` applies it. Inspect `rex block types --json` to see which creators started. The picker checks for the requested flavor. Without the plugin, System, Nvim, Yazi and Lazygit still launch as ordinary terminals, while Markdown reports the missing plugin. Existing terminals are not converted. The programs inherit the Rex host's configuration and start in the source working directory when known. Splits ask the source block for its directory; System, Markdown and Lazygit use their launch directories. Updating scripts on disk does not update an already running plugin. Save your work and close plugin panes before replacing the running plugin.

The [agent guide](../scripts/rex_blocks/SKILL.md) covers discovery, reuse, targeting and method arguments. With an existing session on the test server:

```sh
bid=$(rex -S "$url" block new -s "$sid" dev.renux.nvim.editor '{"cwd":"/absolute/project"}')
rex -S "$url" block inspect "$bid" --json
rex -S "$url" block call -b "$bid" state
rex -S "$url" block call -b "$bid" open '{"path":"src/main.zig","line":42}'
rex -S "$url" block call -b "$bid" read '{"line":42,"count":10}'
rex -S "$url" block call -b "$bid" buffers
rex -S "$url" block call -b "$bid" selection
rex -S "$url" block call -b "$bid" diagnostics
rex -S "$url" block call -b "$bid" highlight '{"line":42,"count":3}'
```

`selection` is the active Visual selection. `open` accepts existing regular files up to 8 MiB under the editor's current directory. `read` returns unsaved lines, not a disk read. A timeout does not mean Neovim cancelled a command; check `state` before retrying.

For `dev.renux.yazi.browser`, use `selected` for the visible selection and `cd`, `reveal` or `select` for navigation. For `dev.renux.lazygit.repository`, `status`, `staged` and `diff` use Git in the launch repository. `open_diff` uses Lazygit's private socket to request a **commit** diff for a specific line. No method stages, discards or commits changes.

### Graphical Neovim

Run the plugin on the **Rex host** using a Python interpreter with `msgpack`. For example, from the checkout:

```sh
uv venv "$HOME/.local/share/renux/nvim-env"
uv pip install --python "$HOME/.local/share/renux/nvim-env/bin/python" msgpack
```

Use the absolute path to that environment's `bin/python` in place of `/usr/bin/python3` in the plugin declaration above. Save your edits and close affected blocks before replacing an already running plugin. Open a new **Nvim** split in Renux. No Neovide executable, forwarded editor socket or extra configuration in `init.lua` is needed. A shell running `nvim` is still a terminal, as is an Nvim block without `msgpack`.

Renux attaches a second UI to the running editor. Neovim supplies window grids, highlights, cursor modes, floats, command prompts, messages, tabs and completions. GTK draws them with the Renux font and respects the system animation preference. Click a tab or completion to select it. Use Ctrl with the wheel, `+`, `-` or `0` for pane-local zoom. The existing terminal path handles keyboard shortcuts, input methods and paste. `Ctrl+Shift+C` copies a Visual selection using `selection` (up to 200 lines and 32 KiB).

**Images:** Renux draws Kitty graphics from the same block's terminal stream. For `snacks.nvim` the host requests direct transfers (`SNACKS_GHOSTTY=1`, `SNACKS_SSH=1` unless already configured), so the client never needs to open the host's image paths. Image conversion and when to show a hover or inline preview remain the plugin's responsibility. On the first Unicode image placeholder, Renux switches the block to a single Neovim-composed grid so the terminal receives the image positions as well as the pixels.

**Input and display:** Trackpad scrolling uses Renux's scroll speed and Neovim's `mousescroll`; a flick coasts unless animations are disabled. Neovim receives pointer moves when `mousemoveevent` and mouse reporting are enabled. Drop up to 16 local files under the editor's working directory to open them (8 MiB each); dropping local files into a remote editor does not upload them. The block uses the terminal's font by default, supports `guifont` family lists with `:h` point sizes, and honors `linespace`. Independently positioned floating windows animate only in multigrid mode.

When Neovim's `ui2` is enabled or completion uses a custom `pumheight`, `pumborder` or `completeitemalign`, Renux lets Neovim lay out the whole screen. This preserves the editor's menu order, borders, match highlights and plugin prompts. GTK still renders the cells, scrolls and draws the Renux cursor. Other configurations use separate window grids and Renux menus. Reopen the block after changing these startup options.

With the editor focused, open the command palette:

- **Toggle Nvim graphical view** switches the entire block between graphical and terminal modes without closing the buffer. Neovim negotiates capabilities across attached clients, so a terminal-only client can lack prompts, messages and completion menus while a GUI is attached. Switch to terminal mode before using that client. Other Renux views follow the switch automatically. A lost GUI connection expires on the host after ten seconds.
- **Preview current Markdown buffer** opens a Markdown split and calls `follow`. This explicitly shares unsaved Markdown with readers of that block. See the restrictions below.

The `gui` block method carries sequenced redraw batches and bounded mouse, completion and tab events over the existing Rex control connection. It is for the renderer, not for reading files or running commands. The host permits four views per editor, with a 192 KiB reply budget and a 2 MiB backlog per view. A sequence mismatch starts a fresh attachment and drops stale input. Transport or rendering failures fall back to the terminal. Network latency affects redraw speed.

To exercise the host and GTK against disposable sessions (requires Nvim, Rex, Xvfb and D-Bus):

```sh
zig build
uv run --no-project --with msgpack python -B scripts/test-rex-nvim-ui.py
uv run --no-project --with msgpack --with python-xlib python scripts/test-nvim-gui.py zig-out/bin/renux
```

### Markdown

```sh
bid=$(rex block new -b "$REX_BLOCK" dev.renux.markdown.document '{"cwd":"/absolute/project"}')
rex block call -b "$bid" open '{"path":"docs/guide.md"}'
rex block call -b "$bid" outline
rex block call -b "$bid" goto '{"heading":"Installation"}'
rex block call -b "$bid" render '{"markdown":"# Draft\n\nThis is not written to disk."}'
```

Pass `path` or `markdown` at creation, not both. Otherwise the block looks for `README.md`, `README.markdown` or `README`. `open` watches a regular UTF-8 Markdown file under the launch directory (no symlinks; 128 KiB of text and at most 224 KiB after JSON escaping). Invalid saves leave the last valid version visible. `document` returns the source; passing the current `revision` omits unchanged text. `state` omits the source. `outline` returns up to 200 headings. `goto` navigates both views, but ordinary scrolling is local to each client.

Use `follow {"block_id":"block:…"}` to preview a native Nvim block's named Markdown buffers in the same project and Rex session. This shares **unsaved text** with clients that can read the preview. Switching to unrelated files pauses updates. `open` or `render` stops following. The preview does not write back to Nvim or the project.

The plugin advertises a standard terminal UI: use `j`/`k`, arrows, Space/`b`, `g`/`G` and `q`. The terminal view formats a subset of Markdown. The following graphical enhancements are specific to Renux. Press `o` or click the path field to open another host file.

#### How the reader fits into Rex

`src/ui/workspace.zig` builds a terminal pane as usual. `src/ui/document.zig` checks the block's flavor, `dev.renux.markdown.document`, and requests the Markdown source via `block.method`. The terminal stays available until the first valid document arrives. The reader checks the revision every 500 ms rather than parsing terminal output. `md_sections.zig` and `markdown.zig` turn the source into GTK widgets. Cursor movement, selection and jump labels use the displayed text and line layout on the client; none of those keystrokes require a round trip to the host.

The Renux-specific API is the replaceable part: document and navigation requests in `document.zig`, asset requests in `md_media.zig`, and shared threads in `md_review.zig`. If a different Rex document API becomes available, compare its file, revision and thread semantics before changing these calls. Keep private drafts local and preserve the terminal fallback for other clients.

#### Rendering

Renux uses GTK, md4c and Tree-sitter, without a web view. It uses trusted installed system and Neovim site grammars, not parser libraries supplied by the document. Code fences above 16 KiB or without a matching grammar stay selectable and copyable as plain text. The reader supports GitHub alerts and callout variants, striped tables, collapsible YAML metadata and `<details>` sections, heading links, relative Markdown links, footnote previews and backlinks. A small HTML subset (`summary`, `kbd`, `mark`, `sub`, `sup`, `br`, `p`, `img`) maps to native widgets or styles. The reader honors quoted paragraph alignment and numeric image widths, such as `<p align="center"><img src="icon.png" width="128"></p>`. It does not execute HTML.

Local PNG, JPEG, GIF, WebP and static SVG files are read on the **Rex host** relative to the current file or project root for inline content. Images must stay within the project (no symlinks, absolute paths, web URLs or external SVG resources). Click an image to enlarge. The `asset` method returns at most 96 KiB per call, 6 MiB total. Subsequent chunks use the initial generation token and the client pins the document revision to avoid mixing assets.

To enable equations and Mermaid diagrams, install Node.js 22.13+ and run the following **in the plugin directory on the host**, not in the document's repository:

```sh
cd /absolute/path/to/renux/scripts/rex_blocks
npm ci --ignore-scripts --no-audit --no-fund
```

Keep `render.mjs`, `package.json`, `package-lock.json`, `node_modules` and the Python modules together. The helper renders supported TeX (MathJax) and fenced `mermaid` (flowchart, state, sequence, class, ER) to static SVG. It uses a restricted, time-limited Node subprocess, not a browser. Missing dependencies or unsupported diagrams fall back to source. Not all Mermaid dialects or LaTeX packages are supported. Math and images may occupy their own row; headings, links and table cells can retain text instead. The native reader budgets 32 media widgets and 32 syntax-highlighted fences per document and can fall back to selectable source for very complex input.

#### Reviewing a document

Drag across paragraphs, or press `v` to select the character at the cursor. Use `V` for a whole displayed line. Extend in either direction with a motion: `ve` selects through the end of the word, `v2e` through two word ends, and `Vj` selects two lines. `y` or `Ctrl+C` copies the selection and returns the cursor to its beginning. Escape leaves Visual mode. The reading cursor uses the configured Renux cursor shader; it pauses while the note editor or pane picker has focus. `c` opens a note below the selection, or the sentence at the reading cursor if nothing is selected. **Enter** saves locally, **Shift+Enter** inserts a new line, and Escape cancels. Click a numbered marker to edit a draft directly. Clear the text and press Enter to delete it. Shared threads remain separate: Enter in a reply sends that reply to the thread, and never edits someone else's comment.

**Notes** opens the full list at the top of the document. `n` / `N` jump between notes when not searching. Press `Enter` on a highlighted passage to open its note, or type the note number followed by `Enter` (for example `2 Enter`) to open it from anywhere in the reader. Resolved discussions are hidden until **Show resolved**.

| Reading shortcut | Action |
|---|---|
| `Ctrl++` or `Ctrl+=`, `Ctrl+-`, `Ctrl+0` | Enlarge, shrink or reset this reader's text |
| `h` / `l`, `j` / `k` | Move the cursor by character or displayed line; scroll only when the cursor reaches an edge |
| `w` / `e` / `b` | Next word start, word end, previous word start; `W` / `E` / `B` treat punctuation as part of a word |
| `0` / `^` / `$` | First character, first nonblank or last character of a displayed line |
| `gg` / `G` | Beginning/end; use a count such as `30G` to move to a displayed line |
| `Ctrl+d` / `Ctrl+u` | Move the cursor half a screen down/up. With a count, move that many displayed lines. The page scrolls only to keep the cursor visible. |
| `Ctrl+f` / `Ctrl+b` | Scroll a full page down/up |
| `[` / `]`, `{` / `}` | Select the previous/next sentence or text block; a count such as `3]` repeats the motion |
| `zz`, `zt`, `zb` | Position the selected passage at the center, top or bottom |
| `f`, character, label | Type the accent-colored letter replacing your target. If several targets share that letter, type the next letter shown. Visual mode extends the selection. Escape cancels. |
| `/` or `Ctrl+Shift+F`, `?` | Search rendered text forward or backward; Enter accepts the match |
| `n` / `N`, Escape | Repeat or reverse a search, or close it |

- From the reader, **Copy for chat** (`Ctrl+Shift+Y`) copies numbered quotes and feedback for pasting into a chat. **Share** (`Ctrl+Shift+S`) publishes the saved drafts to this Rex block, not to an agent's terminal. Clients must explicitly read `comments`; this does not notify a specific agent. Replies and resolution changes are shared immediately.
- Before sharing, notes stay in Renux memory for that block, not in the Markdown file or on Rex. They survive hiding a pane but not closing the block or quitting Renux. Copy or share before leaving. File threads are kept separately under `$XDG_STATE_HOME/renux/markdown` (default `~/.local/state/renux/markdown`) on the host. Inline threads are scoped to the block and exact source, and disappear on block closure. A quote that no longer matches uniquely may show as detached.
- The API exposes `comments {version?}`, `comment {quote,text,context?}`, `publish {notes}`, `reply {id,text}` and `resolve {id,resolved?}`. Pass a `revision` from `document` to reject stale requests; `context` is the nearest heading. Reopen with `resolved:false`. Shared notes are accessible to clients with access to the preview; don't publish sensitive content.

Run `python3 -B scripts/test-rex-assets.py`, `python3 -B scripts/test-rex-threads.py`, `python3 -B scripts/test-rex-blocks.py` and `RENUX_MARKDOWN_TEST=1 xvfb-run -a zig build test` from the checkout. The asset suite requires the Node dependencies.

### System

`dev.renux.system.monitor` runs Overtop (also checked in `~/.cargo/bin`), then btop or top on Linux. `state` reports `backend`, `cwd` and `capabilities`. `hardware`, `processes {"limit":10}` and `inspect {"pid":1234}` return read-only metrics. Overtop supplies JSON; the Linux fallback reads `/proc`. The process list is ordered by resident memory and capped at 50; it excludes full command lines, executable paths and environment variables. `history {"since":"1h","limit":20}` requires Overtop and previously recorded samples. The plugin does not start a recording daemon or alter services.
