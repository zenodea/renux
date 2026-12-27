# Markdown

[Host plugin setup](README.md#native-blocks)

```sh
bid=$(rex block new -b "$REX_BLOCK" dev.renux.markdown.document '{"cwd":"/absolute/project"}')
rex block call -b "$bid" open '{"path":"docs/guide.md"}'
rex block call -b "$bid" outline
rex block call -b "$bid" goto '{"heading":"Installation"}'
rex block call -b "$bid" render '{"markdown":"# Draft\n\nThis is not written to disk."}'
```

Pass `path` or `markdown` at creation, not both. Otherwise the block looks for `README.md`, `README.markdown` or `README`. `open` watches a regular UTF-8 Markdown file under the launch directory (no symlinks; 128 KiB of text and at most 224 KiB after JSON escaping). Invalid saves leave the last valid version visible. `document` returns the source; passing the current `revision` omits unchanged text. `state` omits the source. `outline` returns up to 200 headings, including those in quotes and lists. `goto` navigates both views, but ordinary scrolling is local to each client.

Use `follow {"block_id":"block:…"}` to preview a native Nvim block's named Markdown buffers in the same project and Rex session. This shares **unsaved text** with clients that can read the preview. Switching to unrelated files pauses updates. Once you hide or close the reader, it checks Nvim only about every 30 seconds. `open` or `render` stops following. The preview does not write back to Nvim or the project.

The plugin advertises a standard terminal UI: use `j`/`k`, arrows, Space/`b`, `g`/`G` and `q`. The terminal view formats a subset of Markdown. In that view `q` or `Ctrl+C` ends the block; the graphical reader never passes keys or pastes on to it. The following graphical enhancements are specific to Renux. Press `o` or click the path field to open another host file.

## How the reader fits into Rex

`src/ui/workspace.zig` builds a terminal pane as usual. `src/blocks/blocks.zig` selects the renderer for `dev.renux.markdown.document`. `src/blocks/markdown/block.zig` requests the Markdown source via `block.method`. The terminal stays available until the first valid document arrives. While its window is on screen, the reader checks the revision every 500 ms rather than parsing terminal output. `sections.zig` and `renderer.zig` turn the source into GTK widgets. Cursor movement, selection and jump labels use the displayed text and line layout on the client; none of those keystrokes require a round trip to the host.

The Renux-specific API is the replaceable part: document and navigation requests in `block.zig`, asset requests in `media.zig`, and shared threads in `review.zig`. If a different Rex document API becomes available, compare its file, revision and thread semantics before changing these calls. Keep private drafts local and preserve the terminal fallback for other clients.

## Rendering

Renux uses GTK, md4c and Tree-sitter, without a web view. The reader supports GitHub alerts and callout variants, striped tables, collapsible YAML metadata and `<details>` sections, heading links, footnote previews and backlinks. Link definitions such as `[docs]: https://…` work across sections.

- **HTML:** common tags become native text styles, headings, lines and lists: `h1` to `h6`, `b`, `i`, `s`, `u`, `code`, `pre`, `kbd`, `mark`, `sub`, `sup`, `a`, `br`, `hr`, `p`, `div`, `ul`, `ol`, `li`, `summary`, `img` and similar. HTML tables show as plain lines. The reader honors quoted paragraph alignment and numeric image widths, such as `<p align="center"><img src="icon.png" width="128"></p>`. Common entities such as `&mdash;` show as their character. Unknown tags such as `<file>` stay in the text. The reader does not execute HTML.
- **Sections in lists:** a `<details>` inside a list item or a quote stays open in its place.
- **Links:** a relative Markdown link opens in the reader. Ctrl+click a web link to [open it in a Browser](browser.md#open-a-link) beside the pane. A link to any other project file opens a preview of that file. As on GitHub, a leading `/` means the project root, also for images. `<a id="name">` works as a link target.
- **External images** are never loaded. The reader shows their description as a link instead, so a row of badges stays on one line.
- **Code colors** come from Tree-sitter grammars that are already installed: in the system library folders, Homebrew, NixOS or your Nix profile, or in your Neovim `site` folder or nvim-treesitter. Renux checks who owns them and never uses a grammar that the document supplies. Restart Renux after you install one. Recognized languages get basic colors when a trusted grammar is unavailable. Unknown languages and oversized chunks (more than 16 KiB in 512 lines) stay selectable and copyable as plain text. Only recognized languages count towards the limit of 32 highlighted fences below.
- **Large tables:** a table with more than 32 columns, or too large for the rendering limits, shows as its Markdown source.

Local PNG, JPEG, GIF, WebP and static SVG files are read on the **Rex host** relative to the current file or project root for inline content. Images must stay within the project (no symlinks, absolute paths, web URLs or external SVG resources). Exports from Illustrator, Inkscape and Figma work: editor data, filters and unknown attributes are dropped. SVG files with scripts, `foreignObject`, embedded images or entities are refused. The `asset` method returns at most 96 KiB per call, 6 MiB total. Subsequent chunks use the initial generation token and the client pins the document revision to avoid mixing assets.

To enable equations and Mermaid diagrams, install Node.js 22.13+ and run the following **in the plugin directory on the host**, not in the document's repository:

```sh
cd /absolute/path/to/renux/scripts/rex_blocks
npm ci --ignore-scripts --no-audit --no-fund
```

Keep `markdown/render.mjs`, `package.json`, `package-lock.json`, `node_modules` and the Python modules together. The helper renders supported TeX (MathJax) and fenced `mermaid` (flowchart, state, sequence, class, ER) to static SVG. It uses a restricted, time-limited Node subprocess, not a browser. Missing dependencies or unsupported diagrams fall back to source, with the reason above it. Not all Mermaid dialects or LaTeX packages are supported. The reader recognizes `$…$`, `$$…$$` and math-like `\(…\)` and `\[…\]` pairs outside code. A display formula can span lines and blank lines, also in lists and quotes, without its `=`, `-` or `#` becoming Markdown. Inline math is formatted locally and stays selectable in the sentence: scripts, Greek, operators, accents, letter styles and small fractions. Only environments such as `matrix` move to their own line. Use display math for full MathJax rendering. Unsupported inline TeX stays readable as source. Comments quote inline math in a simpler form, such as `x_i²`. The native reader budgets 32 media widgets and 32 syntax-highlighted fences per document. Long lists use compact rows; if a document exceeds the rendering limits, the reader shows a warning and selectable source.

## Reviewing a document

Drag across paragraphs, or press `v` to select the character at the cursor. Use `V` for a whole displayed line. Extend in either direction with a motion: `ve` selects through the end of the word, `v2e` through two word ends, and `Vj` selects two lines. `y` or `Ctrl+C` copies the selection and returns the cursor to its beginning. Escape leaves Visual mode. The reading cursor uses the configured Renux cursor shader; it pauses while the note editor or pane picker has focus. `c` opens a note below the selection, or the sentence at the reading cursor if nothing is selected. **Enter** saves locally, **Shift+Enter** inserts a new line, and Escape cancels. Click a numbered marker to edit a draft directly. Clear the text and press Enter to delete it. Shared threads remain separate: Enter in a reply sends that reply to the thread, and never edits someone else's comment.

If saving fails, keep the editor open and press Enter to retry, or copy your text before leaving. If another window saved a different version of these drafts, Renux stops rather than overwriting or sharing stale text. Copy your edits before pressing Escape to reload the saved version. Outside the editor, open **Notes** to reload. Changes from different windows are not merged automatically.

**Notes** opens the full list at the top of the document. `n` / `N` jump between notes when not searching. Press `Enter` on a highlighted passage to open its note, or type the note number followed by `Enter` (for example `2 Enter`) to open it from anywhere in the reader. Resolved discussions are hidden until **Show resolved**.

| Reading shortcut | Action |
|---|---|
| `Ctrl++` or `Ctrl+=`, `Ctrl+-`, `Ctrl+0` | Enlarge, shrink or reset this reader's text. Ctrl with the wheel also works. Each block keeps its size until Renux quits. |
| `h` / `l`, `j` / `k` | Move the cursor by character or displayed line; scroll only when the cursor reaches an edge |
| `w` / `e` / `b` | Next word start, word end, previous word start; `W` / `E` / `B` treat punctuation as part of a word |
| `0` / `^` / `$` | First character, first nonblank or last character of a displayed line |
| `gg` / `G` | Beginning/end; use a count such as `30G` to move to a displayed line |
| `Ctrl+d` / `Ctrl+u` | Move the cursor half a screen down/up. With a count, move that many displayed lines. The page scrolls only to keep the cursor visible. |
| `Ctrl+f` / `Ctrl+b` | Scroll a full page down/up |
| `[` / `]`, `{` / `}` | Select the previous/next sentence or text block; a count such as `3]` repeats the motion |
| `zz`, `zt`, `zb` | Position the selected passage at the center, top or bottom |
| `f`, character, label | Type the accent-colored letter replacing your target. If several targets share that letter, type the next letter shown. Backspace takes back the last letter. Visual mode extends the selection. Escape cancels. |
| `/` or `Ctrl+Shift+F`, `?` | Search rendered text forward or backward from the cursor. A match in a closed section opens it. Enter accepts the match |
| `n` / `N`, Escape | Go to the next or previous match from the cursor, or close the search |

Trackpad scrolling follows the scroll speed in Settings and carries on after a flick, as in terminal panes.

- From the reader, **Copy for chat** (`Ctrl+Shift+Y`) copies numbered quotes and feedback for pasting into a chat. **Share** (`Ctrl+Shift+S`) publishes the saved drafts to this Rex block, not to an agent's terminal. Clients must explicitly read `comments`; this does not notify a specific agent. Replies and resolution changes are shared immediately.
- Before sharing, notes stay on the computer running Renux, not in the Markdown file or on Rex. Renux saves them, and the note you are typing, in `$XDG_STATE_HOME/renux/markdown-drafts` (default `~/.local/state/renux/markdown-drafts`), readable only by you, so they are back after a restart or a crash. If the block has closed, the next reader you open on the same file takes them over. Drafts on inline content stay when it is rendered again, and go when the block closes. The files are removed once you share or delete the notes.
- File threads are kept under `$XDG_STATE_HOME/renux/markdown` (default `~/.local/state/renux/markdown`) on the host. Everyone who opens the file sees the same threads, whatever project directory they started from. Renaming the file leaves its threads behind. Inline threads are scoped to the block and exact source, and disappear on block closure.
- A note on a repeated phrase stays on the one you selected while the number of matches under that heading is the same. Otherwise a quote must match exactly once, or the note shows as **Detached**. It keeps its quote, and you can still open or share it.
- The API exposes `comments {version?}`, `comment {quote,text,context?,occurrence?}`, `publish {notes}`, `reply {id,text}` and `resolve {id,resolved?}`. Pass a `revision` from `document` to reject a stale `comment` or `publish`; replies and resolving go by `id` and ignore it. `context` is the nearest heading, and `occurrence` (from 1) picks a match when the quote appears there more than once. `created` is in Unix seconds. `detached` is a hint: the host only estimates the displayed text, while Renux checks the real one. The same reply within 10 seconds counts as a retry and is not added again. Reopen with `resolved:false`. Shared notes are accessible to clients with access to the preview; don't publish sensitive content.

Run `python3 -B tests/blocks/markdown/assets.py`, `python3 -B tests/blocks/markdown/threads.py`, `python3 -B tests/blocks/integration.py` and `RENUX_MARKDOWN_TEST=1 xvfb-run -a zig build test` from the checkout. The Python suites need Python 3.11+. The asset suite skips the figures without the Node dependencies.
