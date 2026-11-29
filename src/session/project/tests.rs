#![cfg(unix)]

use super::{Entry, Manager, State, Worktrees};
use crate::{
    backend::Rex,
    config::{Config, SessionConfig, WorktreeConfig},
    model::Source,
    session::{ConnectOptions, ListOptions, is_blacklisted},
};
use serde_json::{Value, json};
use std::{
    fs,
    os::unix::fs::{PermissionsExt, symlink},
    path::{Path, PathBuf},
    process::Command,
};

fn executable(path: &Path, script: &str) -> PathBuf {
    fs::write(path, script).unwrap();
    fs::set_permissions(path, fs::Permissions::from_mode(0o700)).unwrap();
    path.to_owned()
}

fn git(directory: &Path, args: &[&str]) -> String {
    let output = Command::new("git")
        .current_dir(directory)
        .args(args)
        .output()
        .unwrap();
    assert!(
        output.status.success(),
        "git {args:?} in {}: {}",
        directory.display(),
        String::from_utf8_lossy(&output.stderr)
    );
    String::from_utf8(output.stdout).unwrap()
}

fn repository(path: &Path) -> PathBuf {
    fs::create_dir_all(path).unwrap();
    git(
        path,
        &[
            "-c",
            "init.defaultRefFormat=files",
            "init",
            "--template=",
            "-b",
            "main",
        ],
    );
    git(
        path,
        &[
            "-c",
            "user.name=Fixture",
            "-c",
            "user.email=fixture@example.invalid",
            "-c",
            "core.hooksPath=/dev/null",
            "commit",
            "--no-gpg-sign",
            "--allow-empty",
            "-m",
            "fixture",
        ],
    );
    path.to_owned()
}

fn linked(repo: &Path, path: &Path, branch: &str) -> PathBuf {
    git(
        repo,
        &["worktree", "add", "-b", branch, path.to_str().unwrap()],
    );
    path.to_owned()
}

fn detached(repo: &Path, path: &Path) -> PathBuf {
    git(
        repo,
        &["worktree", "add", "--detach", path.to_str().unwrap()],
    );
    path.to_owned()
}

fn json_file(path: &Path, value: Value) {
    fs::write(path, serde_json::to_vec(&value).unwrap()).unwrap();
}

fn manager(root: &Path, config: Config) -> Manager {
    Manager {
        rex: Rex {
            bin: root.join("rex"),
            server: None,
            client: None,
        },
        config,
        state_dir: root.join("state"),
    }
}

fn session(id: &str, name: &str, path: &Path) -> Entry {
    let mut entry = Entry::new(name, path, Source::Rex);
    entry.session_id = Some(id.into());
    entry
}

