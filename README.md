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
| **Layout (Dev)** | `rexue_layout_dev` | Switch session agents above the current workspace (80% width) with a full-height **Diff** (20%) |
| **Studio** | `rexue_studio` | Responsive AI Agent Studio cockpit: Session & Agents rail, Global Tasks, Editor, and Agent CLI |
| **Notes** | `rexue_notes` | Two-page Markdown notes list, preview, and editor in a floating pane |
| **Tasks** | `rexue_tasks` | Global Markdown task checklist with priorities (`P1`–`P3`) and `#tags` in a right split sidebar |

**Requirements:** Git on the local Rex server's `PATH` and a Rex client with [Custom UI](https://www.superlogical.com/rex/docs/customize/custom-ui). **Diff**, **Agents**, **Notes**, **Tasks**, and **Studio** use the experimental Lua block plugin API (`rex.plugin` / `rex.block_type` / `rex.tui`; tested on macOS with Rex Server `1.1.0-preview.5`, API rev 77).

## Install

Copy the modules and starter settings beside Rex's `init.lua` (or the parent directory of `REX_CONFIG`). Existing `rexue.toml` files are kept.

```sh
dir="${XDG_CONFIG_HOME:-$HOME/.config}/rex"
mkdir -p "$dir"
cp rexue.lua rexue_studio_theme.lua rexue_diff*.lua rexue_agents*.lua rexue_notes*.lua rexue_tasks*.lua "$dir/"
cp -n examples/rexue.toml "$dir/"
```

Register Rexue in `init.lua` (matches [examples/init.lua](examples/init.lua)):

```lua
-- Add this block to Rex's init.lua with Rexue's files beside it.
do
  local dir = rex.fs.script_dir()
  -- Enabling Diff + Agents registers rexue_layout_dev; Agents + Tasks (or studio = true) registers rexue_studio.
  dofile(dir .. "/rexue.lua")(dir .. "/rexue.toml", { diff = true, agents = true, notes = true, tasks = true })
end

-- Optional shortcuts
-- rex.bind("alt+a", "rexue_agents_all")
-- rex.bind("alt+s", "rexue_studio")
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
| `opts.diff` + `opts.agents` | — | `false` | Automatically registers `rexue_layout_dev` when both are `true` |
| `opts.studio` (or `opts.agents` + `opts.tasks`) | `boolean` | `false` | Registers `rexue_studio` (and ensures `rexue_agents` and `rexue_tasks` plugins are loaded) |

Omit `opts` to enable **Projects** and **Worktrees** only.

### 2. Settings file (`rexue.toml`)

Matches [examples/rexue.toml](examples/rexue.toml):

```toml
projects = ["~/.config", "~/projects"]

# Optional Studio defaults (separate argv arrays; omitted = clean shells)
# editor = ["nvim"]
# agent = ["pi"]
```

| Key | Type | Description |
| --- | --- | --- |
| `projects` | `string[]` | Double-quoted absolute or `~/` paths (supports multi-line arrays, trailing commas, and `#` comments). Scans immediate child Git checkout roots (skips non-Git, bare, nested, and unreadable dirs; deduplicates symlinks; capped at 2,000 entries). |
| `editor` | `string[]` *(optional)* | Separate argv array for **Studio**'s Editor pane (e.g. `["nvim"]`). Never shell-interpolated; omit to open a clean shell in the workspace directory. |
| `agent` | `string[]` *(optional)* | Separate argv array for **Studio**'s Agent CLI pane (e.g. `["pi"]` or `["codex"]`). Never shell-interpolated; omit to open a clean shell in the workspace directory. |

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
- **Theme** defaults to `auto`. Text, syntax colors, and unchanged lines follow the terminal palette. Added and deleted lines use green and red backgrounds, with stronger tints for changed words. These backgrounds switch between the built-in light and dark shades with the terminal. Press `c` to cycle through the built-in `dark` and `light` themes and back to `auto`.
- **Limits**: Caps at 2,000 files and 10,000 lines per file; tabs expand to 4-col stops with CJK width handling.

