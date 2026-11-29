# Configuration

Rexue loads `$XDG_CONFIG_HOME/rexue/rexue.toml`, falling back to `~/.config/rexue/rexue.toml` when `XDG_CONFIG_HOME` is unset or empty. Override with `-C`/`--config-file PATH`. A missing default file uses defaults; an explicit `--config-file` must exist.

Unknown keys warn and are ignored unless `strict_mode = true`; type errors always fail. Paths expand `~` and environment variables, and relative paths/imports resolve from the working directory. See the [editable example](../examples/rexue.toml).

## General settings

| Key | Default | Behavior |
| --- | --- | --- |
| `strict_mode` | `false` | Reject unknown keys. |
| `import` | `[]` | Append `[[session]]`, `[[wildcard]]`, and `[[worktree]]` definitions from exact filenames, in order. No globs, nested imports, or imported globals. |
| `blacklist` | `[]` | Entry-name regexes; `list --blacklisted` shows matches instead. |
| `sort_order` | `[]` | Source order when sessions and agents are requested together (default: `rex`, `agent`). Nested arrays follow listed order. |
| `dir_length` | `1` | Trailing path components in directory names. |
| `git_dir_length` | `1` | Trailing components of the Git naming anchor. |
| `git_namer_use_worktree_root` | `false` | Use the checkout root as the Git naming anchor. |
| `separator_aware` | `false` | Rank picker name segments separately. |

Naming lengths `≤ 0` normalize to `1`. `[[name_substitution]]` applies nonempty `find` → `replace` before naming; `regex = true` enables regex matching (default: `false`).

## Sessions and startup

Each `[[session]]` requires a unique nonempty `name` and a nonempty `path`. Definitions supply `connect` targets, metadata for matching live sessions, and Git repository paths for the main picker.

| Optional field | Behavior |
| --- | --- |
| `startup_command` | Shell command run when creating a new session. |
| `startup_script` | Shell text or an existing file relative to the session directory; overrides `startup_command` in its layer. |
| `preview_command` | Directory preview command; empty output falls back to a directory listing. |
| `disable_startup_command` | Suppress default startup fallback (explicit session startup still runs). Default: `false`. |
| `alias` | Unique alias, compared using Unicode simple case folding. |
| `alias_auto_connect` | Auto-connect an exact alias outside alias-filter mode. Default: `false`. |
| `icon` | Custom picker icon; falls back to the matching wildcard. |

`[default_session]` supplies `startup_command`, `startup_script`, `preview_command`, and `disable_startup_command`. `[[wildcard]]` accepts the same fields plus `pattern` and `icon` (first match wins). Patterns support component-local `*`, `?`, character classes (`[a-z]`, `[^x]`), and backslash escapes; a trailing `/**` matches descendants of its literal prefix, excluding the prefix itself.

**Resolution rules:**
- **Startup**: Takes the first nonempty layer: `connect --command` → session → enabled wildcard → enabled defaults. Scripts override commands within each layer; empty values fall through. A wildcard disable skips its startup and, without an explicit session, suppresses defaults. A session disable controls its default fallback; a default disable suppresses default startup globally. Reconnecting never reruns startup.
- **Preview**: Takes the first nonempty session, wildcard, or default command. Startup and preview scripts run via `sh`; `{}` passes the session path as data, preserving spaces and shell punctuation. Live previews capture the focused terminal of a session's active tab, a selected tab's focused terminal, or the selected pane.

## Worktrees

`[[worktree]]` registers a repository with a required `path` and optional `icon` (paths must be unique after normalization). Worktree commands use the system `git` and work on the current checkout or `--path` without registration. Existing checkouts—including detached checkouts and those created by other tools—open at their registered paths.

