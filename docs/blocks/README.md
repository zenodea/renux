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

[`scripts/rex_blocks/plugin.py`](../../scripts/rex_blocks/plugin.py) runs each program on its own pseudo-terminal. Each block has a private temporary directory and targets its own running app. Only the optional graphical Nvim view needs an extra Python package (`msgpack`). Tested on Linux with Python 3.14, Nvim 0.13, Yazi and ya 26.9.1, Lazygit 0.68 and Git. The code uses Python 3.11+ and Nvim 0.11+ APIs. Use the tested tool versions or newer for the app-specific controls. Run `python3 tests/blocks/integration.py` to exercise the methods in a disposable server with a temporary home and test repository.

This is opt-in. Use only on a trusted Rex server: clients with block access can read unsaved text, paths, selections and diagnostics and can open files. In a [rip block](rip.md), this includes drafts, comments, project messages, recent conversations, attachments and tool output. This is a new block creator, not a way to add methods to existing shells. Plugin restart and server snapshot restoration of editor contents are **not** implemented. Save changes before restarting the plugin or server. Prefer a disposable session for evaluation.

### Enable from Renux on Linux

On first launch choose **Enable** when Renux offers native blocks, or choose **Not Now**. With Chromium installed, you can return to setup through **New Block… → Browser**. Release packages include all blocks. [Source builds](../../README.md#build-from-source-on-linux) install only the selected blocks and skip setup when none are selected. No Rex configuration changes until you confirm. A running, compatible plugin needs no setup.

Renux checks the selected local Rex socket, process, account, configuration and existing plugins. It validates the change with Rex, keeps an existing `init.lua` beside it as `init.lua.renux-*.bak`, reloads the server configuration for all clients and checks that the plugin advertises the selected Browser and Markdown blocks, or at least one selected block if neither was built. It doesn't restart the server. A failed verification restores the file if it hasn't changed. Check `rex server status` and `rex block types --json` before retrying: the server may still be starting the plugin. Renux won't reload again over it.

Use manual setup for a linked or managed config, another plugin, a remote host, or when the local server can't be verified. Never add a second registration to upgrade an existing one.

### Manual setup

Point the server's `init.lua` at `plugin.py` on the Rex host. Installing Renux with any block puts it in `share/renux/rex_blocks/` under the install prefix, such as `~/.local/share/renux/rex_blocks/plugin.py`. On a host without Renux, use `scripts/rex_blocks/plugin.py` in a stable, trusted checkout. Replace the absolute path below, keep the plugin's files together, and use a Python 3.11+ interpreter:

```lua
rex.plugin {
  name = 'renux',
  command = { '/usr/bin/python3', '-B', '/home/you/.local/share/renux/rex_blocks/plugin.py' },
}
```

On most Linux systems the interpreter is `/usr/bin/python3`. On macOS don't use `/usr/bin/python3`: it is Python 3.9, and the plugin stops with "Python 3.11 or newer required". Use Homebrew's `/opt/homebrew/bin/python3`, for example.

The plugin offers a block only if it finds the block's programs on its `PATH`. For each block it leaves out, it writes the reason and that `PATH` to its standard error. A Rex server started by launchd usually has a short `PATH` without Homebrew. Set it in the declaration:

```lua
  command = { '/usr/bin/env', 'PATH=/opt/homebrew/bin:/usr/bin:/bin', 'python3', '-B', '/home/you/.local/share/renux/rex_blocks/plugin.py' },
```

`rex config check` checks the declaration; `rex config reload` applies it. Inspect `rex block types --json` to see which creators started. Renux asks each host which flavors it can create when it connects, after a config reload or a failed launch, and before opening a block that the host lacked last time. Without the plugin, System, Nvim, rip, Yazi and Lazygit still launch as ordinary terminals. The local Linux picker offers setup through Browser and rip when included in the build. Open Markdown from a Neovim preview or a [Rex command](markdown.md), not the picker. Remote hosts never offer Browser creation. Existing terminals are not converted. The programs inherit the Rex host's configuration and start in the source working directory when known. Splits ask the source block for its directory; System, Markdown, rip and Lazygit use their launch directories. Updating scripts on disk does not update an already running plugin. Save your work and close plugin panes before replacing the running plugin.

The [agent guide](../../scripts/rex_blocks/SKILL.md) covers discovery, reuse, targeting and method arguments. With an existing session on the test server:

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

An error from the plugin has a `code` and a `message`. Rex passes on the few codes it knows and reports every other one as `internal`, with the message unchanged. So a caller can match on the first three codes below, and has only the message for the rest:

| Plugin code | What a caller gets from Rex | Meaning |
|---|---|---|
| `invalid_input` | `bad_request` | The arguments are wrong, or don't fit the current state of the block |
| `not_found` | `not_found` | The plugin has no block with this ID |
| `conflict` | `conflict` | The Markdown document changed while one of its images or figures was loading |
| `file_unreadable` | `internal` | The Markdown file is missing or can't be read |
| `unavailable` | `internal` | A program, page or permission is missing, the program exited, or the block closed during the call |
| `timeout` | `internal` | System, Lazygit or Yazi did not answer in time |
| `internal` | `internal` | Anything else |

A call that Rex cancels gets no reply. A call that is still running when its block closes gets `unavailable`. Calls to one block run in order, except graphical Nvim and rip updates, rip figures, Markdown images and figures, and Browser actions, which don't wait for other calls.

For `dev.renux.yazi.browser`, use `selected` for the visible selection and `cd`, `reveal` or `select` for navigation. For `dev.renux.lazygit.repository`, `status`, `staged` and `diff` use Git in the launch repository. `open_diff` uses Lazygit's private socket to request a **commit** diff for a specific line. No method stages, discards or commits changes.

- [Browser: embedded Chromium tabs](browser.md)
- [Graphical Neovim](nvim.md)
- [rip: coding agent with a shared terminal](rip.md)
- [Markdown](markdown.md)

### System

`dev.renux.system.monitor` runs Overtop (also checked in `~/.cargo/bin`), then btop or top on Linux. `state` reports `backend`, `cwd` and `capabilities`. `hardware`, `processes {"limit":10}` and `inspect {"pid":1234}` return read-only metrics. Overtop supplies JSON; the Linux fallback reads `/proc`. The process list is ordered by resident memory and capped at 50; it excludes full command lines, executable paths and environment variables. `history {"since":"1h","limit":20}` requires Overtop and previously recorded samples. The plugin does not start a recording daemon or alter services.
