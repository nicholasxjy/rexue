//! Native Git worktree discovery and lifecycle.
use crate::{
    config::{Config, expand_path},
    model::{Entry, Source},
    process,
};
use anyhow::{Context, Result, bail, ensure};
use serde::{Deserialize, Serialize};
use serde_json::{Value, json};
use std::{
    fs,
    io::{ErrorKind, Write},
    path::{Component, Path, PathBuf},
    process::Command,
    time::Duration,
};

const GIT_TIMEOUT: Duration = Duration::from_secs(30);
const WORKTREES_DIR: &str = ".worktrees";

#[derive(Debug, Clone, Default)]
pub struct Selection {
    /// A repository, linked worktree, or directory inside one. Defaults to cwd.
    pub path: Option<PathBuf>,
}
impl Selection {
    fn directory(&self) -> Result<PathBuf> {
        self.path
            .clone()
            .map_or_else(std::env::current_dir, Ok)
            .context("cannot determine worktree repository directory")
    }
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct WorktreeEntry {
    pub repo: PathBuf,
    pub branch: Option<String>,
    pub path: PathBuf,
    pub head: String,
    #[serde(default)]
    pub icon: Option<String>,
}
impl WorktreeEntry {
    pub fn entry(&self) -> Entry {
        let name = self
            .branch
            .clone()
            .unwrap_or_else(|| detached_label(&self.head));
        let mut entry = Entry::new(name, &self.path, Source::Worktree);
        entry.project = Some(self.repo.clone());
        entry.icon = self.icon.clone();
        entry
    }
}
pub(crate) fn checkout_target(path: &Path) -> Result<&str> {
    path.to_str().context("Rex requires a UTF-8 checkout path")
}

pub(crate) fn detached_label(head: &str) -> String {
    format!("(detached {})", head.chars().take(8).collect::<String>())
}
#[derive(Debug, Serialize)]
pub struct PreparedWorktree {
    pub path: PathBuf,
    pub created: bool,
}
#[derive(Debug, Clone, Copy, Default)]
pub struct RemoveOptions {
    pub force: bool,
    pub force_delete: bool,
    pub no_delete_branch: bool,
}

pub struct Worktrees<'a> {
    config: &'a Config,
}
impl<'a> Worktrees<'a> {
    pub fn new(config: &'a Config) -> Self {
        Self { config }
    }

    pub fn list(&self, selection: &Selection) -> Result<Vec<WorktreeEntry>> {
        self.list_for_picker(&selection.directory()?)
    }

    pub(crate) fn list_for_picker(&self, directory: &Path) -> Result<Vec<WorktreeEntry>> {
        let mut repo = Repository::read(directory)?;
        let icon = self.config.worktree.iter().find_map(|cfg| {
            let configured = expand_path(&cfg.path).ok()?;
            (same_path(&configured, &repo.anchor)
                || repo
                    .entries
                    .iter()
                    .any(|entry| same_path(&configured, &entry.path)))
            .then(|| cfg.icon.clone())
            .flatten()
        });
        for entry in &mut repo.entries {
            entry.icon = icon.clone();
        }
        Ok(repo.entries)
    }

    /// Resolve the current registered checkout from a directory inside it.
    pub fn current(&self, selection: &Selection) -> Result<PreparedWorktree> {
        let directory = selection.directory()?;
        let dir = canonical(&directory);
        let entry = Repository::read(&directory)?
            .entries
            .into_iter()
            .filter(|entry| dir.starts_with(canonical(&entry.path)))
            .max_by_key(|entry| entry.path.components().count())
            .context("current directory is not inside a registered worktree")?;
        Ok(PreparedWorktree {
            path: entry.path,
            created: false,
        })
    }

    pub fn prepare(
        &self,
        selection: &Selection,
        target: &str,
        create: bool,
        base: Option<&str>,
    ) -> Result<PreparedWorktree> {
        ensure!(!target.is_empty(), "provide a branch or worktree path");
        ensure!(create || base.is_none(), "--base requires worktree create");
        let directory = selection.directory()?;
        let repo = Repository::read(&directory)?;
        if !create && let Some(entry) = matching_entry(&repo.entries, &directory, target)? {
            verify_checkout(entry)?;
            return Ok(PreparedWorktree {
                path: entry.path.clone(),
                created: false,
            });
        }

        validate_branch(&directory, target)?;
        ensure!(
            repo.bare || repo.primary_known,
            "cannot locate the primary checkout; retry from the original checkout or configure core.worktree in the Git directory"
        );
        let local = local_head(&directory, target)?.is_some();
        let start = if create {
            ensure!(
                !local
                    && !repo
                        .entries
                        .iter()
                        .any(|entry| entry.branch.as_deref() == Some(target)),
                "branch {target:?} already exists"
            );
            Some(commit_id(&directory, base.unwrap_or("HEAD"))?)
        } else if local {
            None
        } else {
            Some(remote_ref(&directory, target)?)
        };
        let path = repo.checkout_path(&directory, target)?;
        let mut command = git(&directory);
        command.args(["worktree", "add", "--no-guess-remote"]);
        if !create && !local {
            command.arg("--track");
        }
        if start.is_some() {
            command.arg("-b").arg(target);
        }
        let added = process::terminal(
            command
                .arg("--")
                .arg(&path)
                .arg(start.as_deref().unwrap_or(target)),
        )
        .with_context(|| format!("could not add worktree at {}", path.display()));
        // A failed post-checkout hook can leave a usable registered checkout.
        if !repo.bare && (added.is_ok() || path.join(".git").is_file()) {
            update_exclusion(&repo.anchor, target).with_context(|| {
                format!(
                    "could not update the local Git exclusion for {}",
                    path.display()
                )
            })?;
        }
        added?;
        Ok(PreparedWorktree {
            path,
            created: true,
        })
    }

