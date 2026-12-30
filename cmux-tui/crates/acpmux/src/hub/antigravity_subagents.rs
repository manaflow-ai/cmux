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
use crate::antigravity_transcript::{ChildState, ParentMessage, Snapshot, TranscriptTail};
use crate::subagents::expiry::Ended;
use std::ffi::OsString;
use std::path::PathBuf;
use std::sync::OnceLock;
use std::time::Duration;

/// How often an active Antigravity chat checks its running subagents' `transcript.jsonl` files.
const POLL_INTERVAL: Duration = Duration::from_secs(1);

/// How long the 1 s tailer reuses projected stores for an adopted session whose `launch_env` is
/// not yet recorded in this daemon, avoiding per-second config/stat/profile-key work.
const ADOPTED_HOMES_TTL: Duration = Duration::from_secs(30);

/// Minimum interval between telemetry-only `subagent_progress` emissions for one running child
/// (state transitions and newly discovered `parentMessages` always emit immediately).
const TELEMETRY_THROTTLE: Duration = Duration::from_secs(3);

/// Maximum `TranscriptTail::poll_file` chunks drained during one reconciliation pass.
const MAX_RECONCILE_CHUNKS: usize = 64;

/// Maximum tail bytes read from a parent `transcript.jsonl` when resolving omitted `conversationId`s.
const TAIL_BYTES: u64 = 128 * 1024;

/// Maximum poll ticks spent solely waiting to discover a `conversationId` for unlinked foreground
/// Antigravity subagents when no linked child is running.
const MAX_UNLINKED_POLL_TICKS: u32 = 15;

/// Maximum cached child transcript descriptors held open by one session tailer.
const MAX_CACHED_FILES: usize = 32;

/// Initial and maximum backoff intervals when a child transcript does not yet exist on disk.
const MISSING_BACKOFF_INITIAL: Duration = Duration::from_secs(1);
const MISSING_BACKOFF_MAX: Duration = Duration::from_secs(30);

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

/// Active per-(Hub, session) async reconciliation keys so rapid tap lines do not pile up tasks.
fn active_reconcilers() -> &'static StdMutex<HashSet<(usize, String)>> {
    static ACTIVE: OnceLock<StdMutex<HashSet<(usize, String)>>> = OnceLock::new();
    ACTIVE.get_or_init(|| StdMutex::new(HashSet::new()))
}

struct ReconcileGuard {
    key: Option<(usize, String)>,
}

impl Drop for ReconcileGuard {
    fn drop(&mut self) {
        if let Some(key) = self.key.take() {
            active_reconcilers().lock().unwrap_or_else(|e| e.into_inner()).remove(&key);
        }
    }
}

/// Semantic progress fields compared across poll ticks so `last_activity_ms`-only transcript
/// bumps do not emit redundant `subagent_progress` records.
#[derive(Debug, Clone, PartialEq, Eq)]
struct ProgressKey {
    state: ChildState,
    tokens: u64,
    tool_uses: u64,
    action: Option<String>,
    model: Option<String>,
    last_message: Option<String>,
    result: Option<String>,
}

impl ProgressKey {
    fn from_snapshot(snap: &Snapshot) -> Self {
        Self {
            state: snap.state.clone(),
            tokens: snap.tokens,
            tool_uses: snap.tool_uses,
            action: snap.action.clone(),
            model: snap.model.clone(),
            last_message: snap.last_message.clone(),
            result: snap.result.clone(),
        }
    }
}

