# Rexue

A Rex Lua extension for opening Git projects, managing worktrees in tabs, inspecting read-only diffs, monitoring AI coding agents, and capturing Markdown notes. All commands live in the **Rexue** category of the Command Palette.

| Command | Action ID | What it does |
| --- | --- | --- |
| **Projects** | `rexue_projects` | Open a Git repository in a new Rex session |
| **Worktrees** | `rexue_worktrees` | Switch, create, or delete Git worktrees as tabs |
| **Diff** | `rexue_diff` | Read-only repository diff in a right split pane |
| **Agents** | `rexue_agents` | Live coding agent board for the current tab |
| **Agents (Session)** | `rexue_agents_session` | Live coding agent board for the current session |
| **Agents (All)** | `rexue_agents_all` | Floating coding agent board across all sessions |
| **Layout (Dev)** | `rexue_layout_dev` | Switch session agents above the current workspace (80% width) with a full-height **Diff** (20%) |
| **Notes** | `rexue_notes` | Two-page Markdown notes list, preview, and editor in a floating pane |

**Requirements:** Git on the local Rex server's `PATH` and a Rex client with [Custom UI](https://www.superlogical.com/rex/docs/customize/custom-ui). **Diff**, **Agents**, and **Notes** use the experimental Lua block plugin API (`rex.plugin` / `rex.block_type` / `rex.tui`; tested on macOS with Rex Server `1.1.0-preview.4`, API rev 69).

## Install

Copy the modules and starter settings beside Rex's `init.lua` (or the parent directory of `REX_CONFIG`). Existing `rexue.toml` files are kept.

```sh
dir="${XDG_CONFIG_HOME:-$HOME/.config}/rex"
mkdir -p "$dir"
cp rexue.lua rexue_diff*.lua rexue_agents*.lua rexue_notes*.lua "$dir/"
cp -n examples/rexue.toml "$dir/"
```

Register Rexue in `init.lua` (matches [examples/init.lua](examples/init.lua)):

```lua
-- Add this block to Rex's init.lua with Rexue's files beside it.
do
  local dir = rex.fs.script_dir()
  -- Enabling both Diff and Agents also registers rexue_layout_dev.
  dofile(dir .. "/rexue.lua")(dir .. "/rexue.toml", { diff = true, agents = true, notes = true })
end

-- Optional shortcut for Agents (All)
-- rex.bind("alt+a", "rexue_agents_all")
```

Validate and reload:

```sh
rex config check && rex config reload
```

To uninstall, remove the registration block from `init.lua` and reload. Existing worktrees, branches, and notes remain on disk.

## Configuration

### 1. Module options (`init.lua`)

`dofile(dir .. "/rexue.lua")(settings_path, opts)`

| Argument / Key | Type | Default | Description |
| --- | --- | --- | --- |
| `settings_path` | `string` | *(required)* | Path to `rexue.toml` (read at invocation time) |
| `opts.diff` | `boolean` | `false` | Registers `rexue_diff` (requires `rexue_diff*.lua`) |
| `opts.agents` | `boolean` | `false` | Registers `rexue_agents`, `rexue_agents_session`, `rexue_agents_all` (requires `rexue_agents*.lua`) |
| `opts.notes` | `boolean` | `false` | Registers `rexue_notes` (requires `rexue_notes*.lua`) |
| `opts.diff` + `opts.agents` | — | `false` | Automatically registers `rexue_layout_dev` when both are `true` |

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
| **Agents PNG icons** | Place `rexue_agents_kitty.lua` and `rexue_bees.json` beside `rexue.lua` | macOS/Linux local socket only. Maps `queen`, `pi`, `agy`, `codex`, `claude`, `opencode`, `grok` to arrays of 5 base64 square transparent PNGs (`wings up`, `wings down`, `idle`, `done`, `error`; each `≤ 4,096` base64 chars). Reopen **Agents** to apply; remove `rexue_bees.json` to fall back to text. |
| **Managed worktrees** | `~/.rex/worktrees/<project>/<worktree>` | Prefixed with parent dir name on root collisions (e.g. `projects-app`). Changing `projects` never moves existing checkouts. |
| **Notes files** | `~/.rex/notes/note-*.md` | Shared across all sessions on the server. Private (`0600`) UTF-8 Markdown written via `/usr/bin/mktemp` + atomic rename. |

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
- **Live terminal** opens by default in **Message**. It follows the selected agent's cursor or the bottom of the screen without resizing the target terminal. The view preserves ANSI, 256-color and truecolor text. Undercurl appears as an underline. Underline color, hyperlinks, blink and inline Kitty graphics are unsupported. Press `i` or click inside the live terminal to interact. The first click focuses the terminal and subsequent clicks are forwarded. Press `Ctrl+]` to return to the board.
- **Steps** is the read-only timeline. Press `m` to switch views. Steps samples the selected pane every half second and shows replies, tool calls with results, thinking, permission prompts and errors in terminal theme colors. For local Claude sessions, it also reads JSONL when it can verify the PID, working directory and session. Prompts and stalled tasks stay visible above the scrolling history. On compact panes, **Activity** gives up rows first to keep **Message** readable.
- **Theme**: All Agents panels (board, **Steps**, help overlay, footer, and **Layout (Dev)** strip/bar) inherit the terminal theme palette dynamically, keeping default backgrounds and mapping semantic roles and agent identities to ANSI colors (`1–6` on light themes, `9–14` on dark themes). Target terminal truecolor inside the live **Message** stream and optional Kitty PNG icons remain untouched.
- **Urgency & lifecycle**: Sorted `blocked > error > working > done > idle > unknown`. Unread `done` and exited `error` rows remain until jumped (`Enter`) or dismissed (`x`); switches to a compact list below 28 columns.

