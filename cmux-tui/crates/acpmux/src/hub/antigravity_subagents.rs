//! Reconciles live Antigravity child subagents across parent turns from each child's
//! `transcript.jsonl` under `<antigravity-store>/brain/<conversationId>/.system_generated/logs/`.
//!
//! Over ACP, `agy` completes `invoke_subagent` ~1s after spawning the child and emits no further
//! updates for the child's conversation. Without transcript reconciliation, acpmux either falsely
//! marks children done when the parent turn ends or leaves them running forever. This watcher runs
//! only while an Antigravity session has live background children with a `conversationId`.

use super::*;
use crate::subagents::expiry::Ended;
use std::io::{Read as _, Seek as _, SeekFrom};
use std::path::{Path, PathBuf};
use std::sync::OnceLock;
use std::time::Duration;

/// Poll interval while an Antigravity session has active tracked child subagents.
const POLL_EVERY: Duration = Duration::from_secs(2);

/// Maximum tail bytes read from a child's `transcript.jsonl` on each check.
const TAIL_BYTES: u64 = 128 * 1024;

/// Active watcher registry keyed by `(hub_addr, session_id)` so each session runs at most one
/// background reconciler without touching `Session`'s layout.
static WATCHERS: OnceLock<std::sync::Mutex<HashSet<(usize, String)>>> = OnceLock::new();

fn watchers() -> &'static std::sync::Mutex<HashSet<(usize, String)>> {
    WATCHERS.get_or_init(|| std::sync::Mutex::new(HashSet::new()))
}

struct WatchGuard {
    key: (usize, String),
}

impl Drop for WatchGuard {
    fn drop(&mut self) {
        watchers().lock().unwrap_or_else(|e| e.into_inner()).remove(&self.key);
    }
}

/// Test-only override for the Antigravity `brain` directory (`<store>/brain`).
// test-hook-allow: per-test override matching `antigravity_stop::AGY_LOGS_FOR_TEST`.
#[cfg(test)]
pub(super) static AGY_BRAIN_FOR_TEST: std::sync::Mutex<Option<PathBuf>> =
    std::sync::Mutex::new(None);

fn brain_dirs() -> Vec<PathBuf> {
    #[cfg(test)]
    if let Some(dir) = AGY_BRAIN_FOR_TEST.lock().unwrap_or_else(|e| e.into_inner()).clone() {
        return vec![dir];
    }
    let mut dirs = vec![crate::adopt::HarnessHomes::from_env().antigravity.join("brain")];
    if let Some(home) = dirs::home_dir() {
        let gui_brain = home.join(".gemini/antigravity/brain");
        if !dirs.contains(&gui_brain) {
            dirs.push(gui_brain);
        }
    }
    dirs
}

/// Lifecycle state observed from an Antigravity child conversation's `transcript.jsonl`.
#[derive(Debug, Clone, PartialEq, Eq)]
pub(super) enum ChildLifecycle {
    Running { tool_uses: u64, tokens: u64, action: Option<String> },
    Completed { tool_uses: u64, tokens: u64, ended_at: Option<u64> },
    Failed { error: Option<String>, ended_at: Option<u64> },
}

/// Inspects `<brain>/<conv_id>/.system_generated/logs/transcript.jsonl` across candidate brain
/// directories and classifies whether the child subagent is still running, completed, or failed.
pub(super) fn inspect_transcript(brain_dirs: &[PathBuf], conv_id: &str) -> ChildLifecycle {
    if !is_safe_conv_id(conv_id) {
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

fn is_safe_conv_id(id: &str) -> bool {
    !id.is_empty()
        && id.len() <= 128
        && id.chars().all(|c| c.is_ascii_alphanumeric() || c == '-' || c == '_')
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
        let dirs = brain_dirs();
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

    /// Starts at most one lightweight background reconciler per Antigravity session whenever it
    /// has tracked background child subagents running. Exits as soon as all children settle.
    pub(in crate::hub) fn ensure_antigravity_subagent_watch(
        self: &Arc<Self>,
        session: &Arc<Session>,
    ) {
        if self.stopping.load(Ordering::SeqCst)
            || !session.read_meta(super::super::stream::is_antigravity_meta)
        {
            return;
        }
        let has_children = !session
            .subagents
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .running_antigravity_children()
            .is_empty();
        if !has_children {
            return;
        }
        let key = (Arc::as_ptr(self) as usize, session.id.clone());
        if !watchers().lock().unwrap_or_else(|e| e.into_inner()).insert(key.clone()) {
            return;
        }
        let hub = Arc::downgrade(self);
        let session = session.clone();
        let Ok(handle) = tokio::runtime::Handle::try_current() else {
            watchers().lock().unwrap_or_else(|e| e.into_inner()).remove(&key);
            return;
        };
        handle.spawn(async move {
            let _guard = WatchGuard { key };
            loop {
                tokio::time::sleep(POLL_EVERY).await;
                let Some(hub) = hub.upgrade() else { break };
                if hub.stopping.load(Ordering::SeqCst) {
                    break;
                }
                let hub_check = hub.clone();
                let session_check = session.clone();
                let still_running = tokio::task::spawn_blocking(move || {
                    hub_check.reconcile_antigravity_subagents(&session_check)
                })
                .await
                .unwrap_or(false);
                if !still_running {
                    break;
                }
            }
        });
    }
}

#[cfg(all(test, acpmux_tests_hub))]
#[path = "antigravity_subagents_tests.rs"]
mod tests;