/// Per-subagent incremental tail state held only while the tailer task runs.
#[derive(Default)]
pub(super) struct TailEntry {
    pub(super) conversation_id: String,
    pub(super) tail: TranscriptTail,
    emitted: Option<ProgressKey>,
    emitted_parent_messages: HashSet<(u64, usize)>,
    last_progress_at: Option<tokio::time::Instant>,
    /// Already-verified transcript file kept open across poll ticks while the child runs,
    /// avoiding repeated root canonicalization and `O_NOFOLLOW` directory walks every second.
    pub(super) open_file: Option<std::fs::File>,
    /// Index into `homes` that last opened this child's transcript, tried first on reopen.
    preferred_home: Option<usize>,
    /// Consecutive poll attempts that found no transcript under any candidate home.
    pub(super) miss_streak: u32,
    /// Earliest poll instant to retry opening a missing transcript.
    pub(super) next_open_at: Option<tokio::time::Instant>,
    /// Candidate `homes` snapshot at the last miss so adding/changing a store retries immediately.
    last_miss_homes: Vec<PathBuf>,
    /// True when a telemetry-only update was deferred by [`TELEMETRY_THROTTLE`] and must still
    /// flush once the window elapses even if no new bytes are appended.
    pending_telemetry: bool,
}

impl TailEntry {
    fn reset_for_conversation(&mut self, conv_id: String) {
        self.conversation_id = conv_id;
        self.tail = TranscriptTail::default();
        self.emitted = None;
        self.emitted_parent_messages.clear();
        self.last_progress_at = None;
        self.open_file = None;
        self.preferred_home = None;
        self.miss_streak = 0;
        self.next_open_at = None;
        self.last_miss_homes.clear();
        self.pending_telemetry = false;
    }
}

/// One change discovered while polling a child transcript off the async runtime.
struct Delta {
    subagent_id: String,
    conversation_id: String,
    snapshot: Snapshot,
    /// Newly discovered `parentMessages` not yet emitted in any earlier record for this child.
    parent_messages: Vec<ParentMessage>,
}

fn inspect_transcript_with_roots(
    roots: &[(usize, super::super::media_read::VerifiedRoot)],
    conv_id: &str,
    parent_id: Option<&str>,
) -> (Snapshot, bool, Option<u64>) {
    if !super::super::subagent_transcript::plain_id(conv_id) {
        return (Snapshot::default(), false, None);
    }
    let Some((_, mut file)) = open_child_transcript_from(roots, None, conv_id) else {
        return (Snapshot::default(), false, None);
    };
    let mut tail = TranscriptTail::default();
    for _ in 0..MAX_RECONCILE_CHUNKS {
        let before = tail.offset();
        match tail.poll_file(&mut file, parent_id) {
            Ok(true) => {}
            Ok(false) if tail.offset() > before => {}
            Ok(false) | Err(_) => break,
        }
    }
    let meta = file.metadata().ok();
    let caught_up = meta.as_ref().is_some_and(|m| tail.offset() >= m.len());
    let mtime_ms = meta
        .and_then(|m| m.modified().ok())
        .and_then(|t| t.duration_since(std::time::UNIX_EPOCH).ok())
        .map(|d| d.as_millis() as u64);
    (tail.snapshot().clone(), caught_up, mtime_ms)
}