| Key / Input | Action |
| --- | --- |
| `Tab` | Switch focus between file list and diff |
| `j` / `k`, `↑` / `↓` | Move selection or scroll diff |
| `]` / `[` · `n` / `p` (`}` / `{`) | Next/previous change (hunk) · next/previous file |
| `Enter` / `Space` · `z` / `f` | Open file or toggle group/dir/fold · expand/collapse all folds |
| `/` | Live-filter file list (`Enter` opens, `Esc` clears) |
| `m` / `t` / `b` | Toggle scope · tree/flat · show/hide file list |
| `v` / `c` | Cycle layout (`auto`/`sbs`/`unified`) · theme (`auto`/`dark`/`light`) |
| `h` / `l` (`H` / `L`), `0` | Horizontal scroll 4 (16) cols · reset |
| Mouse | Wheel scrolls region under pointer; click file/fold/rail; drag files in narrow view |
| `r` / `?` / `q` | Refresh · help overlay · close |

### Agents

**Agents** (tab) and **Agents (Session)** (session) open a new right split each time; **Agents (All)** opens a floating pane across all sessions (`Enter` jumps and closes on success).

![Rexue Agents live dashboard](docs/agents-board.png)

- **Detection**: Matches `pi`, `agy` (`antigravity` / `antigravity-cli`), `codex`, `claude` (`claude-code`), `opencode`, and `grok` (`grok-<ver>-*`, `grok-build-cli`) via live process tree, using OSC 7501 (`program_status`) with conservative active-viewport terminal-text fallback.
- **Message (Steps)** is the read-only timeline for standalone boards. It samples only the selected pane every half second and keeps the agent's replies as the main content, collapsing thinking phases and tool calls into a compact 1-line summary (`◌` thinking count + `⚙` tool pass/fail/running counts) while keeping permission prompts, errors (including failed tools), and stalled tasks visible. Press `e` to expand or collapse individual tool calls and details, and `[` / `]` or `PgUp` / `PgDn` to scroll long replies. For local Claude sessions, it also reads JSONL when it can verify the PID, working directory, and session. On compact panes, **Activity** gives up rows first to keep **Message** readable. (Interactive live VT forwarding lives exclusively in **Layout (Dev)**.)
- **Theme**: All Agents panels (standalone boards, **Studio**, **Message**, help overlay, footer, and **Layout (Dev)** strip/bar) default to the calm adaptive dark/light **Studio RGB** palette (`auto`, sitting cleanly on the terminal background, reserving solid fills for urgent `blocked`/`error`/`stalled` badges, and keeping the original bee/queen sprites and optional Kitty PNG icons spotless). Press `c` to cycle `auto` → `dark` → `light` → `terminal` (strict 0-RGB ANSI fallback).
- **Urgency & lifecycle**: Sorted `blocked > error > working > done > idle > unknown`. Unread `done` and exited `error` rows remain until jumped (`Enter`) or dismissed (`x`); switches to a compact list below 28 columns.

| Key / Input | Action |
| --- | --- |
| `←` / `→`, `h` / `l`, `j` / `k` | Select previous / next agent |
| `↑` / `↓` | Move by card row (or 1 row in compact list) |
| `Enter` | Recheck live state, clear unread, and focus target pane |
| `[` / `]`, `PgUp` / `PgDn` | Scroll replies and steps by line or page |
| `e` | Expand or collapse individual tool calls, thinking, and details |
| `c` | Cycle theme (`auto` / `dark` / `light` / `terminal`) |
| Mouse | Click a card or activity row to select, double-click to jump, or use the wheel to move selection |
| `d` / `x` / `r` | Toggle details · dismiss unread/exited error · refresh |
| `?` / `Esc` / `q` | Toggle help · close help → reset scroll and expansion → close details → close floating **Agents (All)** · close pane |

### Studio

With `agents = true` and `tasks = true` (or `studio = true`), run **Rexue → Studio** or `rex do rexue_studio` from any local tiled terminal (inside or outside a Git repository). **Studio** transforms the invoking tab in place while preserving your running terminal's live PID and working directory: if the invoking terminal is already running a detected coding agent (`pi`, `agy`, `codex`, `claude`, `opencode`, `grok`), it stays in the **Agent CLI** slot and spawns **Editor**; otherwise it stays in the **Editor** slot and spawns **Agent CLI** (using optional `editor`/`agent` argv arrays from `rexue.toml`, or clean shells when unset). When `diff = true` inside a Git repository, **wide** and **laptop** viewports also include a full-height live **Diff** panel on the right; when `rexue_agents_kitty.lua` and `rexue_bees.json` are installed, **Studio** automatically uses the original Kitty PNG bee icons.

