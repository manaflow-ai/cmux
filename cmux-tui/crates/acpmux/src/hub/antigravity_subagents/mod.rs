//! Hub wiring for live Antigravity (`agy acp`) subagent lifecycle tracking (`parse.rs`).

mod parse;

use crate::hub::{Hub, Session};
use crate::rpc::method;
use crate::store::SessionStatus;
use parse::{SubagentChange, Tracker, antigravity_homes};
use serde_json::{Value, json};
use std::collections::HashMap;
use std::path::PathBuf;
use std::sync::{Arc, Mutex as StdMutex, OnceLock};

/// Polling cadence of the background watcher while Antigravity subagents are active and the parent
/// is quiet on ACP stdout.
const WATCH_INTERVAL_MS: u64 = 1_500;
/// Cap on dormant session trackers retained in memory.
const MAX_TRACKED_SESSIONS: usize = 512;

static TRACKERS: OnceLock<StdMutex<HashMap<String, Tracker>>> = OnceLock::new();

fn trackers() -> &'static StdMutex<HashMap<String, Tracker>> {
    TRACKERS.get_or_init(|| StdMutex::new(HashMap::new()))
}

fn is_antigravity_session(session: &Session) -> bool {
    session.read_meta(|m| {
        m.family.as_deref() == Some("antigravity")
            || m.harness == "antigravity"
            || m.harness.starts_with("antigravity-")
    })
}

struct WatcherGuard {
    session_id: String,
}

impl Drop for WatcherGuard {
    fn drop(&mut self) {
        let mut map = trackers().lock().unwrap_or_else(|e| e.into_inner());
        if let Some(tracker) = map.get_mut(&self.session_id) {
            tracker.watcher_running = false;
        }
    }
}

impl Hub {
    /// Observes a live non-replay `session/update` on an Antigravity session, emitting any
    /// immediate subagent state transitions and syncing `agy`'s parent transcript when active.
    pub(in crate::hub) fn observe_antigravity_update(
        &self,
        session: &Arc<Session>,
        update: &Value,
    ) {
        if !is_antigravity_session(session) {
            return;
        }
        let now = crate::store::now_ms();
        let (outcome, has_active) = {
            let mut map = trackers().lock().unwrap_or_else(|e| e.into_inner());
            if map.len() >= MAX_TRACKED_SESSIONS && !map.contains_key(&session.id) {
                map.retain(|_, t| t.has_active());
            }
            let tracker = map.entry(session.id.clone()).or_default();
            let outcome = tracker.observe_tool_call(update, now);
            let has_active = tracker.has_active();
            (outcome, has_active)
        };
        self.emit_antigravity_subagent_updates(session, outcome.changes);
        if outcome.force_sync || has_active {
            self.sync_antigravity_subagents(session, outcome.force_sync);
        }
        if outcome.should_watch || self.antigravity_has_active(session) {
            self.ensure_antigravity_subagent_watcher(session);
        }
    }

    fn antigravity_has_active(&self, session: &Session) -> bool {
        let Some(map) = TRACKERS.get() else { return false };
        map.lock()
            .unwrap_or_else(|e| e.into_inner())
            .get(&session.id)
            .is_some_and(Tracker::has_active)
    }

    /// Clears active Antigravity subagents when a new turn starts or the harness exits.
    pub(in crate::hub) fn clear_antigravity_subagents(&self, session: &Session) {
        let Some(map) = TRACKERS.get() else { return };
        let mut guard = map.lock().unwrap_or_else(|e| e.into_inner());
        if session.status() == SessionStatus::Closed {
            guard.remove(&session.id);
        } else if let Some(tracker) = guard.get_mut(&session.id) {
            tracker.clear_active();
        }
    }

    /// Reads newly appended lines from `session`'s Antigravity transcript and emits any subagent
    /// state transitions into the session log.
    pub(in crate::hub) fn sync_antigravity_subagents(&self, session: &Session, force: bool) {
        let launch_env = session.launch_env.lock().unwrap_or_else(|e| e.into_inner()).clone();
        let homes = antigravity_homes(launch_env.as_ref());
        self.sync_antigravity_subagents_with_homes(session, &homes, force, crate::store::now_ms());
    }

