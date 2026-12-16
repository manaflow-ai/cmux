//! Live transcript tailer for running Antigravity (`agy acp`) subagents.
//!
//! `agy acp` does not stream child conversation events over the parent's ACP connection, but it
//! writes each child's live steps to `<antigravity_home>/brain/<conversationId>/.system_generated/logs/transcript.jsonl`.
//! When a chat has running Antigravity subagents with known `conversationId`s (`SubagentTree::antigravity_running`),
//! one lightweight per-session task polls their transcripts incrementally and emits standard
//! `subagent_progress` and `subagent_state_update` records into the chat's log. The task exits as
//! soon as no Antigravity subagents remain running or the chat is purged.

use super::super::*;
use crate::antigravity_transcript::{ChildState, Snapshot, TranscriptTail};
use std::ffi::OsString;
use std::path::PathBuf;
use std::sync::OnceLock;
use std::time::Duration;

/// How often an active Antigravity chat checks its running subagents' `transcript.jsonl` files.
const POLL_INTERVAL: Duration = Duration::from_secs(1);

/// Active per-(Hub, session) tailer keys so at most one tailer runs per session.
fn active_tailers() -> &'static StdMutex<HashSet<(usize, String)>> {
    static ACTIVE: OnceLock<StdMutex<HashSet<(usize, String)>>> = OnceLock::new();
    ACTIVE.get_or_init(|| StdMutex::new(HashSet::new()))
}

/// Per-subagent incremental tail state held only while the tailer task runs.
#[derive(Default)]
pub(super) struct TailEntry {
    pub(super) conversation_id: String,
    pub(super) tail: TranscriptTail,
    pub(super) emitted: Option<Snapshot>,
}

/// One change discovered while polling a child transcript off the async runtime.
struct Delta {
    subagent_id: String,
    conversation_id: String,
    snapshot: Snapshot,
}

impl Hub {
    /// Starts the per-session live transcript tailer if `session` has running Antigravity
    /// subagents with known `conversationId`s and no tailer is already active for it.
    pub(in crate::hub) fn ensure_antigravity_subagent_tailer(
        self: &Arc<Self>,
        session: &Arc<Session>,
    ) {
        if session.purged.load(Ordering::SeqCst) {
            return;
        }
        let has_running = !session
            .subagents
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .antigravity_running()
            .is_empty();
        if !has_running {
            return;
        }
        let key = (Arc::as_ptr(self) as usize, session.id.clone());
        {
            let mut active = active_tailers().lock().unwrap_or_else(|e| e.into_inner());
            if !active.insert(key.clone()) {
                return;
            }
        }
        let hub_weak = Arc::downgrade(self);
        let session_weak = Arc::downgrade(session);
        tokio::spawn(async move {
            let mut tails: HashMap<String, TailEntry> = HashMap::new();
            loop {
                let (Some(hub), Some(session)) = (hub_weak.upgrade(), session_weak.upgrade())
                else {
                    active_tailers().lock().unwrap_or_else(|e| e.into_inner()).remove(&key);
                    break;
                };
                let keep = hub.poll_antigravity_subagents(&session, &mut tails).await;
                if !keep {
                    let mut active = active_tailers().lock().unwrap_or_else(|e| e.into_inner());
                    let restarted = !session.purged.load(Ordering::SeqCst)
                        && !session
                            .subagents
                            .lock()
                            .unwrap_or_else(|e| e.into_inner())
                            .antigravity_running()
                            .is_empty();
                    if !restarted {
                        active.remove(&key);
                        break;
                    }
                }
                tokio::select! {
                    _ = tokio::time::sleep(POLL_INTERVAL) => {}
                    _ = hub.shutdown.notified() => {
                        active_tailers().lock().unwrap_or_else(|e| e.into_inner()).remove(&key);
                        break;
                    }
                }
            }
        });
    }

    /// Runs one poll pass for `session`'s running Antigravity subagents. Returns `true` while at
    /// least one Antigravity subagent remains running.
    pub(super) async fn poll_antigravity_subagents(
        &self,
        session: &Session,
        tails: &mut HashMap<String, TailEntry>,
    ) -> bool {
        if session.purged.load(Ordering::SeqCst) {
            return false;
        }
        let running =
            session.subagents.lock().unwrap_or_else(|e| e.into_inner()).antigravity_running();
        if running.is_empty() {
            return false;
        }
        let homes = self.antigravity_homes_for(session).await;
        let parent_id = session.read_meta(|m| m.agent_session_id.clone());
        let mut work = std::mem::take(tails);
        let running_keys: HashSet<String> = running.iter().map(|(id, _)| id.clone()).collect();
        work.retain(|id, _| running_keys.contains(id));

        let (updated_tails, deltas) = tokio::task::spawn_blocking(move || {
            let mut deltas = Vec::new();
            for (subagent_id, conv_id) in running {
                if !super::super::subagent_transcript::plain_id(&conv_id) {
                    continue;
                }
                let entry = work.entry(subagent_id.clone()).or_default();
                if entry.conversation_id != conv_id {
                    entry.conversation_id = conv_id.clone();
                    entry.tail = TranscriptTail::default();
                    entry.emitted = None;
                }
                let Some(mut file) = open_child_transcript(&homes, &conv_id) else {
                    continue;
                };
                if entry.tail.poll_file(&mut file, parent_id.as_deref()).is_err() {
                    continue;
                }
                let snap = entry.tail.snapshot().clone();
                if snap.tokens == 0
                    && snap.tool_uses == 0
                    && snap.action.is_none()
                    && snap.model.is_none()
                    && snap.state == ChildState::Running
                {
                    continue;
                }
                if entry.emitted.as_ref() != Some(&snap) {
                    entry.emitted = Some(snap.clone());
                    deltas.push(Delta { subagent_id, conversation_id: conv_id, snapshot: snap });
                }
            }
            (work, deltas)
        })
        .await
        .unwrap_or_default();
        *tails = updated_tails;

        if !deltas.is_empty() {
            self.emit_antigravity_deltas(session, deltas);
        }

        !session
            .subagents
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .antigravity_running()
            .is_empty()
    }

