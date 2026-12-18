//! Live transcript tailing and cross-turn lifecycle reconciliation for Antigravity (`agy acp`)
//! subagents.
//!
//! `agy acp` completes `invoke_subagent` ~1 s after spawning a child and does not stream child
//! conversation events over the parent's ACP connection, but writes each child's live steps to
//! `<antigravity_home>/brain/<conversationId>/.system_generated/logs/transcript.jsonl`.
//!
//! - While a chat has running Antigravity subagents with known `conversationId`s
//!   (`SubagentTree::antigravity_running`), one lightweight per-session task polls their
//!   transcripts incrementally (`TranscriptTail`) and emits standard `subagent_progress` and
//!   `subagent_state_update` records into the chat's log.
//! - When no live tailer is active (e.g. during an aged sweep or after restart),
//!   [`Hub::reconcile_antigravity_subagents`] checks each running background child's transcript
//!   tail synchronously so finished or failed children settle cleanly instead of staying live
//!   forever.

use super::super::*;
use crate::antigravity_transcript::{ChildState, Snapshot, TranscriptTail};
use crate::subagents::expiry::Ended;
use std::ffi::OsString;
use std::io::{Read as _, Seek as _, SeekFrom};
use std::path::{Path, PathBuf};
use std::sync::OnceLock;
use std::time::Duration;

/// How often an active Antigravity chat checks its running subagents' `transcript.jsonl` files.
const POLL_INTERVAL: Duration = Duration::from_secs(1);

/// Maximum tail bytes read from a child's `transcript.jsonl` during synchronous reconciliation.
const TAIL_BYTES: u64 = 128 * 1024;

/// Maximum poll ticks spent solely waiting to discover a `conversationId` for unlinked foreground
/// Antigravity subagents when no linked child is running.
const MAX_UNLINKED_POLL_TICKS: u32 = 15;

/// Active per-(Hub, session) tailer keys so at most one tailer runs per session.
fn active_tailers() -> &'static StdMutex<HashSet<(usize, String)>> {
    static ACTIVE: OnceLock<StdMutex<HashSet<(usize, String)>>> = OnceLock::new();
    ACTIVE.get_or_init(|| StdMutex::new(HashSet::new()))
}

struct TailerGuard {
    key: Option<(usize, String)>,
}

impl Drop for TailerGuard {
    fn drop(&mut self) {
        if let Some(key) = self.key.take() {
            active_tailers().lock().unwrap_or_else(|e| e.into_inner()).remove(&key);
        }
    }
}

/// Test-only override for the Antigravity `brain` directory (`<store>/brain`).
// test-hook-allow: per-test override matching `antigravity_stop::AGY_LOGS_FOR_TEST`.
#[cfg(test)]
pub(super) static AGY_BRAIN_FOR_TEST: std::sync::Mutex<Option<PathBuf>> =
    std::sync::Mutex::new(None);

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

/// Lifecycle state observed from an Antigravity child conversation's `transcript.jsonl` tail.
#[derive(Debug, Clone, PartialEq, Eq)]
pub(super) enum ChildLifecycle {
    Running { tool_uses: u64, tokens: u64, action: Option<String> },
    Completed { tool_uses: u64, tokens: u64, ended_at: Option<u64> },
    Failed { error: Option<String>, ended_at: Option<u64> },
}

/// Inspects `<brain>/<conv_id>/.system_generated/logs/transcript.jsonl` across candidate brain
/// directories and classifies whether the child subagent is still running, completed, or failed.
pub(super) fn inspect_transcript(brain_dirs: &[PathBuf], conv_id: &str) -> ChildLifecycle {
    if !super::super::subagent_transcript::plain_id(conv_id) {
        return ChildLifecycle::Running { tool_uses: 0, tokens: 0, action: None };
    }
    let path = brain_dirs
        .iter()
        .map(|b| b.join(conv_id).join(".system_generated/logs/transcript.jsonl"))
        .find(|p| p.is_file());
    let Some(path) = path else {
        return ChildLifecycle::Running { tool_uses: 0, tokens: 0, action: None };
    };
    let Ok(text) = read_tail(&path, TAIL_BYTES) else {
        return ChildLifecycle::Running { tool_uses: 0, tokens: 0, action: None };
    };
    classify_jsonl(&text)
}

