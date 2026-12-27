# Rexue

A Rex Lua extension for opening Git projects, managing worktrees in tabs, inspecting read-only diffs, monitoring AI coding agents, and writing Markdown notes. All actions live in the **Rexue** category of the Command Palette.

| Command | Action ID | Description |
| --- | --- | --- |
| **Projects** | `rexue_projects` | Open a Git project in a new Rex session |
| **Worktrees** | `rexue_worktrees` | Switch, create, or delete Git worktrees as tabs |
| **Diff** | `rexue_diff` | Inspect repository diffs in a read-only split pane |
| **Agents** | `rexue_agents` | Monitor AI coding agents in the current tab |
| **Agents (Session)** | `rexue_agents_session` | Monitor AI coding agents across the current session |
| **Agents (All)** | `rexue_agents_all` | Monitor AI coding agents across all sessions |
| **Layout (Dev)** | `rexue_layout_dev` | Arrange Agents (Session) and Diff around the current tab’s panes |
| **Notes** | `rexue_notes` | Capture, edit, and preview Markdown notes in a floating pane |

**Requirements:** Git on the local Rex server's `PATH` and a Rex client with [Custom UI](https://www.superlogical.com/rex/docs/customize/custom-ui) (tested on macOS with Rex Server `1.1.0-preview.2+`, Rex for Mac `1.0.2-snapshot.2516`, and Git `2.98.0`). **Diff**, **Agents**, and **Notes** use Rex's experimental Lua block plugin API (`rex.plugin` / `rex.block_type` / `rex.tui`; tested on Rex Server `1.1.0-preview.4`, API revision 69).

## Install

Copy the modules and initial settings beside Rex's `init.lua` (or the parent directory of `REX_CONFIG` if set). Existing `rexue.toml` files are preserved.

```sh
dir="${XDG_CONFIG_HOME:-$HOME/.config}/rex"
mkdir -p "$dir"
cp rexue.lua rexue_diff*.lua rexue_agents*.lua rexue_notes*.lua "$dir/"
cp -n examples/rexue.toml "$dir/"
```

Add the registration block to `init.lua` once (or copy [examples/init.lua](examples/init.lua) if it does not exist):

```lua
do
  local dir = rex.fs.script_dir()
  -- Enabling both Diff and Agents also registers rexue_layout_dev.
  dofile(dir .. "/rexue.lua")(dir .. "/rexue.toml", { diff = true, agents = true, notes = true })
end

-- Optional shortcut for Agents (All)
-- rex.bind("alt+a", "rexue_agents_all")
```

Run `rex config check && rex config reload`, then open the Command Palette (check `client.palette.toggle` in `rex keymap`).