fn reconcile_children(
    homes: &[PathBuf],
    parent_id: Option<&str>,
    children: Vec<(String, String, Option<u64>)>,
    now_ms: u64,
) -> (Vec<Ended>, Vec<(String, u64)>, bool) {
    let roots = open_verified_roots(homes);
    let mut ended = Vec::new();
    let mut refreshed = Vec::new();
    let mut still_running = false;
    for (id, conv_id, started_at) in children {
        let (snap, caught_up, mtime_ms) =
            inspect_transcript_with_roots(&roots, &conv_id, parent_id);
        match snap.state {
            ChildState::Running => {
                // At EOF trust parsed transcript timestamps; if unread tail bytes remain (partial
                // trailing line or chunk cap), bound deferral by file mtime so a crashed partial
                // write still ages out after AGE_OUT_MS instead of staying alive forever.
                let activity_ms = if caught_up {
                    snap.last_activity_ms
                } else {
                    match (snap.last_activity_ms, mtime_ms) {
                        (Some(a), Some(b)) => Some(a.max(b)),
                        (a, b) => a.or(b),
                    }
                };
                if let Some(last) = activity_ms
                    && now_ms.saturating_sub(last) >= crate::subagents::expiry::AGE_OUT_MS
                {
                    ended.push(Ended {
                        id,
                        state: "disconnected",
                        reason: "aged_out",
                        ended_at: Some(last),
                        started_at,
                    });
                } else {
                    if let Some(last) = activity_ms.filter(|&at| at > 0) {
                        refreshed.push((id, last.min(now_ms)));
                    }
                    still_running = true;
                }
            }
            ChildState::Completed => {
                ended.push(Ended {
                    id,
                    state: "completed",
                    reason: "antigravity_transcript",
                    ended_at: snap.last_activity_ms,
                    started_at,
                });
            }
            ChildState::Failed(_) => {
                ended.push(Ended {
                    id,
                    state: "failed",
                    reason: "antigravity_transcript",
                    ended_at: snap.last_activity_ms,
                    started_at,
                });
            }
            ChildState::Cancelled => {
                ended.push(Ended {
                    id,
                    state: "cancelled",
                    reason: "antigravity_transcript",
                    ended_at: snap.last_activity_ms,
                    started_at,
                });
            }
        }
    }
    (ended, refreshed, still_running)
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
            let mut adopted_homes: Option<(std::time::Instant, Vec<PathBuf>)> = None;
            let mut unlinked_only_ticks: u32 = 0;
            loop {
                let (Some(hub), Some(session)) = (hub_weak.upgrade(), session_weak.upgrade())
                else {
                    break;
                };
                if hub.stopping.load(Ordering::SeqCst) {
                    break;
                }
                let keep = hub
                    .poll_antigravity_subagents_inner(
                        &session,
                        &mut tails,
                        Some(&mut adopted_homes),
                    )
                    .await;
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
        self.poll_antigravity_subagents_inner(session, tails, None).await
    }

    async fn poll_antigravity_subagents_inner(
        &self,
        session: &Session,
        tails: &mut HashMap<String, TailEntry>,
        adopted_homes: Option<&mut Option<(std::time::Instant, Vec<PathBuf>)>>,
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
        let has_launch_env = session.launch_env.lock().unwrap_or_else(|e| e.into_inner()).is_some();
        let homes = match (has_launch_env, adopted_homes) {
            (true, Some(slot)) => {
                *slot = None;
                self.antigravity_homes_for(session).await
            }
            (false, Some(slot)) => {
                if let Some((at, cached)) = slot.as_ref()
                    && at.elapsed() < ADOPTED_HOMES_TTL
                {
                    cached.clone()
                } else {
                    let resolved = self.antigravity_homes_for(session).await;
                    *slot = Some((std::time::Instant::now(), resolved.clone()));
                    resolved
                }
            }
            (_, None) => self.antigravity_homes_for(session).await,
        };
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
        // Sample Tokio's clock on the async thread so paused-time tests are deterministic.
        let poll_now = tokio::time::Instant::now();
        let (updated_tails, deltas, refreshed_activity) = tokio::task::spawn_blocking(move || {
            let mut deltas = Vec::new();
            let mut refreshed_activity: Vec<(String, u64)> = Vec::new();
            let mut cached_files = work.values().filter(|e| e.open_file.is_some()).count();
            let mut verified_roots: Option<Vec<(usize, super::super::media_read::VerifiedRoot)>> =
                None;
            for (subagent_id, conv_id) in running {
                if !super::super::subagent_transcript::plain_id(&conv_id) {
                    continue;
                }
                let entry = work.entry(subagent_id.clone()).or_default();
                if entry.conversation_id != conv_id {
                    if entry.open_file.is_some() {
                        cached_files = cached_files.saturating_sub(1);
                    }
                    entry.reset_for_conversation(conv_id.clone());
                }
                if !poll_entry_file(
                    entry,
                    &homes,
                    &mut verified_roots,
                    &conv_id,
                    parent_for_tail.as_deref(),
                    poll_now,
                    &mut cached_files,
                ) {
                    continue;
                }
                let snap = entry.tail.snapshot().clone();
                if snap.state == ChildState::Running
                    && let Some(at) = snap.last_activity_ms
                    && at > 0
                {
                    refreshed_activity.push((subagent_id.clone(), at));
                }
                if snap.tokens == 0
                    && snap.tool_uses == 0
                    && snap.action.is_none()
                    && snap.model.is_none()
                    && snap.parent_messages.is_empty()
                    && snap.state == ChildState::Running
                {
                    continue;
                }
                let new_parent_messages: Vec<ParentMessage> = snap
                    .parent_messages
                    .iter()
                    .filter(|m| !entry.emitted_parent_messages.contains(&(m.step, m.call_index)))
                    .cloned()
                    .collect();
                let progress_key = ProgressKey::from_snapshot(&snap);
                let terminal = snap.state != ChildState::Running;
                if terminal && entry.open_file.take().is_some() {
                    cached_files = cached_files.saturating_sub(1);
                }
                let state_changed =
                    entry.emitted.as_ref().is_none_or(|prev| prev.state != progress_key.state);
                let has_new_parent_messages = !new_parent_messages.is_empty();
                let telemetry_changed = entry.emitted.as_ref() != Some(&progress_key);
                let throttle_elapsed = entry
                    .last_progress_at
                    .is_none_or(|at| poll_now.saturating_duration_since(at) >= TELEMETRY_THROTTLE);
                let should_emit = if terminal || state_changed || has_new_parent_messages {
                    telemetry_changed || has_new_parent_messages
                } else {
                    telemetry_changed && throttle_elapsed
                };
                if should_emit {
                    entry.pending_telemetry = false;
                    for msg in &new_parent_messages {
                        entry.emitted_parent_messages.insert((msg.step, msg.call_index));
                    }
                    entry.emitted = Some(progress_key);
                    entry.last_progress_at = Some(poll_now);
                    deltas.push(Delta {
                        subagent_id,
                        conversation_id: conv_id,
                        snapshot: snap,
                        parent_messages: new_parent_messages,
                    });
                } else if telemetry_changed && !throttle_elapsed {
                    entry.pending_telemetry = true;
                }
            }
            (work, deltas, refreshed_activity)
        })
        .await
        .unwrap_or_default();
        *tails = updated_tails;

        if !refreshed_activity.is_empty() {
            let now = crate::store::now_ms();
            let mut tree = session.subagents.lock().unwrap_or_else(|e| e.into_inner());
            for (id, at) in refreshed_activity {
                tree.refresh_expiry_activity(&id, at.min(now));
            }
        }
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
    /// `transcript.jsonl`, settling completed, failed, or cancelled children into the session log.
    /// Returns `true` while at least one tracked Antigravity child is still running.
    pub(in crate::hub) async fn reconcile_antigravity_subagents(&self, session: &Session) -> bool {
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
        let homes = self.antigravity_homes_for(session).await;
        let parent_id = session.read_meta(|m| m.agent_session_id.clone());
        let now_ms = crate::store::now_ms();
        let (ended, refreshed, still_running) = tokio::task::spawn_blocking(move || {
            reconcile_children(&homes, parent_id.as_deref(), children, now_ms)
        })
        .await
        .unwrap_or((Vec::new(), Vec::new(), true));
        if !refreshed.is_empty() {
            let mut tree = session.subagents.lock().unwrap_or_else(|e| e.into_inner());
            for (id, at) in refreshed {
                tree.refresh_expiry_activity(&id, at);
            }
        }
        if !ended.is_empty() {
            self.end_subagents(session, ended);
        }
        still_running
    }

    /// Synchronous reconciliation over already-resolved `homes` (used only when no Tokio runtime
    /// is available, such as sync unit tests).
    pub(super) fn reconcile_antigravity_subagents_in(
        &self,
        session: &Session,
        homes: &[PathBuf],
    ) -> bool {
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
        let parent_id = session.read_meta(|m| m.agent_session_id.clone());
        let (ended, refreshed, still_running) =
            reconcile_children(homes, parent_id.as_deref(), children, crate::store::now_ms());
        if !refreshed.is_empty() {
            let mut tree = session.subagents.lock().unwrap_or_else(|e| e.into_inner());
            for (id, at) in refreshed {
                tree.refresh_expiry_activity(&id, at);
            }
        }
        if !ended.is_empty() {
            self.end_subagents(session, ended);
        }
        still_running
    }

    /// Reconciles `session`'s Antigravity children on `handle` (at most one pass in flight per
    /// session), then runs the aged-out sweep so transcript state settles before `aged_out`.
    pub(super) fn spawn_antigravity_reconcile_and_sweep(
        self: &Arc<Self>,
        handle: tokio::runtime::Handle,
        session: &Arc<Session>,
        force: bool,
    ) {
        let key = (Arc::as_ptr(self) as usize, session.id.clone());
        {
            let mut active = active_reconcilers().lock().unwrap_or_else(|e| e.into_inner());
            if !active.insert(key.clone()) {
                return;
            }
        }
        let hub_weak = Arc::downgrade(self);
        let session_weak = Arc::downgrade(session);
        handle.spawn(async move {
            let _guard = ReconcileGuard { key: Some(key) };
            let (Some(hub), Some(session)) = (hub_weak.upgrade(), session_weak.upgrade()) else {
                return;
            };
            if hub.stopping.load(Ordering::SeqCst) || session.purged.load(Ordering::SeqCst) {
                return;
            }
            let still_running = hub.reconcile_antigravity_subagents(&session).await;
            hub.finish_sweep_aged_subagents(&session, force);
            if still_running {
                hub.ensure_antigravity_subagent_tailer(&session);
            }
        });
    }

    pub(super) fn antigravity_brain_dirs(&self) -> Vec<PathBuf> {
        let mut dirs = vec![self.harness_homes().antigravity.join("brain")];
        if let Some(home) = dirs::home_dir() {
            let gui_brain = home.join(".gemini/antigravity/brain");
            if !dirs.contains(&gui_brain) {
                dirs.push(gui_brain);
            }
        }
        dirs
    }

    /// Candidate Antigravity stores for `session`: an isolated `HOME` from the running agent's
    /// recorded `launch_env` (avoiding config/stat/profile work on the 1 s poll loop), falling
    /// back to [`Self::launch_env`] when the session has not launched in this daemon, followed by
    /// `hub.harness_homes().antigravity`.
    pub(in crate::hub) async fn antigravity_homes_for(&self, session: &Session) -> Vec<PathBuf> {
        let isolated = match recorded_antigravity_home(session) {
            Some(home) => home,
            None => {
                let meta = session.meta();
                self.launch_env(&meta)
                    .await
                    .and_then(|(_, env)| env_antigravity_home(&env))
                    .or_else(|| env_antigravity_home(&meta.session_env))
            }
        };
        self.antigravity_homes_with(isolated)
    }

    /// Best-effort synchronous store lookup when no Tokio runtime is available.
    pub(in crate::hub) fn antigravity_homes_for_sync(&self, session: &Session) -> Vec<PathBuf> {
        let isolated = match recorded_antigravity_home(session) {
            Some(home) => home,
            None => {
                let meta = session.meta();
                env_antigravity_home(&meta.session_env).or_else(|| {
                    let cfg = self.config.try_read().ok()?;
                    let profile =
                        super::super::resolve::session_profile_for_meta(&cfg, &meta).ok()?;
                    env_antigravity_home(&profile.env)
                        .or_else(|| env_antigravity_home(&cfg.defaults_for(&meta.harness).env))
                })
            }
        };
        self.antigravity_homes_with(isolated)
    }

    fn antigravity_homes_with(&self, isolated: Option<PathBuf>) -> Vec<PathBuf> {
        let mut homes = Vec::with_capacity(2);
        if let Some(isolated) = isolated {
            homes.push(isolated);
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
            let mut records = Vec::with_capacity(deltas.len());
            for delta in deltas {
                // Keep expiry's last_event anchored to the transcript's own last activity while
                // Running so re-reading an old silent transcript after restart never resets AGE_OUT_MS.
                let clock = if delta.snapshot.state == ChildState::Running {
                    delta
                        .snapshot
                        .last_activity_ms
                        .filter(|&at| at > 0)
                        .map_or(now, |at| at.min(now))
                } else {
                    now
                };
                tree.set_clock(clock);
                let (kind, update) = build_update(&delta, now);
                let mut params = json!({"sessionId": session.id, "update": update});
                tree.annotate_live(&mut params, true);
                // `annotate_live` copied `parentMessages` into `_meta.acpmux.subagents[0]`, the
                // sole location clients read; drop the duplicate copy from `params.update`.
                if let Some(update) = params.get_mut("update").and_then(Value::as_object_mut) {
                    update.remove("parentMessages");
                }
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

/// Returns `Some(isolated)` when `session.launch_env` is recorded in this daemon (avoiding
/// config/stat/profile projection), or `None` for sessions not yet launched here (e.g. adopted).
fn recorded_antigravity_home(session: &Session) -> Option<Option<PathBuf>> {
    let launched = session
        .launch_env
        .lock()
        .unwrap_or_else(|e| e.into_inner())
        .as_ref()
        .map(env_antigravity_home)?;
    Some(launched.or_else(|| session.read_meta(|m| env_antigravity_home(&m.session_env))))
}

fn env_antigravity_home(env: &std::collections::BTreeMap<String, String>) -> Option<PathBuf> {
    env.get("HOME")
        .filter(|v| !v.contains('$'))
        .map(PathBuf::from)
        .filter(|p| p.is_absolute())
        .map(|home| home.join(".gemini/antigravity-cli"))
}

fn missing_backoff(streak: u32) -> Duration {
    let shift = streak.saturating_sub(1).min(5);
    let secs = MISSING_BACKOFF_INITIAL.as_secs().saturating_mul(1u64 << shift);
    Duration::from_secs(secs).min(MISSING_BACKOFF_MAX)
}

fn open_verified_roots(homes: &[PathBuf]) -> Vec<(usize, super::super::media_read::VerifiedRoot)> {
    homes
        .iter()
        .enumerate()
        .filter_map(|(idx, home)| {
            super::super::media_read::VerifiedRoot::open(home).ok().map(|root| (idx, root))
        })
        .collect()
}

fn open_child_transcript_from(
    roots: &[(usize, super::super::media_read::VerifiedRoot)],
    preferred_home: Option<usize>,
    conv_id: &str,
) -> Option<(usize, std::fs::File)> {
    let parts: [OsString; 5] = [
        "brain".into(),
        conv_id.into(),
        ".system_generated".into(),
        "logs".into(),
        "transcript.jsonl".into(),
    ];
    if let Some(pref) = preferred_home
        && let Some((idx, root)) = roots.iter().find(|(idx, _)| *idx == pref)
        && let Ok(file) = root.open_regular(&parts)
    {
        return Some((*idx, file));
    }
    for (idx, root) in roots {
        if preferred_home == Some(*idx) {
            continue;
        }
        if let Ok(file) = root.open_regular(&parts) {
            return Some((*idx, file));
        }
    }
    None
}

/// Polls one `TailEntry`, reusing its already-verified `File` handle across ticks when still live
/// (`links == 1`) and applying bounded backoff when the transcript does not yet exist.
/// Returns `true` when the caller should inspect `entry.tail.snapshot()` for an emission.
fn poll_entry_file(
    entry: &mut TailEntry,
    homes: &[PathBuf],
    verified_roots: &mut Option<Vec<(usize, super::super::media_read::VerifiedRoot)>>,
    conv_id: &str,
    parent_id: Option<&str>,
    poll_now: tokio::time::Instant,
    cached_files: &mut usize,
) -> bool {
    if let Some(mut file) = entry.open_file.take() {
        if let Ok(meta) = file.metadata()
            && meta.is_file()
            && super::super::media_read::file_links(&meta) == 1
        {
            if meta.len() == entry.tail.offset() {
                entry.open_file = Some(file);
                return entry.pending_telemetry;
            }
            let ok = entry.tail.poll_file(&mut file, parent_id).is_ok();
            if ok && entry.tail.snapshot().state == ChildState::Running {
                entry.open_file = Some(file);
            } else {
                *cached_files = cached_files.saturating_sub(1);
            }
            return ok;
        }
        // Unlinked or atomically replaced (`nlink == 0`): drop stale FD and reopen below.
        *cached_files = cached_files.saturating_sub(1);
    }
    if entry.next_open_at.is_some_and(|at| poll_now < at) && entry.last_miss_homes == homes {
        return false;
    }
    let roots = verified_roots.get_or_insert_with(|| open_verified_roots(homes));
    let Some((home_idx, mut file)) =
        open_child_transcript_from(roots, entry.preferred_home, conv_id)
    else {
        entry.miss_streak = entry.miss_streak.saturating_add(1);
        entry.next_open_at = Some(poll_now + missing_backoff(entry.miss_streak));
        if entry.last_miss_homes != homes {
            entry.last_miss_homes = homes.to_vec();
        }
        return false;
    };
    entry.miss_streak = 0;
    entry.next_open_at = None;
    entry.last_miss_homes.clear();
    entry.preferred_home = Some(home_idx);
    let polled = match entry.tail.poll_file(&mut file, parent_id) {
        Ok(polled) => polled,
        Err(_) => return false,
    };
    if entry.tail.snapshot().state == ChildState::Running && *cached_files < MAX_CACHED_FILES {
        entry.open_file = Some(file);
        *cached_files += 1;
    }
    polled || entry.pending_telemetry || entry.emitted.is_none()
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
    if !delta.parent_messages.is_empty() {
        let msgs: Vec<Value> = delta
            .parent_messages
            .iter()
            .map(|m| {
                let id = if m.call_index == 0 {
                    format!("{}:{}", delta.subagent_id, m.step)
                } else {
                    format!("{}:{}:{}", delta.subagent_id, m.step, m.call_index)
                };
                let mut obj = serde_json::Map::new();
                obj.insert("id".into(), json!(id));
                if let Some(at) = m.at_ms {
                    obj.insert("at".into(), json!(at));
                }
                obj.insert("text".into(), json!(m.text));
                Value::Object(obj)
            })
            .collect();
        update.insert("parentMessages".into(), Value::Array(msgs));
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
            if let Some(ended_at) = delta.snapshot.last_activity_ms {
                update.insert("endedAt".into(), json!(ended_at));
            }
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
            if let Some(ended_at) = delta.snapshot.last_activity_ms {
                update.insert("endedAt".into(), json!(ended_at));
            }
            if let Some(err) = err {
                update.insert("error".into(), json!(err));
            }
            ("subagent_state_update", Value::Object(update))
        }
        ChildState::Cancelled => {
            update.insert("sessionUpdate".into(), json!("subagent_state_update"));
            update.insert("state".into(), json!("cancelled"));
            if let Some(ended_at) = delta.snapshot.last_activity_ms {
                update.insert("endedAt".into(), json!(ended_at));
            }
            ("subagent_state_update", Value::Object(update))
        }
    }
}

#[path = "antigravity_subagent_resolve.rs"]
mod resolve;

#[cfg(all(test, acpmux_tests_hub))]
#[path = "antigravity_subagents_tests.rs"]
mod tests;

#[cfg(all(test, acpmux_tests_hub))]
#[path = "antigravity_subagents_cache_tests.rs"]
mod cache_tests;
