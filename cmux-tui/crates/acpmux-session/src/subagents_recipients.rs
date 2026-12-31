//! Subagent recipient lookup helpers (`subagents.rs`).

use super::{SubagentTree, truncate_label};

impl SubagentTree {
    /// The name a `SendMessage` to `to` reads by: the subagent whose agent id (what Claude Code
    /// names it by), session id or name `to` is, as its list names it (its name, else its task).
    /// None when no subagent of this session is `to`, or nothing names it.
    pub fn recipient(&self, to: &str) -> Option<String> {
        let to = to.trim();
        if to.is_empty() {
            return None;
        }
        let child = if self.parents.contains_key(to) {
            Some(to)
        } else {
            self.previews
                .iter()
                .find(|(_, p)| p.agent_id.as_deref() == Some(to))
                .map(|(id, _)| id.as_str())
        }?;
        self.names
            .get(child)
            .cloned()
            .or_else(|| {
                self.previews.get(child).and_then(|p| p.task.as_deref()).map(truncate_label)
            })
            .filter(|name| !name.trim().is_empty() && name != to)
    }
}
