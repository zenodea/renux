# Markdown

[Host plugin setup](README.md#native-blocks)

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

## How the reader fits into Rex

`src/ui/workspace.zig` builds a terminal pane as usual. `src/blocks/blocks.zig` selects the renderer for `dev.renux.markdown.document`. `src/blocks/markdown/block.zig` requests the Markdown source via `block.method`. The terminal stays available until the first valid document arrives. The reader checks the revision every 500 ms rather than parsing terminal output. `sections.zig` and `renderer.zig` turn the source into GTK widgets. Cursor movement, selection and jump labels use the displayed text and line layout on the client; none of those keystrokes require a round trip to the host.

The Renux-specific API is the replaceable part: document and navigation requests in `block.zig`, asset requests in `media.zig`, and shared threads in `review.zig`. If a different Rex document API becomes available, compare its file, revision and thread semantics before changing these calls. Keep private drafts local and preserve the terminal fallback for other clients.

## Rendering

Renux uses GTK, md4c and Tree-sitter, without a web view. It uses trusted installed system and Neovim site grammars, not parser libraries supplied by the document. Code fences above 16 KiB or without a matching grammar stay selectable and copyable as plain text. The reader supports GitHub alerts and callout variants, striped tables, collapsible YAML metadata and `<details>` sections, heading links, relative Markdown links, footnote previews and backlinks. A small HTML subset (`summary`, `kbd`, `mark`, `sub`, `sup`, `br`, `p`, `img`) maps to native widgets or styles. The reader honors quoted paragraph alignment and numeric image widths, such as `<p align="center"><img src="icon.png" width="128"></p>`. It does not execute HTML.

Local PNG, JPEG, GIF, WebP and static SVG files are read on the **Rex host** relative to the current file or project root for inline content. Images must stay within the project (no symlinks, absolute paths, web URLs or external SVG resources). Click an image to enlarge. The `asset` method returns at most 96 KiB per call, 6 MiB total. Subsequent chunks use the initial generation token and the client pins the document revision to avoid mixing assets.

To enable equations and Mermaid diagrams, install Node.js 22.13+ and run the following **in the plugin directory on the host**, not in the document's repository:

```sh
cd /absolute/path/to/renux/scripts/rex_blocks
npm ci --ignore-scripts --no-audit --no-fund
```

Keep `markdown/render.mjs`, `package.json`, `package-lock.json`, `node_modules` and the Python modules together. The helper renders supported TeX (MathJax) and fenced `mermaid` (flowchart, state, sequence, class, ER) to static SVG. It uses a restricted, time-limited Node subprocess, not a browser. Missing dependencies or unsupported diagrams fall back to source. Not all Mermaid dialects or LaTeX packages are supported. Inline math stays in the sentence as selectable text, with common symbols and numeric scripts formatted locally. Unsupported inline TeX stays readable as source. Use display math for full MathJax rendering. The native reader budgets 32 media widgets and 32 syntax-highlighted fences per document. Long lists use compact rows; if a document exceeds the rendering limits, the reader shows a warning and selectable source.

## Reviewing a document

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

Run `python3 -B tests/blocks/markdown/assets.py`, `python3 -B tests/blocks/markdown/threads.py`, `python3 -B tests/blocks/integration.py` and `RENUX_MARKDOWN_TEST=1 xvfb-run -a zig build test` from the checkout. The asset suite requires the Node dependencies.
