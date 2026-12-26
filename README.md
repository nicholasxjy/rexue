# Rexue

Open a Git project in a new Rex session, manage its worktrees in tabs, inspect repository diffs in a split pane, and monitor active AI agent panes in a live side panel. Rexue adds **Projects**, **Worktrees**, **Diff**, and **Agents** to the Rex Command Palette.

Rexue runs inside Rex. **Projects** and **Worktrees** need Git on the local Rex server's PATH and a Rex client with [Custom UI](https://www.superlogical.com/rex/docs/customize/custom-ui) (tested on macOS with Rex Server 1.1.0-preview.2+, Rex for Mac 1.0.2-snapshot.2516, and Git 2.98.0). **Diff** and **Agents** use Rex's experimental `rex.plugin` / `rex.block_type` / `rex.tui` Lua block plugin API (tested on macOS with Rex Server `1.1.0-preview.4`, API revision 69). Older Rex builds may lack these APIs.

## Install

From this checkout, copy the modules and initial settings beside Rex's `init.lua`. The commands below use the default config directory and preserve existing settings. If you use `REX_CONFIG`, use its parent directory instead.

```sh
dir="${XDG_CONFIG_HOME:-$HOME/.config}/rex"
mkdir -p "$dir"
cp rexue.lua rexue_diff.lua rexue_diff_git.lua rexue_diff_sbs.lua rexue_diff_syntax.lua rexue_agents.lua rexue_agents_kitty.lua "$dir/"
cp -n examples/rexue.toml "$dir/"
```

Add the following to `init.lua` once. If the file doesn't exist, copy [examples/init.lua](examples/init.lua) to `$dir/init.lua`.

```lua
do
  local dir = rex.fs.script_dir()
  dofile(dir .. "/rexue.lua")(dir .. "/rexue.toml", { diff = true, agents = true })
end
```

Run `rex config check` and then `rex config reload`. Open the Command Palette from the Rex tab bar and search for **Projects**, **Worktrees**, **Diff**, **Agents**, **Agents (Session)**, or **Agents (All)** in the Rexue category. To find your shortcut, look for `client.palette.toggle` in `rex keymap`. The action names for custom bindings are `rexue_projects`, `rexue_worktrees`, `rexue_diff`, `rexue_agents`, `rexue_agents_session`, and `rexue_agents_all`.

If you only want **Projects** and **Worktrees**, omit `{ diff = true, agents = true }` and the plugin files. You can also enable `diff = true` or `agents = true` independently and copy only the corresponding `rexue_diff*.lua` or `rexue_agents.lua` files.
When upgrading from the old command-line tool, remove its picker bindings and use the new settings below. The actions need no separate executable. To uninstall, remove the registration block and reload the config. Existing checkouts and branches stay in place.

## Projects

Edit `rexue.toml` beside the module. Rexue reads it at invocation time. It accepts a single `projects` array with double-quoted absolute or home-relative paths. The array can span lines and have a trailing comma. Put comments on separate lines.

```toml
projects = ["~/.config", "~/projects"]
```

Each root contributes its immediate children that are Git checkout roots. For example, `~/.config/nvim` appears as **.config/nvim** and `~/projects/app` as **projects/app**. An ordinary directory, a bare repository and a repository two levels down are excluded. Unreadable roots are skipped with a log warning. Aliases to the same physical checkout appear once. The subtitle shows the full path.

Choosing an item creates a fresh session named after its title and displays it in the calling client. Reopening the same project creates another session. Escape cancels a prompt. The native picker accepts up to 2,000 entries.

## Worktrees

Run **Worktrees** from a local terminal in the repository, a linked checkout or a subdirectory. The foreground process's current directory determines which checkout is active. The list comes from Git and includes checkouts outside Rexue's storage.

- **Choose a checkout** to focus a tab using it in this session or open a new tab there. Matching uses live terminal directories and Git checkout roots. Renaming a tab is safe. Changing out of a checkout releases its association.
- **New Worktree** creates a new branch from the invoking checkout's HEAD. Type one valid branch and directory name, such as `login`, and choose **Create**. Slashes and existing names are rejected. Rexue opens and selects the new tab in the same session.
- **Delete Worktree** lists eligible checkouts. Review the full path and confirm. Rexue runs `git worktree remove` without force, keeps the branch, closes the matching tab and shows a completion message. Dismiss it with Return or Escape.

Choose **← Back to Worktrees** from the new or delete picker to return to the worktree list. From the deletion confirmation, **← Back to Delete Worktree** goes back one step and **Cancel** exits without deleting anything. **Esc** clears any filter first, then goes up one level. At the top level it closes the picker.