    /// Resolve a registered checkout before its directory is removed.
    pub fn resolve(&self, selection: &Selection, target: &str) -> Result<WorktreeEntry> {
        ensure!(
            !target.is_empty(),
            "provide the worktree branch or path to remove"
        );
        let directory = selection.directory()?;
        let entries = self.list_for_picker(&directory)?;
        matching_entry(&entries, &directory, target)?
            .cloned()
            .context("target is not a registered worktree; use `rexue worktree list` to select one")
    }

    pub fn remove(
        &self,
        selection: &Selection,
        target: &str,
        options: RemoveOptions,
    ) -> Result<Value> {
        self.remove_entry(&self.resolve(selection, target)?, options)
    }

    pub fn remove_entry(&self, entry: &WorktreeEntry, options: RemoveOptions) -> Result<Value> {
        ensure!(
            !same_path(&entry.repo, &entry.path),
            "cannot remove the main worktree"
        );
        let repo = Repository::read(&entry.repo)?;
        let registered = repo
            .entries
            .iter()
            .find(|row| row.path == entry.path)
            .context("target is no longer a registered worktree")?;
        ensure!(
            same_path(&repo.anchor, &entry.repo) && !same_path(&registered.path, &repo.anchor),
            "cannot remove the main worktree"
        );
        ensure!(
            registered.branch == entry.branch,
            "the worktree branch changed before removal"
        );
        match registered.path.symlink_metadata() {
            Ok(_) => verify_checkout(registered)?,
            Err(error) if error.kind() == ErrorKind::NotFound => {}
            Err(error) => return Err(error.into()),
        }
        let path = canonical(&registered.path);
        ensure!(
            !repo
                .entries
                .iter()
                .any(|other| other.path != registered.path
                    && canonical(&other.path).starts_with(&path)),
            "cannot remove a worktree containing another registered checkout"
        );
        // Use the main/bare registration as cwd so it survives removal of the caller's checkout.
        let mut command = git(&repo.anchor);
        command.args(["-c", "status.showUntrackedFiles=all", "worktree", "remove"]);
        if options.force {
            command.arg("--force");
        }
        process::text(command.arg("--").arg(&registered.path))?;

        let mut result = json!({
            "kind": "worktree",
            "path": registered.path.to_string_lossy(),
            "branch": registered.branch,
            "branch_outcome": "not_attempted",
            "branch_checked_out_at": null,
        });
        if options.force_delete
            && !options.no_delete_branch
            && let Err(error) = delete_branch(registered, &entry.head, repo.bare, &mut result)
        {
            result["error"] = json!(format!("{error:#}"));
        }
        Ok(json!([result]))
    }
}

pub(crate) fn repository_anchor(directory: &Path) -> Result<(PathBuf, bool)> {
    let repo = Repository::read(directory)?;
    Ok((repo.anchor, repo.bare))
}

struct Repository {
    anchor: PathBuf,
    bare: bool,
    primary_known: bool,
    entries: Vec<WorktreeEntry>,
}
impl Repository {
    fn read(directory: &Path) -> Result<Self> {
        let output = process::output(
            git(directory).args(["worktree", "list", "--porcelain", "-z"]),
            GIT_TIMEOUT,
        )
        .with_context(|| format!("could not list worktrees in {}", directory.display()))?;
        let mut repo = parse_list(&output.stdout)
            .with_context(|| format!("could not read worktrees in {}", directory.display()))?;
        if repo.bare {
            return Ok(repo);
        }

        // Porcelain derives the primary path from the common Git directory.
        let is_primary = |path: &PathBuf| {
            let dot_git = path.join(".git");
            (dot_git.is_file() || dot_git.is_dir())
                && !repo.entries[1..]
                    .iter()
                    .any(|entry| same_path(path, &entry.path))
        };
        let mut primary = git_toplevel(directory)?.filter(is_primary);
        if let Some(candidate) = &primary
            && !same_path(candidate, &repo.anchor)
            && !same_path(&git_directory(directory)?, &git_common_dir(directory)?)
        {
            primary = None;
        }
        // Query the registration so Git resolves core.worktree relative to its Git directory.
        if primary.is_none()
            && repo.anchor.is_dir()
            && !same_path(directory, &repo.anchor)
            && let Some(candidate) = git_toplevel(&repo.anchor)?.filter(is_primary)
            && same_path(&git_common_dir(directory)?, &git_directory(&candidate)?)
        {
            primary = Some(candidate);
        }
        if let Some(primary) = primary {
            repo.anchor = primary;
            repo.entries[0].path = repo.anchor.clone();
            for entry in &mut repo.entries {
                entry.repo = repo.anchor.clone();
            }
        } else {
            repo.primary_known = false;
            repo.entries.remove(0);
        }
        Ok(repo)
    }

