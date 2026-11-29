use serde::{Deserialize, Serialize};
use std::path::PathBuf;
use unicode_casefold::{Locale, UnicodeCaseFold, Variant};

/// Unicode simple, non-Turkic folding for case-insensitive aliases.
/// Keep single-character folds (ß never expands to ss; dotted İ stays distinct).
pub fn alias_key(value: &str) -> String {
    value
        .chars()
        .map(|ch| {
            let mut lower = ch.to_lowercase();
            let first = lower.next().unwrap_or(ch);
            if lower.next().is_none() { first } else { ch }
        })
        .case_fold_with(Variant::Simple, Locale::NonTurkic)
        .collect()
}

pub(crate) fn clean(text: &str) -> String {
    strip_ansi_escapes::strip_str(text)
        .chars()
        .filter(|c| !c.is_control())
        .collect()
}

#[cfg(test)]
mod folding_tests {
    use super::alias_key;
    #[test]
    fn unicode_simple_alias_folding() {
        for (a, b) in [("ä", "Ä"), ("Σ", "ς"), ("ſ", "S"), ("K", "k"), ("ẞ", "ß")] {
            assert_eq!(alias_key(a), alias_key(b));
        }
        for (a, b) in [("ß", "ss"), ("İ", "i\u{307}"), ("I", "ı")] {
            assert_ne!(alias_key(a), alias_key(b));
        }
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "lowercase")]
pub enum Source {
    Agent,
    Rex,
    Config,
    Directory,
    Worktree,
}
impl Source {
    pub fn as_str(self) -> &'static str {
        match self {
            Self::Agent => "agent",
            Self::Rex => "rex",
            Self::Config => "config",
            Self::Directory => "directory",
            Self::Worktree => "worktree",
        }
    }
    pub fn glyph(self) -> &'static str {
        match self {
            Self::Agent => "󰚩",
            Self::Rex => "",
            Self::Config => "",
            Self::Directory => "",
            Self::Worktree => "",
        }
    }
}
#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct Agent {
    pub app: String,
    pub state: String,
    pub session_name: String,
    pub window_id: String,
    pub block_id: String,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct Tab {
    pub name: String,
    pub window_id: String,
    #[serde(default)]
    pub is_agent: bool,
    #[serde(default)]
    pub panes: Vec<Entry>,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct Entry {
    pub name: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub pane_title: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub program: Option<String>,
    #[serde(default)]
    pub path: PathBuf,
    /// Canonical project directory, or an empty path when unknown.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub project: Option<PathBuf>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub checkout_name: Option<String>,
    pub source: Source,
    #[serde(default)]
    pub session_id: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub window_id: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub block_id: Option<String>,
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub tabs: Vec<Tab>,
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub tab_names: Vec<String>,
    /// Display indices into tab_names; session and pane identity use full IDs.
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub agent_tab_indices: Vec<usize>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub agent: Option<Agent>,
    #[serde(default)]
    pub icon: Option<String>,
    #[serde(default)]
    pub alias: Option<String>,
    #[serde(default)]
    pub alias_auto_connect: bool,
}
impl Entry {
    pub fn new(name: impl Into<String>, path: impl Into<PathBuf>, source: Source) -> Self {
        Self {
            name: name.into(),
            pane_title: None,
            program: None,
            path: path.into(),
            project: None,
            checkout_name: None,
            source,
            session_id: None,
            window_id: None,
            block_id: None,
            tabs: Vec::new(),
            tab_names: Vec::new(),
            agent_tab_indices: Vec::new(),
            agent: None,
            icon: None,
            alias: None,
            alias_auto_connect: false,
        }
    }
    pub fn target(&self) -> &str {
        self.block_id()
            .or(self.window_id())
            .or(self.session_id.as_deref())
            .unwrap_or(&self.name)
    }
    pub fn window_id(&self) -> Option<&str> {
        self.agent
            .as_ref()
            .map(|agent| agent.window_id.as_str())
            .or(self.window_id.as_deref())
    }
    pub fn block_id(&self) -> Option<&str> {
        self.agent
            .as_ref()
            .map(|agent| agent.block_id.as_str())
            .or(self.block_id.as_deref())
    }
    pub fn is_session(&self) -> bool {
        self.source == Source::Rex && self.window_id().is_none() && self.block_id().is_none()
    }
    pub fn display_name(&self) -> String {
        match &self.agent {
            Some(agent) => format!("{} [{}]", self.name, agent.state),
            None => self.name.clone(),
        }
    }
}