#[test]
fn discovers_repositories_and_offers_only_unoccupied_checkouts() {
    let dir = tempfile::tempdir().unwrap();
    let root = dir.path().canonicalize().unwrap();
    let live = repository(&root.join("left/project"));
    let configured = repository(&root.join("right/project"));
    let nested = repository(&live.join("vendor/nested"));
    let registered = repository(&root.join("registered"));
    let hidden_only = repository(&root.join("hidden-only"));
    let active = linked(&live, &root.join("active"), "active");
    let attached = linked(&live, &root.join("attached"), "attached");
    let blocked = linked(&live, &root.join("blocked"), "blocked");
    let spare = linked(&live, &root.join("spare"), "spare");
    let detached = detached(&live, &root.join("detached checkout"));
    let head = git(&detached, &["rev-parse", "HEAD"]);
    let detached_name = format!("(detached {})", &head[..8]);
    let registered_link = linked(
        &registered,
        &root.join("registered-linked"),
        "registered-linked",
    );
    let active_subdir = active.join("docs");
    let active_alias = root.join("active-alias");
    fs::create_dir(&active_subdir).unwrap();
    symlink(&active, &active_alias).unwrap();
    let registered_subdir = registered_link.join("src");
    fs::create_dir(&registered_subdir).unwrap();
    let registered_alias = root.join("registered-alias");
    symlink(&registered_subdir, &registered_alias).unwrap();
    let manager = manager(
        &root,
        Config {
            session: vec![SessionConfig {
                name: "configured".into(),
                path: configured.to_str().unwrap().into(),
                ..Default::default()
            }],
            worktree: vec![WorktreeConfig {
                path: registered_alias.to_str().unwrap().into(),
                icon: Some("registered-icon".into()),
            }],
            blacklist: vec!["^blocked$".into()],
            ..Default::default()
        },
    );
    let visible = |entry: &Entry| {
        entry.target() != "session:attached-full" && !is_blacklisted(&manager.config, entry)
    };
    let plain = root.join("plain");
    fs::create_dir(&plain).unwrap();
    let deleted = active_alias.join("docs/deleted");
    let mut entries = vec![
        session("session:main-full", "main session", &live),
        session(
            "session:active-one-full",
            "first",
            &active_alias.join("docs"),
        ),
        session("session:active-two-full", "second", &active_subdir),
        session("session:attached-full", "attached session", &attached),
        session("session:blocked-full", "blocked", &blocked),
        session("session:nested-full", "nested session", &nested),
        session("session:isolated-full", "blocked", &hidden_only),
        session("session:plain-full", "plain", &plain),
        session("session:deleted-full", "deleted", &deleted),
        session("session:unknown-full", "unknown", Path::new("")),
    ];
    manager.discover_projects(
        &mut entries,
        &manager.config.entries().unwrap(),
        &State::default(),
        &visible,
        &Worktrees::new(&manager.config),
    );
    for (id, project, label) in [
        ("session:main-full", live.as_path(), Some("main")),
        ("session:active-one-full", &live, Some("active")),
        ("session:active-two-full", &live, Some("active")),
        ("session:nested-full", &nested, Some("main")),
        ("session:plain-full", &plain, None),
        ("session:deleted-full", &active_subdir.join("deleted"), None),
        ("session:unknown-full", Path::new(""), None),
    ] {
        let entry = entries.iter().find(|entry| entry.target() == id).unwrap();
        assert_eq!(entry.project.as_deref(), Some(project), "{id}");
        assert_eq!(entry.checkout_name.as_deref(), label, "{id}");
    }
    let mut offered: Vec<_> = entries
        .iter()
        .filter(|entry| entry.source == Source::Worktree)
        .map(|entry| {
            assert_eq!(entry.checkout_name.as_deref(), Some(entry.name.as_str()));
            (
                entry.path.as_path(),
                entry.project.as_deref().unwrap(),
                entry.name.as_str(),
                entry.icon.as_deref(),
            )
        })
        .collect();
    offered.sort();
    let mut expected = [
        (spare.as_path(), live.as_path(), "spare", None),
        (
            detached.as_path(),
            live.as_path(),
            detached_name.as_str(),
            None,
        ),
        (configured.as_path(), configured.as_path(), "main", None),
        (
            registered.as_path(),
            registered.as_path(),
            "main",
            Some("registered-icon"),
        ),
        (
            registered_link.as_path(),
            registered.as_path(),
            "registered-linked",
            Some("registered-icon"),
        ),
    ];
    expected.sort();
    assert_eq!(offered, expected);
}

#[test]
fn failed_checkout_list_keeps_live_git_project_grouping() {
    let dir = tempfile::tempdir().unwrap();
    let root = dir.path().canonicalize().unwrap();
    let broken = repository(&root.join("first"));
    let broken_linked = linked(&broken, &root.join("first-linked"), "linked");
    // Git can still identify the common directory, but listing needs the refs.
    git(&broken, &["pack-refs", "--all"]);
    let common = broken.join(".git");
    fs::write(common.join("packed-refs"), "invalid ref\n").unwrap();

    let repo = repository(&root.join("second"));
    let checkout = linked(&repo, &root.join("second-linked"), "feature");
    let moved = root.join("moved");
    // Move it without updating Git's registration so its label must come from HEAD.
    fs::rename(&checkout, &moved).unwrap();
    let manager = manager(&root, Config::default());
    let mut entries = vec![
        session("session:broken-full", "broken", &broken),
        session(
            "session:broken-linked-full",
            "broken linked",
            &broken_linked,
        ),
        session("session:moved-full", "moved", &moved),
    ];
    manager.discover_projects(
        &mut entries,
        &[],
        &State::default(),
        &|_| true,
        &Worktrees::new(&manager.config),
    );
    assert_eq!(entries.len(), 4);
    for (entry, (id, path, project)) in entries.iter().zip([
        ("session:broken-full", &broken, &common),
        ("session:broken-linked-full", &broken_linked, &common),
        ("session:moved-full", &moved, &repo),
    ]) {
        assert_eq!(entry.target(), id);
        assert_eq!(&entry.path, path);
        assert_eq!(entry.project.as_deref(), Some(project.as_path()));
    }
    assert_eq!(entries[2].checkout_name.as_deref(), Some("feature"));
    assert_eq!(entries[3].source, Source::Worktree);
    assert_eq!(entries[3].path, repo);
    assert_eq!(entries[3].project.as_deref(), Some(repo.as_path()));
}