    fn checkout_path(&self, directory: &Path, branch: &str) -> Result<PathBuf> {
        let anchor = self.anchor.canonicalize()?;
        let relative = Path::new(WORKTREES_DIR).join(branch);
        let path = anchor.join(&relative);
        for entry in &self.entries {
            if !same_path(&entry.path, &anchor) {
                let other = canonical(&entry.path);
                ensure!(
                    !path.starts_with(&other) && !other.starts_with(&path),
                    "worktree destination would overlap registered checkout {}",
                    entry.path.display()
                );
            }
        }
        let mut ancestor = anchor.clone();
        for component in relative.components() {
            ancestor.push(component);
            match fs::symlink_metadata(&ancestor) {
                Ok(metadata) => {
                    ensure!(
                        metadata.is_dir(),
                        "worktree destination crosses a file or symlink: {}",
                        ancestor.display()
                    );
                    ensure!(
                        !ancestor.join(".git").try_exists()?,
                        "worktree destination crosses another checkout: {}",
                        ancestor.display()
                    );
                }
                Err(error) if error.kind() == ErrorKind::NotFound => break,
                Err(error) => {
                    return Err(error)
                        .with_context(|| format!("cannot inspect {}", ancestor.display()));
                }
            }
        }
        if path.is_dir() {
            ensure!(
                path.read_dir()?.next().is_none(),
                "worktree destination is not empty: {}",
                path.display()
            );
        }
        if !self.bare {
            let common = git_common_dir(directory)?;
            ensure!(
                !path.starts_with(canonical(&common))
                    && same_path(&git_directory(&anchor)?, &common),
                "cannot use {} as the primary checkout; retry from the original checkout or check core.worktree",
                anchor.display()
            );
            let tracked = process::output(
                git(&anchor).args(["--literal-pathspecs", "ls-files", "-z", "--", WORKTREES_DIR]),
                GIT_TIMEOUT,
            )?;
            for name in tracked
                .stdout
                .split(|&byte| byte == 0)
                .filter(|name| !name.is_empty())
            {
                let tracked = path_from_bytes(name)?;
                ensure!(
                    !tracked.starts_with(&relative) && !relative.starts_with(&tracked),
                    "worktree destination overlaps tracked path {}",
                    tracked.display()
                );
            }
        }
        Ok(path)
    }
}

fn verify_checkout(entry: &WorktreeEntry) -> Result<()> {
    ensure!(
        entry
            .path
            .symlink_metadata()
            .is_ok_and(|metadata| metadata.is_dir())
            && entry.path.join(".git").try_exists()?,
        "registered worktree is unavailable: {}",
        entry.path.display()
    );
    ensure!(
        same_path(&git_common_dir(&entry.path)?, &git_common_dir(&entry.repo)?),
        "a different Git repository occupies registered worktree path {}",
        entry.path.display()
    );
    Ok(())
}

fn git_toplevel(directory: &Path) -> Result<Option<PathBuf>> {
    let output = process::output_allowing_exit(
        git(directory).args(["rev-parse", "--show-toplevel"]),
        GIT_TIMEOUT,
        128,
    )?;
    if output.status.success() {
        Ok(Some(git_output_path(&output.stdout)?))
    } else {
        Ok(None)
    }
}

pub(crate) fn git_directory(directory: &Path) -> Result<PathBuf> {
    let output = process::output(
        git(directory).args(["rev-parse", "--absolute-git-dir"]),
        GIT_TIMEOUT,
    )?;
    git_output_path(&output.stdout)
}

pub(crate) fn git_common_dir(directory: &Path) -> Result<PathBuf> {
    let output = process::output(
        git(directory).args(["rev-parse", "--path-format=absolute", "--git-common-dir"]),
        GIT_TIMEOUT,
    )?;
    git_output_path(&output.stdout)
}

fn git_output_path(output: &[u8]) -> Result<PathBuf> {
    let path = path_from_bytes(output.strip_suffix(b"\n").context("missing Git path")?)?;
    ensure!(path.is_absolute(), "Git returned a non-absolute path");
    Ok(path)
}

fn git(directory: &Path) -> Command {
    let mut command = Command::new("git");
    command.current_dir(directory).env("GIT_NO_LAZY_FETCH", "1");
    command
}

fn canonical(path: &Path) -> PathBuf {
    path.canonicalize().unwrap_or_else(|_| path.to_owned())
}
fn same_path(a: &Path, b: &Path) -> bool {
    a == b || canonical(a) == canonical(b)
}

