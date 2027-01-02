# Rexue

A Rex Lua extension for opening Git projects, managing worktrees in tabs, inspecting read-only diffs, monitoring AI coding agents, capturing Markdown notes, and tracking a global task checklist. All commands live in the **Rexue** category of the Command Palette.

| Command | Action ID | What it does |
| --- | --- | --- |
| **Projects** | `rexue_projects` | Open a Git repository in a new Rex session |
| **Worktrees** | `rexue_worktrees` | Switch, create, or delete Git worktrees as tabs |
| **Diff** | `rexue_diff` | Read-only repository diff in a right split pane |
| **Agents** | `rexue_agents` | Coding agent board for the current tab |
| **Agents (Session)** | `rexue_agents_session` | Coding agent board for the current session |
| **Agents (All)** | `rexue_agents_all` | Floating coding agent board across all sessions |
| **Rexue Studio** | `rexue_studio` | Session agents above the current workspace (80% width) with **Diff** (50% height) above **Tasks** (50% height) on the right (20% width) |
| **Notes** | `rexue_notes` | Two-page Markdown notes list, preview, and editor in a floating pane |
| **Tasks** | `rexue_tasks` | Global two-state task checklist in a right split sidebar |

**Requirements:** Git on the local Rex server's `PATH` and a Rex client with [Custom UI](https://www.superlogical.com/rex/docs/customize/custom-ui). **Diff**, **Agents**, **Notes**, and **Tasks** use the experimental Lua block plugin API (`rex.plugin` / `rex.block_type` / `rex.tui`; tested on macOS with Rex Server `1.1.0-preview.4`, API rev 69).

## Install

Copy the modules and starter settings beside Rex's `init.lua` (or the parent directory of `REX_CONFIG`). Existing `rexue.toml` files are kept.

```sh
dir="${XDG_CONFIG_HOME:-$HOME/.config}/rex"
mkdir -p "$dir"
cp rexue.lua rexue_theme.lua rexue_diff*.lua rexue_agents*.lua rexue_notes*.lua rexue_tasks*.lua "$dir/"
cp -n examples/rexue.toml "$dir/"
```

Register Rexue in `init.lua` (matches [examples/init.lua](examples/init.lua)):

```lua
-- Add this block to Rex's init.lua with Rexue's files beside it.
do
  local dir = rex.fs.script_dir()
  -- Enabling Diff, Agents, and Tasks also registers rexue_studio.
  dofile(dir .. "/rexue.lua")(dir .. "/rexue.toml", { diff = true, agents = true, notes = true, tasks = true })
end

-- Optional shortcut for Agents (All)
-- rex.bind("alt+a", "rexue_agents_all")
```

Validate and reload:

```sh
rex config check && rex config reload
```

To uninstall, remove the registration block from `init.lua` and reload. Existing worktrees, branches, notes, and tasks remain on disk.

## Configuration

### 1. Module options (`init.lua`)

`dofile(dir .. "/rexue.lua")(settings_path, opts)`

| Argument / Key | Type | Default | Description |
| --- | --- | --- | --- |
| `settings_path` | `string` | *(required)* | Path to `rexue.toml` (read at invocation time) |
| `opts.diff` | `boolean` | `false` | Registers `rexue_diff` (requires `rexue_diff*.lua`) |
| `opts.agents` | `boolean` | `false` | Registers `rexue_agents`, `rexue_agents_session`, `rexue_agents_all` (requires `rexue_agents*.lua`) |
| `opts.notes` | `boolean` | `false` | Registers `rexue_notes` (requires `rexue_notes*.lua`) |
| `opts.tasks` | `boolean` | `false` | Registers `rexue_tasks` (requires `rexue_tasks*.lua`) |
| `opts.diff` + `opts.agents` + `opts.tasks` | — | `false` | Automatically registers `rexue_studio` when all three are `true` |

Omit `opts` to enable **Projects** and **Worktrees** only.

