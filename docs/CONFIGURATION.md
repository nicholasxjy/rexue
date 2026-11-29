# Configuration

Rexue loads `$XDG_CONFIG_HOME/rexue/rexue.toml`, falling back to `~/.config/rexue/rexue.toml` when XDG_CONFIG_HOME is unset or empty. Override with `-C/--config-file PATH`. A missing default file uses defaults; an explicit file must exist.

Unknown keys warn and are ignored unless `strict_mode = true`; type errors always fail. Paths expand `~` and environment variables. Relative paths and imports resolve from the working directory. See the [editable example](../examples/rexue.toml).

## General settings

| Key | Default | Behavior |
| --- | --- | --- |
| `strict_mode` | `false` | Reject unknown keys. |
| `import` | `[]` | Append session, wildcard and worktree definitions from exact filenames, in order. No globs, nested imports or imported globals. |
| `blacklist` | `[]` | Entry-name regexes; `list --blacklisted` shows matches instead. |
| `sort_order` | `[]` | Source order when sessions and agents are requested together; default: `rex`, `agent`. Nested arrays follow their listed order. |
| `dir_length` | `1` | Trailing path components in directory names. |
| `git_dir_length` | `1` | Trailing components of the Git naming anchor. |
| `git_namer_use_worktree_root` | `false` | Use the checkout root as the Git naming anchor. |
| `separator_aware` | `false` | Rank picker name segments separately. |

Naming lengths ≤0 become 1. `[[name_substitution]]` applies nonempty `find` → `replace` before naming; `regex = true` enables regex matching (default: `false`).

## Sessions and startup

Each `[[session]]` requires a unique nonempty `name` and a nonempty `path`. Definitions provide `connect` targets, metadata for matching live sessions and Git repository paths for the main picker.

| Optional field | Behavior |
| --- | --- |
| `startup_command` | Shell command for a new session. |
| `startup_script` | Shell text or an existing file relative to the session directory; overrides the command in its layer. |
| `preview_command` | Directory preview; empty output falls back to a directory listing. |
| `disable_startup_command` | Suppress default startup fallback; explicit session startup still runs. Default: `false`. |
| `alias` | Unique alias, compared using Unicode simple case folding. |
| `alias_auto_connect` | Auto-connect an exact alias outside alias-filter mode. Default: `false`. |
| `icon` | Custom picker icon; falls back to the matching wildcard. |

`[default_session]` supplies startup, preview and disable settings. `[[wildcard]]` accepts these settings plus `pattern` and `icon`; the first match wins. Patterns support component-local `*`, `?`, classes (`[a-z]`, `[^x]`) and backslash escapes. A trailing `/**` matches descendants of its literal prefix, excluding that prefix.

Startup takes the first nonempty layer: `connect --command` → session → enabled wildcard → enabled defaults. Scripts take precedence over commands within each layer; empty values fall through. A wildcard disable skips its startup and, without an explicit session, suppresses defaults. A session disable controls its default fallback; a default disable suppresses default startup globally. Reconnecting never reruns startup.

Preview takes the first nonempty session, wildcard or default command. Startup/preview scripts run through `sh`; `{}` passes the session path as data, preserving spaces and shell punctuation. Live previews capture the focused terminal of a session's active tab, a selected tab's focused terminal, or the exact selected pane.

## Worktrees

`[[worktree]]` registers a repository with a required `path` and optional `icon`. Paths must be unique after normalization. Worktree commands use the current checkout or `--path` without registration.

Worktree commands use the system `git`. Existing checkouts, including detached checkouts and those created by other tools, open at their registered paths.

`create feature/login` starts a new branch at the selected checkout’s `HEAD` (override with `--base REF`) and places it at `.worktrees/feature/login` under the main checkout. A bare repository uses its own directory as the root for `.worktrees/`. In a repository with a main checkout, Rexue locally excludes `/.worktrees/` through Git’s `info/exclude`. If `git init --separate-git-dir` placed the metadata elsewhere and Git cannot identify the main checkout from a linked one, run `create --path <main-checkout> <branch>` or configure Git’s `core.worktree`.