fn matching_entry<'a>(
    entries: &'a [WorktreeEntry],
    directory: &Path,
    target: &str,
) -> Result<Option<&'a WorktreeEntry>> {
    let path = directory.join(target);
    if let Some(entry) = entries
        .iter()
        .find(|entry| entry.path == path)
        .or_else(|| entries.iter().find(|entry| same_path(&entry.path, &path)))
    {
        return Ok(Some(entry));
    }
    let mut matching = entries
        .iter()
        .filter(|entry| entry.branch.as_deref() == Some(target));
    let first = matching.next();
    ensure!(
        matching.next().is_none(),
        "branch {target:?} has multiple registered worktrees; select its exact path"
    );
    Ok(first)
}

fn validate_branch(directory: &Path, branch: &str) -> Result<()> {
    ensure!(
        !branch.starts_with('-')
            && !branch.contains("@{")
            && Path::new(branch)
                .components()
                .all(|part| matches!(part, Component::Normal(_))),
        "invalid branch name {branch:?}"
    );
    let validated = process::text(git(directory).args(["check-ref-format", "--branch", branch]))
        .with_context(|| format!("invalid branch name {branch:?}"))?;
    ensure!(
        validated.strip_suffix('\n') == Some(branch),
        "invalid branch name {branch:?}"
    );
    Ok(())
}

fn commit_id(directory: &Path, base: &str) -> Result<String> {
    ensure!(
        !base.is_empty() && !base.starts_with('-'),
        "invalid worktree base {base:?}"
    );
    let output = process::text(git(directory).args([
        "rev-parse",
        "--verify",
        "--end-of-options",
        &format!("{base}^{{commit}}"),
    ]))
    .with_context(|| format!("cannot resolve worktree base {base:?} to a commit"))?;
    let oid = output.trim_end();
    ensure!(
        valid_oid(oid),
        "Git returned an invalid commit for base {base:?}"
    );
    Ok(oid.into())
}

fn local_head(directory: &Path, branch: &str) -> Result<Option<String>> {
    let reference = format!("refs/heads/{branch}");
    let refs = process::text(git(directory).args([
        "for-each-ref",
        "--format=%(refname) %(objectname)",
        &reference,
    ]))?;
    Ok(refs
        .lines()
        .filter_map(|line| line.split_once(' '))
        .find_map(|(name, head)| (name == reference).then(|| head.to_owned())))
}

fn remote_ref(directory: &Path, branch: &str) -> Result<String> {
    let remotes = process::text(git(directory).arg("remote"))?;
    let probe = "rexue upstream lookup";
    let mut reference = None;
    for remote in remotes.lines() {
        // A command-only upstream configuration asks Git to map the source through
        // this remote's fetch refspecs without creating a branch or resolving its short name.
        let output = process::output_allowing_exit(
            git(directory).args([
                "-c",
                &format!("branch.{probe}.remote={remote}"),
                "-c",
                &format!("branch.{probe}.merge=refs/heads/{branch}"),
                "-c",
                "core.warnAmbiguousRefs=false",
                "rev-parse",
                "--verify",
                "--quiet",
                "--symbolic-full-name",
                &format!("{probe}@{{upstream}}"),
            ]),
            GIT_TIMEOUT,
            1,
        )?;
        if output.status.success() {
            let upstream = output
                .stdout
                .strip_suffix(b"\n")
                .context("missing Git upstream")?;
            let upstream = std::str::from_utf8(upstream)?;
            ensure!(
                upstream.starts_with("refs/"),
                "Git returned an invalid upstream"
            );
            ensure!(
                reference.is_none(),
                "branch {branch:?} matches multiple remote-tracking branches"
            );
            reference = Some(upstream.to_owned());
        }
    }
    reference.with_context(|| format!("unknown branch {branch:?}"))
}

fn delete_branch(
    entry: &WorktreeEntry,
    expected: &str,
    bare: bool,
    result: &mut Value,
) -> Result<()> {
    let Some(branch) = entry.branch.as_deref() else {
        return Ok(());
    };
    result["branch_outcome"] = json!("retained_failed");
    if let Some(other) = checkout_for_branch(&entry.repo, branch)? {
        record_other_checkout(result, &other);
        bail!("branch {branch:?} is checked out at {}", other.display());
    }
    if entry.head != expected || entry.head.bytes().all(|byte| byte == b'0') {
        result["branch_outcome"] = json!("retained_raced");
        bail!("branch {branch:?} changed before deletion");
    }
    let reference = format!("refs/heads/{branch}");
    ensure_no_branch_operation(&entry.repo, bare, branch, &reference)?;
    if let Err(error) = process::text(git(&entry.repo).args([
        "update-ref",
        "--no-deref",
        "-d",
        &reference,
        &entry.head,
    ])) {
        if let Ok(Some(other)) = checkout_for_branch(&entry.repo, branch) {
            record_other_checkout(result, &other);
        } else if let Ok(tip) = local_head(&entry.repo, branch)
            && tip.as_deref() != Some(&entry.head)
        {
            result["branch_outcome"] = json!("retained_raced");
            return Err(error)
                .with_context(|| format!("branch {branch:?} changed before deletion"));
        }
        return Err(error).with_context(|| format!("could not delete branch {branch:?}"));
    }
    result["branch_outcome"] = json!("deleted");
    // A committed hook or another Git process may have recreated the branch.
    if local_head(&entry.repo, branch)?.is_none() {
        remove_branch_config(&entry.repo, branch)?;
    }
    Ok(())
}