If a name such as `back` also matches the Back row, select **Create** to submit the typed name.

New checkouts live at `~/.rex/worktrees/<project_name>/<worktree_name>`. If two configured roots contain an `app` repository, their folders become, for example, `projects-app` and `work-app`. Ambiguous root names block creation. Changing the roots never moves existing checkouts. A checkout outside the current managed directory remains available to open and can be removed with Git.

### Safety and recovery

The main checkout, external paths, locked entries and missing checkouts are excluded from deletion. Git protects modified and untracked files. Back up ignored files you need before deleting a worktree.

Rexue checks open tabs across local sessions before removal. If multiple tabs use the checkout, close the extras yourself. A tab in another session, a split tab, the last tab in a session or a foreground program other than a recognized shell also blocks removal. If no matching tab is open, confirmation explicitly says so. No other tabs are closed.

If Git registered a worktree but a hook or tab creation failed, inspect the checkout and choose it in **Worktrees** to open it. If Rex refuses `session.select`, select the existing tab manually and check the client's Remote Control setting. After a timeout, check the session list and `git worktree list` before retrying. If Git removed the checkout but Rex could not verify or close its tab, the error identifies the tab to inspect.

## Diff

Run **Diff** from a local terminal in a Git repository, linked worktree, or subdirectory. Rexue opens a read-only `com.rexue.diff.view` pane split to the right of the invoking terminal. Invoking **Diff** again for the same checkout in the same session focuses and refreshes the existing pane instead of opening a duplicate.

The Diff view is strictly read-only—it never stages, unstages, discards, or edits repository files.

- **Scope (`m`)**: toggles between **Grouped** (`Conflicts`, `Staged Changes`, `Changes`, `Untracked Files` with `??` badge) and **Combined** (`HEAD` vs Working Tree, including untracked files).
- **File list**: shows status badges (`M`, `A`, `D`, `R`, `C`, `U`, `??`), `+N`/`-M` stats (or `bin`), renames formatted as `→ new_name`, and collapsible group/directory headers with distinct active vs passive selection. Press `t` to toggle **tree** vs **flat**, `/` to live-filter files (`Enter` opens, `Esc` clears), and `b` to show/hide the left sidebar (auto-hides below 56 columns).
- **Diff layout (`v`)** cycles `auto` → `sbs` (side-by-side) → `unified`. In `auto`, the diff area needs 100 columns for side-by-side. Hide the sidebar with `b` to give the code more space. A steady 3-row chrome (header, subheader, footer) keeps code rows aligned without vertical jumping across layout and sidebar toggles.
- **Side-by-side** places line numbers in the middle and lets each file flow continuously. Bands between the files connect blue replacements, green additions and red deletions. Semantic word highlights (`change_word`, `add_word`, `del_word`) tint changed words in both `sbs` and `unified`. A 1-column overview rail on the right edge summarizes change locations and viewport position whenever the diff area is at least 60 columns wide.
- Press **`c`** to switch between light and dark colors for this pane. By default, Rexue uses adaptive `{ light, dark }` styles so native Rex clients switch automatically (defaulting to dark on headless captures). Both `sbs` and `unified` share a unified WCAG 2.1 + APCA-verified token palette with line-based syntax highlighting (including a distinct `type` hue vs `constant`) for Rust, Lua, Python, JavaScript, TypeScript, Go, C-family files and JSON, plus amber highlighting for conflict markers (`<<<<<<<`, `=======`, `>>>>>>>`, `|||||||`). Other files and lines over 1,024 bytes keep the diff coloring.
- Rexue runs Git diff with `--unified=2 --inter-hunk-context=0` and folds **unchanged regions** into hairline `──── ⋯ N unchanged lines ⋯ ────` rows. Press `Enter` or `Space` on a fold row to toggle it, or `z` / `f` to expand/collapse all folds.
- **Navigation**:
  - `Tab` switches focus between the file list and the diff pane.
  - `j` / `k` or `↑` / `↓` moves the selection (cold file previews debounced at 80ms; warm cache hits load immediately) or scrolls the diff.
  - `]` / `[` jumps between change blocks in side-by-side and between Git hunks in unified. `n` / `p` (or `}` / `{`) jumps immediately to the next or previous file.
  - `/` enters live sidebar filtering; `Backspace` edits; `Enter` opens the selected match; `Esc` clears the active filter first.
  - `h` / `l` (or `←` / `→`) scrolls horizontally by 4 columns; `H` / `L` by 16 columns; `0` resets horizontal scroll.
  - **Mouse**: wheel scrolls the hovered pane (sidebar or diff); left-clicking selects/toggles sidebar rows, moves the diff cursor, toggles fold rows, or jumps via the overview rail.
  - `r` refreshes repository status and the active file diff; `q` closes the diff pane.
  - `?` toggles the compact help overlay.