Git runs its configured hooks. If a `post-checkout` hook fails after Git registers a checkout, `worktree list` shows its path and `connect` can reopen it. Worktrunk templates, approvals, hooks and PR/MR shortcuts are no longer used.

`connect` opens the checkout containing the current directory or `--path`. With a branch argument it reuses the registered checkout, creates one for an existing local branch, or creates a tracking branch when exactly one remote matches in the local Git refs. `create` is the command for a new branch.

`remove` keeps the branch by default (`--no-delete-branch`). `--force` permits discarding uncommitted work in the checkout. `-D` or `--force-delete` also deletes the local branch. After Git removes a checkout, Rexue closes its associated sessions, tabs, panes and agents. Ownership follows current directories or recorded connection paths, including subdirectories and symlinks, regardless of names or picker visibility. If Git refuses to remove the checkout, the sessions stay open. If `-D` removes the checkout but Git rejects the branch deletion, Rexue closes the associated sessions and reports the branch error. `remove --json` includes the `branch_outcome`.

If the launching session belongs to the removed checkout, Rexue switches to the first available worktree in picker order, otherwise the first unrelated live session. A session scheduled to close is ineligible for the handoff, even if its terminal has moved to the destination. It closes associated sessions, with the launcher last and after picker teardown. With no destination, it closes them without switching. Switch failures preserve sessions; close failures report the full session ID.

An empty or failed worktree list keeps the picker open with `Not a Git repository or no worktrees found` and any error. Refresh retries; create and cancel remain available with no rows or matches.

## Picker settings

The main picker groups live sessions by project. Each project heading shows its directory path, using `~` for the home directory (for example `~/.pi` or `~/Projects/app`). Directories outside the home directory show their absolute path. A Git repository and its linked worktrees share one project. The picker discovers repositories from live sessions and the paths in `[[session]]` and `[[worktree]]`. Each live session gets its own row, including sessions that share a checkout. Git supplies rows for the remaining checkouts. Enter on one of those rows opens the checkout. For project membership, the session’s recorded connection directory takes precedence over its active terminal directory. Non-Git directories each form a project. Sessions without a known directory share an `Other sessions` group.

By default the session tree shows projects, sessions and worktrees, with the current session selected. Panes start folded, including under visible tabs when `show_tabs = true`. Each session or worktree title is followed by its pane icons in tab and pane order, including repeated programs. The icons stay visible when the panes expand. Set `expand_all_on_start = true` in `[tui]` to expand every branch, or `false` to collapse every branch and select the current project. The setting applies once when the picker opens. Enter toggles a project or focuses the selected session, tab or pane. Ctrl+Alt+L expands a row or moves to its first child. Ctrl+Alt+H collapses a row or moves to its parent. Backspace deletes a character from the search query. Searching includes collapsed branches and shows the ancestors of each match. Clearing the query restores the browsing expansion state. Panes appear directly beneath their session by default. Set `[tui].show_tabs = true` to group them under selectable tab rows. `list` continues to list live sessions and `picker --agents` lists agent panes. Rename and close act on live session rows. Use `worktree picker` to remove a checkout. Pane rows show their terminal title followed by agent state. Session, app, pane number and tab context remain searchable.