fn read_tail(path: &Path, max_bytes: u64) -> std::io::Result<String> {
    let mut file = std::fs::File::open(path)?;
    let len = file.metadata()?.len();
    let skip_first = len > max_bytes;
    if skip_first {
        file.seek(SeekFrom::Start(len.saturating_sub(max_bytes)))?;
    }
    let mut buf = Vec::new();
    file.read_to_end(&mut buf)?;
    let text = String::from_utf8_lossy(&buf);
    if skip_first && let Some((_, rest)) = text.split_once('\n') {
        Ok(rest.to_owned())
    } else {
        Ok(text.into_owned())
    }
}

/// Classifies an Antigravity `transcript.jsonl` tail into `Running`, `Completed`, or `Failed`.
pub(super) fn classify_jsonl(text: &str) -> ChildLifecycle {
    let mut tool_uses: u64 = 0;
    let mut tokens: u64 = 0;
    let mut action: Option<String> = None;
    let mut last: Option<Value> = None;

    for line in text.lines() {
        let trimmed = line.trim();
        if trimmed.is_empty() {
            continue;
        }
        let Ok(entry) = serde_json::from_str::<Value>(trimmed) else { continue };
        let input = entry.get("input_tokens").and_then(Value::as_u64).unwrap_or(0);
        let output = entry.get("output_tokens").and_then(Value::as_u64).unwrap_or(0);
        let step_tokens = input.saturating_add(output);
        if step_tokens > 0 {
            tokens = tokens.saturating_add(step_tokens);
        }
        if let Some(calls) = entry.get("tool_calls").and_then(Value::as_array) {
            tool_uses = tool_uses.saturating_add(calls.len() as u64);
            if let Some(name) = calls
                .last()
                .and_then(|c| c.get("name").or_else(|| c.get("tool")).and_then(Value::as_str))
                .filter(|s| !s.is_empty())
            {
                action = Some(name.to_owned());
            }
        }
        last = Some(entry);
    }

    let Some(entry) = last else {
        return ChildLifecycle::Running { tool_uses: 0, tokens: 0, action: None };
    };
    let kind = entry.get("type").and_then(Value::as_str).unwrap_or("");
    let status = entry.get("status").and_then(Value::as_str).unwrap_or("");
    let ended_at = entry
        .get("created_at")
        .and_then(Value::as_str)
        .and_then(|ts| chrono::DateTime::parse_from_rfc3339(ts).ok())
        .and_then(|dt| u64::try_from(dt.timestamp_millis()).ok());

    if kind == "ERROR_MESSAGE" || status == "ERROR" {
        let error = entry
            .get("error")
            .and_then(Value::as_str)
            .or_else(|| entry.get("content").and_then(Value::as_str))
            .map(str::trim)
            .filter(|s| !s.is_empty())
            .map(str::to_owned);
        return ChildLifecycle::Failed { error, ended_at };
    }

    let has_tool_calls =
        entry.get("tool_calls").and_then(Value::as_array).is_some_and(|calls| !calls.is_empty());

    if kind == "PLANNER_RESPONSE" && status == "DONE" && !has_tool_calls {
        return ChildLifecycle::Completed { tool_uses, tokens, ended_at };
    }

    ChildLifecycle::Running { tool_uses, tokens, action }
}

impl Hub {
    /// Whether a live Antigravity transcript tailer task is currently active for `session`.
    pub(super) fn has_antigravity_subagent_tailer(&self, session: &Session) -> bool {
        let key = (std::ptr::from_ref(self) as usize, session.id.clone());
        active_tailers().lock().unwrap_or_else(|e| e.into_inner()).contains(&key)
    }