    pub(in crate::hub) fn sync_antigravity_subagents_with_homes(
        &self,
        session: &Session,
        homes: &[PathBuf],
        force: bool,
        now_ms: u64,
    ) {
        let Some(agent_sid) = session.read_meta(|m| m.agent_session_id.clone()) else {
            return;
        };
        let changes = {
            let mut map = trackers().lock().unwrap_or_else(|e| e.into_inner());
            let Some(tracker) = map.get_mut(&session.id) else {
                return;
            };
            tracker.sync_with_homes(&agent_sid, homes, force, now_ms)
        };
        self.emit_antigravity_subagent_updates(session, changes);
    }

    /// Writes each live Antigravity subagent state change as a `subagent_state_update` record in
    /// `session`'s log and updates summary counts when they change.
    fn emit_antigravity_subagent_updates(&self, session: &Session, changes: Vec<SubagentChange>) {
        if changes.is_empty() {
            return;
        }
        let (records, running_changed, after, background_changed) = {
            let mut tree = session.subagents.lock().unwrap_or_else(|e| e.into_inner());
            let before = tree.running_count();
            let recent_before = tree.recent_revision();
            let bg_before = tree.background_running();
            tree.set_clock(crate::store::now_ms());
            let records: Vec<Value> = changes
                .into_iter()
                .map(|change| {
                    let mut update = serde_json::Map::new();
                    update.insert("sessionUpdate".into(), json!("subagent_state_update"));
                    update.insert("subagentSessionId".into(), json!(change.call_id));
                    update.insert("state".into(), json!(change.state));
                    if let Some(agent_id) = change.agent_id {
                        update.insert("agentId".into(), json!(agent_id));
                    }
                    if let Some(error) = change.error {
                        update.insert("error".into(), json!(error));
                    }
                    if let Some(last_message) = change.last_message {
                        update.insert("lastMessage".into(), json!(last_message));
                    }
                    if let Some(reason) = change.reason {
                        update.insert("reason".into(), json!(reason));
                    }
                    if let Some(ended_at) = change.ended_at {
                        update.insert("endedAt".into(), json!(ended_at));
                    }
                    if let Some(started_at) = change.started_at {
                        update.insert("startedAt".into(), json!(started_at));
                    }
                    let mut params = json!({"sessionId": session.id, "update": update});
                    tree.annotate_live(&mut params, true);
                    json!({"jsonrpc": "2.0", "method": method::SESSION_UPDATE, "params": params})
                })
                .collect();
            let after = tree.running_count();
            let running_changed = after != before || tree.recent_revision() != recent_before;
            let background_changed = tree.background_running() != bg_before;
            (records, running_changed, after, background_changed)
        };
        for record in records {
            self.append(session, "in", "subagent_state_update", record);
        }
        if running_changed {
            self.subagents_running(session, after);
        }
        if background_changed {
            self.refresh_work_below(session);
        }
    }

    /// Starts a lightweight scoped poll loop while Antigravity subagents are running so crashes or
    /// completions written while the parent is silent on ACP stdout still surface within ~1.5 s.
    fn ensure_antigravity_subagent_watcher(&self, session: &Arc<Session>) {
        let Some(hub_weak) = self.hub_ref.get().cloned() else {
            return;
        };
        {
            let mut map = trackers().lock().unwrap_or_else(|e| e.into_inner());
            let Some(tracker) = map.get_mut(&session.id) else {
                return;
            };
            if tracker.watcher_running || !tracker.has_active() {
                return;
            }
            tracker.watcher_running = true;
        }
        let session_weak = Arc::downgrade(session);
        let session_id = session.id.clone();
        self.scope.spawn_until_cancelled("antigravity-subagents", async move {
            let _guard = WatcherGuard { session_id };
            let mut interval =
                tokio::time::interval(std::time::Duration::from_millis(WATCH_INTERVAL_MS));
            interval.set_missed_tick_behavior(tokio::time::MissedTickBehavior::Delay);
            interval.tick().await;
            loop {
                interval.tick().await;
                let (Some(hub), Some(session)) = (hub_weak.upgrade(), session_weak.upgrade())
                else {
                    break;
                };
                if session.status() == SessionStatus::Closed
                    || !hub.antigravity_has_active(&session)
                {
                    break;
                }
                hub.sync_antigravity_subagents(&session, true);
                if !hub.antigravity_has_active(&session) {
                    break;
                }
            }
        });
    }
}

#[cfg(all(test, acpmux_tests_hub))]
mod tests;