Tabs use a custom name, otherwise the focused terminal's title, then its pane label. Live agent titles are appended once per tab; an unnamed agent tab without a title uses its app name. Tab and pane titles replace `|` separators with spaces and collapse adjacent spaces. Their first word stays at normal brightness; the remaining text is dimmed. Unavailable pane titles, whitespace-only titles and titles without visible non-whitespace content after display cleaning fall back to the foreground program name, then the pane label. Program names use the script, argv0 or executable name, in that order. Session rows default to the terminal icon (``); tabs share the Rex icon (``), regardless of the program or agents inside. Custom session/source icons still take precedence. In Rex, pane rows show the detected agent’s brand icon, including Antigravity (`agy` or `antigravity`), Aider, Claude Code, Copilot CLI and Grok. Other programs use their bundled Rex artwork. Zsh and unknown programs use Rex’s default terminal artwork. `NO_COLOR` and other terminals use the existing character fallback for panes. `show_icons = false` disables both image and character source icons. List rows use spaced icons and a theme-aware highlight across the current row. The fzf layout is retained; content and layout differences from Rex's native picker are accepted. Both pickers and their dialogs default to fzf’s 16-color scheme, using the terminal palette so colors follow live dark/light theme changes. Custom `--color` and `--no-color` settings are inherited from `FZF_DEFAULT_OPTS_FILE`, then `FZF_DEFAULT_OPTS` in fzf’s usual order. Selected-row colors follow that scheme, with dedicated foreground colors for source icons and the current-item marker; `NO_COLOR` keeps fzf’s monochrome default. Other global fzf options are ignored to preserve the picker’s input/output protocol and configured actions. Tree connectors, aliases, worktree paths and agent states are subdued; configured icon colors remain in use for character fallbacks. Pane rows omit the app/pane-number prefix and session suffix from their visible title. Agent pane titles show `[•••]` while working, `[Blocked]` when blocked, `[Done]` on completion, and `[Failed]` on error. Idle and running panes omit the status label. Search uses both the complete original name and pane title. A bold, terminal-palette green Nerd Font checkmark (``) follows the current item's text with two spaces and identifies the current pane or its nearest visible ancestor. Worktree pickers mark the current checkout. The marker stays on that target while navigating or filtering, including prefilled queries, and remains visible when source icons are disabled. Long rows keep their beginning and use an ellipsis, reserving space for the current-item marker. Native rounded selection backgrounds, proportional typography, right-aligned status pills and elapsed status time are not reproduced by the current fzf renderer. Terminal fonts and cell geometry determine the exact appearance.

`--focus-pane BLOCK_ID` preserves the invoking pane's identity for the current-item marker and agent picker. A floating picker excludes its own temporary pane. The floating shortcut keeps one session picker per tab: invoking it again focuses the existing picker; closing it permits reopening. Worktree pickers select the checkout containing the current directory or `--path`, including subdirectories and symlinks, otherwise the first row. Initial focus applies once; a prefilled query keeps normal search ordering.

Requires fzf **0.63+**. `[tui]` applies to both pickers:

| Key | Default | Behavior |
| --- | --- | --- |
| `show_icons` | `true` | Show source, custom, tab and agent status-heading icons, plus the pane program icons after session and worktree titles. |
| `show_tabs` | `false` | Set to `true` to show tabs between sessions and panes. |
| `expand_all_on_start` | unset | Only panes start folded. `true` expands every branch. `false` collapses every branch. |
| `prompt` | `"> "` | Empty configuration uses the default. |
| `placeholder` | `"Filter Sessions..."` | Empty uses the default; worktrees use `"Filter worktrees..."` unless customized. |
| `pointer` | `"> "` | Empty or wider than two terminal cells uses the default. |
| `alias_filter_prefix` | `"/"` | One non-whitespace character; empty disables alias filtering. |
| `alias_auto_connect_delay` | `"150ms"` | Empty uses the default; ≤0 connects immediately. Supports ns, us/µs/μs, ms, s, m, h, fractions and combinations. |
| `preview` | `false` | Initial preview visibility. |
| `preview_width` | `60` | Percentage clamped to 10–90; ≤0 uses 60. |
| `preview_min_width` | `100` | Minimum terminal width for preview; ≤0 uses 100. |
| `preview_border` | `"line"` | `none`, `line`, `thick`, `double`; unknown uses `line`. |

CLI overrides: `--focus-pane`, `--icons`, `--separator-aware`, `--prompt`, `--placeholder`, `--query`, `--preview`, `--no-preview`, `--no-alias-auto`. Boolean values use `=`, e.g. `--icons=false`; `--no-preview` wins. CLI prompt/placeholder values may be empty. Worktree picker supports icons, prompt, placeholder and query overrides.

