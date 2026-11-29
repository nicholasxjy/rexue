use super::{Manager, State, git_anchor, normalize};
use crate::{
    config::expand_path,
    model::Entry,
    process,
    worktree::{Worktrees, detached_label},
};
use anyhow::{Context, Result};
use std::{
    collections::{BTreeMap, HashMap, HashSet},
    path::{Path, PathBuf},
    process::Command,
};

#[derive(Clone)]
struct Checkout {
    root: PathBuf,
    common_dir: PathBuf,
}

#[derive(Default)]
struct Repository {
    directory: Option<PathBuf>,
    project: Option<PathBuf>,
    occupied: HashSet<PathBuf>,
    labels: HashMap<PathBuf, Option<String>>,
    icon: Option<String>,
}

impl Manager {
    pub(super) fn discover_projects(
        &self,
        entries: &mut Vec<Entry>,
        configs: &[Entry],
        state: &State,
        visible: &impl Fn(&Entry) -> bool,
        worktrees: &Worktrees<'_>,
    ) {
        let mut git = GitDirectories::default();
        let mut repositories = BTreeMap::<PathBuf, Repository>::new();
        let mut session_checkouts = Vec::new();
        for (index, entry) in entries
            .iter_mut()
            .enumerate()
            .filter(|(_, e)| e.is_session())
        {
            let directory = normalize(Self::connection_path(entry, state));
            if let Some(checkout) = git.checkout(&directory) {
                let repo = repositories.entry(checkout.common_dir.clone()).or_default();
                // Hidden sessions still occupy their checkout, but do not introduce a project.
                repo.occupied.insert(checkout.root.clone());
                if visible(entry) {
                    repo.directory.get_or_insert_with(|| checkout.root.clone());
                    session_checkouts.push((index, checkout));
                }
            } else {
                entry.project = Some(directory);
            }
        }
        for entry in configs {
            let directory = existing_directory(&entry.path);
            if let Some(checkout) = git.checkout(&directory) {
                let repo = repositories.entry(checkout.common_dir).or_default();
                if visible(entry) {
                    repo.directory.get_or_insert(checkout.root);
                } else {
                    repo.occupied.insert(checkout.root);
                }
            }
        }
        for config in &self.config.worktree {
            let path = expand_path(&config.path).and_then(|path| {
                git.checkout(&existing_directory(&path)).with_context(|| {
                    format!(
                        "configured worktree repository is unavailable: {}",
                        path.display()
                    )
                })
            });
            match path {
                Ok(checkout) => {
                    let repo = repositories.entry(checkout.common_dir).or_default();
                    repo.directory.get_or_insert(checkout.root);
                    if repo.icon.is_none() {
                        repo.icon = config.icon.clone().filter(|icon| !icon.is_empty());
                    }
                }
                Err(error) => warn(&error),
            }
        }

        for repo in repositories.values_mut() {
            let Some(directory) = &repo.directory else {
                continue;
            };
            let rows = match worktrees.list_for_picker(directory) {
                Ok(rows) => rows,
                Err(error) => {
                    warn(&error);
                    continue;
                }
            };
            let Some(first) = rows.first() else { continue };
            let project = normalize(&first.repo);
            repo.project = Some(project.clone());
            for row in rows {
                let checkout = existing_directory(&row.path);
                if checkout.as_os_str().is_empty() || repo.labels.contains_key(&checkout) {
                    continue;
                }
                let mut entry = row.entry();
                repo.labels
                    .insert(checkout.clone(), Some(entry.name.clone()));
                if !repo.occupied.contains(&checkout) {
                    entry.project = Some(project.clone());
                    entry.checkout_name = Some(entry.name.clone());
                    entry.icon = repo.icon.clone().or(entry.icon);
                    entries.push(entry);
                }
            }
        }
        for (index, checkout) in session_checkouts {
            let repo = repositories.get_mut(&checkout.common_dir).unwrap();
            entries[index].project = Some(
                repo.project
                    .get_or_insert_with(|| {
                        // Resolve the live project's Git anchor even when listing yields no rows.
                        match git_anchor(&checkout.root) {
                            Ok(project) => project,
                            Err(error) => {
                                warn(&error.context(format!(
                                    "could not identify project for {}",
                                    checkout.root.display()
                                )));
                                checkout.common_dir.clone()
                            }
                        }
                    })
                    .clone(),
            );
            entries[index].checkout_name = repo
                .labels
                .entry(checkout.root.clone())
                .or_insert_with(|| git_label(&checkout.root))
                .clone();
        }
    }
}

fn existing_directory(path: &Path) -> PathBuf {
    if path.as_os_str().is_empty() {
        return PathBuf::new();
    }
    path.canonicalize()
        .ok()
        .filter(|path| path.is_dir())
        .unwrap_or_default()
}

// The nearest Git marker matters even when an ancestor checkout was already seen.
pub(super) fn git_directory(path: &Path) -> Option<&Path> {
    path.ancestors().find(|directory| {
        !directory.as_os_str().is_empty()
            && (directory.join(".git").symlink_metadata().is_ok()
                || (directory.join("HEAD").is_file() && directory.join("objects").is_dir()))
    })
}

#[derive(Default)]
struct GitDirectories(HashMap<PathBuf, Option<Checkout>>);

impl GitDirectories {
    fn checkout(&mut self, directory: &Path) -> Option<Checkout> {
        if !directory.is_dir() {
            return None;
        }
        let root = git_directory(directory)?;
        self.0
            .entry(root.to_owned())
            .or_insert_with(|| match git_checkout(root) {
                Ok(checkout) => Some(checkout),
                Err(error) => {
                    warn(&error.context(format!(
                        "could not inspect Git repository at {}",
                        root.display()
                    )));
                    None
                }
            })
            .clone()
    }
}

fn git_checkout(root: &Path) -> Result<Checkout> {
    Ok(Checkout {
        root: root.to_owned(),
        common_dir: crate::worktree::git_common_dir(root)?.canonicalize()?,
    })
}

fn git_label(root: &Path) -> Option<String> {
    let git = || {
        let mut command = Command::new("git");
        command.arg("-C").arg(root);
        command
    };
    if let Ok(branch) = process::text(git().args(["symbolic-ref", "--quiet", "--short", "HEAD"])) {
        return Some(branch.trim_end().to_owned());
    }
    match process::text(git().args(["rev-parse", "--short=8", "HEAD"])) {
        Ok(head) => Some(detached_label(head.trim_end())),
        Err(error) => {
            warn(&error.context(format!("could not identify checkout at {}", root.display())));
            None
        }
    }
}

fn warn(error: &anyhow::Error) {
    eprintln!("rexue: {error:#}");
}

#[cfg(test)]
mod tests;
