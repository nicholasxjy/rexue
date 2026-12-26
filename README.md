# Rexue

Open a Git project in a new Rex session, manage its worktrees in tabs, and monitor active AI agent panes in a live side panel. Rexue adds **Projects**, **Worktrees**, and **Agents** to the Rex Command Palette.

Rexue runs as two Lua files (`rexue.lua` and `rexue_agents.lua`) in Rex. **Projects** and **Worktrees** need Git on the local Rex server's PATH and a Rex client with [Custom UI](https://www.superlogical.com/rex/docs/customize/custom-ui). **Agents** additionally needs Rex `1.1.0-preview.4`+ (`rex.plugin`, `rex.block_type`, and `rex.tui`). Tested on macOS with Rex Server `1.1.0-preview.4` (API revision 69), Rex for Mac `1.0.2-snapshot.2516`, and Git `2.98.0`. Older Rex builds may lack these APIs.

## Install

From this checkout, copy the modules and initial settings beside Rex's `init.lua`. The commands below use the default config directory and preserve existing settings. If you use `REX_CONFIG`, use its parent directory instead.

```sh
dir="${XDG_CONFIG_HOME:-$HOME/.config}/rex"
mkdir -p "$dir"
cp rexue.lua rexue_agents.lua "$dir/"
cp -n examples/rexue.toml "$dir/"
```

Add the following to `init.lua` once. If the file doesn't exist, copy [examples/init.lua](examples/init.lua) to `$dir/init.lua`.

```lua
do
  local dir = rex.fs.script_dir()
  dofile(dir .. "/rexue.lua")(dir .. "/rexue.toml")
end
```

Run `rex config check` and then `rex config reload`. Open the Command Palette from the Rex tab bar and search for **Projects**, **Worktrees**, or **Agents** in the Rexue category. To find your shortcut, look for `client.palette.toggle` in `rex keymap`. The action names for custom bindings are `rexue_projects`, `rexue_worktrees`, and `rexue_agents`.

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

## Agents

Run **Agents** (`rexue_agents`) to open a live dashboard (`rexue.agents.view`, registered via `rex.plugin` from `rexue_agents.lua`) tracking AI coding CLIs in the current session.

- **Open behavior**: Singleton per session. First open creates a **right split pane** in the current tab (falling back to a new tab if invoked without a splittable block). Running **Agents** again focuses and selects the existing panel.
- **Sort order**: Flat urgency order: `blocked` > `error` > `working` > `done` > `idle` > `unknown`, ties broken by `updated_at` descending, then full `block_id` ascending.
- **Lifecycle**: `done` stays visible with an unread badge until you jump to it (`Enter`) or dismiss it (`x`). Normal exit (back to shell or pane closed) removes the row automatically. Exiting in `error` state or with a non-zero exit code keeps a dismissible error entry until cleared with `x` (bounded cap).
- **Keys**:
  - `j` / `k` or Arrow keys: move selection (tracked by full `block_id` across redraws)
  - `Enter`: recheck live `rex.session.view`, clear unread state, and focus/select the target pane while keeping the Agents panel open (vanished panes are handled safely)
  - `d`: toggle the bottom detail drawer (full `msg`, `kind`, `agent`, `tab`, `cwd`, `pid`, `block_id`, signal source `L1`/`L3`)
  - `x`: dismiss the selected unread `done` or exited `error` entry
  - `r`: refresh immediately
  - `q`: close the Agents block
- **Adaptive layout**: Header shows `Agents` and live counts (`needs action · working · idle`). Each row includes a colorful half-block pixel bee indicator whose pose and palette reflect the agent's state (`working` flaps wings with a spark, `blocked` pulses alert wings/`!`, `error`/`exited` flips red with drooped wings, `done` raises blue V-wings with `✓`/unread `●`, `idle` rests lower with `z`, and `unknown` dims with `?`). A lightweight animation timer runs only while an agent is `working` or `blocked`. Narrow splits (`<60` cols) render single-line rows with a compact 3×1 mini-bee and compact hints. Wide splits/tabs (`>=60` cols) render compact two-line Swarm-Board rows with a 6×2 bee (line 1: status badge, agent, tab label, `kind` pill, unread dot, right-aligned age; line 2: activity/action summary and `cwd_base · tab · L1/L3`). Empty sessions show the resting bee beside `No running agents in this session`.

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

Run `python3 tests/acceptance.py` on macOS with Rex, Git and Python 3.10+ installed. The suite starts a private Rex server with a temporary HOME, config, socket and state directory (copying `rexue.lua`, `rexue_agents.lua`, `examples/init.lua`, `examples/rexue.toml`, and `tests/driver.lua`). It exercises real Git repositories, real Rex sessions/tabs/splits, the **Agents** block plugin (`rexue.agents.view`), fake PTY CLI fixtures (all 6 CLIs, child-subprocess survival, spoofed OSC 7501 rejection, urgency sorting, L1/L3 fusion, lifecycle, narrow/wide `capture`, jump/dismiss/drawer, and teardown). The test driver supplies picker answers and records client selection requests.

For the native client check, register all three actions in a test configuration and use a disposable repository:

1. **Projects & Worktrees**: Open **Projects**, select the project, then run **Worktrees → New Worktree**. Check that **← Back to Worktrees** returns without creating a branch or tab. Enter **New Worktree** again and create a checkout. Check the selected tab in the app, its working directory and `git worktree list --porcelain`. Select the checkout again to verify reuse. Delete it through **Worktrees**, verify the completion prompt, and check that the original tab and the branch remain.
2. **Agents**: Open **Agents** in a tab and confirm it opens as a right split pane; invoke **Agents** again from another tab and confirm singleton reuse/selection. Resize between `<60` and `>=60` columns to verify single-line vs. two-line layout and immediate live redraw (`b:redraw()` flushing). Rename a tab, press `Enter` on an agent row to confirm `focus_block` switches the visible tab to the renamed tab while keeping the Agents panel open (block plugins cannot call `client.perform` directly in Rex `1.1.0-preview.4`), toggle `d` for details, dismiss a `done`/exited-`error` row with `x`, and close with `q`.