```text
Wide (>= 188 cols, Git + diff):            Laptop (132–187 cols, >= 28 rows, Git + diff):
┌───────────┬──────────┬──────────┬──────┐ ┌───────────┬──────────────────┬─────────┐
│Session+Git│          │          │      │ │Session+Git│   Editor (54%)   │         │
│Agents(58%)│  Editor  │Agent CLI │ Diff │ │Agents(58%)├──────────────────┤  Diff   │
├───────────┤  (54%)   │  (46%)   │(22%) │ ├───────────┤  Agent CLI (46%) │  (24%)  │
│Tasks (42%)│          │          │      │ │Tasks (42%)│                  │         │
└───────────┴──────────┴──────────┴──────┘ └───────────┴──────────────────┴─────────┘
     23%          center (55%)               26% of left+ctr   74% of left+ctr

Split (104–131 cols, >= 30 rows):          Compact (< 104 cols or < 30 rows):
┌──────────────┬────────────────────┐      ┌─────────────────────────────────┐
│ Session+Git  │   Editor (53%)     │      │ Session+Git · Agents strip (21%)│
│ Agents (58%) ├────────────────────┤      ├─────────────────────────────────┤
├──────────────┤   Agent CLI (47%)  │      │ Primary workspace (79%)         │
│ Tasks (42%)  │ (+float Diff `d`)  │      │ (+ float Tasks `t` / Diff `d`)  │
└──────────────┴────────────────────┘      └─────────────────────────────────┘
      27%
```
*(Outside Git or when `diff = false`, Studio uses a 4-pane layout on `>= 144` cols (`wide`) and `104–143` cols (`split`).)*

- **Pinned Session Info header**: Displays session label, scope badge (`session`/`all`), Git branch/worktree & compact dirty diff stat (`+N -M ?U` when inside a Git checkout), live urgency counts (`! blocked`, `✕ error`, `● working`, `✓ done`), stalled-agent alert pill, and per-agent elapsed turn timers.
- **Non-destructive agent switching**: Pressing `Enter` on Studio's own tiled **Agent CLI** focuses it directly; pressing `Enter` on a background-tab agent opens a floating Live-VT peek strictly bounded to the Agent CLI slot (`0 SIGWINCH`, source tab untouched; `Ctrl+]` returns to the rail, `Esc` dismisses and returns to **Editor**). Press `g` to jump natively to the agent's real tab or session.
- **Idempotent & reload-safe**: Re-running **Studio** from any pane (including a live-VT peek or after `rex config reload`) recovers panes by live IDs, flavors, and block metadata (never pane labels), recreates only closed panes without duplicating survivors, unzooms, and recalibrates all split borders.

| Key (in Studio rail) | Action |
| --- | --- |
| `j` / `k`, `↑` / `↓`, `←` / `→` | Select agent |
| `!` | Jump selection to next `blocked` / `error` urgent agent |
| `Enter` / double-click | Focus Studio Agent CLI, or open in-place Live-VT peek for background agent |
| `Ctrl+]` (in peek) / `Esc` | Return focus to Studio rail / dismiss peek and focus Editor |
| `g` | Native jump to selected agent's real tab or session |
| `s` | Toggle Agents roster scope (`session` ↔ `all`) |
| `d` / `n` / `t` | Focus & refresh tiled **Diff** (or toggle float `85%×85%`) · floating **Notes** (`70%×70%`) · focus or toggle **Tasks** drawer (`80%×76%`) |
| `+` | Open inline Quick Launcher modal (`pi`, `codex`, `agy`, `opencode`, `claude`, `grok`, `nvim`, or configured defaults) |
| `c` / `?` / `q` | Cycle theme (syncs Studio **Tasks**) · help · close pane |

### Layout (Dev)

With `diff = true` and `agents = true`, run **Rexue → Layout (Dev)** or `rex do rexue_layout_dev` from a local tiled terminal inside a Git checkout. Install all `rexue_agents*.lua` files, including `rexue_agents_dev.lua`.

