# Rexue

Open a Git project in a new Rex session and manage its worktrees in tabs. Rexue adds **Projects** and **Worktrees** to the Rex Command Palette.

Rexue runs as one Lua file in Rex. It needs Git on the local Rex server's PATH and a Rex client with [Custom UI](https://www.superlogical.com/rex/docs/customize/custom-ui). Tested on macOS with Rex Server 1.1.0-preview.2, Rex for Mac 1.0.2-snapshot.2516 and Git 2.98.0. This version uses `rex.fs`, `rex.exec.start` and the native picker. Older Rex builds may lack these APIs.

## Install

From this checkout, copy the module and initial settings beside Rex's `init.lua`. The commands below use the default config directory and preserve existing settings. If you use `REX_CONFIG`, use its parent directory instead.

```sh
dir="${XDG_CONFIG_HOME:-$HOME/.config}/rex"
mkdir -p "$dir"
cp rexue.lua "$dir/"
cp -n examples/rexue.toml "$dir/"
```

Add the following to `init.lua` once. If the file doesn't exist, copy [examples/init.lua](examples/init.lua) to `$dir/init.lua`.

```lua
do
  local dir = rex.fs.script_dir()
  dofile(dir .. "/rexue.lua")(dir .. "/rexue.toml")
end
```

Run `rex config check` and then `rex config reload`. Open the Command Palette from the Rex tab bar and search for **Projects** or **Worktrees** in the Rexue category. To find your shortcut, look for `client.palette.toggle` in `rex keymap`. The action names for custom bindings are `rexue_projects` and `rexue_worktrees`.

When upgrading from the old command-line tool, remove its picker bindings and use the new settings below. The two actions need no separate executable. To uninstall, remove the registration block and reload the config. Existing checkouts and branches stay in place.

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

## Verification

Run `python3 tests/acceptance.py` on macOS with Rex, Git and Python 3.10+ installed. The suite starts a private Rex server with a temporary HOME, config, socket and state directory. It exercises real Git repositories and real Rex sessions, tabs and terminal directories. The test driver supplies picker answers and records client selection requests.

For the client check, register the two actions in a test configuration and use a disposable repository. Open **Projects**, select the project, then run **Worktrees → New Worktree**. Check that **← Back to Worktrees** returns without creating a branch or tab. Enter **New Worktree** again and create a checkout. Check the selected tab in the app, its working directory and `git worktree list --porcelain`. Select the checkout again to verify reuse. Delete it through **Worktrees**, verify the completion prompt, and check that the original tab and the branch remain.
