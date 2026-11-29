# Verification

Run from the repository root on macOS. Script checks require Python 3; picker suites require fzf **0.63+**, and worktree suites require Git. Automated suites use isolated fixtures; app focus, rendering, and shortcuts require live Rex checks.

## Rust checks

```sh
cargo fmt --check
cargo test
cargo clippy --all-targets -- -D warnings
cargo build
```

Build before running script acceptance suites, which execute `target/debug/rexue` directly. [Public contracts](../tests/scope.rs) cover commands, configuration, and examples; [backend tests](../tests/backend.rs) cover session reuse, IDs, agents, previews, startup, and removal.

## Interactive picker acceptance

```sh
python3 scripts/pty_smoke.py --binary target/debug/rexue
python3 scripts/worktree_removal_smoke.py --binary target/debug/rexue
```

- `pty_smoke.py`: Runs real fzf in a PTY to verify default pane folding, program icons, expanded/collapsed startup, manual folds, nested search selection, aliases, shortcuts, previews, rename/removal, worktree create/refresh, terminal restoration, and the `@` agent view (status trees, heading icons, navigation across headings, half-page movement, heading double-clicks, and agent-only `#` numbering).
- `worktree_removal_smoke.py`: Uses real Git and fake Rex sessions to verify ownership, handoff, dirty-checkout protection, failure recovery, and unrelated-session preservation.

For cleanup against live Rex (creates a temporary repository and test-owned resources, verifies removal, and cleans up without changing the app's selected session):

```sh
python3 scripts/live_worktree_cleanup_smoke.py --binary target/debug/rexue
```

## Extended keyboard acceptance

Run for input decoding or navigation-key changes:

```sh
python3 scripts/keyboard_smoke.py --binary target/debug/rexue
```

Covers control bytes, CSI-u, xterm modifyOtherKeys, navigation, and suspend/resume restoration. Unit tests cover fragmented reports, release events, Unicode, and bracketed paste.

## Git worktree acceptance

Run for discovery, create/connect, or removal changes:

```sh
python3 scripts/worktree_smoke.py --binary target/debug/rexue
```

Uses real Git with temporary repositories, hooks, and fake Rex sessions to verify linked/detached checkouts, nested branch names, native hooks, branch retention, removal ownership, and session reuse.

## Focused CLI probes

Run the relevant probe for shell placeholders, positional scope, or wildcard matching:

```sh
python3 scripts/shell_smoke.py --binary target/debug/rexue
python3 scripts/shell_scope_smoke.py --binary target/debug/rexue
python3 scripts/wildcard_smoke.py --binary target/debug/rexue
```

## Startup and idle performance

```sh
cargo build --release
python3 scripts/performance_smoke.py --binary target/release/rexue --max-rex-calls 3 --max-selection-rex-calls 1
python3 scripts/performance_smoke.py --binary target/release/rexue --agents --max-rex-calls 3 --max-selection-rex-calls 1
python3 scripts/performance_smoke.py --binary target/release/rexue --legacy-rex --max-rex-calls 56
python3 scripts/performance_smoke.py --binary target/release/rexue --query project-0 --max-selection-rex-calls 1 --max-selection-fzf-calls 0
python3 scripts/performance_smoke.py --binary target/release/rexue --agents --query project-0 --max-selection-rex-calls 1 --max-selection-fzf-calls 0
```

To test the snapshot Lua against mocked RPCs (requires an installed Rex CLI):

```sh
cargo test --test backend lua_snapshot_only_reads_needed_connection_metadata -- --ignored
```

- **Fixture model**: Uses real fzf with four fixture sessions (each with one unnamed tab, three agents, and one shell), adding a 15ms wait per Rex process to model startup/connection cost. Reports 5-run medians for visible-list time, Enter-to-switch submission (`switch_ms`), Enter-to-exit time, Rex process counts, idle RSS, and CPU, while verifying idle requests and terminal restoration. Use `--runs N`, `--idle-seconds N`, or `--output PATH` to customize.
- **Native discovery & connection**: Discovery uses a fresh Lua snapshot. Selecting a resolved live session, tab, or pane uses one Rex CLI process for client preflight, a fresh target snapshot, focus, and `session.select` (agent selection fetches only process/program status while keeping its current tab). A JSON-line handshake on stdin/stdout validates the snapshot before committing the switch; the state lock precedes the snapshot, and history is saved after success. Cancellation, malformed data, or preflight errors close the child without focusing. `--legacy-rex` tests the non-Lua fallback (56 Rex processes).
- **Caching & budgets**: Rendered rows are reused per query and catalog revision (invalidated on refresh/removal; stale results are discarded). Selection revalidates the row ID against the query and refreshes target metadata before focus. A transparent fzf wrapper counts post-Enter filter processes (settled queries require `0`).
- **Measurement notes**: Compare identical build settings without concurrent suites. Picker timing includes Python PTY startup; RSS sums the picker and descendants; idle CPU excludes the wrapper. Per-RPC network latency, live app rendering, and peak memory are outside this fixture. Omit call-limit flags for older binaries.

## Agent picker navigation

See [picker behavior](CONFIGURATION.md#picker-settings). Preserve full session/window/block IDs and refresh agent metadata before focus (refresh a pane's current tab before focusing; selecting a tab must focus that tab). Omit exited processes even if status records remain (`done` alone does not mean exit).

The [floating shortcut](../examples/rex-picker-floating.lua) must resolve `ctx.block_id` with `session.describe_block` and pass that block's `window_id` to `session.new_layer`, since the server's active window may refer to another tab after an agent switch.

For focus or shortcut changes, verify against live Rex:

1. Connect to an agent and verify its session, tab, and exact pane.
2. Invoke the floating shortcut twice from that pane without closing it; verify the second invocation focuses the same picker block ID and leaves one picker layer. Cancel and reopen with empty and prefilled queries; verify the list appears in that tab, excludes only its temporary pane, and retains other floating panes.
3. Restore the initial session/tab and close only test-created panes.

Validate shortcut examples without installing them:

```sh
rex do scripts/shortcut_smoke.lua
rex config check examples/rex-picker.lua
rex config check examples/rex-picker-floating.lua
```

(`shortcut_smoke.lua` reloads the shortcut per command against mocked Rex APIs to check concurrency, focus, independent tabs, reopening, and failure recovery without modifying live sessions.)

## Verification records

Receipts reflect recorded runs, not the current checkout. Update them only after running checks (use `--output PATH` when saving a script receipt) and record commands, outcomes, and fixture vs. live evidence.

| Evidence | Receipts |
| --- | --- |
| Automated | [Picker](verification/fzf.json), [keyboard](verification/keyboard.json), [worktrees](verification/worktree.json), [removal](verification/worktree-removal.json), [CLI](verification/public-cli.json), [session/agent fixtures](verification/session-agents.json) |
| Live navigation | [Session tree](verification/session-tree.json), [initial focus](verification/initial-focus.json), [agents](verification/agent-picker.json) |
| Pane style | [Pane rendering, accepted differences, and live navigation](verification/pane-style.md) |
| Performance | [Selection](verification/performance-selection.json), [startup](verification/performance-startup.json), [earlier samples](verification/performance.json) |