| Key / Input | Action |
| --- | --- |
| `←` / `→`, `h` / `l`, `j` / `k` | Select previous / next agent |
| `↑` / `↓` | Move by card row (or 1 row in compact list) |
| `Enter` | Recheck live state, clear unread, and focus target pane |
| `m` | Switch between the live terminal and Steps |
| `i` / Click live terminal | Enter Interact mode |
| `Ctrl+]` / Click outside | Exit Interact mode and return to the board |
| `H` / `J` / `K` / `L`, `PgUp` / `PgDn`, `0` | Pan or scroll the live terminal, or resume following with `0` |
| `[` / `]`, `PgUp` / `PgDn`, `e` | Scroll Steps by line or page, or expand and collapse tool details and replies with `e` |
| Mouse | Click a card to select, double-click to jump, or use the wheel to move selection or scroll the live terminal |
| `d` / `x` / `r` | Toggle details · dismiss unread/exited error · refresh |
| `?` / `Esc` / `q` | Toggle help · close help → reset Steps scroll and expansion → close details → close floating **Agents (All)** · close pane |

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

The original terminal keeps focus. The queen bee, session name and live status counts stay pinned at the left of the strip as the agent list scrolls. Focus the top strip to browse **live agents in this session** in tab/pane order. Bees wrap across rows; `↑` / `↓` at the edge indicate more rows. Names and states appear below or beside the bees, with numbers for repeated agent types. Very short strips use text. Resizing or adding agents never takes height from the workspace.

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

## Verification

**Automated (isolated private Rex server + real Git):**

```sh
python3 tests/acceptance.py
python3 tests/agents_steps.py
python3 tests/agents_vt.py
python3 tests/notes_store.py
python3 tests/notes_cli.py
python3 tests/notes_markdown.py
```

**macOS native client checklist:**

1. **Projects & Worktrees**: Open a project; create, reuse, and delete a worktree (confirm branch preserved and **← Back** creates nothing).
2. **Diff**: Scroll down in a patch, focus the adjacent terminal, then save several edits to the same file, including an equal-length replacement. Check that the preview updates without input, flicker, focus changes, or scroll jumps. Verify that `git add` and `git restore` update the list and `r` still works. Check grouped/combined scopes, resize across `104 → 103 → 79 → 40 → 180` cols, `b`/`/`/`v`/`z`, horizontal `◂`/`▸`, drag preview, and overview rail. In `auto`, switch between two dark themes, then two light themes, then back to the original dark theme with Diff open. Check gutters, syntax, word highlights, and conflict markers in unified and side-by-side views. Use `c` to check both built-in themes and return to `auto`.
3. **Agents**: Open tab/session/floating all scopes (with and without `rexue_bees.json`) side by side with a live agent pane. Switch between dark and light terminal themes (and two distinct palettes of each) with the board, help overlay, compact list, and **Layout (Dev)** strip/bar open to confirm all UI chrome, sprites, and labels follow the terminal theme. Check live **Message** stream fidelity (24-bit colors, CJK alignment, cursor, `undercurl` → `underline`, original agent size unchanged), `i` / first-click focus-only → second-click forwarding / typing / paste / `Ctrl+C` → `Ctrl+]` exit, `m` toggle between **live** and **steps**, `H`/`J`/`K`/`L` pan + `0` follow, `d` details, `Enter` jump (including renamed tab & cross-session close), wheel scrolling, `?`, and `Esc`.
4. **Notes**: Check floating Page 1 → Page 2 flow, CJK editing/wrapping at narrow widths (`24`, `32`, `40`), delete/undo, `c` light/dark toggle, and `rex notes` reuse.
5. **Layout (Dev)**: Arrange a split tab while another tab already shows Diff. Check initial terminal focus, 80/20 width and 15/85 height. With and without `rexue_bees.json`, resize across `80×24`, `120×40`, `180×50`, `240×60` with 0, 1, 5, 10, 20 and 50 session agents. Check wrapping, duplicate names, row navigation and overflow. Switch between two agents via `Enter` and `Ctrl+]`, type and paste, and verify the active tab, other terminals and Diff stay put. Use `Esc` in the strip to reveal the original splits. Drag both borders and re-run after a config reload; check proportions, focus and no duplicates.
