//! Part of `Hub`; see `hub/mod.rs`. What a fork is told of its parent's live helpers.
//!
//! A fork copies the parent's conversation, so its agent reads the parent's `Task` calls,
//! sub-sessions and background tasks as its own and waits for them. They stay the parent's:
//! their completion notices and task ends are routed to the parent's session only (their
//! owner is the parent's id), and the fork has no handle on them. The fork's first turn
//! carries a note that names them and their owner (Leo, 2026-12-06: "our forking is kinda
//! funky maybe it doesnt bring over helpers but they're... semi both working on it?").

use super::*;
use crate::context_inventory::ContextPart;

/// What the agent answered `session/fork` with under `key`, or none.
pub(super) fn answered(res: &Value, key: &str) -> Option<crate::store::SharedValue> {
    res.get(key).cloned().filter(|v| !v.is_null()).map(Into::into)
}

/// The context part's source.
pub(super) const SOURCE: &str = "fork-helpers";

/// What of the parent still runs: helper labels (subagents and sub-sessions) and background
/// task labels.
#[derive(Debug, Default, Clone, PartialEq, Eq)]
pub(super) struct ParentWork {
    pub helpers: Vec<String>,
    pub tasks: Vec<String>,
}

impl ParentWork {
    pub(super) fn is_empty(&self) -> bool {
        self.helpers.is_empty() && self.tasks.is_empty()
    }
}

/// The first-turn note, or none when the parent has nothing running.
pub(super) fn note(
    parent_name: &str,
    parent_id: &str,
    fork_name: &str,
    work: &ParentWork,
) -> Option<String> {
    if work.is_empty() {
        return None;
    }
    let list = |label: &str, items: &[String]| {
        (!items.is_empty()).then(|| format!("{label}: {}", items.join("; ")))
    };
    let running: Vec<String> =
        [list("helpers and subagents", &work.helpers), list("background tasks", &work.tasks)]
            .into_iter()
            .flatten()
            .collect();
    Some(format!(
        "This chat, {fork_name}, was forked from {parent_name} ({parent_id}). Work the conversation above started in {parent_name} is still running there and stays with {parent_name} ({}). Their results and completion notices go to {parent_name}, never to you. Do not wait for, poll, stop or restate them; if you need one, ask {parent_name}.",
        running.join("; ")
    ))
}

/// Caps a label to one short line.
fn label(text: &str) -> String {
    let line = text.lines().next().unwrap_or_default().trim();
    short_text(line, 80)
}

impl Hub {
    /// The parent's helpers and background tasks that run now.
    pub(super) fn parent_work(&self, parent: &Session, turn_runs: bool) -> ParentWork {
        let mut helpers: Vec<String> = parent
            .subagents
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .running_now(turn_runs)
            .into_iter()
            .map(|(id, name)| match name {
                Some(name) => format!("{} ({id})", label(name)),
                None => id.to_owned(),
            })
            .collect();
        {
            let sessions = self.sessions.lock().unwrap_or_else(|e| e.into_inner());
            for id in self.subsessions.open_children(&parent.id) {
                if let Some(child) = sessions.get(&id)
                    && matches!(child.status(), SessionStatus::Running | SessionStatus::Waiting)
                {
                    helpers.push(format!("{} ({id})", child.read_meta(|m| m.name.clone())));
                }
            }
        }
        let filter = BgListFilter { running: true, ids: None };
        let listed = self.bg_list_where(parent, &BgScope::Every, &filter);
        let tasks = listed
            .get("tasks")
            .and_then(Value::as_array)
            .map(|tasks| {
                tasks
                    .iter()
                    .map(|t| {
                        let id = t.get("id").and_then(Value::as_str).unwrap_or("task");
                        let what = ["description", "command"]
                            .iter()
                            .find_map(|k| {
                                t.get(k).and_then(Value::as_str).filter(|s| !s.is_empty())
                            })
                            .unwrap_or_default();
                        format!("{id} {}", label(what)).trim().to_owned()
                    })
                    .collect()
            })
            .unwrap_or_default();
        ParentWork { helpers, tasks }
    }

    /// The part a fork's first turn carries about its parent's live work, if any.
    pub(super) fn fork_helpers_part(
        &self,
        parent: &Session,
        parent_name: &str,
        fork_name: &str,
        turn_runs: bool,
    ) -> Option<ContextPart> {
        let text = note(parent_name, &parent.id, fork_name, &self.parent_work(parent, turn_runs))?;
        Some(ContextPart {
            id: SOURCE.into(),
            source: SOURCE.into(),
            label: "Parent's running work".into(),
            tokens: crate::context_inventory::estimated_tokens(&text),
            included: true,
            editable: false,
            measurement: "estimated".into(),
            source_bytes: None,
            channel: Some("user-context".into()),
            text: Some(text.into()),
        })
    }
}

/// `parts` with the fork's note added. A native fork whose parent had delivered its context
/// keeps that in its transcript, so only the note is sent; otherwise the note joins the rest.
pub(super) fn with_part(
    parts: Option<Vec<ContextPart>>,
    delivered: bool,
    part: ContextPart,
) -> Vec<ContextPart> {
    let mut parts = if delivered { Vec::new() } else { parts.unwrap_or_default() };
    parts.retain(|p| p.source != SOURCE);
    parts.push(part);
    parts
}

#[cfg(all(test, acpmux_tests_hub))]
#[path = "fork_helpers_tests.rs"]
mod fork_helpers_tests;