Enable `diff = true`, `agents = true`, and `notes = true` independently and copy the matching `rexue_diff*.lua`, `rexue_agents*.lua`, or `rexue_notes*.lua` files. Omit the options table for **Projects** and **Worktrees** only. See [Notes](#notes) for the optional `rex notes` shell shortcut.

To uninstall, remove the registration block from `init.lua` and reload. Existing checkouts, branches, and notes stay intact.

## Projects

Edit `rexue.toml` beside `rexue.lua`:

```toml
projects = ["~/.config", "~/projects"]
```

- Read at invocation time; accepts double-quoted absolute or `~/` paths, multi-line arrays with trailing commas, and `#` comments on their own lines.
- Scans immediate child directories that are Git checkout roots (titled `<root>/<repo>`, full path in the subtitle). Skips non-Git directories, bare repos, nested repos, and unreadable roots (logged as warnings); deduplicates symlink aliases; capped at 2,000 entries.
- Choosing a project opens a new session named after it (reopening creates another session). `Esc` cancels.

## Worktrees

Run **Worktrees** from a local terminal inside a repository, linked worktree, or subdirectory. Entries come from Git's worktree registry, including checkouts outside Rexue's storage.

- **Choose a checkout**: Focuses an existing tab in this session whose live directory is inside that checkout, or opens a new tab (safe across tab renames).
- **New Worktree**: Creates a new branch from the current checkout's `HEAD` and opens its tab. Enter a single valid branch/directory name without slashes or collisions (select **Create** if a name such as `back` also matches the Back row).
- **Delete Worktree**: Lists eligible checkouts, confirms with the full path, runs non-force `git worktree remove` (keeping the branch), closes the matching tab, and shows a completion prompt.
- **Navigation**: **← Back** steps up one level; `Esc` clears any filter first, then steps up or closes.

### Storage and safety

- Managed checkouts live under `~/.rex/worktrees/<project_name>/<worktree_name>`. If two configured roots contain the same project name, their folder names are prefixed with their parent directory (e.g., `projects-app`); ambiguous parent names block creation. Changing roots never moves existing checkouts.
- Deletion excludes the main checkout, external paths, and locked or missing entries. It is also blocked if multiple tabs use the checkout, the tab is in another session, split, the last tab in its session, or not running a recognized shell. Git protects modified and untracked files; back up ignored files you need.
- If a Git hook, tab creation, `session.select`, or tab close fails or times out, inspect `git worktree list`, the reported tab, and the client's Remote Control setting before retrying.

## Notes

Open **Rexue → Notes** from the Command Palette or run `rex do rexue_notes` in a Rex terminal. The **Notes list** (Page 1) opens in a centered floating pane covering 70% of the tab’s width and height. Opening Notes leaves the layout underneath unchanged. No title or Git checkout is required. Press `Enter` (or click a note) to open its full-pane **Markdown preview** (Page 2). When no notes exist yet, the list shows a centered empty state with a clickable **+ New note** button. Invoking Notes again in that tab brings the existing pane to the front and refreshes its list, keeping any size or position you chose. If Notes is still in a split from an earlier version, the command moves it into a floating pane and keeps any edit in progress. Each tab can have its own pane. All projects and sessions under the same server account share the same notes.

![Rexue Notes, showing the note list and a Markdown preview](docs/notes-preview.png)

See the [editor](docs/notes-edit.png), [narrow preview](docs/notes-narrow.png), and [light theme](docs/notes-light.png). These frames show an earlier split-pane preview. Updated two-page captures can be regenerated from `rex capture --format=html`.

### The `rex notes` shortcut

Rex `1.1.0-preview.4` exposes Lua actions through `rex do`. To type `rex notes` directly, load the matching shell integration from this checkout. Both routes invoke `rexue_notes`.

- **Nushell** — `source examples/rex-notes.nu`. For new shells, copy the file to a directory in `$nu.user-autoload-dirs`.
- **Bash or Zsh** — `source examples/rex-notes.sh`. For new shells, source the script by absolute path in `~/.bashrc` or `~/.zshrc`. It leaves any existing `rex` alias or function in place. Use `command rex` to bypass the function.

### Capture and review

Notes uses a unified two-page flow at every pane width:

- **Page 1 (List)** shows the title, an excerpt, and the last update time. At 88 columns or wider, the title and excerpt share one row, with extra width going to the excerpt. A title without an excerpt can use both columns. **Edit** and **Del** stay aligned as you move between notes. Narrower panes stack the excerpt below the title or omit it when the list is under six rows tall. Use **/** to search or **+** to create a note. The selected row includes **Edit** and **Del** buttons at 30 columns or wider when the excerpt row or column is available. The footer keeps **Open**, **Edit**, and **Del** accessible even at 24 columns.
- **Page 2 (Preview)**: Shows the full-pane rendered Markdown with always-visible header controls (**← Back / Notes**, **Edit**, **Del**), clickable task checkboxes (`☐`/`☑`), and a clickable footer bar with **Back**, **Edit**, and **Del**.
- **Editor**: Leaving the editor with `Esc` (or clicking **Preview** / **Done** / **←**) saves and enters Page 2 preview of that note; an untouched blank new note returns to Page 1 list without creating a file.

| Action | Keys / Click |
| --- | --- |
| Start a fresh note | `n` (or `Ctrl+N`), click **+** or empty-state **+ New note** |
| Open preview (Page 2) | `Enter` / `→` / `l`, or click a note row |
| Return to list (Page 1) | `Esc` / `Backspace` / `←` / `h`, or click **← Notes / Back** |
| Edit note | `e` from list or preview (`Enter` in preview), click **Edit**, or double-click preview |
| Delete / undo recent delete | `d` or click **Del**, then `y` / click **y Delete** (`Esc` / click **Esc Cancel** cancels); `u` or click banner/footer **Undo** |
| Search notes live | `/` or click **/** (`Esc` clears, `↵` opens preview) |
| Toggle task checkbox | `x` in preview, or click `☐` / `☑` |
| Undo / redo edits | `Ctrl+Z` / `Ctrl+Y` (`Ctrl+Shift+Z`) |
| Word / line editing | `Alt+←` / `Alt+→`, `Ctrl+W` / `Alt+BS`, `Ctrl+U`, `Ctrl+K` |
| Indent / outdent in list or code | `Tab` / `Shift+Tab` |
| Cycle theme (`auto` / `dark` / `light`) | `c` while browsing |
| Refresh the collection | `r` while browsing |
| Save now or retry after a failure | `Ctrl+S` |
| Keep a conflicting edit as a separate note | `Ctrl+G` after a failed update |
| Keyboard shortcuts overlay | `?` while browsing |

The preview renders headings (with a subtle rule under H1), horizontal rules, bullet/ordered lists with hanging indents, interactive task lists (`☐`/`☑`), quotes with continuous borders, emphasis, strikethrough, links, padded inline code, and syntax-highlighted fenced code cards. The editor applies lightweight Markdown highlighting and subtle active-line shading while preserving exact raw Markdown source and byte offsets. Preview and editing use the available pane width with small side margins that grow gradually on wide screens. Scrollbars appear in the right margin without changing how lines wrap. The header shows save status when space allows. The footer shows clickable keycaps, word count, and scroll progress on wider panes.

### Saving and recovery

Notes batches edits for 350 ms and flushes on leaving the editor or closing the pane. Each note is a private UTF-8 Markdown file in `~/.rex/notes/` on the server. The filename is independent of the title. Writes use `/usr/bin/mktemp` and a same-directory rename. Removing the shell integration or disabling the plugin leaves the files in place.

- If another pane changed a note, press `Ctrl+G` to keep your version as a separate note. Closing the pane externally during a conflict also attempts to save a copy. If the disk cannot be written, keep the pane open, fix the error, and retry with `Ctrl+S`.
- A server crash can lose changes since the last save. If it interrupts a write, the previously saved file remains intact. Check for a hidden draft in the notes directory. A leftover `.<note-id>.lock` directory will block further updates to that note. Confirm no writer is active before removing that empty directory.
- For scripted multiline input, `rex send --submit` delivers a paste followed by Enter. On Rex `1.1.0-preview.4`, a long burst of simulated keys from plain `rex send` can overflow the plugin's input queue.

## Diff

Run **Diff** from a local terminal in a Git repository, worktree, or subdirectory. Opens a strictly read-only right split (`com.rexue.diff.view`). Re-invoking for the same checkout in the same session focuses and refreshes the existing pane.

- **Modes**: **Grouped** (`Conflicts`, `Staged Changes`, `Changes`, `Untracked Files`) or **Combined** (`HEAD` vs working tree, including untracked files).
- **File list** shows status badges (`M`, `A`, `D`, `R`, `C`, `U`, `??`), `+N`/`-M` or `bin`, and renames as `→ new_name`. Switch between tree and flat views or use `/` to filter.
- **Responsive panes**: Below 80 columns, the file list stacks above a full-width preview (compressing to 1 row on short viewports). At 80–103 columns, the file list auto-collapses so the unified preview keeps the full width (`b` or `/` opens the file list). At 104 columns or more, the file list appears on the left (`24–30` cols). Move the highlight with `↑` / `↓` or drag across file rows to preview changes. The wheel scrolls the region under the pointer. Unified view shows one line number per row on narrow panes, using the original number for deletions. Below six rows, only the preview fits.
- **Views and aids**: Cycles `auto` → `sbs` (side-by-side, used in `auto` at `≥ 106` diff columns, i.e., `≥ 137` cols with sidebar) → `unified`. Side-by-side uses standard left-aligned gutters, a 1-column center divider, and aligned dot-hatch spacers on asymmetric hunks. Both layouts share unified red `-` / green `+` semantics, word-level highlights, `◂`/`▸` horizontal overflow indicators with a `col+N` offset badge, collapsible unchanged-line folds, logical line anchoring across layout switches, and an overview rail (`≥ 60` diff columns).
- **Colors and syntax**: Adapts to Rex's light/dark theme automatically (`c` toggles per pane), with line-based syntax highlighting for Rust, Lua, Python, JS/TS, Go, C-family, and JSON, plus amber conflict markers.
- **Limits**: Caps at 2,000 files (with a truncation notice) and 10,000 lines per file; very long lines skip word-diff/syntax; tabs expand to 4-column stops with CJK width handling.

| Key | Action |
| --- | --- |
| `Tab` | Switch focus between file list and diff |
| `j` / `k`, `↑` / `↓` | Move selection or scroll diff |
| `]` / `[` | Next / previous change (or hunk in unified) |
| `n` / `p` (`}` / `{`) | Next / previous file |
| `Enter` / `Space` | Open file or toggle group / directory / fold |
| `/` | Live-filter the file list (`Enter` opens, `Esc` clears) |
| `z` / `f` | Expand / collapse all unchanged folds |
| `m` / `t` / `b` | Toggle scope / tree vs flat / file list |
| `v` / `c` | Cycle layout (`auto`/`sbs`/`unified`) / switch dark & light colors |
| `h` / `l` (`H` / `L`), `0` | Horizontal scroll 4 (16) columns; reset scroll |
| `Mouse` | Scroll with the wheel or click a file, line, fold, or overview rail. In narrow panes, hold the left button and move across files to preview them. Rex API 69 only sends pointer motion while a button is down. |
| `r` / `?` / `q` | Refresh / toggle help / close pane |

## Agents

**Agents** (current tab) and **Agents (Session)** (current session) open the live dashboard (`rexue.agents.view`) in a new right split each time, falling back to a new tab if splitting is unavailable.

**Agents (All)** opens a new floating pane over the current tab and lists agents across all sessions. You can also run `rex do rexue_agents_all` in a Rex terminal. Press `Enter` to jump to the selected agent. A successful jump closes the floating dashboard, even when the agent is in another tab or session. If the jump fails, the dashboard stays open.

- **Board**: Responsive card grid with animated bees, Activity feed, and Message panel; switches to a compact text list in narrow panes. The header displays the scope; session- and all-session panes label each card with its `tab` or `session · tab`.
- **Urgency and lifecycle**: Sorted `blocked > error > working > done > idle > unknown` (ties by latest update, then block ID). Unread `done` and exited `error` entries stay visible until jumped to (`Enter`) or dismissed (`x`); normal exits clear automatically.
- **Detection**: Recognizes `pi`, `agy` (`antigravity` / `antigravity-cli`), `codex`, `claude` (`claude-code`), `opencode`, and `grok` (`grok-<ver>-*`, `grok-build-cli`) via Rex's live process tree (including child subprocesses). Uses OSC 7501 (`program_status`) as the primary signal—accepted only for matched agents—with conservative terminal-text fallback.

| Key | Action |
| --- | --- |
| `←` / `→`, `h` / `l`, `j` / `k` | Select previous / next agent |
| `↑` / `↓` | Move between card rows |
| `Enter` | Recheck live state, clear unread, and focus target pane (switches sessions in **Agents (All)**) |
| `d` | Toggle details (PID, block ID, cwd, status; plus `session_id` in **Agents (All)**) |
| `x` | Dismiss unread `done` or exited `error` entry |
| `r` / `q` | Refresh / close pane |

### Optional PNG icons

On macOS or Linux with a local Unix socket, place `rexue_agents_kitty.lua` and a local `rexue_bees.json` beside `rexue.lua`, then close and reopen **Agents** (remove `rexue_bees.json` to revert). The JSON maps `queen`, `pi`, `agy`, `codex`, `claude`, `opencode`, and `grok` to arrays of five square, transparent, base64-encoded PNGs ordered `wings up`, `wings down`, `idle`, `done`, `error`. Each PNG must be `≤ 4,096` base64 characters (one Kitty graphics transfer). Artwork is not bundled; missing assets or unsupported terminals fall back to text. Verify PNG rendering in a native client.

## Layout (Dev)

With both `agents = true` and `diff = true`, **Layout (Dev)** is enabled automatically. Run **Rexue → Layout (Dev)** from the Command Palette or `rex do rexue_layout_dev` from a local terminal in a Git checkout.

The current tab shows **Agents (Session)** on the left (20%), your existing panes in the center (60%), and **Diff** for the current checkout on the right (20%). Your original working pane keeps focus. The layout opens **Diff** in this tab even if another tab already shows the same checkout’s diff.

Run **Layout (Dev)** again to restore the proportions without duplicating the side panes. If you switch checkouts in the center, the next run replaces the layout’s Diff pane with one for the new checkout. Rexue leaves the client’s **Autobalance Splits** setting unchanged.

## Verification

- **Automated suite:** Run `python3 tests/acceptance.py` on macOS with Rex, Git, and Python 3.10+. It launches an isolated private Rex server exercising real Git repositories, sessions, tabs, splits, **Notes**, **Diff**, and **Agents** (all six CLIs, child subprocesses, spoofed OSC 7501 rejection, sorting, lifecycle, layouts, and teardown).
- Run `python3 tests/notes_store.py` for storage and failure recovery, `python3 tests/notes_cli.py` for shell dispatch, and `python3 tests/notes_markdown.py` for Markdown rendering and source offsets. The Notes integration tests use `examples/init.lua` directly and exercise the action with CLI and palette origins.
- **Native client checklist:** Use a disposable repository containing staged, modified, deleted, renamed, untracked, binary, CJK-named, and multi-hunk files:
  1. **Projects & Worktrees:** Open a project, run **Worktrees → New Worktree**, verify **← Back** creates nothing, then create a checkout and confirm the tab's cwd and `git worktree list --porcelain`. Reopen it to verify tab reuse. Delete it and verify the original tab and branch remain.
  2. **Diff:** Open the right split and verify grouped sections, `→ new_name` renames, layout across `m`, `t`, `/`, `b`, `v`, and `z`, auto-unified (`< 106` diff cols), and reuse and refresh on re-invocation. Resize across `104 → 103 → 79 → 40 → 180` columns and verify the file list moves from left split (`≥ 104`) to auto-collapsed (`80–103`, reopened with `b`/`/`) to stacked above the preview (`< 80`), with the active line anchored across transitions. Drag across file rows, scroll each region, click a changed line, and check long-line `◂`/`▸` overflow markers plus `col+N`. In wide side-by-side mode, check left-aligned gutters, dot-hatch spacers on asymmetric hunks, unified red/green word highlights, amber conflict markers, overview rail, `[`/`]`, `c` light/dark toggle, and CJK/tab alignment.
  3. **Agents:** Open **Agents** (confirm tab scoping and that repeated opens create new panes), **Agents (Session)** (tab labels), and **Agents (All)** (floating pane in the invoking window, session labels, and automatic closure after same-tab and cross-session `Enter` jumps). Test responsive columns across widths (e.g., 55, 56, 84, and 112 cols), light/dark themes, row/item navigation, `d` details, jumping after renaming a target tab, `x` dismiss, and `q` close.
  4. Open **Notes** from the palette and confirm the **Notes list** (Page 1) takes focus in a floating pane without resizing the panes beneath it. Create a short note with mixed Chinese and English, a list, and a fenced code block, then press `Esc` to verify it lands on the **Preview** (Page 2). Test **← Back / Notes**, **Edit**, and **Del** (plus clickable **y Delete** / **Esc Cancel** and `u` undo) on both Page 1 and Page 2 across normal and narrow panes (e.g., 24, 32, and 40 columns), checking wrapping and CJK alignment. Run `rex notes` from the original terminal to confirm reuse, delete the test note, and verify the original terminal regains focus on close.
  5. Leave **Diff** open in one tab. In another tab for the same checkout, split the terminal and run **Layout (Dev)** from one of the panes. Check that **Agents (Session)** appears on the left, both original panes stay together in the center with the working pane focused, and **Diff** appears on the right. Resize the side panes and run the action again. Verify the widths return to roughly 20% / 60% / 20% without duplicate panes.
