/// The settings that place and name the worktrees made here, as
/// `git.worktree.create` reads them (`cmux_config::worktree_names`).
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Names {
    /// `worktrees.location`: None for `~/.cmux/worktrees`.
    pub location: Option<serde_json::Value>,
    /// `worktrees.branchPrefix`, default `cmux/`.
    pub branch_prefix: String,
}

impl Default for Names {
    fn default() -> Self {
        Self {
            location: None,
            branch_prefix: cmux_config::worktree_names::DEFAULT_BRANCH_PREFIX.to_owned(),
        }
    }
}

impl Names {
    /// The settings file's values now; the defaults when it is missing or unreadable.
    pub fn read() -> Self {
        match crate::user_settings::read() {
            crate::user_settings::Settings::Parsed(doc) => Self::from_settings(&doc),
            _ => Self::default(),
        }
    }

    /// The values of the settings document `doc`.
    pub fn from_settings(doc: &serde_json::Value) -> Self {
        use cmux_config::worktree_names::{BRANCH_PREFIX_KEY, LOCATION_KEY, branch_prefix};
        let value = |key: &str| crate::user_settings::value(doc, key);
        Self {
            location: value(LOCATION_KEY),
            branch_prefix: branch_prefix(value(BRANCH_PREFIX_KEY).as_ref()),
        }
    }
}
