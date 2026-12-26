# Rexue

A Rex Lua extension for opening Git projects, managing worktrees in tabs, inspecting read-only diffs, and monitoring AI coding agents. All actions live in the **Rexue** category of the Command Palette.

| Command | Action ID | Description |
| --- | --- | --- |
| **Projects** | `rexue_projects` | Open a Git project in a new Rex session |
| **Worktrees** | `rexue_worktrees` | Switch, create, or delete Git worktrees as tabs |
| **Diff** | `rexue_diff` | Inspect repository diffs in a read-only split pane |
| **Agents** | `rexue_agents` | Monitor AI coding agents in the current tab |
| **Agents (Session)** | `rexue_agents_session` | Monitor AI coding agents across the current session |
| **Agents (All)** | `rexue_agents_all` | Monitor AI coding agents across all sessions |

**Requirements:** Git on the local Rex server's `PATH` and a Rex client with [Custom UI](https://www.superlogical.com/rex/docs/customize/custom-ui) (tested on macOS with Rex Server `1.1.0-preview.2+`, Rex for Mac `1.0.2-snapshot.2516`, and Git `2.98.0`). **Diff** and **Agents** use Rex's experimental Lua block plugin API (`rex.plugin` / `rex.block_type` / `rex.tui`; tested on Rex Server `1.1.0-preview.4`, API revision 69).

## Install

Copy the modules and initial settings beside Rex's `init.lua` (or the parent directory of `REX_CONFIG` if set). Existing `rexue.toml` files are preserved.

```sh
dir="${XDG_CONFIG_HOME:-$HOME/.config}/rex"
mkdir -p "$dir"
cp rexue.lua rexue_diff.lua rexue_diff_git.lua rexue_diff_sbs.lua rexue_diff_syntax.lua rexue_agents.lua rexue_agents_kitty.lua "$dir/"
cp -n examples/rexue.toml "$dir/"
```

Add the registration block to `init.lua` once (or copy [examples/init.lua](examples/init.lua) if it does not exist):

```lua
do
  local dir = rex.fs.script_dir()
  dofile(dir .. "/rexue.lua")(dir .. "/rexue.toml", { diff = true, agents = true })
end
```

Run `rex config check && rex config reload`, then open the Command Palette (check `client.palette.toggle` in `rex keymap`).

`diff = true` and `agents = true` are optional and independent—copy only `rexue_diff*.lua` or `rexue_agents*.lua` as needed, or omit the options table for **Projects** and **Worktrees** only. To uninstall, remove the block from `init.lua` and reload; existing checkouts and branches stay intact.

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

## Diff

Run **Diff** from a local terminal in a Git repository, worktree, or subdirectory. Opens a strictly read-only right split (`com.rexue.diff.view`). Re-invoking for the same checkout in the same session focuses and refreshes the existing pane.

- **Modes**: **Grouped** (`Conflicts`, `Staged Changes`, `Changes`, `Untracked Files`) or **Combined** (`HEAD` vs working tree, including untracked files).
- **Sidebar**: Shows status badges (`M`, `A`, `D`, `R`, `C`, `U`, `??`), `+N`/`-M` or `bin`, renames as `→ new_name`, collapsible tree/flat views, and live `/` filtering; auto-hides below 56 columns.
- **Views and aids**: Cycles `auto` → `sbs` (side-by-side, used in `auto` at `≥ 100` diff columns) → `unified`. Side-by-side joins replacements, additions, and deletions with colored bands; both layouts include word-level highlights, collapsible unchanged-line folds, and an overview rail (`≥ 60` diff columns).
- **Colors and syntax**: Adapts to Rex's light/dark theme automatically (`c` toggles per pane), with line-based syntax highlighting for Rust, Lua, Python, JS/TS, Go, C-family, and JSON, plus amber conflict markers.
- **Limits**: Caps at 2,000 files (with a truncation notice) and 10,000 lines per file; very long lines skip word-diff/syntax; tabs expand to 4-column stops with CJK width handling.

| Key | Action |
| --- | --- |
| `Tab` | Switch focus between sidebar and diff |
| `j` / `k`, `↑` / `↓` | Move selection or scroll diff |
| `]` / `[` | Next / previous change (or hunk in unified) |
| `n` / `p` (`}` / `{`) | Next / previous file |
| `Enter` / `Space` | Open file or toggle group / directory / fold |
| `/` | Live-filter sidebar (`Enter` opens, `Esc` clears) |
| `z` / `f` | Expand / collapse all unchanged folds |
| `m` / `t` / `b` | Toggle scope / tree vs flat / sidebar |
| `v` / `c` | Cycle layout (`auto`/`sbs`/`unified`) / switch dark & light colors |
| `h` / `l` (`H` / `L`), `0` | Horizontal scroll 4 (16) columns; reset scroll |
| `Mouse` | Wheel scroll; click file, line, fold, or overview rail |
| `r` / `?` / `q` | Refresh / toggle help / close pane |

## Agents

Live right-split dashboard (`rexue.agents.view`) in three scopes: **Tab** (**Agents**), **Session** (**Agents (Session)**), and **All sessions** (**Agents (All)**). Every invocation opens a new split pane (falling back to a new tab if unsplittable).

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

## Verification

- **Automated suite:** Run `python3 tests/acceptance.py` on macOS with Rex, Git, and Python 3.10+. It launches an isolated private Rex server exercising real Git repositories, sessions, tabs, splits, **Diff**, **Agents** (all six CLIs, child subprocesses, spoofed OSC 7501 rejection, sorting, lifecycle, layouts, and teardown).
- **Native client checklist:** Use a disposable repository containing staged, modified, deleted, renamed, untracked, binary, CJK-named, and multi-hunk files:
  1. **Projects & Worktrees:** Open a project, run **Worktrees → New Worktree**, verify **← Back** creates nothing, then create a checkout and confirm the tab's cwd and `git worktree list --porcelain`. Reopen it to verify tab reuse. Delete it and verify the original tab and branch remain.
  2. **Diff:** Open the right split and verify grouped sections, `→ new_name` renames, steady layout across `m`, `t`, `/`, `b`, `v`, and `z`, auto-unified (`< 100` diff cols), sidebar auto-hide (`< 56` cols), mouse scroll/clicks, and reuse+refresh on re-invocation. In wide side-by-side mode, check sloped bands, word highlights, amber conflict markers, overview rail, `[`/`]`, `c` light/dark toggle, and CJK/tab alignment.
  3. **Agents:** Open **Agents** (confirm tab scoping and that repeated opens create new panes), **Agents (Session)** (tab labels), and **Agents (All)** (session labels and cross-session `Enter` jump). Test responsive columns across widths (e.g., 55, 56, 84, and 112 cols), light/dark themes, row/item navigation, `d` details, jumping after renaming a target tab, `x` dismiss, and `q` close.
