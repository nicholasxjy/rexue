use super::{Catalog, HELPER, InitialFocus};

// Preserve fzf positions, including rows such as agent status headings without a target ID.
fn row_ids(rows: &[u8]) -> impl Iterator<Item = Option<u64>> {
    rows.split(|byte| *byte == 0)
        .filter(|row| !row.is_empty())
        .map(|row| {
            let field = row.split(|byte| *byte == b'\t').next()?;
            std::str::from_utf8(field).ok()?.parse().ok()
        })
}

impl Catalog {
    pub(super) fn visible_focus(&self, focus: &InitialFocus, rows: &[u8]) -> Option<(u64, usize)> {
        let mut id = self.entries[self.initial_position(focus)?];
        loop {
            if let Some(position) = row_ids(rows).position(|row| row == Some(id)) {
                return Some((id, position));
            }
            id = *self.parents.get(&id)?;
        }
    }

    pub(super) fn load_position(&mut self, query: &str) -> Option<usize> {
        let (rendered_query, rows) = self.rendered_rows.as_ref()?;
        if rendered_query != query {
            return None;
        }
        let focus = self.initial_focus.take();
        let pending = self
            .cursor_after_reload
            .take()
            .filter(|(pending_query, _)| pending_query == query)
            .map(|(_, id)| id);
        for id in [pending, self.preferred_match.take()].into_iter().flatten() {
            if let Some(index) = row_ids(rows).position(|row| row == Some(id)) {
                return Some(index);
            }
        }
        let focus = focus.filter(|_| query.is_empty())?;
        // Start on the session when visible. The current marker still follows the exact pane.
        if let InitialFocus::Session { id, .. } = &focus
            && let Some(index) = row_ids(rows).position(|row| {
                row.and_then(|row| self.targets.get(&row))
                    .is_some_and(|entry| {
                        entry.is_session() && entry.session_id.as_ref() == Some(id)
                    })
            })
        {
            return Some(index);
        }
        self.visible_focus(&focus, rows).map(|(_, index)| index)
    }

    pub(super) fn tree_action(&mut self, action: &str, query: &str, field: Option<&str>) -> String {
        let id = field.and_then(|field| field.parse::<u64>().ok());
        if action == "accept" && !id.is_some_and(|id| self.is_project(id)) {
            // A newly typed query may still be loading while fzf displays the
            // previous selection. Its row can be an ancestor of the new match.
            let ready = self
                .rendered_rows
                .as_ref()
                .is_some_and(|(rendered_query, _)| rendered_query == query)
                && self
                    .preferred_match
                    .is_none_or(|preferred| Some(preferred) == id);
            return if ready && field != Some(super::GROUP_ID) {
                "print(accept)+accept".into()
            } else {
                String::new()
            };
        }
        let Some(id) = id else { return String::new() };
        let Some((rendered_query, rows)) = &self.rendered_rows else {
            return String::new();
        };
        if self.agents_only
            || rendered_query != query
            || (!self.is_branch(id) && !self.parents.contains_key(&id))
        {
            return String::new();
        }
        let (index, open) = {
            let mut visible = row_ids(rows);
            let Some(index) = visible.position(|row| row == Some(id)) else {
                return String::new();
            };
            // A visible branch's first child immediately follows it in tree order.
            let child = visible.next().flatten();
            (
                index,
                child.is_some_and(|next| self.parents.get(&next) == Some(&id)),
            )
        };
        let expand = match (action, open) {
            ("accept", _) => !open,
            ("expand", true) => return format!("pos({})", index + 2),
            ("expand", false) => true,
            ("collapse", true) => false,
            ("collapse", false) => {
                return self
                    .parents
                    .get(&id)
                    .and_then(|parent| row_ids(rows).position(|row| row == Some(*parent)))
                    .map_or_else(String::new, |index| format!("pos({})", index + 1));
            }
            _ => return String::new(),
        };
        if !self.is_branch(id) {
            return String::new();
        }
        if !query.is_empty() {
            self.search_folds.insert(id, expand);
        } else if expand {
            self.expanded.insert(id);
        } else {
            self.expanded.remove(&id);
        }
        self.invalidate_rows();
        self.cursor_after_reload = Some((query.to_owned(), id));
        format!("reload({HELPER} rows)")
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::{
        model::{Entry, Source, Tab},
        picker::{PickerOptions, rows},
    };
    use std::sync::Mutex;

    #[test]
    fn navigation_keeps_current_session_selected_and_ignores_stale_row_actions() {
        let mut session = Entry::new("server", "/repo", Source::Rex);
        session.project = Some("/repo".into());
        session.session_id = Some("session:full".into());
        session.tabs.push(Tab {
            name: "shell".into(),
            window_id: "window:full".into(),
            is_agent: false,
            panes: vec![],
        });
        let focus = InitialFocus::Session {
            id: "session:full".into(),
            window_id: Some("window:full".into()),
            block_id: None,
        };
        let mut catalog = Catalog::new(
            PickerOptions {
                show_tabs: true,
                expand_all_on_start: Some(false),
                ..Default::default()
            },
            vec![session],
        );
        catalog.initial_focus = Some(focus.clone());
        let project = catalog.entries[0];
        let state = Mutex::new(catalog);
        let folded = rows(&state, "").unwrap();
        assert_eq!(row_ids(&folded).collect::<Vec<_>>(), [Some(project)]);
        {
            let mut catalog = state.lock().unwrap();
            assert_eq!(catalog.load_position(""), Some(0));
            assert!(
                catalog
                    .tree_action("expand", "", Some(&project.to_string()))
                    .starts_with("reload(")
            );
        }
        let visible = rows(&state, "").unwrap();
        let (id, position) = state
            .lock()
            .unwrap()
            .visible_focus(&focus, &visible)
            .unwrap();
        let field = id.to_string();
        {
            let mut catalog = state.lock().unwrap();
            assert_eq!(
                catalog.targets[&id].session_id.as_deref(),
                Some("session:full")
            );
            assert!(catalog.targets[&id].is_session());
            assert_eq!(catalog.load_position(""), Some(0));
            assert!(
                catalog
                    .tree_action("accept", "shell", Some(&field))
                    .is_empty()
            );
            assert!(
                catalog
                    .tree_action("expand", "stale", Some(&field))
                    .is_empty()
            );
            assert!(!catalog.expanded.contains(&id));
            assert!(
                catalog
                    .tree_action("expand", "", Some(&field))
                    .starts_with("reload(")
            );
        }
        let visible = rows(&state, "").unwrap();
        let mut catalog = state.lock().unwrap();
        assert_eq!(catalog.load_position(""), Some(position));
        let (tab, tab_position) = catalog.visible_focus(&focus, &visible).unwrap();
        assert_eq!(catalog.targets[&tab].target(), "window:full");
        assert_eq!(
            catalog.tree_action("expand", "", Some(&field)),
            format!("pos({})", tab_position + 1)
        );
        assert_eq!(
            catalog.tree_action("collapse", "", Some(&tab.to_string())),
            format!("pos({})", position + 1)
        );
        catalog.tree_action("collapse", "", Some(&field));
        drop(catalog);
        // A query change can supersede a fold reload before fzf's load callback.
        let filtered = rows(&state, "shell").unwrap();
        let mut catalog = state.lock().unwrap();
        assert!(
            catalog
                .tree_action("accept", "shell", Some(&field))
                .is_empty()
        );
        let index = catalog.load_position("shell").unwrap();
        assert_eq!(row_ids(&filtered).nth(index), Some(Some(tab)));
    }
}