### 2. Settings file (`rexue.toml`)

Matches [examples/rexue.toml](examples/rexue.toml):

```toml
projects = ["~/.config", "~/projects"]
```

| Key | Type | Description |
| --- | --- | --- |
| `projects` | `string[]` | Only supported key. Double-quoted absolute or `~/` paths (supports multi-line arrays, trailing commas, and standalone `#` comment lines). Scans immediate child Git checkout roots (skips non-Git, bare, nested, and unreadable dirs; deduplicates symlinks; capped at 2,000 entries). |

### 3. Optional integrations & storage paths

| Item | How to enable / Location | Details |
| --- | --- | --- |
| **Keybindings** | `rex.bind("alt+a", "rexue_agents_all")` in `init.lua` | Works with any action ID from the table above |
| **`rex notes` shortcut** | Bash/Zsh: `source examples/rex-notes.sh`<br>Nushell: `source examples/rex-notes.nu` | Forwards `rex notes` to `rex do rexue_notes` (use `command rex` to bypass in Bash/Zsh) |
| **`rex tasks` shortcut** | Bash/Zsh: `source examples/rex-tasks.sh`<br>Nushell: `source examples/rex-tasks.nu` | Forwards `rex tasks` to `rex do rexue_tasks` (use `command rex` to bypass in Bash/Zsh) |
| **Agents PNG icons** | Place `rexue_agents_kitty.lua` and `rexue_bees.json` beside `rexue.lua` | macOS/Linux local socket only. Maps `queen`, `pi`, `agy`, `codex`, `claude`, `opencode`, `grok` to arrays of 5 base64 square transparent PNGs (`wings up`, `wings down`, `idle`, `done`, `error`; each `≤ 4,096` base64 chars). Reopen **Agents** to apply; remove `rexue_bees.json` to fall back to text. |
| **Managed worktrees** | `~/.rex/worktrees/<project>/<worktree>` | Prefixed with parent dir name on root collisions (e.g. `projects-app`). Changing `projects` never moves existing checkouts. |
| **Notes files** | `~/.rex/notes/note-*.md` | Shared across all sessions on the server. Private (`0600`) UTF-8 Markdown written via `/usr/bin/mktemp` + atomic rename. |
| **Tasks file** | `~/.rex/tasks/tasks.md` | Shared global Markdown checklist across all sessions on the server. Private (`0600`) UTF-8 written via `/usr/bin/mktemp` + atomic rename. |

## Usage

### Projects & Worktrees

- **Projects** lists `<root>/<repo>` entries and opens the selected repo in a new session (`Esc` cancels).
- **Worktrees** runs from a local terminal inside a repo, linked worktree, or subdirectory and reads Git's worktree registry (including external checkouts):
  - **Switch**: Focuses an existing tab whose live cwd is inside that checkout, or opens a new tab.
  - **New Worktree**: Creates a new branch from current `HEAD` and opens its tab (single name without slashes).
  - **Delete Worktree**: Confirms with full path, runs non-force `git worktree remove` (keeps branch), and closes its tab. Blocks main/external/locked/missing checkouts and tabs that are split, last in session, or running non-shell processes.

### Diff

The read-only Diff pane (`com.rexue.diff.view`) updates the file list and preview as you save files or run Git commands, even with focus in another pane. Press `r` to force a reload. Opening Diff again for the same checkout in the same session focuses and refreshes the existing pane.

Diff checks Git status and the active worktree file about every half second. It checks other modified and untracked files in batches of up to 512, so large change lists may take a few seconds to catch up. A file rewritten with its original size and modification time can escape detection outside the small-file content sample. Use `r` in that case. Closing the pane stops the checks.

![The same side-by-side diff in Rex in dark and light mode](docs/diff-sbs.png)