The file list is capped at 2,000 entries and shows a persistent truncation notice in the sidebar banner and header (`truncated(2000+)`) whenever additional files are omitted. Long lines over 1,000 bytes skip intra-line word diffing, word-diff DP matrices are capped at 16,000 cells (falling back to prefix/suffix or full-line tint), and diffs over 10,000 lines are truncated with a notice. Tabs are expanded to 4-column stops before CJK-aware display width slicing.

## Agents

Rexue registers three live dashboard commands backed by `rexue.agents.view` (registered via `rex.plugin` from `rexue_agents.lua`):

- **Agents** (`rexue_agents`): shows AI coding CLIs in the **current tab** (default).
- **Agents (Session)** (`rexue_agents_session`): shows AI coding CLIs across the **current session**.
- **Agents (All)** (`rexue_agents_all`): shows AI coding CLIs across **all sessions**.

- **Open behavior**: Every invocation opens a new **right split pane** in the current tab (falling back to a new tab if invoked without a splittable block). Repeating a command always opens another pane, and each tab can open its own Agents pane.
- **Scope display**: The header shows the scope (`Tab`, `Session`, or `All sessions`) and matching empty message. Tab-scoped panes omit redundant tab labels on cards/rows; session-scoped panes show the tab label; all-sessions panes show `session · tab` (when named) and include `session_id` in the `d` detail view.
- **Sort order**: Flat urgency order: `blocked` > `error` > `working` > `done` > `idle` > `unknown`, ties broken by `updated_at` descending, then full `block_id` ascending.
- **Lifecycle**: `done` stays visible with an unread badge until you jump to it (`Enter`) or dismiss it (`x`). Normal exit (back to shell or pane closed) removes the row automatically. Exiting in `error` state or with a non-zero exit code keeps a dismissible error entry until cleared with `x` (bounded cap).
- **Keys**:
  - Use `←` / `→` or `h` / `l` to step through members, and `↑` / `↓` to move between card rows. `j` / `k` still select the next or previous member. The selection follows the full `block_id` across redraws.
  - `Enter`: recheck live `rex.session.view`, clear unread state, and focus/select the target pane (including switching sessions for **Agents (All)**) while keeping the Agents panel open (vanished panes are handled safely)
  - `d` toggles the selected member’s process ID, block ID, full working directory and status details in the Message pane.
  - `x`: dismiss the selected unread `done` or exited `error` entry
  - `r`: refresh immediately
  - `q`: close the Agents block
- **Roster** follows the Antigravity CLI Swarm Board layout. Cards fill each row from left to right, one column per 28 terminal cells, with at least one column. Each three-line card shows a `6×3` truecolor bee, CLI name, tab, state and age. Working and blocked bees flap their wings. The `12×6` queen appears in the header from 60 columns and 35 rows, or in a smaller empty board when space permits. The default Lua view draws these icons with half-block and quadrant glyphs.
- **Activity** lists the latest status of each agent in roster order. **Message** shows the selected member’s tab, signal source, directory and wrapped status. The board keeps the selected card visible when space runs out. Below 18 columns or three available rows it uses a compact text list.

### Optional PNG icons

On macOS or Linux with a local Unix socket, place `rexue_agents_kitty.lua` and a local `rexue_bees.json` beside `rexue.lua`. Close the existing Agents pane with `q` and reopen **Agents**. Rexue runs the image view in a regular Rex terminal and keeps the same `rexue.agents.view` block detached for status, layout and keyboard handling. Closing the terminal releases the detached block. Remove the JSON file and reopen to use the default view.

The JSON object maps `queen`, `pi`, `agy`, `codex`, `claude`, `opencode` and `grok` to arrays of five base64-encoded PNGs each. The order is wings up, wings down, idle, done and error. Blocked agents use the two flight frames. Use square, transparent canvases with the art centered and upscaled by an integer factor. Each encoded PNG must fit in one Kitty graphics transmission (4,096 base64 characters). The artwork stays local and is not included with Rexue. A missing image set or unavailable Kitty graphics support falls back to text. To verify the images, use the native client. A text capture only shows the space reserved for them.