- **`create <branch>`**: Starts a new branch at the selected checkout's `HEAD` (override with `--base REF`) at `.worktrees/<branch>` under the main checkout (or the bare repository directory). In repositories with a main checkout, Rexue excludes `/.worktrees/` via Git's `info/exclude`. If `git init --separate-git-dir` prevents Git from identifying the main checkout from a linked one, pass `--path <main-checkout>` or set `core.worktree`. Git runs its configured hooks; if a `post-checkout` hook fails after registration, `worktree list` still shows the path and `connect` can reopen it.
- **`connect [target]`**: Opens the checkout containing the current directory or `--path`. With a branch argument, reuses the registered checkout, creates one for an existing local branch, or creates a tracking branch when exactly one remote matches in local Git refs.
- **`remove <target>`**: Keeps the branch by default (`--no-delete-branch`). `--force` discards uncommitted work; `-D` / `--force-delete` also deletes the local branch. After Git removes the checkout, Rexue closes its associated sessions, tabs, panes, and agents (matched by current directory or recorded connection path, including subdirectories and symlinks).
  - If Git refuses to remove the checkout, sessions stay open. If `-D` removes the checkout but branch deletion fails, sessions still close and the branch error is reported (`remove --json` includes `branch_outcome`).
  - **Handoff**: If the launching session belongs to the removed checkout, Rexue switches to the first available worktree in picker order, otherwise the first unrelated live session (excluding any session scheduled to close), closing the launcher last after picker teardown. Switch failures preserve sessions; close failures report the full session ID.
- **Empty picker**: Keeps the picker open with `Not a Git repository or no worktrees found` and any error; refresh, create, and cancel remain available.

## Picker settings

Requires fzf **0.63+**. `[tui]` applies to both session and worktree pickers:

| Key | Default | Behavior |
| --- | --- | --- |
| `show_icons` | `true` | Show source, custom, tab, and agent status-heading icons, plus pane program icons after session/worktree titles. |
| `show_tabs` | `false` | Group panes under selectable tab rows between sessions and panes. |
| `expand_all_on_start` | unset | Default: only panes start folded. `true` expands every branch; `false` collapses every branch and selects the current project. Applies once on open. |
| `prompt` | `"> "` | Empty configuration uses the default. |
| `placeholder` | `"Filter Sessions..."` | Empty uses the default; worktree picker uses `"Filter worktrees..."` unless customized. |
| `pointer` | `"> "` | Empty or wider than two terminal cells uses the default. |
| `alias_filter_prefix` | `"/"` | One non-whitespace character; empty disables alias filtering. |
| `alias_auto_connect_delay` | `"150ms"` | Empty uses the default; `≤ 0` connects immediately. Supports `ns`, `us`/`µs`/`μs`, `ms`, `s`, `m`, `h`, fractions, and combinations. |
| `preview` | `false` | Initial preview visibility. |
| `preview_width` | `60` | Percentage clamped to `10–90`; `≤ 0` uses `60`. |
| `preview_min_width` | `100` | Minimum terminal width for preview; `≤ 0` uses `100`. |
| `preview_border` | `"line"` | `none`, `line`, `thick`, `double`; unknown uses `line`. |

**CLI overrides**: `--focus-pane`, `--icons`, `--separator-aware`, `--prompt`, `--placeholder`, `--query`, `--preview`, `--no-preview`, `--no-alias-auto`. Boolean flags use `=`, e.g., `--icons=false` (`--no-preview` wins). CLI prompt/placeholder values may be empty. The worktree picker supports `--icons`, `--prompt`, `--placeholder`, and `--query`.

### Grouping and navigation

- **Project grouping**: Live sessions group by project directory (`~` for home, absolute path outside home). A Git repository and its linked worktrees share one project (discovered from live sessions, `[[session]]`, and `[[worktree]]`). Recorded connection directories take precedence over active terminal directories. Non-Git directories form separate projects; sessions without a known directory share `Other sessions`.
- **Rows & selection**: Live sessions each get a row; Git supplies rows for remaining checkouts (Enter opens them). By default, projects start expanded, panes start folded, and session/worktree titles show pane program icons in tab/pane order. Rename and close act on live session rows; use `worktree picker` to remove checkouts.
- **Navigation & search**: `Enter` toggles a project or focuses the selected session/tab/pane. `Ctrl+Alt+L` expands or enters the first child; `Ctrl+Alt+H` collapses or returns to the parent. Search reaches into collapsed branches and shows matching ancestors; clearing the query restores the browsing expansion state. Session, app, pane number, and tab context remain searchable.
- **Focus preservation**: `--focus-pane BLOCK_ID` preserves the invoking pane's identity for the current-item marker and agent picker, while a floating picker excludes its own temporary pane and stays one-per-tab. Worktree pickers select the checkout for the current directory or `--path` (otherwise the first row). Initial focus applies once; prefilled queries keep normal search ordering.

### Display, icons, and colors