    /// Starts the per-session live transcript tailer if `session` has running Antigravity
    /// subagents with known `conversationId`s and no tailer is already active for it.
    pub(in crate::hub) fn ensure_antigravity_subagent_tailer(
        self: &Arc<Self>,
        session: &Arc<Session>,
    ) {
        if session.purged.load(Ordering::SeqCst)
            || self.stopping.load(Ordering::SeqCst)
            || !session.read_meta(super::super::stream::is_antigravity_meta)
        {
            return;
        }
        self.ensure_antigravity_workflow_tailer(session);
        let has_parent = session.read_meta(|m| m.agent_session_id.is_some());
        let has_work = {
            let tree = session.subagents.lock().unwrap_or_else(|e| e.into_inner());
            !tree.antigravity_running().is_empty()
                || (has_parent && !tree.antigravity_unlinked_running().is_empty())
        };
        if !has_work {
            return;
        }
        let Ok(handle) = tokio::runtime::Handle::try_current() else {
            return;
        };
        let key = (Arc::as_ptr(self) as usize, session.id.clone());
        {
            let mut active = active_tailers().lock().unwrap_or_else(|e| e.into_inner());
            if !active.insert(key.clone()) {
                return;
            }
        }
        let hub_weak = Arc::downgrade(self);
        let session_weak = Arc::downgrade(session);
        handle.spawn(async move {
            let mut guard = TailerGuard { key: Some(key) };
            let mut tails: HashMap<String, TailEntry> = HashMap::new();
            let mut unlinked_only_ticks: u32 = 0;
            loop {
                let (Some(hub), Some(session)) = (hub_weak.upgrade(), session_weak.upgrade())
                else {
                    break;
                };
                if hub.stopping.load(Ordering::SeqCst) {
                    break;
                }
                let keep = hub.poll_antigravity_subagents(&session, &mut tails).await;
                let keep = if keep {
                    let has_linked = !session
                        .subagents
                        .lock()
                        .unwrap_or_else(|e| e.into_inner())
                        .antigravity_running()
                        .is_empty();
                    if has_linked {
                        unlinked_only_ticks = 0;
                        true
                    } else {
                        unlinked_only_ticks = unlinked_only_ticks.saturating_add(1);
                        unlinked_only_ticks < MAX_UNLINKED_POLL_TICKS
                    }
                } else {
                    false
                };
                if !keep {
                    let mut active = active_tailers().lock().unwrap_or_else(|e| e.into_inner());
                    let restarted = !session.purged.load(Ordering::SeqCst)
                        && !hub.stopping.load(Ordering::SeqCst)
                        && !session
                            .subagents
                            .lock()
                            .unwrap_or_else(|e| e.into_inner())
                            .antigravity_running()
                            .is_empty();
                    if !restarted {
                        if let Some(k) = guard.key.take() {
                            active.remove(&k);
                        }
                        break;
                    }
                }
                tokio::select! {
                    _ = tokio::time::sleep(POLL_INTERVAL) => {}
                    _ = hub.shutdown.notified() => {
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
        let parent_id = session.read_meta(|m| m.agent_session_id.clone());
        let (mut running, unlinked, already_bound) = {
            let tree = session.subagents.lock().unwrap_or_else(|e| e.into_inner());
            (
                tree.antigravity_running(),
                tree.antigravity_unlinked_running(),
                tree.antigravity_bound_conversations(),
            )
        };
        if running.is_empty() && (unlinked.is_empty() || parent_id.is_none()) {
            return false;
        }
        let homes = self.antigravity_homes_for(session).await;
        let mut newly_bound: Vec<(String, String)> = Vec::new();
        if !unlinked.is_empty()
            && let Some(parent_cid) = parent_id.clone()
        {
            let brain_dirs: Vec<PathBuf> = {
                let mut dirs: Vec<PathBuf> = homes.iter().map(|h| h.join("brain")).collect();
                for d in self.antigravity_brain_dirs() {
                    if !dirs.contains(&d) {
                        dirs.push(d);
                    }
                }
                dirs
            };
            let discovered = tokio::task::spawn_blocking(move || {
                resolve::discover_unlinked_from_parent_transcript(
                    &brain_dirs,
                    &parent_cid,
                    &unlinked,
                    &already_bound,
                )
            })
            .await
            .unwrap_or_default();
            if !discovered.is_empty() {
                let mut tree = session.subagents.lock().unwrap_or_else(|e| e.into_inner());
                for (call_id, conv_id) in discovered {
                    if tree.bind_antigravity_conversation(&call_id, &conv_id) {
                        newly_bound.push((call_id, conv_id));
                    }
                }
                running = tree.antigravity_running();
            }
        }
        if running.is_empty() {
            return parent_id.is_some()
                && !session
                    .subagents
                    .lock()
                    .unwrap_or_else(|e| e.into_inner())
                    .antigravity_unlinked_running()
                    .is_empty();
        }
        let mut work = std::mem::take(tails);
        let running_keys: HashSet<String> = running.iter().map(|(id, _)| id.clone()).collect();
        work.retain(|id, _| running_keys.contains(id));

        let parent_for_tail = parent_id.clone();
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
                if entry.tail.poll_file(&mut file, parent_for_tail.as_deref()).is_err() {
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

        if !newly_bound.is_empty() {
            let covered: HashSet<&str> = deltas.iter().map(|d| d.subagent_id.as_str()).collect();
            let remaining: Vec<(String, String)> =
                newly_bound.into_iter().filter(|(id, _)| !covered.contains(id.as_str())).collect();
            if !remaining.is_empty() {
                self.emit_antigravity_bound(session, remaining);
            }
        }
        if !deltas.is_empty() {
            self.emit_antigravity_deltas(session, deltas);
        }

        let tree = session.subagents.lock().unwrap_or_else(|e| e.into_inner());
        !tree.antigravity_running().is_empty()
            || (parent_id.is_some() && !tree.antigravity_unlinked_running().is_empty())
    }

    /// Reconciles every running Antigravity background child of `session` against its
    /// `transcript.jsonl`, settling completed/failed children into the session log.
    /// Returns `true` while at least one tracked Antigravity child is still running.
    pub(in crate::hub) fn reconcile_antigravity_subagents(&self, session: &Session) -> bool {
        if !session.read_meta(super::super::stream::is_antigravity_meta) {
            return false;
        }
        let children = session
            .subagents
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .running_antigravity_children();
        if children.is_empty() {
            return false;
        }
        let dirs = self.antigravity_brain_dirs();
        let mut ended = Vec::new();
        let mut still_running = false;
        for (id, conv_id, started_at) in children {
            match inspect_transcript(&dirs, &conv_id) {
                ChildLifecycle::Running { .. } => {
                    still_running = true;
                }
                ChildLifecycle::Completed { ended_at, .. } => {
                    ended.push(Ended {
                        id,
                        state: "completed",
                        reason: "antigravity_transcript",
                        ended_at,
                        started_at,
                    });
                }
                ChildLifecycle::Failed { ended_at, .. } => {
                    ended.push(Ended {
                        id,
                        state: "failed",
                        reason: "antigravity_transcript",
                        ended_at,
                        started_at,
                    });
                }
            }
        }
        if !ended.is_empty() {
            self.end_subagents(session, ended);
        }
        still_running
    }

    fn antigravity_brain_dirs(&self) -> Vec<PathBuf> {
        let mut dirs = Vec::new();
        #[cfg(test)]
        if let Some(dir) = AGY_BRAIN_FOR_TEST.lock().unwrap_or_else(|e| e.into_inner()).clone() {
            dirs.push(dir);
        }
        let configured = self.harness_homes().antigravity.join("brain");
        if !dirs.contains(&configured) {
            dirs.push(configured);
        }
        if let Some(home) = dirs::home_dir() {
            let gui_brain = home.join(".gemini/antigravity/brain");
            if !dirs.contains(&gui_brain) {
                dirs.push(gui_brain);
            }
        }
        dirs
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

#[path = "antigravity_subagent_resolve.rs"]
mod resolve;
#[path = "antigravity_workflows.rs"]
mod workflows;

#[cfg(all(test, acpmux_tests_hub))]
#[path = "antigravity_subagents_tests.rs"]
mod tests;
