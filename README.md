# rexue

An **fzf picker for Rex sessions, coding agents, and Git worktrees**. Connect to a project once; later visits reuse its session. Verified on macOS.

![Rex session picker](assets/s.png)

## Install

Install and open [Rex](https://www.superlogical.com/rex/docs/installation), then run inside a Rex terminal:

```sh
brew install rust fzf
cargo install --locked rexue
```

Requires Rust **1.90+**, fzf **0.63+**, and a C compiler (`xcode-select --install` on macOS). Worktree commands also require `git` in `PATH` (`brew install git`).

- If `rexue` is not found, add `export PATH="$HOME/.cargo/bin:$PATH"` to `~/.zshrc` and reopen the terminal.
- To install from a local checkout: `cargo install --locked --path .`.

## Use

```sh
rexue                        # Open the picker
rexue list                   # List live sessions
rexue list --agents          # List running agents
rexue connect ~/Projects/app # Create or reuse a session
rexue connect app            # Resolve a session name or alias
rexue last                   # Return to the previous session
```

### Picker

- **Tree view**: Groups live sessions and worktrees by project (expanded by default, current session selected). Sessions and worktrees display one program icon per pane after their titles, with panes folded. Search reaches inside collapsed branches and shows matches in context.
- **Customization**: Set `[tui].show_tabs = true` to show tab rows, or `[tui].expand_all_on_start` to `true`/`false` to expand/collapse all branches on open. Run `rexue picker --agents` for a flat agent list. See [Picker settings](docs/CONFIGURATION.md#picker-settings).
- **Shortcuts**:
  - `Enter`: toggle project, open worktree, or focus session/tab/pane
  - `Ctrl+Alt+L` / `Ctrl+Alt+H`: expand or enter branch / collapse or return to parent
  - `Ctrl+J` / `Ctrl+K`: move down / up
  - `Ctrl+O`: toggle preview · `@`: toggle agent view · `Ctrl+R`: rename · `Ctrl+X`: close (with confirmation) · `Esc`: cancel
  - See [Keybindings](docs/CONFIGURATION.md#keybindings).

### Worktrees

Run inside a Git repository or pass `--path ~/Projects/app`:

```sh
rexue worktree picker
rexue worktree create feature/widgets
rexue worktree connect feature/widgets
rexue worktree remove feature/widgets
```

Rexue discovers existing checkouts via Git and places new checkouts under `.worktrees/<branch>` in the main worktree. Removing a checkout closes its Rex sessions while keeping the branch so `connect` can reopen it later. See [Worktrees](docs/CONFIGURATION.md#worktrees).

Use `--client NAME` when multiple Rex clients are connected. Run `rexue <command> --help` for options and `rexue completion --help` for shell completions.

## Configure

Configuration is optional. Save to `~/.config/rexue/rexue.toml` (or `$XDG_CONFIG_HOME/rexue/rexue.toml`), or override with `-C PATH`:

```toml
strict_mode = true

[[session]]
name = "app"
path = "~/Projects/app"
alias = "a"

[tui]
preview = true
```

Run `rexue connect a`. Add `startup_command` to run a command on creation, or `[[worktree]]` with a repository `path` to register it for worktree commands. Repositories from `[[session]]` and `[[worktree]]` appear in the picker before their first session opens. See the [example config](examples/rexue.toml) and [configuration reference](docs/CONFIGURATION.md).

For global Rex shortcuts, merge [Alt+S: floating picker](examples/rex-picker-floating.lua) or [Cmd+Shift+P: new tab](examples/rex-picker.lua) into [Rex's `init.lua`](https://www.superlogical.com/rex/docs/customize/config), then run `rex config check && rex config reload`.

## Development

See [Rust checks](docs/VERIFICATION.md#rust-checks), [interactive acceptance](docs/VERIFICATION.md#interactive-picker-acceptance), and [performance measurements](docs/VERIFICATION.md#startup-and-idle-performance).

[MIT license](LICENSE) · [Third-party notices](THIRD_PARTY_LICENSES)