### Detection and signals

Rexue identifies panes from Rex's live `block.method("process")` tree (`foreground` → `ancestors` → `child`, inspecting `argv0`, `invoked_path`, `path`, `name`, and `script`) with zero shell interpolation. Child subprocesses (such as a command running under an agent) stay attributed to the agent. Supported CLIs:

- `pi` (including `node` runtime with `argv0=pi`)
- `agy` (`antigravity` / `antigravity-cli`)
- `codex`
- `claude` (`claude-code`)
- `opencode`
- `grok` (including versioned `grok-<ver>-*` binaries and `grok-build-cli`)

Status updates are driven by Rex events (`terminal.program_status_changed`, `terminal.program_status_removed`, `terminal.process_changed`, `terminal.child_exited`, `terminal.pwd_changed`, `terminal.bell`, `terminal.title_changed`, and block/window events) with coalesced debounce and a cancellable fallback timer:

- **L1 (`program_status` / OSC 7501)**: Primary source for `idle`, `working`, `blocked` (with `kind`/`msg`), `done`, and `error`. Accepted **only** when the process tree matches a supported agent, preventing spoofed OSC 7501 sequences from plain shells or stale records.
- **L3 (`format` text tail)**: Conservative fallback used only when L1 `records` is empty; never overrides non-empty L1 state (`unknown` if ambiguous).

## Verification

Run `python3 tests/acceptance.py` on macOS with Rex, Git and Python 3.10+ installed. The suite starts a private Rex server with a temporary HOME, config, socket and state directory (copying `rexue.lua`, `rexue_diff*.lua`, `rexue_agents.lua`, `examples/init.lua`, `examples/rexue.toml`, and `tests/driver.lua`). It exercises real Git repositories, real Rex sessions, tabs, splits, Lua block plugins (**Diff** and **Agents**), terminal directories, and fake PTY CLI fixtures (all 6 CLIs, child-subprocess survival, spoofed OSC 7501 rejection, urgency sorting, L1/L3 fusion, lifecycle, narrow/wide `capture`, jump/dismiss/drawer, pixel bee indicators, and teardown). The test driver supplies picker answers and records client selection requests.

For the client check, register all six actions and both plugins (`rexue_diff` and `rexue_agents`) in a test configuration and use a disposable repository containing modified, staged, deleted, renamed, untracked, binary, and CJK-named files plus multi-hunk unchanged stretches.

1. Open **Projects**, select the project, then run **Worktrees → New Worktree**. Check that **← Back to Worktrees** returns without creating a branch or tab. Enter **New Worktree** again and create a checkout. Check the selected tab in the app, its working directory and `git worktree list --porcelain`. Select the checkout again to verify reuse. Delete it through **Worktrees**, verify the completion prompt, and check that the original tab and the branch remain.
2. Run **Diff** inside the repository. Verify the pane opens as a right split with grouped sections (`Staged Changes`, `Changes`, `Untracked Files`), renames formatted as `→ new_name`, and a steady 3-row chrome across mode toggles. Toggle `m` (grouped/combined), `t` (tree/flat), `/` (live filter, then `Esc`), `b` (sidebar), `v` (auto/sbs/unified) and `z` (expand/collapse all folds). Resize below 100 diff columns to verify auto-unified fallback with syntax highlighting, and below 56 columns to verify sidebar auto-hide. Test mouse wheel scrolling and clicking sidebar/diff/overview-rail rows. Invoke **Diff** again to verify focus and refresh reuse.
3. In a wide side-by-side view, check a file with an insertion before a replacement. Verify continuous line numbers, a sloped band joining the offset lines, semantic word highlights, amber conflict markers, overview rail thumb, and accurate `[` / `]` navigation. Press `c` and compare both palettes (and default auto theme switching), including CJK and tab alignment. The bands use terminal block characters, so their edges depend on the client's font and cell size.
4. Open **Agents** in a tab and verify the right split only shows agents in that tab. Run **Agents** again in the same tab and in another tab to confirm repeated invocations always open a new pane. Run **Agents (Session)** to verify all agents in the current session appear with tab labels, and **Agents (All)** to verify agents across sessions appear with session labels and cross-session `Enter` jumping works. With several agents, try 55, 56, 84 and 112 columns and check for one, two, three and four roster columns. Compare the bees in both themes. Navigate across and down, resize with the last member selected and check that Activity and Message follow the selection. Toggle `d` for details, rename the target tab and press `Enter` to jump to it. Use `x` to clear an unread completion or exited error and `q` to close the board.