fn ensure_no_branch_operation(
    directory: &Path,
    bare: bool,
    branch: &str,
    reference: &str,
) -> Result<()> {
    // update-ref does not inspect operation state. Use Git's administrative directories
    // so the checks also cover registered worktrees whose checkout is unavailable.
    let common = git_common_dir(directory)?;
    let check = |git_dir: &Path| -> Result<()> {
        let matches_rebase = |file| -> Result<bool> {
            let state = read_operation_state(&git_dir.join(file))?;
            let name = state.trim_ascii_end();
            Ok(name.strip_prefix(b"refs/heads/").unwrap_or(name) == branch.as_bytes())
        };
        let in_use = matches_rebase("rebase-merge/head-name")?
            || (!git_dir.join("rebase-apply/applying").try_exists()?
                && matches_rebase("rebase-apply/head-name")?)
            || (git_dir.join("BISECT_LOG").try_exists()?
                && read_operation_state(&git_dir.join("BISECT_START"))?.trim_ascii_end()
                    == branch.as_bytes())
            // Each sequencer record holds the ref name and two OIDs.
            || read_operation_state(&git_dir.join("rebase-merge/update-refs"))?
                .split(|&byte| byte == b'\n')
                .step_by(3)
                .any(|line| line.trim_ascii_end() == reference.as_bytes());
        ensure!(
            !in_use,
            "branch {branch:?} is in use by a Git operation in {}",
            git_dir.display()
        );
        Ok(())
    };
    if !bare {
        check(&common)?;
    }
    match fs::read_dir(common.join("worktrees")) {
        Ok(registrations) => {
            for registration in registrations {
                let registration = registration?;
                if registration.file_type()?.is_dir() {
                    check(&registration.path())?;
                }
            }
        }
        Err(error) if error.kind() == ErrorKind::NotFound => {}
        Err(error) => return Err(error.into()),
    }
    Ok(())
}

fn read_operation_state(path: &Path) -> Result<Vec<u8>> {
    match fs::read(path) {
        Ok(state) => Ok(state),
        Err(error) if error.kind() == ErrorKind::NotFound => Ok(Vec::new()),
        Err(error) => Err(error).with_context(|| format!("could not read {}", path.display())),
    }
}

fn remove_branch_config(directory: &Path, branch: &str) -> Result<()> {
    let section = format!("branch.{branch}");
    let output = process::output_allowing_exit(
        git(directory)
            .env("LC_ALL", "C")
            .args(["config", "--local", "--remove-section", &section]),
        GIT_TIMEOUT,
        128,
    )
    .with_context(|| {
        format!("branch {branch:?} was deleted, but its configuration could not be removed")
    })?;
    ensure!(
        output.status.success()
            || output.stderr == format!("fatal: no such section: {section}\n").as_bytes(),
        "branch {branch:?} was deleted, but its configuration could not be removed: {}",
        String::from_utf8_lossy(&output.stderr).trim()
    );
    Ok(())
}

fn checkout_for_branch(directory: &Path, branch: &str) -> Result<Option<PathBuf>> {
    Ok(Repository::read(directory)?
        .entries
        .into_iter()
        .find_map(|entry| (entry.branch.as_deref() == Some(branch)).then_some(entry.path)))
}

fn record_other_checkout(result: &mut Value, path: &Path) {
    result["branch_outcome"] = json!("retained_checked_out");
    result["branch_checked_out_at"] = json!(path.to_string_lossy());
}

const EXCLUDE_RULE: &[u8] = b"/.worktrees/";

fn update_exclusion(directory: &Path, branch: &str) -> Result<()> {
    if ignored(directory, branch)? {
        return Ok(());
    }
    let output = process::output(
        git(directory).args([
            "rev-parse",
            "--path-format=absolute",
            "--git-path",
            "info/exclude",
        ]),
        GIT_TIMEOUT,
    )?;
    let path = path_from_bytes(
        output
            .stdout
            .strip_suffix(b"\n")
            .context("missing Git info/exclude path")?,
    )?;
    ensure!(
        path.is_absolute(),
        "Git returned a non-absolute info/exclude path"
    );
    let info = path.parent().context("missing Git info directory")?;
    fs::create_dir_all(info)?;
    // Serialize Rexue writers on the directory, which survives atomic file replacement.
    let lock = fs::File::open(info)?;
    fs2::FileExt::lock_exclusive(&lock)?;
    let original = read_exclude(&path)?;
    if let Some((bytes, _)) = &original
        && bytes
            .split(|&byte| byte == b'\n')
            .any(|line| line.trim_ascii_end() == EXCLUDE_RULE)
    {
        return Ok(());
    }
    if ignored(directory, branch)? {
        return Ok(());
    }
    let mut update = tempfile::NamedTempFile::new_in(info)?;
    if let Some((bytes, permissions)) = &original {
        update.as_file().set_permissions(permissions.clone())?;
        update.write_all(bytes)?;
        if !bytes.is_empty() && !bytes.ends_with(b"\n") {
            update.write_all(b"\n")?;
        }
    }
    update.write_all(EXCLUDE_RULE)?;
    update.write_all(b"\n")?;
    ensure!(
        read_exclude(&path)? == original,
        "Git info/exclude changed during update"
    );
    update.persist(&path)?;
    Ok(())
}