#[test]
fn worktree_connection_uses_recorded_ownership_after_pane_focus() {
    let dir = tempfile::tempdir().unwrap();
    let root = dir.path().canonicalize().unwrap();
    let repo = repository(&root.join("repo"));
    let checkout = detached(&repo, &root.join("linked detached"));
    let mut manager = manager(&root, Config::default());
    manager.rex.bin = executable(
        &manager.rex.bin,
        r#"#!/bin/sh
root=${0%/*}
shift 3
case "$1 $2" in
    'do --eval') printf 'Error: unknown flag: --eval\n' >&2; exit 2 ;;
    'ls --json')
        printf '%s' '{"sessions":[{"session_id":"session:existing-full","label":"moving-session"},{"session_id":"session:unknown-full","label":"unknown"}]}' ;;
    'session inspect')
        if [ "$3" = 'session:unknown-full' ]; then printf '%s' '{"windows":[]}'; exit 0; fi
        focused=block:initial-full
        if [ -f "$root/focused" ]; then focused=$(/bin/cat "$root/focused"); fi
        printf '{"active_window_id":"window:terminal-full","windows":[{"window_id":"window:terminal-full","label":"Terminal","focused_block_id":"%s","layers":[{"blocks":[{"block_id":"block:initial-full","creator_name":"com.superlogical.terminal"},{"block_id":"block:target-full","creator_name":"com.superlogical.terminal"}]}]}]}' "$focused" ;;
    'block call')
        case "$7" in
            process) exec /bin/cat "$root/$6.json" ;;
            title|program_status|pwd) printf '{}' ;;
            *) exit 91 ;;
        esac ;;
    'focus -s')
        [ "$3" = 'session:existing-full' ] && [ "$4" = 'block:target-full' ] || exit 92
        printf '%s' "$4" > "$root/focused" ;;
    'new '*)
        printf '%s' "$4" > "$root/created-path"
        printf '%s' '{"session_id":"session:created-full","initial_windows":[{"block_ids":["block:created-full"]}]}' ;;
    *) printf 'unexpected fake Rex command: %s %s\n' "$1" "$2" >&2; exit 93 ;;
esac
"#,
    );
    for (block, path) in [("initial", &repo), ("target", &checkout)] {
        json_file(
            &root.join(format!("block:{block}-full.json")),
            json!({"foreground": {"cwd": path}}),
        );
    }
    let opts = ConnectOptions {
        detach: true,
        ..Default::default()
    };
    let unknown = manager.connect("session:unknown-full", &opts).unwrap();
    assert!(!unknown.created);
    assert!(unknown.path.as_os_str().is_empty());
    let initial = manager.connect("session:existing-full", &opts).unwrap();
    assert!(!initial.created);
    assert_eq!(initial.path, repo);
    assert_eq!(
        manager.state().unwrap().paths.get(&initial.session_id),
        Some(&repo)
    );

    let entries = manager.list(&ListOptions::default()).unwrap();
    let existing = entries
        .iter()
        .find(|entry| entry.target() == initial.session_id)
        .unwrap();
    let pane = existing.tabs[0]
        .panes
        .iter()
        .find(|pane| pane.target() == "block:target-full")
        .unwrap();
    let focused = manager.connect_entry(pane.clone(), &opts).unwrap();
    assert_eq!(focused.session_id, initial.session_id);
    assert_eq!(focused.path, checkout);
    assert_eq!(
        fs::read_to_string(root.join("focused")).unwrap(),
        "block:target-full"
    );

    assert_eq!(
        manager.state().unwrap().paths.get(&initial.session_id),
        Some(&repo)
    );
    let plain = manager.connect(checkout.to_str().unwrap(), &opts).unwrap();
    let path_connection = manager.connect_path(&checkout, &opts).unwrap();
    let standalone_worktree = manager
        .connect_entry(Entry::new("detached", &checkout, Source::Worktree), &opts)
        .unwrap();
    for connection in [plain, path_connection, standalone_worktree] {
        assert!(!connection.created);
        assert_eq!(connection.session_id, initial.session_id);
        assert_eq!(connection.path, checkout);
    }
    assert!(!root.join("created-path").exists());
    let selected = manager
        .picker_entries(&ListOptions::default())
        .unwrap()
        .into_iter()
        .find(|entry| entry.source == Source::Worktree && entry.path == checkout)
        .unwrap();
    assert_eq!(selected.project.as_deref(), Some(repo.as_path()));
    let target = manager.connect_entry(selected.clone(), &opts).unwrap();
    assert!(target.created);
    assert_eq!(target.session_id, "session:created-full");
    assert_eq!(target.path, checkout);
    assert_eq!(
        fs::read_to_string(root.join("created-path")).unwrap(),
        checkout.to_str().unwrap()
    );
    let state = manager.state().unwrap();
    assert_eq!(state.paths.get(&initial.session_id), Some(&repo));
    assert_eq!(state.paths.get(&target.session_id), Some(&checkout));
    assert!(!state.paths.contains_key(&unknown.session_id));

    // A session may claim a subdirectory after the unopened row was rendered.
    let nested = checkout.join("src");
    fs::create_dir(&nested).unwrap();
    let mut state = state;
    state.paths.insert(unknown.session_id.clone(), nested);
    manager.save(&state).unwrap();
    let reused = manager.connect_entry(selected, &opts).unwrap();
    assert!(!reused.created);
    assert_eq!(reused.session_id, unknown.session_id);
}
