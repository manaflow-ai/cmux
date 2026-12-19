//! Reconcile tool updates from a reconnecting agent during journal recovery.

use super::*;

/// The inbound loop is active during recovery. Track only each tool's
/// latest transition, never its arguments or output. An end observed
/// after the journal snapshot must supersede the restored open call.
#[derive(Default)]
pub(in crate::hub) struct ToolGap {
    own: Option<String>,
    changes: std::collections::HashMap<String, (u64, bool)>,
}

pub(super) struct RestoringTools<'a>(&'a Session);

impl Drop for RestoringTools<'_> {
    fn drop(&mut self) {
        self.0.restoring_tools.lock().unwrap_or_else(|e| e.into_inner()).take();
    }
}

impl ToolGap {
    pub(super) fn begin(session: &Session) -> RestoringTools<'_> {
        let own = session.read_meta(|m| m.agent_session_id.clone());
        *session.restoring_tools.lock().unwrap_or_else(|e| e.into_inner()) =
            Some(Self { own, ..Default::default() });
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
        if let Some(own) = gap.own.as_deref()
            && params.get("sessionId").and_then(Value::as_str).is_some_and(|s| s != own)
        {
            return;
        }
        if gap.changes.len() < 1024 || gap.changes.contains_key(id) {
            gap.changes.insert(id.to_owned(), (h, matches!(status, Some("completed" | "failed"))));
        }
    }

    pub(super) fn apply(self, work: &mut OpenWork) {
        for (id, (h, ended)) in self.changes {
            if h <= work.last_host_seq {
                continue;
            }
            let status = if ended { "completed" } else { "in_progress" };
            let update =
                json!({"sessionUpdate":"tool_call_update","toolCallId":id,"status":status});
            crate::hub::stalled_turn::track_tool(&mut work.open_tools, &update);
            work.doing.note(&update, crate::store::now_ms());
        }
    }
}