    /// Candidate Antigravity stores for `session`: an isolated `HOME` in the chat's spawn profile
    /// env (when configured), followed by `hub.harness_homes().antigravity`.
    pub(in crate::hub) async fn antigravity_homes_for(&self, session: &Session) -> Vec<PathBuf> {
        let mut homes = Vec::with_capacity(2);
        let meta = session.meta();
        let resolved = {
            let cfg = self.config.read().await;
            super::super::resolve::session_profile(
                &cfg,
                &meta.harness,
                &meta.cwd,
                meta.remote_origin,
            )
            .ok()
            .map(|profile| (profile, cfg.defaults_for(&meta.harness)))
        };
        if let Some((profile, defaults)) = resolved
            && let Ok(spawned) = self.spawn_profile_for(&meta, &profile, &defaults.env).await
            && let Some(env_home) = spawned
                .env
                .get("HOME")
                .filter(|v| !v.contains('$'))
                .map(PathBuf::from)
                .filter(|p| p.is_absolute())
        {
            homes.push(env_home.join(".gemini/antigravity-cli"));
        }
        let default_home = self.harness_homes().antigravity;
        if !homes.contains(&default_home) {
            homes.push(default_home);
        }
        homes
    }

    fn emit_antigravity_deltas(&self, session: &Session, deltas: Vec<Delta>) {
        let now = crate::store::now_ms();
        let (records, before, after) = {
            let mut tree = session.subagents.lock().unwrap_or_else(|e| e.into_inner());
            let before = tree.running_count();
            tree.set_clock(now);
            let mut records = Vec::with_capacity(deltas.len());
            for delta in deltas {
                let (kind, update) = build_update(&delta, now);
                let mut params = json!({"sessionId": session.id, "update": update});
                tree.annotate_live(&mut params, true);
                let record =
                    json!({"jsonrpc": "2.0", "method": method::SESSION_UPDATE, "params": params});
                records.push((kind, record));
            }
            (records, before, tree.running_count())
        };
        for (kind, record) in records {
            self.append(session, "in", kind, record);
        }
        if after != before {
            self.subagents_running(session, after);
        }
        self.refresh_work_below(session);
    }
}

fn open_child_transcript(homes: &[PathBuf], conv_id: &str) -> Option<std::fs::File> {
    let parts: [OsString; 5] = [
        "brain".into(),
        conv_id.into(),
        ".system_generated".into(),
        "logs".into(),
        "transcript.jsonl".into(),
    ];
    for home in homes {
        if let Ok(file) = super::super::media_read::open_regular_below(home, &parts) {
            return Some(file);
        }
    }
    None
}

fn build_update(delta: &Delta, now_ms: u64) -> (&'static str, Value) {
    let mut update = serde_json::Map::new();
    update.insert("subagentSessionId".into(), json!(delta.subagent_id));
    update.insert("agentId".into(), json!(delta.conversation_id));
    if delta.snapshot.tokens > 0 {
        update.insert("tokens".into(), json!(delta.snapshot.tokens));
    }
    if let Some(model) = &delta.snapshot.model {
        update.insert("model".into(), json!(model));
    }
    match &delta.snapshot.state {
        ChildState::Running => {
            update.insert("sessionUpdate".into(), json!("subagent_progress"));
            if delta.snapshot.tool_uses > 0 {
                update.insert("toolUses".into(), json!(delta.snapshot.tool_uses));
            }
            if let Some(started) = delta.snapshot.started_at_ms {
                update.insert("elapsedMs".into(), json!(now_ms.saturating_sub(started)));
            }
            if let Some(action) = &delta.snapshot.action {
                update.insert("action".into(), json!(action));
            }
            if let Some(last) = &delta.snapshot.last_message {
                update.insert("lastMessage".into(), json!(last));
            }
            ("subagent_progress", Value::Object(update))
        }
        ChildState::Completed => {
            update.insert("sessionUpdate".into(), json!("subagent_state_update"));
            update.insert("state".into(), json!("completed"));
            if let Some(last) = &delta.snapshot.last_message {
                update.insert("lastMessage".into(), json!(last));
            }
            if let Some(result) = &delta.snapshot.result {
                update.insert("result".into(), json!(result));
            }
            ("subagent_state_update", Value::Object(update))
        }
        ChildState::Failed(err) => {
            update.insert("sessionUpdate".into(), json!("subagent_state_update"));
            update.insert("state".into(), json!("failed"));
            if let Some(err) = err {
                update.insert("error".into(), json!(err));
            }
            ("subagent_state_update", Value::Object(update))
        }
        ChildState::Cancelled => {
            update.insert("sessionUpdate".into(), json!("subagent_state_update"));
            update.insert("state".into(), json!("cancelled"));
            ("subagent_state_update", Value::Object(update))
        }
    }
}

#[cfg(all(test, acpmux_tests_hub))]
#[path = "antigravity_subagents_tests.rs"]
mod tests;
