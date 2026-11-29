use super::{Catalog, Row};
use std::{
    collections::{BTreeMap, BTreeSet},
    path::Path,
};

pub(super) fn project_label(path: &Path) -> String {
    if path.as_os_str().is_empty() {
        return "Other sessions".into();
    }
    crate::session::abbreviate(path)
}

pub(super) fn append_children(
    children: &BTreeMap<Option<u64>, Vec<u64>>,
    parent: Option<u64>,
    entries: &mut Vec<u64>,
) {
    if let Some(ids) = children.get(&parent) {
        for &id in ids {
            entries.push(id);
            append_children(children, Some(id), entries);
        }
    }
}

pub(super) struct TreeView {
    parents: BTreeMap<u64, u64>,
    branches: BTreeSet<u64>,
    expanded: BTreeSet<u64>,
    search_folds: BTreeMap<u64, bool>,
}

impl TreeView {
    pub(super) fn new(catalog: &Catalog) -> Self {
        Self {
            parents: catalog.parents.clone(),
            branches: catalog.branches.clone(),
            expanded: catalog.expanded.clone(),
            search_folds: catalog.search_folds.clone(),
        }
    }

    pub(super) fn visible(&self, rows: &[Row], matches: &[usize], filtering: bool) -> Vec<usize> {
        let mut needed = BTreeSet::new();
        if filtering {
            for &index in matches {
                let mut id = rows[index].id;
                while needed.insert(id) {
                    let Some(&parent) = self.parents.get(&id) else {
                        break;
                    };
                    id = parent;
                }
            }
        }
        let mut open = BTreeSet::new();
        let mut visible = Vec::new();
        for (index, row) in rows.iter().enumerate() {
            let parent = self.parents.get(&row.id);
            if parent.is_some_and(|parent| !open.contains(parent)) {
                continue;
            }
            if filtering {
                let parent_opened = parent.and_then(|parent| self.search_folds.get(parent));
                if !needed.contains(&row.id) && parent_opened != Some(&true) {
                    continue;
                }
                if self.search_folds.get(&row.id) != Some(&false) {
                    open.insert(row.id);
                }
            } else if self.expanded.contains(&row.id) {
                open.insert(row.id);
            }
            visible.push(index);
        }
        visible
    }

    pub(super) fn last_children(&self, visible: impl Iterator<Item = u64>) -> BTreeMap<u64, u64> {
        visible
            .filter_map(|id| self.parents.get(&id).map(|&parent| (parent, id)))
            .collect()
    }

    pub(super) fn prefix(&self, id: u64, last_children: &BTreeMap<u64, u64>) -> String {
        let mut connectors = Vec::new();
        let mut child = id;
        while let Some(&parent) = self.parents.get(&child) {
            let is_last = last_children.get(&parent) == Some(&child);
            connectors.push(match (child == id, is_last) {
                (true, true) => "└── ",
                (true, false) => "├── ",
                (false, true) => "    ",
                (false, false) => "│   ",
            });
            child = parent;
        }
        let mut prefix = String::new();
        for connector in connectors.into_iter().rev() {
            prefix.push_str(connector);
        }
        if self.branches.contains(&id) {
            prefix.push_str(if last_children.contains_key(&id) {
                "▾ "
            } else {
                "▸ "
            });
        }
        prefix
    }
}