fn ignored(directory: &Path, branch: &str) -> Result<bool> {
    let output = process::output_allowing_exit(
        git(directory).args([
            "check-ignore",
            "--no-index",
            "-q",
            "--",
            &format!("{WORKTREES_DIR}/{branch}/"),
        ]),
        GIT_TIMEOUT,
        1,
    )?;
    Ok(output.status.success())
}

fn read_exclude(path: &Path) -> Result<Option<(Vec<u8>, fs::Permissions)>> {
    match fs::symlink_metadata(path) {
        Ok(metadata) => {
            ensure!(
                metadata.is_file(),
                "expected a regular Git exclusion file at {}",
                path.display()
            );
            Ok(Some((fs::read(path)?, metadata.permissions())))
        }
        Err(error) if error.kind() == ErrorKind::NotFound => Ok(None),
        Err(error) => Err(error.into()),
    }
}

fn path_from_bytes(bytes: &[u8]) -> Result<PathBuf> {
    #[cfg(unix)]
    {
        use std::os::unix::ffi::OsStrExt;
        Ok(PathBuf::from(std::ffi::OsStr::from_bytes(bytes)))
    }
    #[cfg(not(unix))]
    {
        Ok(PathBuf::from(std::str::from_utf8(bytes)?))
    }
}

fn valid_oid(oid: &str) -> bool {
    matches!(oid.len(), 40 | 64) && oid.bytes().all(|byte| byte.is_ascii_hexdigit())
}

fn parse_list(output: &[u8]) -> Result<Repository> {
    let records = output
        .strip_suffix(b"\0\0")
        .context("incomplete Git worktree list")?
        .split(|&byte| byte == 0)
        .collect::<Vec<_>>();
    let mut repo = None;
    let mut entries = Vec::new();
    for fields in records.split(|field| field.is_empty()) {
        let (path, attributes) = fields.split_first().context("empty Git worktree record")?;
        let path = path_from_bytes(
            path.strip_prefix(b"worktree ")
                .context("missing Git worktree path")?,
        )?;
        ensure!(
            path.is_absolute(),
            "Git returned a non-absolute worktree path"
        );
        let bare = attributes.contains(&b"bare".as_slice());
        let (anchor, _) = repo.get_or_insert_with(|| (path.clone(), bare));
        if bare {
            continue;
        }
        let head = attributes
            .iter()
            .find_map(|field| field.strip_prefix(b"HEAD "))
            .context("missing worktree HEAD")?;
        let head = std::str::from_utf8(head)?;
        ensure!(valid_oid(head), "invalid worktree HEAD");
        let branch = attributes
            .iter()
            .find_map(|field| field.strip_prefix(b"branch refs/heads/"))
            .map(std::str::from_utf8)
            .transpose()
            .context("Git returned a branch name that is not UTF-8")?
            .map(str::to_owned);
        entries.push(WorktreeEntry {
            repo: anchor.clone(),
            path,
            head: head.into(),
            branch,
            icon: None,
        });
    }
    let (anchor, bare) = repo.context("Git worktree list has no repository anchor")?;
    Ok(Repository {
        anchor,
        bare,
        primary_known: true,
        entries,
    })
}

#[cfg(test)]
mod runner_regressions {
    use super::{Config, Selection, Worktrees};
    use std::{fs, path::Path, process::Command};

    fn git(dir: &Path, args: &[&str]) -> String {
        let output = Command::new("git")
            .current_dir(dir)
            .args(args)
            .output()
            .unwrap();
        assert!(
            output.status.success(),
            "git {args:?} in {}: {}",
            dir.display(),
            String::from_utf8_lossy(&output.stderr)
        );
        String::from_utf8(output.stdout).unwrap().trim_end().into()
    }

    fn seed(dir: &Path, message: &str) {
        git(
            dir,
            &[
                "-c",
                "user.name=Rexue Tests",
                "-c",
                "user.email=rexue@example.invalid",
                "-c",
                "commit.gpgSign=false",
                "commit",
                "--allow-empty",
                "-m",
                message,
            ],
        );
    }

