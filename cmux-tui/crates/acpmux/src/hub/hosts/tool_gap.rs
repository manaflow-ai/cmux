//! Reconcile tool updates from a reconnecting agent during journal recovery.

use super::*;

/// The inbound loop is active during recovery. Track only each tool's
/// latest transition, never its arguments or output. An end observed
/// after the journal snapshot must supersede the restored open call.
#[derive(Default)]
pub(in crate::hub) struct ToolGap {
    roots: Vec<String>,
    // A late receipt may be newer than the recovery snapshot. Retain
    // the turn identity until installation can match it to open work.
    yielded: Option<String>,
    changes: std::collections::HashMap<(String, String), (u64, bool)>,
}

pub(super) struct RestoringTools<'a>(&'a Session);

impl Drop for RestoringTools<'_> {
    fn drop(&mut self) {
        self.0.restoring_tools.lock().unwrap_or_else(|e| e.into_inner()).take();
    }
}

impl ToolGap {
    pub(super) fn begin(session: &Session) -> RestoringTools<'_> {
        let mut roots = session.read_meta(|m| {
            m.retired_agent_session_ids
                .iter()
                .chain(m.agent_session_id.iter())
                .cloned()
                .collect::<Vec<_>>()
        });
        // Hosted Claude sends updates using the ACP ID. A newer
        // native root does not turn old root IDs into subagents.
        roots.push(session.id.clone());
        *session.restoring_tools.lock().unwrap_or_else(|e| e.into_inner()) =
            Some(Self { roots, ..Default::default() });
        RestoringTools(session)
    }

    pub(in crate::hub) fn observe(session: &Session, params: &Value, h: u64) {
        let Some(update) = params.get("update") else { return };
        let kind = update.get("sessionUpdate").and_then(Value::as_str);
        if !matches!(kind, Some("tool_call" | "tool_call_update")) {
            return;
        }
        let Some(id) = update.get("toolCallId").and_then(Value::as_str) else { return };
        let status = update.get("status").and_then(Value::as_str);
        if status.is_none() && kind == Some("tool_call_update") {
            return;
        }
        let mut pending = session.restoring_tools.lock().unwrap_or_else(|e| e.into_inner());
        let Some(gap) = pending.as_mut() else { return };
        let owner = params.get("sessionId").and_then(Value::as_str).unwrap_or_default();
        let key = (id.to_owned(), owner.to_owned());
        if gap.changes.len() < 1024 || gap.changes.contains_key(&key) {
            gap.changes.insert(key, (h, matches!(status, Some("completed" | "failed"))));
        }
    }

    pub(in crate::hub) fn record_yield(&mut self, turn: &str) {
        self.yielded = Some(turn.to_owned());
    }

    pub(super) fn apply(self, work: &mut OpenWork) {
        if let Some(receipt) = self.yielded
            && work.turn.as_ref().is_some_and(|(_, turn, ..)| turn == &receipt)
        {
            work.yielded = true;
        }
        let mut changes: Vec<_> = self.changes.into_iter().collect();
        changes.sort_unstable_by_key(|(_, (h, _))| *h);
        for ((id, owner), (h, ended)) in changes {
            if h <= work.last_host_seq {
                continue;
            }
            let status = if ended { "completed" } else { "in_progress" };
            let update =
                json!({"sessionUpdate":"tool_call_update","toolCallId":id,"status":status});
            // Journal activity counts all outstanding tools. A child's
            // completion cannot close a same-named live parent call.
            let root = owner.is_empty()
                || self.roots.contains(&owner)
                || work.doing_sources.get(&id) == Some(&owner);
            if root || !ended || !work.doing.open_tools.contains(&id) {
                crate::hub::stalled_turn::track_tool(&mut work.open_tools, &update);
            }
            if root {
                work.doing.note(&update, crate::store::now_ms());
                if ended {
                    work.doing_sources.remove(&id);
                } else {
                    work.doing_sources.insert(id, owner);
                }
            }
        }
    }
}