- **Scopes**: **Grouped** (`Conflicts`, `Staged Changes`, `Changes`, `Untracked Files`) or **Combined** (`HEAD` vs working tree, including untracked files).
- **Responsive layout**: `< 80` cols stacks the file list above the preview; `80–103` cols auto-collapses the file list (`b` or `/` toggles); `≥ 104` cols shows a left sidebar (`24–30` cols). **Side-by-side** activates in `auto` at `≥ 106` diff cols (`≥ 137` total with sidebar), with aligned gutters, dot-hatch spacers, word highlights, overview rail (`≥ 60` diff cols), and syntax highlighting (Rust, Lua, Python, JS/TS, Go, C-family, JSON).
- **Theme** defaults to `auto`, automatically adapting between **NIGHTWIRE** (dark cyberpunk 24-bit TrueColor) and **Daylight Cyber** (light high-contrast TrueColor) when Rex switches between dark and light mode, sharing chamfered `◢ DIFF ◤` tags, focus rails, and WCAG-verified diff tints across Studio panels. Press `c` to cycle `auto` → `dark` (legacy `cyber`) → `light` → `ansi` (terminal palette with adaptive diff backgrounds) → `auto`.
- **Limits**: Caps at 2,000 files and 10,000 lines per file; tabs expand to 4-col stops with CJK width handling.

| Key / Input | Action |
| --- | --- |
| `Tab` | Switch focus between file list and diff |
| `j` / `k`, `↑` / `↓` | Move selection or scroll diff |
| `]` / `[` · `n` / `p` (`}` / `{`) | Next/previous change (hunk) · next/previous file |
| `Enter` / `Space` · `z` / `f` | Open file or toggle group/dir/fold · expand/collapse all folds |
| `/` | Live-filter file list (`Enter` opens, `Esc` clears) |
| `m` / `t` / `b` | Toggle scope · tree/flat · show/hide file list |
| `v` / `c` | Cycle layout (`auto`/`sbs`/`unified`) · theme (`auto`/`dark`/`light`/`ansi`) |
| `h` / `l` (`H` / `L`), `0` | Horizontal scroll 4 (16) cols · reset |
| Mouse | Wheel scrolls region under pointer; click file/fold/rail; drag files in narrow view |
| `r` / `?` / `q` | Refresh · help overlay · close |

### Agents

**Agents** (tab) and **Agents (Session)** (session) open a new right split each time; **Agents (All)** opens a floating pane across all sessions (`Enter` jumps and closes on success).

![Rexue Agents live dashboard](docs/agents-board.png)

- **Detection**: Matches `pi`, `agy` (`antigravity` / `antigravity-cli`), `codex`, `claude` (`claude-code`), `opencode`, and `grok` (`grok-<ver>-*`, `grok-build-cli`) via live process tree, using OSC 7501 (`program_status`) with conservative active-viewport terminal-text fallback.
- **Message (Steps)** is the read-only timeline for standalone boards. It samples only the selected pane every half second and keeps the agent's replies as the main content, collapsing thinking phases and tool calls into a compact 1-line summary (`◌` thinking count + `⚙` tool pass/fail/running counts) while keeping permission prompts, errors (including failed tools), and stalled tasks visible. Press `e` to expand or collapse individual tool calls and details, and `[` / `]` or `PgUp` / `PgDn` to scroll long replies. For local Claude sessions, it also reads JSONL when it can verify the PID, working directory, and session. On compact panes, **Activity** gives up rows first to keep **Message** readable. (Interactive live VT forwarding lives exclusively in **Rexue Studio**.)
- **Theme**: Defaults to `auto`, automatically adapting between **NIGHTWIRE** (dark) and **Daylight Cyber** (light) across the board, **Message**, help overlay, footer, pixel-art bees, and **Rexue Studio** strip/live view (including Kitty PTY CSI `?997` switches), sharing full-pane surfaces, agent identities, pulsing `[live]` / `● LINKED` indicators, segmented activity bars, and chamfered command dock styling. Press `c` to cycle `auto` → `dark` (legacy `cyber`) → `light` → `ansi` (zero-RGB ANSI inheritance with reverse highlights) → `auto`. Optional transparent Kitty PNG icons render over the panel canvas (or terminal default background in `ansi`).
- **Urgency & lifecycle**: Sorted `blocked > error > working > done > idle > unknown`. Unread `done` and exited `error` rows remain until jumped (`Enter`) or dismissed (`x`); switches to a compact list below 28 columns.