In the session picker, `@` toggles a tree of agent panes under Rex program status headings in this order: Working, Blocked, Failed (`error`), Done, Idle, then Running (live agents without reported status). Headings use Nerd Font icons: `` Working, `` Blocked, `` Failed, `` Done, `` Idle and `` Running; `show_icons = false` hides them. Each heading is a tree root with agent children using the same subdued `├──` / `└──` connectors as the session tree. Empty groups are hidden. Filtering preserves the groups and fuzzy ranking within each group, recalculating the last child in each group; headings are separate display-only rows without selection highlighting. Navigation skips headings, clicking a heading moves focus to an agent, and double-clicking a heading never connects. Counts and `#` numbering include agents only. The current search is preserved; press `@` again to restore the full list. Change or disable this shortcut with `tui.keybindings.toggle_agents`. `/` filters aliases of live sessions and auto-connects an exact alias after typing. Outside this mode, auto-connect requires `alias_auto_connect = true`. Prefilled queries never auto-connect. `#` starts numbered selection unless it is the alias prefix. These modes do not apply to worktree pickers.

`[icons.SOURCE]` accepts `icon` and `color` for `agent`, `rex`, `config`, `directory`, `worktree`. Colors: black, red, green, yellow, blue, magenta, cyan, white, optional `bright-`, or gray/grey. For session/source rows and character fallbacks, custom icons take priority: session → repository → wildcard → source. Native program artwork keeps its original colors.

### Keybindings

`[tui.keybindings]` maps each action to an array of keys. Omit the action to keep its defaults, supply an array to replace them, or use `[]` to disable it. Headers and prompts show the first shortcut for each enabled action.

```toml
[tui.keybindings]
rename = ["ctrl-r", "alt-r", "f2"]
toggle_preview = ["alt-o"]
select_2 = ["2", "alt-2"]
```

| Action | Defaults | Context |
| --- | --- | --- |
| `accept` | `enter`, `double-click` | Connect or submit text/confirmation. |
| `cancel` | `esc`, `ctrl-c`, `ctrl-g`, `ctrl-q` | Both pickers and dialogs. |
| `up` / `down` | `up`, `ctrl-k`, `ctrl-p` / `down`, `ctrl-j`, `ctrl-n` | Both pickers. |
| `half_page_up` / `half_page_down` | `ctrl-u` / `ctrl-d` | Both pickers. |
| `toggle_preview` | `ctrl-o` | Both pickers. |
| `toggle_agents` | `@` | Session picker: toggle between agent panes and the full list, keeping the current search. |
| `expand` / `collapse` | `ctrl-alt-l` / `ctrl-alt-h` | Session picker. Expand or enter the first child, collapse or return to the parent. |
| `rename` | `ctrl-r` | Live sessions. |
| `remove` | `ctrl-x` | Close the selected live session in the main picker. Remove a checkout in the dedicated worktree picker. Both ask for confirmation. |
| `refresh` | `ctrl-r` | Worktree picker. |
| `create_worktree` | `ctrl-w` | Worktree picker, including empty results. |
| `select_1` … `select_9` | `1` … `9` | Select a numbered row in `#` mode; otherwise insert the digit. |
| `confirm_yes` / `confirm_no` | `y` / `n`, `q` | Confirm / cancel removal. |
| `confirm_up` / `confirm_down` | `up`, `ctrl-k`, `ctrl-p`, `left`, `btab` / `down`, `ctrl-j`, `ctrl-n`, `right`, `tab` | Removal confirmation. |

Keys include `enter`, `esc`, `tab`, `space`, arrows, `page-down`, `f1`–`f12`, `ctrl-a`–`ctrl-z`, `alt-r` and modified navigation (`ctrl-up`). Single printable characters are allowed except `: , + ( ) [ ] { }` and backslash. Names are case-sensitive; `return`/`ctrl-m`, `shift-tab`, `pgup` and `pgdn` normalize before validation.

Rexue accepts both extended keyboard reports and legacy Escape-prefixed control bytes for `ctrl-alt-l` and `ctrl-alt-h`.

Invalid keys or duplicate assignments in one context fail loading. Reassign a key by replacing/disabling its previous action; separate contexts may share keys. Removing a printable shortcut restores text input for that key. Other fzf editing/mouse bindings remain available. Launch shortcuts belong in [Rex's `init.lua`](../README.md#configure).