- **Titles**: Tabs use their custom name, then the focused terminal's title, then its pane label (live agent titles are appended once per tab; unnamed agent tabs without a title use the app name). Tab and pane titles replace `|` with spaces, collapse adjacent spaces, keep the first word at normal brightness, and dim the rest. Empty/unavailable pane titles fall back to the foreground program name (`script` → `argv0` → executable), then pane label. Pane rows omit the app/pane-number prefix and session suffix, and append agent status: `[•••]` (working), `[Blocked]`, `[Done]`, `[Failed]` (idle and running omit labels).
- **Icons**: Sessions default to `` and tabs share ``. In Rex, panes show the detected agent's brand icon (Antigravity, Aider, Claude Code, Copilot CLI, Grok) or bundled Rex program artwork (`shell.png` for zsh/unknown). `NO_COLOR` and non-Rex terminals use character fallbacks; `show_icons = false` hides all source and icon glyphs. `[icons.SOURCE]` configures `icon` and `color` (`black`, `red`, `green`, `yellow`, `blue`, `magenta`, `cyan`, `white`, optional `bright-`, or `gray`/`grey`) for `agent`, `rex`, `config`, `directory`, `worktree`. Priority: session → repository → wildcard → source.
- **Current-item marker & truncation**: A bold green `` follows the current item's text with two spaces (and marks the current checkout in worktree pickers), staying visible during navigation, filtering, and `show_icons = false`. Long rows truncate with an ellipsis while reserving space for the marker.
- **Colors**: Pickers and dialogs default to fzf's 16-color terminal-palette scheme so colors follow live light/dark theme changes. Custom `--color` and `--no-color` are inherited from `FZF_DEFAULT_OPTS_FILE` then `FZF_DEFAULT_OPTS`; other global fzf options are ignored. `NO_COLOR` keeps monochrome defaults.

### Modes (`@`, `/`, `#`)

- **Agent view (`@`)**: Toggles a grouped tree of agent panes under Nerd Font status headings: Working (``), Blocked (``), Failed (``), Done (``), Idle (``), and Running (``). Empty groups are hidden; `show_icons = false` hides heading icons. Headings are display-only (skipped by navigation; double-clicking never connects). Counts and `#` numbering include agents only. Filtering preserves groups and query text; press `@` again (or customize `tui.keybindings.toggle_agents`) to restore the full list.
- **Alias filter (`/`)**: Filters live session aliases and auto-connects an exact match after `alias_auto_connect_delay`. Outside this mode, auto-connect requires `alias_auto_connect = true`. Prefilled queries never auto-connect.
- **Numbered selection (`#`)**: Starts numbered row selection unless `#` is configured as `alias_filter_prefix`.

*(These modes do not apply to the worktree picker.)*

### Keybindings

`[tui.keybindings]` maps each action to an array of keys. Omit an action to keep defaults, provide an array to replace them, or use `[]` to disable it. Headers and prompts display the first shortcut for each enabled action.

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
| `toggle_agents` | `@` | Session picker: toggle agent view, preserving query. |
| `expand` / `collapse` | `ctrl-alt-l` / `ctrl-alt-h` | Session picker: expand/enter first child or collapse/go to parent. |
| `rename` | `ctrl-r` | Live sessions. |
| `remove` | `ctrl-x` | Close live session (main picker) or remove checkout (worktree picker), with confirmation. |
| `refresh` | `ctrl-r` | Worktree picker. |
| `create_worktree` | `ctrl-w` | Worktree picker (including empty results). |
| `select_1` … `select_9` | `1` … `9` | Select numbered row in `#` mode; otherwise insert digit. |
| `confirm_yes` / `confirm_no` | `y` / `n`, `q` | Removal confirmation. |
| `confirm_up` / `confirm_down` | `up`, `ctrl-k`, `ctrl-p`, `left`, `btab` / `down`, `ctrl-j`, `ctrl-n`, `right`, `tab` | Removal confirmation. |

Valid keys include `enter`, `esc`, `tab`, `space`, arrow keys, `page-down`, `f1`–`f12`, `ctrl-a`–`ctrl-z`, `alt-r`, modified navigation (`ctrl-up`), and single printable characters (excluding `: , + ( ) [ ] { } \`). Names are case-sensitive (`return`/`ctrl-m`, `shift-tab`, `pgup`, and `pgdn` normalize before validation). Both extended keyboard reports and legacy Escape-prefixed control bytes are accepted for `ctrl-alt-l` and `ctrl-alt-h`.

Invalid keys or duplicate bindings within the same context fail loading (separate contexts may share keys). Disabling a printable shortcut restores text input for that key. Launch shortcuts belong in [Rex's `init.lua`](../README.md#configure).