| Key / Input | Action |
| --- | --- |
| `←` / `→`, `h` / `l`, `j` / `k` | Select previous / next agent |
| `↑` / `↓` | Move by card row (or 1 row in compact list) |
| `Enter` | Recheck live state, clear unread, and focus target pane |
| `[` / `]`, `PgUp` / `PgDn` | Scroll replies and steps by line or page |
| `e` | Expand or collapse individual tool calls, thinking, and details |
| Mouse | Click a card or activity row to select, double-click to jump, or use the wheel to move selection |
| `c` / `d` / `x` / `r` | Cycle theme (`auto`/`dark`/`light`/`ansi`) · toggle details · dismiss unread/exited error · refresh |
| `?` / `Esc` / `q` | Toggle help · close help → reset scroll and expansion → close details → close floating **Agents (All)** · close pane |

### Rexue Studio

With `diff = true`, `agents = true`, and `tasks = true`, run **Rexue → Rexue Studio** or `rex do rexue_studio` from a local tiled terminal inside a Git checkout. Install all `rexue_agents*.lua` files, including `rexue_agents_dev.lua`.

```text
             80%                  20%
┌─────────────────────────────┬─────────┐
│ <repo> · Session    15%     │ Diff    │
├─────────────────────────────┤   50%   │
│ Original panes      85%     ├─────────┤
│ or interactive agent view   │ Tasks   │
│                             │   50%   │
└─────────────────────────────┴─────────┘
```

The pane labels match the workspace checkout: `<repo> · Session`, `<repo> · Diff`, and `<repo> · Tasks`.

The original terminal keeps focus. Focus the top strip to browse **live agents in this session** in tab/pane order. At 80 columns or more, the queen bee, session name and live status counts stay on the left. In narrower strips, a compact one-line summary stays directly above the top-aligned scrolling list so the agents can use the full width. If only one row is available in a narrow strip, the list takes priority.

Bees wrap across rows. `↑` / `↓` at the edge indicate more rows. Names and states appear below or beside the bees, with numbers for repeated agent types. Very short strips use text. Resizing or adding agents never takes height from the workspace.

| Input | Action |
| --- | --- |
| `←` / `→`, `↑` / `↓` | Select an agent or move by row. The highlight follows the selection; `◆` marks the active view. |
| `Enter` / double-click | Show and interact with the selected agent **here**, without switching tabs or moving its terminal. |
| `Ctrl+]` in the live view | Focus the strip, keeping the current agent on screen until you confirm another selection. |
| `Esc` in the strip | Return to the original panes and terminal focus. |