    #[test]
    fn separate_git_dir_resolves_primary_before_creating_from_linked() -> anyhow::Result<()> {
        let temp = tempfile::tempdir()?;
        let root = temp.path().canonicalize()?;
        let main = root.join("main");
        let meta = root.join("metadata");
        let linked = root.join("linked");
        git(
            &root,
            &[
                "init",
                "--template=",
                "-b",
                "main",
                &format!("--separate-git-dir={}", meta.display()),
                "main",
            ],
        );
        seed(&main, "primary");
        let config = Config::default();
        let worktrees = Worktrees::new(&config);
        let subdir = main.join("subdir");
        fs::create_dir(&subdir)?;
        let original = Selection { path: Some(subdir) };
        let rows = worktrees.list(&original)?;
        assert_eq!(rows.len(), 1);
        assert_eq!(rows[0].path, main);
        assert_eq!(rows[0].repo, main);
        assert_eq!(worktrees.current(&original)?.path, main);

        let added = worktrees.prepare(&original, "from-original", true, None)?;
        assert!(added.created);
        assert_eq!(added.path, main.join(".worktrees/from-original"));
        assert!(!meta.join(".worktrees").exists());

        git(
            &main,
            &[
                "worktree",
                "add",
                "-b",
                "native-linked",
                linked.to_str().unwrap(),
            ],
        );
        let connected = worktrees.prepare(&original, "native-linked", false, None)?;
        assert!(!connected.created);
        assert_eq!(connected.path, linked);

        let linked_selection = Selection {
            path: Some(linked.clone()),
        };
        let rows = worktrees.list(&linked_selection)?;
        assert_eq!(rows.len(), 2);
        assert!(rows.iter().any(|entry| entry.path == linked));
        assert!(rows.iter().any(|entry| entry.path == added.path));
        assert_eq!(worktrees.current(&linked_selection)?.path, linked);
        let connected = worktrees.prepare(&linked_selection, "from-original", false, None)?;
        assert!(!connected.created);
        assert_eq!(connected.path, added.path);

        let refs = git(&main, &["show-ref"]);
        let registrations = git(&main, &["worktree", "list", "--porcelain"]);
        let config_before = git(&meta, &["config", "--local", "--list"]);
        let exclude = fs::read(meta.join("info/exclude"))?;
        let error = worktrees
            .prepare(&linked_selection, "blocked", true, None)
            .unwrap_err()
            .to_string();
        assert!(
            error.contains("original checkout") && error.contains("core.worktree"),
            "{error}"
        );
        assert_eq!(git(&main, &["show-ref"]), refs);
        assert_eq!(
            git(&main, &["worktree", "list", "--porcelain"]),
            registrations
        );
        assert_eq!(git(&meta, &["config", "--local", "--list"]), config_before);
        assert_eq!(fs::read(meta.join("info/exclude"))?, exclude);
        assert!(!main.join(".worktrees/blocked").exists());
        assert!(!meta.join(".worktrees").exists());

        for (value, branch) in [
            (main.to_str().unwrap(), "absolute"),
            ("../main", "relative"),
        ] {
            git(&meta, &["config", "--local", "core.worktree", value]);
            let added = worktrees.prepare(&linked_selection, branch, true, None)?;
            assert!(added.created);
            assert_eq!(added.path, main.join(".worktrees").join(branch));
            assert!(added.path.join(".git").is_file());
            assert!(!meta.join(".worktrees").exists());
        }
        Ok(())
    }

