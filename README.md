# rexue

An **fzf picker for Rex sessions, coding agents and Git worktrees**. Connect to a project once; later visits reuse its session. Verified on macOS.

## Demo

![Rex session picker](assets/s.png)

## Install

Install and open [Rex](https://www.superlogical.com/rex/docs/installation), then run inside a Rex terminal:

```sh
brew install rust fzf
cargo install --locked rexue
```

Requires Rust **1.90+**, fzf **0.63+** and a C compiler. On macOS, `xcode-select --install` installs missing compiler tools. If `rexue` is not found, add `export PATH="$HOME/.cargo/bin:$PATH"` to `~/.zshrc` and reopen the terminal.

Worktree commands use `git` from `PATH`. On macOS, `brew install git` installs it.

For a local checkout, use `cargo install --locked --path .`.

## Use

```sh
rexue                        # Open the picker.
rexue list                   # List live sessions.
rexue list --agents          # List running agents.
rexue connect ~/Projects/app # Create or reuse a session.
rexue connect app            # Resolve a session name or configured alias.
rexue last                   # Return to the previous session.
```

The picker groups sessions and worktrees by project. Projects start expanded. Sessions and worktrees show one program icon per pane after their titles, with the panes themselves folded. The current session starts selected. Set `[tui].show_tabs = true` to show tab rows with their panes folded. Set `[tui].expand_all_on_start` to `true` to expand every branch or `false` to collapse every branch. Search reaches inside collapsed projects and shows each match in context. `picker --agents` shows a flat agent list. [Picker settings](docs/CONFIGURATION.md#picker-settings)

**Enter** toggles a project, opens a worktree, or focuses a session, tab or pane. **Ctrl+Alt+L** expands or enters a branch, and **Ctrl+Alt+H** collapses it or returns to its parent. **Esc** cancels, **Ctrl+J/K** moves, **Ctrl+O** toggles preview, **@** toggles agent panes, **Ctrl+R** renames a session and **Ctrl+X** closes a session after confirmation. [Keybindings](docs/CONFIGURATION.md#keybindings)

For worktrees, run inside a Git repository or add `--path ~/Projects/app`:

```sh
rexue worktree picker
rexue worktree create feature/widgets
rexue worktree connect feature/widgets
rexue worktree remove feature/widgets
```

Rexue finds existing checkouts through Git. New checkouts live under `.worktrees/<branch>` in the main worktree. Removing a checkout closes its associated Rex sessions and keeps its branch, so `connect` can reopen it later. [Worktree options](docs/CONFIGURATION.md#worktrees)

Select a Rex app with `--client NAME` when several are connected. Use `rexue <command> --help` for options and `rexue completion --help` for supported shells.

## Configure

Configuration is optional. Save this as `~/.config/rexue/rexue.toml`, or `$XDG_CONFIG_HOME/rexue/rexue.toml` if XDG_CONFIG_HOME is nonempty:

```toml
strict_mode = true

[[session]]
name = "app"
path = "~/Projects/app"
alias = "a"

[tui]
preview = true
```

Run `rexue connect a`. Add `startup_command` to run a command on creation, or `[[worktree]]` with a repository `path` to register it for worktree commands. Git repositories from `[[session]]` and `[[worktree]]` also appear in the picker before their first session opens. Override the file with `-C PATH`. See the [editable example](examples/rexue.toml) and [configuration reference](docs/CONFIGURATION.md).

For shortcuts, merge [Alt+S: floating picker](examples/rex-picker-floating.lua) or [Cmd+Shift+P: new tab](examples/rex-picker.lua) into [Rex's `init.lua`](https://www.superlogical.com/rex/docs/customize/config), then run `rex config check && rex config reload`.

## Development

See [Rust checks](docs/VERIFICATION.md#rust-checks), [interactive acceptance](docs/VERIFICATION.md#interactive-picker-acceptance) and [performance measurements](docs/VERIFICATION.md#startup-and-idle-performance).

[MIT license](LICENSE) · [Third-party notices](THIRD_PARTY_LICENSES)