```text
             80%                  20%
┌─────────────────────────────┬─────────┐
│ Session agents      15%     │         │
├─────────────────────────────┤  Diff   │
│ Original panes      85%     │         │
│ or interactive agent view   │         │
└─────────────────────────────┴─────────┘
```

The original terminal keeps focus. Focus the top strip to browse **live agents in this session** in tab/pane order. At 80 columns or more, the queen bee, session name and live status counts stay on the left. In narrower strips, a compact one-line summary stays directly above the top-aligned scrolling list so the agents can use the full width. If only one row is available in a narrow strip, the list takes priority.

Bees wrap across rows. `↑` / `↓` at the edge indicate more rows. Names and states appear below or beside the bees, with numbers for repeated agent types. Very short strips use text. Resizing or adding agents never takes height from the workspace.

| Input | Action |
| --- | --- |
| `←` / `→`, `↑` / `↓` | Select an agent or move by row. The highlight follows the selection; `◆` marks the active view. |
| `Enter` / double-click | Show and interact with the selected agent **here**, without switching tabs or moving its terminal. |
| `Ctrl+]` in the live view | Focus the strip, keeping the current agent on screen until you confirm another selection. |
| `Esc` in the strip | Return to the original panes and terminal focus. |

The live view reuses a single floating layer over the lower-left area. It uses the [Agents](#agents) live terminal renderer and input forwarding, with the same display limitations. It follows the original terminal's cursor rather than resizing it. Diff stays on the workspace checkout. Run Layout (Dev) again to return to the tiled workspace, restore both proportions and update Diff for the invoking checkout without duplicating panes. Standalone Agents boards still jump to the original pane on `Enter`.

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

Right split sidebar (30% width, `com.rexue.tasks.view`) via **Rexue → Tasks**, `rex do rexue_tasks`, or `rex tasks` (and embedded in **Studio**). Opening **Tasks** again in the same window raises (if floating), focuses, and refreshes the existing pane. Works outside any Git repo and stays 100% compatible with plain `- [ ]` / `- [x]` Markdown checklists while adding optional inline priority (`[P1]` / `[P2]` / `[P3]`) and `#tag` badges.

- **Editing**: Inline multi-line editing directly in the task slot or `+ Add a task` slot, with grapheme-aware cursor navigation across CJK and ZWJ emoji, hanging-indent wrapping, and a 1-column right gutter before the scrollbar rail. Paste sanitizes newlines and control characters into single-line task entries; `Esc` cancels and empty submits are ignored.
- **Theme**: Defaults to the curated adaptive dark/light **Studio RGB** palette (`auto`, harmonized with **Studio**, **Agents**, **Diff**, and **Notes**), with elevated selection rows, real strikethrough on completed items, colored `P1`/`P2`/`P3` priority badges, `#tag` chips, and compact keycap footer hints. Press `c` to cycle `auto` → `dark` → `light` → `terminal` (strict 0-RGB ANSI fallback).
- **Persistence & live sync**: Stored in `~/.rex/tasks/tasks.md`. Multiple open **Tasks** panes on the same server stay synced automatically after saves without overwriting active edit drafts. Reload external edits with `r`; saving over an external disk change preserves your draft without overwriting.

| Key / Input | Action |
| --- | --- |
| `j` / `k`, `↑` / `↓` | Move selection |
| `a` | Start inline add (`+ Add a task`) |
| `e` / `Enter` | Edit selected task inline |
| `Space` | Toggle done / undone (stays in place) |
| `p` | Cycle task priority (`none` → `P1` → `P2` → `P3` → `none`) |
| `/` / `f` | Live filter by text or `#tag` (`Esc` clears) · cycle `#tag` filter pills |
| `K` / `J` | Move task up / down (no-op at boundaries) |
| `d` / `u` | Delete task immediately / undo last delete at original index |
| `c` | Cycle theme (`auto` / `dark` / `light` / `terminal`) |
| Mouse | Click checkbox to toggle done; click `+ Add a task` to add; click row to select; wheel scrolls |
| `r` / `?` / `q` | Reload from disk · help · close pane |

## Verification

**Automated (isolated private Rex server + real Git):**

```sh
python3 tests/acceptance.py
python3 tests/studio.py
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
2. **Diff**: Scroll down in a patch, focus the adjacent terminal, then save several edits to the same file, including an equal-length replacement. Check that the preview updates without input, flicker, focus changes, or scroll jumps. Verify that `git add` and `git restore` update the list and `r` still works. Check grouped/combined scopes, resize across `104 → 103 → 79 → 40 → 180` cols, `b`/`/`/`v`/`z`, horizontal `◂`/`▸`, drag preview, and overview rail. In `auto`, switch between two dark themes, then two light themes, then back to the original dark theme with Diff open. Check gutters, syntax, word highlights, and conflict markers in unified and side-by-side views. Use `c` to check both built-in themes and return to `auto`.
3. **Agents**: Open tab/session/floating all scopes (with and without `rexue_bees.json`) side by side with a live agent pane. Switch between dark and light terminal themes (and two distinct palettes of each) with the board, help overlay, compact list, and **Layout (Dev)** strip/bar open to confirm all UI chrome, selected-agent highlights (Roster card headers, Activity rows, compact rows), sprites, and labels follow the terminal theme without overlapping Kitty PNG icons. Check **Message** collapsed thinking/tool summaries + full CJK/ASCII reply wrapping, pinned prompts/errors/stalls, `[` / `]` / `PgUp` / `PgDn` scrolling, `e` expand/collapse, `d` details, `Enter` jump (including renamed tab & cross-session close), wheel selection, `?`, and `Esc`.
4. **Notes**: Check floating Page 1 → Page 2 flow, CJK editing/wrapping at narrow widths (`24`, `32`, `40`), delete/undo, `c` light/dark toggle, and `rex notes` reuse.
5. **Layout (Dev)**: Arrange a split tab while another tab already shows Diff. Check initial terminal focus, 80/20 width and 15/85 height. With and without `rexue_bees.json`, resize across `80×24`, `120×40`, `180×50`, `240×60` with 0, 1, 5, 10, 20 and 50 session agents. Check wrapping, duplicate names, row navigation and overflow. Switch between two agents via `Enter` and `Ctrl+]`, type and paste, and verify the active tab, other terminals and Diff stay put. Use `Esc` in the strip to reveal the original splits. Drag both borders and re-run after a config reload; check proportions, focus and no duplicates.
6. **Tasks**: Open **Tasks** from a terminal outside and inside a Git repo; verify it opens as a right split sidebar (30% width) and re-running reuses, focuses, and refreshes the same pane (including via `rex tasks`). Add, inline-edit (with CJK and emoji), cycle priority (`p`), add `#tags` and filter (`/` and `f`), toggle done (`Space` and checkbox click), reorder (`K`/`J`), delete (`d`) and undo (`u`). Resize across narrow to wide widths (`26`, `32`, `44`, `80` cols) checking hanging-indent alignment, 1-column gutter before the scrollbar rail, progress bar, and compact keycap footer hints. Switch between dark and light terminal themes and cycle `c` (`auto` / `dark` / `light` / `terminal`) to confirm adaptive RGB contrast, strikethrough done text, and 0-RGB fallback. Open a second **Tasks** pane in another tab (or **Studio**) and verify saves sync live across panes while external edits to `~/.rex/tasks/tasks.md` preserve drafts on conflict (`r` reloads). Close and reopen to confirm persistence.
7. **Studio**: Run **Rexue → Studio** (`rex do rexue_studio`) inside and outside a Git repo, and both from a plain shell / editor and from a running agent pane (`pi`/`codex`/`agy`/`opencode`), confirming live PID/cwd reuse and optional `editor`/`agent` argv launching from `rexue.toml`. Resize across `220×55` (ultrawide), `160×45` (laptop), `120×36` (split stacked workspace), and `80×24` (compact top strip + floating `t` Tasks drawer). Verify Session/Git/Urgency header, `!` urgent jump, `Enter` in-place Live-VT peek (`Ctrl+]` back to rail, `Esc` dismiss to Editor) vs `g` native jump, `s` session/all toggle, `d` floating Diff, `n` floating Notes, `+` Quick Launcher, and `c` synced theme cycling. Close individual panes, rename tabs/panes, run `rex config reload`, and re-run **Studio** to confirm zero-duplicate recovery and calibrated borders.