    #[test]
    fn remote_connect_uses_fetch_sources_and_requires_one_matching_remote() -> anyhow::Result<()> {
        let temp = tempfile::tempdir()?;
        let root = temp.path().canonicalize()?;
        let main = root.join("main");
        let source = root.join("source");
        for (name, dir) in [("main", &main), ("source", &source)] {
            git(&root, &["init", "--template=", "-b", "main", name]);
            seed(dir, name);
        }
        let cases = [
            (
                "feature/slash",
                "refs/remotes/origin/mirror/feature/slash",
                "false",
            ),
            ("custom", "refs/custom/origin/renamed", "simple"),
        ];
        for branch in ["feature/slash", "custom", "ambiguous"] {
            git(&source, &["branch", branch]);
        }
        let remote_head = git(&source, &["rev-parse", "HEAD"]);
        let local_head = git(&main, &["rev-parse", "HEAD"]);
        assert_ne!(local_head, remote_head);
        for branch in ["feature/slash", "custom", "tag-only"] {
            git(&main, &["-c", "tag.gpgSign=false", "tag", branch]);
        }
        let source = source.to_str().unwrap();
        git(&main, &["remote", "add", "origin", source]);
        git(&main, &["remote", "add", "mirror", source]);
        // Git uses the first matching fetch refspec to resolve an upstream.
        git(
            &main,
            &[
                "config",
                "--replace-all",
                "remote.origin.fetch",
                "+refs/heads/custom:refs/custom/origin/renamed",
            ],
        );
        git(
            &main,
            &[
                "config",
                "--add",
                "remote.origin.fetch",
                "+refs/heads/*:refs/remotes/origin/mirror/*",
            ],
        );
        git(
            &main,
            &[
                "config",
                "--replace-all",
                "remote.mirror.fetch",
                "+refs/heads/ambiguous:refs/remotes/mirror/ambiguous",
            ],
        );
        git(&main, &["fetch", "--no-tags", "origin"]);
        git(&main, &["fetch", "--no-tags", "mirror"]);
        git(
            &main,
            &["config", "--local", "checkout.defaultRemote", "origin"],
        );

        let config = Config::default();
        let worktrees = Worktrees::new(&config);
        let selection = Selection {
            path: Some(main.clone()),
        };
        for (branch, upstream, auto_setup) in cases {
            git(
                &main,
                &["config", "--local", "branch.autoSetupMerge", auto_setup],
            );
            let added = worktrees.prepare(&selection, branch, false, None)?;
            assert!(added.created);
            assert_eq!(added.path, main.join(".worktrees").join(branch));
            assert_eq!(git(&added.path, &["rev-parse", "HEAD"]), remote_head);
            assert_eq!(
                git(
                    &added.path,
                    &["rev-parse", "--symbolic-full-name", "@{upstream}"]
                ),
                upstream
            );
            assert_eq!(
                git(
                    &main,
                    &["config", "--get", &format!("branch.{branch}.merge")]
                ),
                format!("refs/heads/{branch}")
            );
        }

        let refs = git(&main, &["show-ref"]);
        let registrations = git(&main, &["worktree", "list", "--porcelain"]);
        let config_before = git(&main, &["config", "--local", "--list"]);
        let exclude = fs::read(main.join(".git/info/exclude"))?;
        for (branch, message) in [
            ("ambiguous", "multiple remote"),
            ("tag-only", "unknown branch"),
        ] {
            let error = worktrees
                .prepare(&selection, branch, false, None)
                .unwrap_err()
                .to_string();
            assert!(error.contains(message) && error.contains(branch), "{error}");
            assert!(!main.join(".worktrees").join(branch).exists());
            assert_eq!(git(&main, &["show-ref"]), refs);
            assert_eq!(
                git(&main, &["worktree", "list", "--porcelain"]),
                registrations
            );
            assert_eq!(git(&main, &["config", "--local", "--list"]), config_before);
            assert_eq!(fs::read(main.join(".git/info/exclude"))?, exclude);
        }
        Ok(())
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn reads_porcelain_paths_heads_and_registration_flags() {
        let rows = parse_list(concat!(
            "worktree /repo\0HEAD 0123456789012345678901234567890123456789\0branch refs/heads/main\0\0",
            "worktree /elsewhere/spaces\tquote\"\nline\0HEAD 8765432187654321876543218765432187654321\0detached\0locked two\nlines\0\0",
            "worktree /missing\0HEAD 1234567812345678123456781234567812345678\0branch refs/heads/feature/a\0prunable reason\0\0",
        ).as_bytes()).unwrap();
        assert!(!rows.bare);
        assert_eq!(rows.anchor, Path::new("/repo"));
        assert_eq!(rows.entries.len(), 3);
        assert_eq!(rows.entries[0].branch.as_deref(), Some("main"));
        assert_eq!(
            rows.entries[1].path,
            Path::new("/elsewhere/spaces\tquote\"\nline")
        );
        assert_eq!(rows.entries[1].entry().name, "(detached 87654321)");
        assert_eq!(rows.entries[2].branch.as_deref(), Some("feature/a"));
        assert_eq!(rows.entries[2].repo, Path::new("/repo"));
    }

    #[test]
    fn bare_registration_is_the_anchor_and_has_no_checkout_entry() {
        let rows = parse_list(concat!(
            "worktree /repo.git\0bare\0\0",
            "worktree /elsewhere/checkout\0HEAD 0000000000000000000000000000000000000000000000000000000000000000\0branch refs/heads/main\0\0",
        ).as_bytes()).unwrap();
        assert!(rows.bare);
        assert_eq!(rows.anchor, Path::new("/repo.git"));
        assert_eq!(rows.entries.len(), 1);
        assert_eq!(rows.entries[0].repo, rows.anchor);
    }

    #[cfg(unix)]
    #[test]
    fn keeps_non_utf8_paths_as_os_bytes() {
        use std::os::unix::ffi::OsStrExt;
        let rows = parse_list(b"worktree /repo\xff\0bare\0\0").unwrap();
        assert_eq!(rows.anchor.as_os_str().as_bytes(), b"/repo\xff");
        assert!(checkout_target(&rows.anchor).is_err());
    }

    #[test]
    fn rejects_truncated_or_malformed_porcelain() {
        for input in [
            b"".as_slice(),
            b"worktree /repo\0bare\0",
            b"worktree relative\0bare\0\0",
            b"worktree /repo\0branch refs/heads/main\0\0",
            b"worktree /repo\0HEAD bad\0detached\0\0",
            b"worktree /repo\0HEAD 0123456789012345678901234567890123456789\0branch refs/heads/\xff\0\0",
        ] {
            assert!(parse_list(input).is_err(), "{input:?}");
        }
    }

    #[test]
    fn accepts_literal_git_branch_names_and_rejects_unsafe_operands() {
        let dir = tempfile::tempdir().unwrap();
        assert!(validate_branch(dir.path(), "feature/a").is_ok());
        for name in [
            "../outside",
            "feature/../outside",
            "feature//a",
            "feature/",
            "/absolute",
            "@{-1}",
            "-b",
            "HEAD",
            "feature\\a",
            "feature/.git",
        ] {
            assert!(validate_branch(dir.path(), name).is_err(), "{name}");
        }
    }
}
