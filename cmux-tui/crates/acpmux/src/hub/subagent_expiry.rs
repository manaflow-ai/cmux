//! Part of `Hub`; see `hub/mod.rs`. Ends the subagents that stopped running without their harness
//! saying so, by writing their ends into the chat's log (the rules: `crate::subagents::expiry`).

use super::*;
use crate::subagents::expiry::Ended;

#[path = "antigravity_subagents.rs"]
pub(super) mod antigravity_subagents;
impl Hub {
    /// Writes each of `ended`'s end into `session`'s log, as the harness would have: a
    /// `subagent_state_update` the tree annotates (its name, task, agent id, background mark),
    /// with `reason` naming the rule. Then the count and the work below the turn follow.
    pub(super) fn end_subagents(&self, session: &Session, ended: Vec<Ended>) {
        if ended.is_empty() {
            return;
        }
        let (records, before, after) = {
            let mut tree = session.subagents.lock().unwrap_or_else(|e| e.into_inner());
            let before = tree.running_count();
            let records: Vec<Value> = ended
                .into_iter()
                .map(|end| {
                    let mut update = serde_json::Map::new();
                    update.insert("sessionUpdate".into(), json!("subagent_state_update"));
                    update.insert("subagentSessionId".into(), json!(end.id));
                    update.insert("state".into(), json!(end.state));
                    update.insert("reason".into(), json!(end.reason));
                    update.insert("recovered".into(), json!(true));
                    // When it really ended and started (`subagents::expiry`), never the moment
                    // this record is written: a client draws the end where it happened.
                    if let Some(at) = end.ended_at {
                        update.insert("endedAt".into(), json!(at));
                    }
                    if let Some(at) = end.started_at {
                        update.insert("startedAt".into(), json!(at));
                    }
                    let mut params = json!({"sessionId": session.id, "update": update});
                    tree.annotate_live(&mut params, true);
                    json!({"jsonrpc": "2.0", "method": method::SESSION_UPDATE, "params": params})
                })
                .collect();
            (records, before, tree.running_count())
        };
        for record in records {
            self.append(session, "in", "subagent_state_update", record);
        }
        if after != before {
            self.subagents_running(session, after);
        }
        self.refresh_work_below(session);
    }

    /// Claude Code's whole list of its live background tasks (`system/background_tasks_changed`):
    /// the background subagents no longer in it end (`task_gone`).
    pub(super) fn subagent_tasks_changed(&self, session: &Session, line: &Value) {
        let Some(tasks) = line.get("tasks").and_then(Value::as_array) else { return };
        let live: HashSet<&str> =
            tasks.iter().filter_map(|t| t.get("task_id").and_then(Value::as_str)).collect();
        let ended = session
            .subagents
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .reconcile_tasks(&live, crate::store::now_ms());
        self.end_subagents(session, ended);
    }

    /// Claude Code's `system/task_notification`: the status it gives a running subagent's task is
    /// kept for its end (`SubagentTree::note_task_ended`).
    pub(super) fn subagent_task_notified(&self, session: &Session, line: &Value) {
        let text = |k: &str| line.get(k).and_then(Value::as_str).filter(|v| !v.is_empty());
        let Some(task) = text("task_id") else { return };
        let status = text("status").unwrap_or("completed");
        let mut tree = session.subagents.lock().unwrap_or_else(|e| e.into_inner());
        tree.set_clock(crate::store::now_ms());
        tree.note_task_ended(task, status);
    }

    /// Claude Code's `system/task_started`: a task that starts again (a SendMessage resume) no
    /// longer ends as its earlier notification said (`SubagentTree::note_task_started`).
    pub(super) fn subagent_task_started(&self, session: &Session, line: &Value) {
        let Some(task) = line.get("task_id").and_then(Value::as_str).filter(|v| !v.is_empty())
        else {
            return;
        };
        session.subagents.lock().unwrap_or_else(|e| e.into_inner()).note_task_started(task);
    }

    /// The running subagents quiet past the bound end (`aged_out`), checked at most once a minute
    /// per chat, or now when `force`.
    pub(super) fn sweep_aged_subagents(self: &Arc<Self>, session: &Arc<Session>, force: bool) {
        if !self.has_antigravity_subagent_tailer(session)
            && session.read_meta(super::stream::is_antigravity_meta)
            && !session
                .subagents
                .lock()
                .unwrap_or_else(|e| e.into_inner())
                .running_antigravity_children()
                .is_empty()
        {
            if let Ok(handle) = tokio::runtime::Handle::try_current() {
                self.spawn_antigravity_reconcile_and_sweep(handle, session, force);
                return;
            }
            let homes = self.antigravity_homes_for_sync(session);
            self.reconcile_antigravity_subagents_in(session, &homes);
        }
        self.finish_sweep_aged_subagents(session, force);
    }

    pub(super) fn finish_sweep_aged_subagents(&self, session: &Session, force: bool) {
        let ended = session
            .subagents
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .sweep_aged(crate::store::now_ms(), force);
        self.end_subagents(session, ended);
    }

    /// Reconciles stale Antigravity transcripts and expires aged-out background subagents during
    /// an idle reaper pass so a silent harness whose subagents died (e.g. after `usage.limit`)
    /// does not stay awake indefinitely.
    pub(super) async fn sweep_idle_subagents(&self, session: &Session) {
        let has_bg =
            session.subagents.lock().unwrap_or_else(|e| e.into_inner()).background_running() > 0;
        if !has_bg {
            return;
        }
        if session.read_meta(super::stream::is_antigravity_meta) {
            let _ = self.reconcile_antigravity_subagents(session).await;
        }
        self.finish_sweep_aged_subagents(session, false);
    }

    /// Whether a subagent-expiry record is pure cleanup that should not reset a session's idle clock.
    pub(super) fn subagent_expiry_bookkeeping(dir: &str, kind: &str, msg: &Value) -> bool {
        (dir == "in"
            && kind == "subagent_state_update"
            && msg.pointer("/params/update/recovered") == Some(&Value::Bool(true)))
            || (dir == "mux"
                && ((kind == "subagents_running" && msg.get("count") == Some(&json!(0)))
                    || (kind == "subagents_working"
                        && msg.get("since").is_some_and(Value::is_null))))
    }
}