The live view reuses a single floating layer over the lower-left area. It uses the [Agents](#agents) live terminal renderer and input forwarding, with the same display limitations. It follows the original terminal's cursor rather than resizing it. Diff stays on the workspace checkout with Tasks below it at equal height. Run Rexue Studio again to return to the tiled workspace, restore all three proportions, refresh Diff/Tasks, update the pane names for the invoking checkout, and avoid duplicating panes. Standalone Agents boards still jump to the original pane on `Enter`.

### Notes

Centered floating pane (`70% × 70%`) via **Rexue → Notes**, `rex do rexue_notes`, or `rex notes`. Uses a two-page flow at every width without requiring a Git repo.

![Rexue Notes list view](docs/notes-list.png)

![Rexue Notes preview view](docs/notes-preview.png)

More captures: [editor](docs/notes-edit.png) · [light theme](docs/notes-light.png) · [narrow preview](docs/notes-narrow.png).

| Action | Keys / Click |
| --- | --- |
| New note · search · refresh | `n` / `Ctrl+N` / `+` · `/` · `r` |
| Open preview · edit | `Enter` / `→` / `l` / click row · `e` / `Edit` / double-click preview |
| Leave editor / return to list | `Esc` / `Preview` (to preview) · `← Notes` (at `≥ 54` cols, to list) |
| Delete · undo delete | `d` / `Del`, then `y` (`Esc` cancels) · `u` or click banner **Undo** |
| Toggle task checkbox | `x` in preview or click `☐` / `☑` |
| Edit shortcuts | `Ctrl+Z` / `Ctrl+Y`, `Alt+←/→`, `Ctrl+W`, `Ctrl+U`, `Ctrl+K`, `Tab`/`Shift+Tab` |
| Save / resolve conflict copy | `Ctrl+S` save now · `Ctrl+G` keep conflicting draft as a new note |
| Theme · help · close | `c` (`auto`/`dark`/`light`) · `?` · `q` |

Autosaves after 350 ms and flushes on leaving the editor or closing the pane. If a write fails on disk, fix the error and press `Ctrl+S`; if a stale `.<note-id>.lock` directory blocks updates after a crash, confirm no writer is active before removing it.

### Tasks

Right split sidebar (30% width, `com.rexue.tasks.view`) via **Rexue → Tasks**, `rex do rexue_tasks`, or `rex tasks`. Opening **Tasks** again in the same window raises (if floating), focuses, and refreshes the existing pane. Works outside any Git repo and is a pure global two-state checklist (`- [ ]` / `- [x]`) with no send-to-agent controls.

- **Editing**: Inline multi-line editing directly in the task slot or `+ Add a task` slot, with grapheme-aware cursor navigation across CJK and ZWJ emoji, hanging-indent wrapping, and a 1-column right gutter before the scrollbar rail. Paste sanitizes newlines and control characters into single-line task entries; `Esc` cancels and empty submits are ignored.
- **Theme**: Defaults to `auto`, automatically adapting between **NIGHTWIRE** (dark) and **Daylight Cyber** (light), pairing flush edge-to-edge `◢ TASKS ◤` chrome, a segmented progress bar (`▰▰▰▱▱ done/total`), `◇` / `◆` diamond checkboxes, full-bleed focus rails (`┃`), tinted inline edit bays, and adaptive 1- or 2-row micro-keycap footers with the rest of Rexue Studio. Press `c` to cycle `auto` → `dark` (legacy `cyber`) → `light` → `ansi` (zero-RGB ANSI palette with reverse selection and `☐` / `✓` checkboxes) → `auto`.
- **Persistence & safety**: Stored in `~/.rex/tasks/tasks.md`. Reloads external changes with `r`. On external conflict during save, your edit draft is kept intact and the file is never overwritten.

| Key / Input | Action |
| --- | --- |
| `j` / `k`, `↑` / `↓` | Move selection |
| `a` | Start inline add (`+ Add a task`) |
| `e` / `Enter` | Edit selected task inline |
| `Space` | Toggle done / undone (stays in place) |
| `K` / `J` | Move task up / down (no-op at boundaries) |
| `d` / `u` | Delete task immediately / undo last delete at original index |
| Mouse | Click checkbox to toggle done; click `+ Add a task` to add; click row to select; wheel scrolls |
| `c` / `r` / `?` / `q` | Cycle theme (`auto`/`dark`/`light`/`ansi`) · reload from disk · help · close pane |

## Verification

**Automated (isolated private Rex server + real Git):**

```sh
python3 tests/acceptance.py
python3 tests/agents_steps.py
python3 tests/agents_vt.py
python3 tests/notes_store.py
python3 tests/notes_cli.py
python3 tests/notes_markdown.py
python3 tests/tasks_store.py
python3 tests/tasks_cli.py
```

**macOS native client checklist:**

1. **Projects & Worktrees**: Open a project; create, reuse, and delete a worktree (confirm branch preserved and **← Back** creates nothing).
2. **Diff**: Scroll down in a patch, focus the adjacent terminal, then save several edits to the same file, including an equal-length replacement. Check that the preview updates without input, flicker, focus changes, or scroll jumps. Verify that `git add` and `git restore` update the list and `r` still works. Check grouped/combined scopes, resize across `104 → 103 → 79 → 40 → 180` cols, `b`/`/`/`v`/`z`, horizontal `◂`/`▸`, drag preview, and overview rail. In `auto`, switch Rex between dark and light mode with Diff open to verify automatic **NIGHTWIRE** ↔ **Daylight Cyber** adaptation across headers, sidebar, gutters, syntax, word highlights, and conflict markers in unified and side-by-side views. Use `c` to check `dark`, `light`, and `ansi` (terminal palette) and return to `auto`.
3. **Agents**: Open tab/session/floating all scopes (with and without `rexue_bees.json`) side by side with a live agent pane. In `auto`, switch between dark and light terminal modes (including Kitty PTY CSI `?997`) with the board, help overlay, compact list, and **Rexue Studio** strip/live view open to confirm automatic **NIGHTWIRE** ↔ **Daylight Cyber** adaptation across chrome, selected-agent highlights (Roster card headers, Activity rows, compact rows), pixel-art bees, and labels without overlapping Kitty PNG icons; press `c` to check `dark`, `light`, and `ansi` (zero-RGB terminal palette inheritance). Check **Message** collapsed thinking/tool summaries + full CJK/ASCII reply wrapping, pinned prompts/errors/stalls, `[` / `]` / `PgUp` / `PgDn` scrolling, `e` expand/collapse, `d` details, `Enter` jump (including renamed tab & cross-session close), wheel selection, `?`, and `Esc`.
4. **Notes**: Check floating Page 1 → Page 2 flow, CJK editing/wrapping at narrow widths (`24`, `32`, `40`), delete/undo, `c` light/dark toggle, and `rex notes` reuse.
5. **Rexue Studio**: Arrange a split tab while another tab already shows Diff. Check initial terminal focus, 80/20 width, 15/85 left height, 50/50 right **Diff**/**Tasks** height, and pane names (`<repo> · Session`, `<repo> · Diff`, `<repo> · Tasks`). With and without `rexue_bees.json`, resize across `80×24`, `120×40`, `180×50`, `240×60` with 0, 1, 5, 10, 20 and 50 session agents. Check wrapping, duplicate names, row navigation and overflow. Switch between two agents via `Enter` and `Ctrl+]`, type and paste, and verify the active tab, other terminals, Diff, and Tasks stay put. Use `Esc` in the strip to reveal the original splits. Drag all three borders and re-run after a config reload; check proportions, focus, labels and no duplicates.
6. **Tasks**: Open **Tasks** from a terminal outside and inside a Git repo; verify it opens as a right split sidebar (30% width) and re-running reuses, focuses, and refreshes the same pane (including via `rex tasks`). Add, inline-edit (with CJK and emoji), toggle done (`Space` and checkbox click), reorder (`K`/`J`), delete (`d`) and undo (`u`). Resize across narrow to wide widths (`24`, `32`, `44`, `80` cols) checking hanging-indent alignment, 1-column gutter before the scrollbar rail, flush full-pane chrome, full-bleed selection/edit bars, and readable adaptive 1- or 2-row keycap footer hints. In `auto`, switch Rex between dark and light mode to confirm automatic **NIGHTWIRE** ↔ **Daylight Cyber** adaptation; press `c` to verify `dark`, `light`, and `ansi` (zero-RGB ANSI palette inheritance, reverse selection highlight, accent `✓`, and dimmed done text). Edit `~/.rex/tasks/tasks.md` externally, confirm `r` reloads and saving over an external change preserves the edit draft without overwriting. Close and reopen to confirm persistence.
