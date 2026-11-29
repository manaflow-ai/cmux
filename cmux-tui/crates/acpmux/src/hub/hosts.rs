//! `Hub` (`hub/mod.rs`): host adoption after restart (plans/cmux-next/durable-sessions.md 2.5).
//! Reattach, replay into the log, then rebuild turn and permission state.

use super::full_access_bound::FullAccessEnd;
use super::full_access_bound::OffLatch;
use super::person::ANSWERED_BY_SLOT;
use super::*;
use crate::agent::{Attached, HostKind, LateHostKind};
use crate::agent_host::{self, Liveness};
use crate::protocol::range;
use cmux_json::JsonSet as _;
use futures_util::StreamExt;

mod checkpoint;
mod journal;

/// `REPLAY_STALL`: wait per replayed entry, then recover from the log;
/// `REPLAY_CEILING`: one host's startup cap. Reattach resends too.
use crate::agent::{REPLAY_CEILING, REPLAY_STALL};

fn replay_stalls() -> bool {
    // Debug fixtures can hold replay proof back until a retry.
    #[cfg(debug_assertions)]
    {
        std::env::var_os("ACPMUX_TEST_REPLAY_INCOMPLETE").is_some()
            || std::env::var_os("ACPMUX_TEST_REPLAY_INCOMPLETE_FILE")
                .is_some_and(|path| Path::new(&path).exists())
    }
    #[cfg(not(debug_assertions))]
    {
        false
    }
}

/// Logged work in flight per host incarnation at last stop.
#[derive(Debug, Default, Clone, serde::Serialize, serde::Deserialize)]
pub(super) struct OpenWork {
    /// Unended turn: (seq, turnId, promptId, prompt, client, control).
    turn: Option<(u64, String, String, String, String, Control)>,
    /// Whether the open turn was started by the Cloud mobile relay.
    cloud_mobile_turn: bool,
    /// Summary line (`prompt_line.rs`); `None` if old.
    turn_line: Option<String>,
    turn_trigger: bool,
    /// Trust-gated (`trustGate`; old records: yes); so are continuations (`auto_resume.rs`).
    turn_trust_gate: bool,
    /// Carried (`carried`, `carried_turn.rs`): hub's prompt; never a steer.
    turn_carried: bool,
    /// The person's own prompt started this turn (`turn_started` `persons`).
    turn_persons: bool,
    /// `carriedTo` turn whose start the restart kept unlogged.
    carry_next: Option<(String, Value)>,
    /// A Web steer raised the carried-into turn early: it is a Web turn (`carried_turn.rs`).
    next_raised: bool,
    /// Start, last model work (Unix ms; `tap.rs` `logged_from_the_model`), kept (`stalled_turn.rs`).
    turn_at: u64,
    heard_at: u64,
    /// That turn's tool calls with no end logged (`stalled_turn.rs`).
    open_tools: std::collections::HashSet<String>,
    /// That turn's `session/prompt` id and logged answer.
    prompt_request: Option<Value>,
    prompt_response: Option<Value>,
    /// Steers (`_meta.steer`) by request id, with answers. Claude Code answers `steered` at once;
    /// codex-acp only its last prompt, so a steer may end the turn (`steer_end.rs`).
    steers: Vec<(Value, Option<Value>)>,
    /// Prompt ids (`_meta.promptId`) per request; `STEER_NO_TURN` requeues (`unread_steer.rs`).
    steer_prompts: HashMap<String, String>,
    /// Unanswered agent requests.
    requests: Vec<(Value, String, Option<Value>, Option<u64>)>,
    /// Asks: (permissionId, request, logged decision).
    pub(super) permissions: HashMap<String, (String, Value, Option<Value>)>,
    /// First-ask time and turn by permissionId, so a reissued ask keeps its age and turn.
    pub(super) asked_at: HashMap<String, (u64, Option<String>)>,
    /// Asks an ancestor session answered (`subsession_answer.rs`).
    ancestor_answers: std::collections::HashSet<String>,
    /// Withdrawn asks; MDM's off never re-asks a withdrawn ancestor answer (review 130 of #23322).
    withdrawn_asks: std::collections::HashSet<String>,
    /// Withdrawn before recorded; this incarnation only.
    pub(super) withdrawn: std::collections::HashSet<String>,
    /// Withdrawals without a `permission_decision` yet.
    pub(super) cancelled_permissions: std::collections::HashSet<String>,
    /// Queued fenced lines (`QUEUED_METHOD`, protocol 3) with no `WRITTEN_METHOD`.
    pub(super) unwritten: std::collections::BTreeSet<u64>,
    /// `unwritten` void: log or note unreadable, or no incarnation start.
    pub(super) receipts_unproven: bool,
    /// Max `hostSeq`; logged in order before ack, so the logged prefix.
    pub(super) last_host_seq: u64,
    /// Floor marks (`remote_floor.rs`): cancelled turn, last starter, "allow always" grant.
    floor_cancelled: Option<String>,
    last_control: Option<Control>,
    /// Last Web turn's and open turn's device: owner's phone stays on the floor.
    last_device: Option<String>,
    turn_device: Option<String>,
    harness_grant: bool,
    /// Host lacked a sandbox canary at start (`remote_sandbox.rs`).
    unsandboxed: bool,
    /// That turn's in-flight tools, latest tool, plan step (`hub/activity.rs`).
    doing: super::activity::TurnActivity,
    /// Main Claude turn was compacting at stop (logged `compaction`); Stop stays prompt-first.
    compacting: bool,
    /// Checkpointed process table (`journal.rs` `keep_processes`) for `recover_work`.
    #[serde(skip)]
    pub(super) processes: Option<super::processes::SavedProcesses>,
}

impl OpenWork {
    fn can_end_replayed_host(&self) -> bool {
        !self.receipts_unproven
            && self.turn.is_none()
            && self.carry_next.is_none()
            && self.requests.is_empty()
            && self.unwritten.is_empty()
            && !self.compacting
    }
}

/// What the host records say (`Hub::read_host_records`).
pub(super) struct HostRecords {
    /// Sessions whose agent host may still run (a live or unproven record).
    pub(super) live: std::collections::HashSet<String>,
    /// Unreadable records: host unknown (#23322, review 69).
    pub(super) unreadable: std::collections::HashSet<String>,
}

impl Hub {
    /// Live-host sessions; startup keeps their turns.
    pub(super) fn live_host_sessions() -> std::collections::HashSet<String> {
        Self::read_live_host_sessions().unwrap_or_default()
    }

    /// `live_host_sessions`, or `None` when the host records cannot be read.
    pub(super) fn read_live_host_sessions() -> Option<std::collections::HashSet<String>> {
        Self::read_host_records().map(|records| records.live)
    }

    /// Host records for the full-access bound.
    pub(super) fn read_host_records() -> Option<HostRecords> {
        let dir = agent_host::hosts_dir();
        let (good, bad) = agent_host::load_records(&dir).ok()?;
        let mut unreadable = std::collections::HashSet::new();
        let mut live: std::collections::HashSet<String> = good
            .into_iter()
            .filter(|(_, r)| {
                agent_host::liveness(&dir, &r.session_id, &r.start_nonce) != Liveness::Dead
            })
            .map(|(_, r)| r.session_id)
            .collect();
        for b in bad {
            // A dead host's unreadable record must not block the session.
            if let Some(nonce) = &b.start_nonce
                && agent_host::liveness(&dir, &b.session_id, nonce) == Liveness::Dead
            {
                let _ = crate::home_fs::remove_file(&b.path);
                continue;
            }
            unreadable.insert(b.session_id.clone());
            live.insert(b.session_id);
        }
        Some(HostRecords { live, unreadable })
    }

    /// Relink `child` (link lost, host alive) on `Inbound::LinkBroken` or `respond_answer`, so
    /// open requests (`ChildAgent::start_reader` keeps them) get real answers. Not under the
    /// spawn lock: a start holds it awaiting `initialize`, answered only here. Racers share one
    /// link (`ChildAgent::reattach_if_lost`). Returns liveness; false if exited, host dead (bounded
    /// as `readopt`), broken by a log failure (`reach_broken_link` backs off), session taken, or
    /// MDM's off (`end_every_managed_full_access`).
    pub(super) async fn reach_lost_link(
        self: &Arc<Self>,
        session: &Arc<Session>,
        child: &Arc<ChildAgent>,
    ) -> bool {
        // A stopped reader on an open-looking socket is a lost link too.
        if child.is_alive().await && !child.is_stopped() {
            return true;
        }
        let Some(record) = child.host_record() else { return false };
        // Ended on purpose (`kill`, failover): skip.
        if child.has_exited()
            || child.is_broken()
            || child.is_retired()
            || child.ended_on_purpose()
            || self.shutting_down()
            || self.full_access_managed_off()
        {
            return false;
        }
        let still_asked =
            session.child.lock().await.as_ref().is_some_and(|c| Arc::ptr_eq(c, child));
        if !still_asked {
            return false;
        }
        // Dead host swap: `agent_host/custody.rs`.
        #[cfg(unix)]
        if child.recover_host().await {
            return child.is_alive().await;
        }
        let dead = agent_host::wait_dead_async(
            agent_host::hosts_dir(),
            record.session_id.clone(),
            record.start_nonce.clone(),
            std::time::Duration::from_secs(2),
        )
        .await;
        if dead || child.has_exited() {
            return false;
        }
        let off = self.off_latch();
        match child.reattach_if_lost().await {
            Ok(true) => {
                self.append(session, "mux", "host_reattached", json!({"reason": "link_lost"}));
                self.judged_after_reattach(session, child, &off).await.is_some()
                    && child.is_alive().await
            }
            Ok(false) => child.is_alive().await,
            Err(e) => {
                tracing::warn!(session = %session.id, "agent host reattach after a lost link failed: {e:#}");
                false
            }
        }
    }

    /// Relink `child` after a log failure (full disk, F20) broke its link; replay from the last
    /// logged entry ends the open turn, which no new request can (it queues behind). Retries
    /// back off 250 ms to 5 s, one connect per try. One per link (`ChildAgent::claim_broken_retry`),
    /// until clean, the agent ends, or the hub shuts down.
    pub(super) async fn reach_broken_link(
        self: &Arc<Self>,
        session: &Arc<Session>,
        child: &Arc<ChildAgent>,
    ) {
        const FIRST: std::time::Duration = std::time::Duration::from_millis(250);
        const MOST: std::time::Duration = std::time::Duration::from_secs(5);
        let mut backoff = FIRST;
        loop {
            tokio::time::sleep(backoff).await;
            let still_asked =
                session.child.lock().await.as_ref().is_some_and(|c| Arc::ptr_eq(c, child));
            let over = !still_asked
                || child.has_exited()
                || child.is_retired()
                || child.ended_on_purpose()
                || self.shutting_down()
                || self.full_access_managed_off();
            if over || !child.is_broken() {
                child.release_broken_retry();
                // Lost a race to a break with none started: reclaim.
                if over || !child.is_broken() || !child.claim_broken_retry() {
                    return;
                }
            }
            let off = self.off_latch();
            match child.reattach_if_lost().await {
                Ok(true) => {
                    self.append(
                        session,
                        "mux",
                        "host_reattached",
                        json!({"reason": "entry_unlogged"}),
                    );
                    let _ = self.judged_after_reattach(session, child, &off).await;
                }
                Ok(false) => {}
                Err(e) => tracing::warn!(
                    session = %session.id,
                    "agent host reattach after an unlogged entry failed: {e:#}"
                ),
            }
            backoff = (backoff * 2).min(MOST);
        }
    }

    /// Readopt the host (link lost or first try failed).
    pub(super) async fn readopt(
        self: &Arc<Self>,
        session: &Arc<Session>,
    ) -> Option<Arc<ChildAgent>> {
        // Local reader stopped: reconnect only, or recovery redoes held work.
        let current = session.child.lock().await.clone();
        // Off read once with its count (`OffLatch`, #23322 review 68).
        let off = self.off_latch();
        // Link closed: harness exited (wait, bounded, for the host lock; caller starts fresh), or
        // host lives: reconnect, so the session never locks.
        if let Some(child) =
            current.as_ref().filter(|c| c.host_record().is_some() && !c.is_broken())
            && let Some(record) = child.host_record()
        {
            // Dead host swap (`agent_host/custody.rs`), then reach the agent.
            #[cfg(unix)]
            if child.recover_host().await && child.is_alive().await {
                return Some(child.clone());
            }
            let dead = agent_host::wait_dead_async(
                agent_host::hosts_dir(),
                record.session_id.clone(),
                record.start_nonce.clone(),
                std::time::Duration::from_secs(2),
            )
            .await;
            if dead || child.has_exited() {
                return None;
            }
            match child.reattach().await {
                Ok(()) => {
                    self.append(session, "mux", "host_reattached", json!({"reason": "link_lost"}));
                    return self.judged_after_reattach(session, child, &off).await;
                }
                Err(e) => {
                    tracing::warn!(session = %session.id, "agent host reattach after a lost link failed: {e:#}");
                    return None;
                }
            }
        }
        if let Some(child) = current.filter(|c| c.is_broken()) {
            match child.reattach().await {
                Ok(()) => {
                    return self.judged_after_reattach(session, &child, &off).await;
                }
                Err(e) => {
                    tracing::warn!(session = %session.id, "agent host reattach failed: {e:#}")
                }
            }
            return Some(child);
        }
        let dir = agent_host::hosts_dir();
        let (good, _) = agent_host::load_records(&dir).ok()?;
        let (_, record) = good.into_iter().find(|(_, r)| r.session_id == session.id)?;
        // A loaded Mac's adopted host is slow, not wedged; 5 s killed a live agent
        // (cmuxterm-hq#5545). A wedged one holds spawn lock and MDM gate up to 30 s.
        let adopted = agent_host::link::with_hello_budget(
            agent_host::link::ADOPT_HELLO_BUDGET,
            self.adopt_one(session, record, &off),
        )
        .await;
        if let Err(e) = adopted {
            tracing::warn!(session = %session.id, "agent host re-adoption failed: {e:#}");
        }
        session.child.lock().await.clone().filter(|c| c.host_record().is_some())
    }

    /// Ctrl-B for a chat on an adopted or reached host (`processes.rs`): what the host runs, not the
    /// config. A silent host goes by its profile's `kind`; no profile keeps the old. A late answer
    /// (behind the replay on a loaded Mac) decides on arrival; dropping it hid Ctrl-B.
    pub(super) async fn note_host_kind(
        self: &Arc<Self>,
        session: &Arc<Session>,
        child: &Arc<ChildAgent>,
        kind: Option<crate::config::HarnessKind>,
    ) {
        let moves = match child.host_kind().await {
            HostKind::Known(claude) => claude,
            HostKind::Late(late) => {
                self.learn_host_kind_late(session, child, late);
                match kind {
                    Some(kind) => super::processes::backgrounds_work(kind),
                    None => return,
                }
            }
            HostKind::Unknown => match kind {
                Some(kind) => super::processes::backgrounds_work(kind),
                None => return,
            },
        };
        session.backgrounds_work.store(moves, Ordering::SeqCst);
    }

    /// Late [`Hub::note_host_kind`]: sets Ctrl-B if `child` is still the agent. Weak handles;
    /// link end drops the wait.
    fn learn_host_kind_late(
        self: &Arc<Self>,
        session: &Arc<Session>,
        child: &Arc<ChildAgent>,
        late: LateHostKind,
    ) {
        let (session, child) = (Arc::downgrade(session), Arc::downgrade(child));
        self.scope.spawn_named("host-kind-late", async move {
            let Some(claude) = late.answer().await else { return };
            let Some(session) = session.upgrade() else { return };
            let current = session.child.lock().await.clone();
            if current.is_some_and(|c| std::ptr::eq(Arc::as_ptr(&c), child.as_ptr())) {
                session.backgrounds_work.store(claude, Ordering::SeqCst);
            }
        });
    }

    /// A reattached `child` under MDM's off (#23322, review 63): the replay is awaited (bounded)
    /// and the log judged again; full access or an incomplete replay ends it, returning None
    /// (caller starts fresh, or refuses if the host lived). Without the off (`off`, plus offs
    /// pushed since) it is handed out at once; the next off judges its replay
    /// (`FloorState::left_host_read`), counting full access until all is logged (review 1 of
    /// #26057). The replay ends before this daemon's `Resume`, not at the hello
    /// (`ChildAgent::learn_replay_end`, review 3); with MDM unset, learned in the background.
    async fn judged_after_reattach(
        &self,
        session: &Arc<Session>,
        child: &Arc<ChildAgent>,
        off: &OffLatch,
    ) -> Option<Arc<ChildAgent>> {
        session.floor.left_host_read.store(false, Ordering::SeqCst);
        // Policy not kept: stop (`policy_mode.rs`).
        if self.refuse_unheld(session).await {
            return None;
        }
        if !off.off() {
            let learning = child.clone();
            tokio::spawn(async move { learning.learn_replay_end(REPLAY_STALL).await });
            return Some(child.clone());
        }
        let replayed = match child.learn_replay_end(REPLAY_STALL).await {
            Some(end) => child.wait_replayed(end, REPLAY_STALL, REPLAY_CEILING).await,
            None => false,
        };
        session.floor.left_host_read.store(false, Ordering::SeqCst);
        let ended = if replayed {
            self.end_if_runs_full_access(session, true).await
        } else {
            self.end_managed_full_access(session).await
        };
        (ended == FullAccessEnd::NotInFullAccess).then(|| child.clone())
    }

    /// Whether a host for `session` may still run (a live or unproven record).
    pub(super) fn host_record_live(session_id: &str) -> bool {
        Self::live_host_sessions().contains(session_id)
    }

    /// Records prove no host runs; unread ones don't (#23322 review 66).
    pub(super) fn host_record_gone(session_id: &str) -> bool {
        Self::read_live_host_sessions().is_some_and(|live| !live.contains(session_id))
    }

    /// At start, before spawns; a prompt may adopt a host first (`readopt`).
    pub async fn adopt_agent_hosts(self: &Arc<Self>) {
        // MDM's off, read once with its push count (`OffLatch`, #23322 review 68).
        let off = self.off_latch();
        // Debug only: integration tests push the off during this bounded hold.
        #[cfg(debug_assertions)]
        if let Some(ms) =
            std::env::var("ACPMUX_TEST_ADOPT_HOLD_MS").ok().and_then(|v| v.parse::<u64>().ok())
        {
            tokio::time::sleep(std::time::Duration::from_millis(ms.min(10_000))).await;
        }
        // Pooled sessions of a previous daemon were never taken: end them.
        self.sweep_pool_hosts().await;
        let dir = agent_host::hosts_dir();
        let (good, bad) = match agent_host::load_records(&dir) {
            Ok(records) => records,
            Err(e) => {
                tracing::warn!("agent hosts: {e:#}");
                // Any host may still hold a line the previous daemon handed it (fail closed).
                self.hold_unresolved(None).await;
                return;
            }
        };
        // Per-host locks and replay: a slow host must not stall later chats. Eight at once; no
        // detached tasks. Hosts that missed hello retry once below.
        let missed = std::sync::Mutex::new(Vec::new());
        futures_util::stream::iter(good)
            .for_each_concurrent(8, |(_, record)| {
                let (dir, off, missed) = (&dir, &off, &missed);
                async move {
                    let session = record.session_id.clone();
                    if super::adopt_retry::adoption_hello_scope(self.adopt_record(dir, record, off))
                        .await
                    {
                        missed.lock().unwrap_or_else(|e| e.into_inner()).push(session);
                    }
                }
            })
            .await;
        let missed = missed.into_inner().unwrap_or_else(|e| e.into_inner());
        if !missed.is_empty() {
            let hub = self.clone();
            // task-owner: one pass per start, `ADOPT_HELLO_BUDGET` per host; one `readopt` took
            // first is found alive and left.
            tokio::spawn(async move { hub.retry_missed_adoptions(missed).await });
        }
        for unreadable in bad {
            // Nothing proves what it may still write: held until its host is proven gone.
            if !Self::host_record_gone(&unreadable.session_id) {
                self.hold_unresolved(Some(&unreadable.session_id)).await;
            }
            if let Some(session) = self.session_by_id(&unreadable.session_id) {
                // MDM's off/cleared grant (#23322): even unadoptable hosts end, by nonce.
                let ended = {
                    let _spawning = session.spawn_lock.lock().await;
                    self.ends_before_adoption(&session, off.off()).await
                };
                if ended && Self::host_record_gone(&session.id) {
                    continue;
                }
                self.mark_unadoptable(
                    &session,
                    json!({"recordVersion": unreadable.record_version, "reason": unreadable.reason}),
                );
            }
        }
    }

    pub(super) async fn adopt_record(
        self: &Arc<Self>,
        dir: &std::path::Path,
        record: agent_host::HostRecord,
        off: &OffLatch,
    ) -> bool {
        if agent_host::liveness(dir, &record.session_id, &record.start_nonce) == Liveness::Dead {
            agent_host::remove_artifacts(dir, &record);
            return false;
        }
        let Some(session) = self.session_by_id(&record.session_id) else {
            if !self.purged_at_start(&record.session_id) {
                // Unreadable chat (list failed, or newer-build metadata): agent and turn run on until a
                // start reads it; held as unresolved, as it may still write.
                tracing::warn!(
                    session = %record.session_id,
                    "agent host of a chat this start could not read: kept running, not adopted"
                );
                self.hold_unresolved(Some(&record.session_id)).await;
                return false;
            }
            // Purged session: nothing shows it, end it.
            let ended = end_host_blocking(
                dir.to_owned(),
                record.session_id.clone(),
                Some(record.start_nonce.clone()),
                Some(record.host_pid),
            )
            .await;
            if ended {
                agent_host::remove_artifacts(dir, &record);
            } else {
                self.hold_unresolved(Some(&record.session_id)).await;
            }
            return false;
        };
        // A prompt may adopt first (`readopt`). One link per host: a second loses the first's
        // open requests.
        let _spawning = self.spawn_lease(&session).await;
        if let Some(child) = session.child.lock().await.as_ref()
            && child.is_alive().await
        {
            return false;
        }
        // MDM's off or a cleared grant (`policy_source.rs`): ended, never adopted (#23322). A
        // failed end (review 51) is held till proven gone (`hold_unresolved`).
        if self.ends_before_adoption(&session, off.off()).await {
            if !Self::host_record_gone(&session.id) {
                self.hold_unresolved(Some(&session.id)).await;
            }
            return false;
        }
        if let Err(e) = self.adopt_one(&session, record, off).await {
            tracing::warn!(session = %session.id, "agent host adoption failed: {e:#}");
            return agent_host::link::missed_hello(&e);
        }
        false
    }

    /// End a running host with no adopted child (unadoptable, or link lost).
    pub(super) async fn end_unadopted_host(&self, session: &Session) {
        // A lost home's hosts may be another daemon's; ours ended with their folder.
        if crate::config::home_path_lost() {
            return;
        }
        let dir = agent_host::hosts_dir();
        let Ok((good, bad)) = agent_host::load_records(&dir) else { return };
        let record = good.iter().find(|(_, r)| r.session_id == session.id).map(|(_, r)| r.clone());
        let host = record
            .as_ref()
            .map(|r| (Some(r.start_nonce.clone()), Some(r.host_pid)))
            .or_else(|| {
                bad.iter()
                    .find(|b| b.session_id == session.id)
                    .map(|b| (b.start_nonce.clone(), b.host_pid))
            });
        let Some((nonce, host_pid)) = host else { return };
        if end_host_blocking(dir.clone(), session.id.clone(), nonce, host_pid).await {
            if let Some(record) = record {
                agent_host::remove_artifacts(&dir, &record);
            } else if let Some(b) = bad.iter().find(|b| b.session_id == session.id) {
                let _ = crate::home_fs::remove_file(&b.path);
            }
            self.append(session, "mux", "host_ended", json!({}));
        } else {
            tracing::warn!(session = %session.id, "could not end its unadopted agent host");
        }
    }

    /// Unknown `id` was purged: all folders listed (`LoadPlan::listed`), and not merely
    /// unreadable (`Store::unlisted`). A partial read purges nothing.
    fn purged_at_start(&self, id: &str) -> bool {
        self.load_plan.lock().unwrap_or_else(|e| e.into_inner()).listed
            && !self.store.unlisted().iter().any(|unread| unread == id)
    }

    pub(super) fn session_by_id(&self, id: &str) -> Option<Arc<Session>> {
        self.session_get(id)
    }

    pub(super) fn mark_unadoptable(&self, session: &Arc<Session>, detail: Value) {
        self.append(session, "mux", "host_unadoptable", detail);
        self.set_status(session, NotWaiting::Disconnected);
        self.save_meta(session);
    }

    /// `off`: MDM's off read once (`OffLatch`). The family gate holds from contact until
    /// `hold_unwritten`, so no off push returns between; any failure leaves a hold only the
    /// host's end settles (`link::adopt_untold`).
    async fn adopt_one(
        self: &Arc<Self>,
        session: &Arc<Session>,
        record: agent_host::HostRecord,
        off: &OffLatch,
    ) -> anyhow::Result<()> {
        let kept = record.clone();
        let mut hold = Some(self.family_hold().await);
        let adopted = self.adopt_held(session, record, off, &mut hold).await;
        if let Some(hold) = hold {
            Self::hold_fences(&session.id, hold, vec![agent_host::link::adopt_untold(&kept)]);
        }
        adopted
    }

    /// Reads `session`'s whole log on a blocking thread. Adoption reads it four times; on the
    /// executor a 1 GB log made a stop wait 583 ms (p50) (`tests/stop_under_load.rs`). A dropped
    /// caller leaves the read unobserved.
    async fn read_whole_log<T: Send + 'static>(
        self: &Arc<Self>,
        session: &Arc<Session>,
        read: impl FnOnce(&Hub, &Session) -> T + Send + 'static,
    ) -> anyhow::Result<T> {
        let (hub, session) = (self.clone(), session.clone());
        // bare blocking (daemon): owned startup, loader, probe, timer, or restore work
        tokio::task::spawn_blocking(move || processes::trim(&session, read(&hub, &session)))
            .await
            .map_err(|e| anyhow::anyhow!("the chat's log was not read: {e}"))
    }

    async fn adopt_held(
        self: &Arc<Self>,
        session: &Arc<Session>,
        record: agent_host::HostRecord,
        off: &OffLatch,
        hold: &mut Option<super::full_access_bound::FamilyHold>,
    ) -> anyhow::Result<()> {
        let incarnation = record.incarnation.clone();
        // Agent still starting at last stop: no agent session id, so every prompt would fail. End
        // it; the next prompt forks from the chat (`fork_start.rs`; cmux#50096).
        if session.read_meta(|m| m.agent_session_id.clone()).is_none() {
            let dir = agent_host::hosts_dir();
            let ended = end_host_blocking(
                dir.clone(),
                record.session_id.clone(),
                Some(record.start_nonce.clone()),
                Some(record.host_pid),
            )
            .await;
            if ended {
                agent_host::remove_artifacts(&dir, &record);
                hold.take();
            }
            tracing::warn!(session = %session.id, ended, "agent host ended at adoption: its start was cut by the restart, so the chat has no agent session; the next prompt starts it again");
            self.append(session, "mux", "host_ended", json!({"reason": "start_cut_by_restart"}));
            return Ok(());
        }
        let of = incarnation.clone();
        if session.read_meta(|m| m.remote_origin)
            && !self
                .read_whole_log(session, move |hub, s| hub.remote_host_env_current(s, &of))
                .await?
        {
            let dir = agent_host::hosts_dir();
            let ended = end_host_blocking(
                dir.clone(),
                record.session_id.clone(),
                Some(record.start_nonce.clone()),
                Some(record.host_pid),
            )
            .await;
            if ended {
                agent_host::remove_artifacts(&dir, &record);
                // Ended: nothing it had can be written now.
                hold.take();
            }
            self.append(
                session,
                "mux",
                "host_ended",
                json!({"reason": "remote_env_policy_changed"}),
            );
            return Ok(());
        }
        let of = incarnation.clone();
        let (resume_after, subagents, turn_open) = self
            .read_whole_log(session, move |hub, s| {
                // One fold of the log, which the reads below and recovery resume from.
                hub.save_checkpoint_now(s, &of);
                (hub.last_host_seq(s, &of), hub.subagents_from_log(s, &of), hub.log_turn_open(s))
            })
            .await?;
        // Seed subagents before replay: lines are tagged from the first (`work_below.rs`).
        self.seed_subagents(session, subagents);
        // And its open turn owns replay work until recovery (`background_turn.rs`).
        let _adopted_turn = self.hold_adopted_turn(session, turn_open);
        let tap = self.session_tap(session);
        let caller_token = record.caller_token.clone();
        let attached = ChildAgent::attach_hosted(
            &session.read_meta(|m| m.harness.clone()),
            record,
            resume_after,
            Vec::new(),
            session.inbound_tx().clone(),
            tap,
        )
        .await?;
        let (child, adopted) = match attached {
            Attached::Ready(child, adopted, _) => (child, adopted),
            Attached::Incompatible { min, max, host_build } => {
                // Replay unread: under MDM's off, full access (`unjudged_host`), ended by nonce; a failed
                // end stays held (`FullAccessEnd::StillRunning`). MDM unset: runs on unadoptable (#26337).
                session.floor.unjudged_host.store(true, Ordering::SeqCst);
                let ended = off.off()
                    && self.end_managed_full_access(session).await == FullAccessEnd::Ended;
                if ended {
                    hold.take();
                    return Ok(());
                }
                let ours = (agent_host::PROTOCOL_MIN, agent_host::PROTOCOL_MAX);
                let (_, detail) = range::agent_host_incompatible(ours, (min, max), &host_build);
                self.mark_unadoptable(session, detail);
                return Ok(());
            }
        };
        // Its replay is not known to be in the log until its end is learned (below).
        child.mark_replay_unknown();
        // Keep the owner's Cloud launch credential for the next start (`agent_credentials.rs`):
        // the host's word first (cmux#52399), else the agent's env, unless it exited (its pid may
        // be reused).
        if !self.hold_launch_credential(session, &adopted.launch_credential.0)
            && adopted.exited.is_none()
        {
            self.recover_credential(session, adopted.harness_pid.zip(adopted.harness_start));
        }
        let proven = self.adopt_caller_token(&session.id, caller_token, &incarnation);
        // A fork asks its start list (`spawn.rs`, at session/new).
        let meta = session.meta();
        let claude_recovery = super::credentials::claude_login_needs_restart(&meta)
            || self.has_saved_claude_token(session, &meta).await;
        let (_, env) = self.harness_env(&meta).await;
        let (all, kind) = {
            let cfg = self.config.read().await;
            let profile = cfg.profile(&meta.harness);
            let all = profile.is_some_and(|p| {
                crate::session_manifest::all_tools(meta.manifest.as_ref(), &meta.cwd, || {
                    crate::agent_tools::lists_all_tools(&meta.harness, p, &env, &meta.cwd)
                })
            });
            (all, profile.map(|p| p.kind))
        };
        child.all_tools.store(all, std::sync::atomic::Ordering::Relaxed);
        // Kept MCP servers (`hub/idle_census.rs`).
        self.restore_launch(session, &child, &incarnation, kind).await;
        *session.child.lock().await = Some(child.clone());
        self.wake_idle_reaper();
        self.spawn_inbound_loop(session).await;
        // Asked once the inbound loop drains the replay, which the answer comes behind.
        self.note_host_kind(session, &child, kind).await;
        // Scan once the host's buffer is all logged.
        let mut replayed = !replay_stalls()
            && child.wait_replayed(adopted.last_h, REPLAY_STALL, REPLAY_CEILING).await;
        session.floor.left_host_read.store(false, Ordering::SeqCst);
        let managed = off.off();
        // Claude login recovery reads rebuilt work; replay must reach Resume first.
        if claude_recovery || managed {
            replayed = replayed
                && match child.learn_replay_end(REPLAY_STALL).await {
                    Some(end) => child.wait_replayed(end, REPLAY_STALL, REPLAY_CEILING).await,
                    None => false,
                };
        } else {
            let learning = child.clone();
            tokio::spawn(async move { learning.learn_replay_end(REPLAY_STALL).await });
        }
        if !replayed {
            tracing::warn!(session = %session.id, "agent host replay incomplete; recovering from the partial log");
        }
        // MDM's off (#23322, review 60): what the host kept unattached is logged now; a mode it
        // moved to is judged before hand-out (callers hold the spawn lock); later reports reach
        // `write_mode_state`. An incomplete replay may hide one, so it ends (review 61). An off
        // pushed since counts (review 68). MDM unset: handed out; the next off rereads the log
        // (review 2 of #26057). Resume may be past `last_h` (review 3 of #26057).
        if managed || (claude_recovery && off.off()) {
            let ended = if replayed {
                self.end_if_runs_full_access(session, true).await
            } else {
                self.end_managed_full_access(session).await
            };
            if ended != FullAccessEnd::NotInFullAccess {
                // Ended: nothing it had can be written now. Still running: held until it ends.
                if ended == FullAccessEnd::Ended {
                    hold.take();
                }
                return Ok(());
            }
        }
        self.append(
            session,
            "mux",
            "host_adopted",
            json!({"incarnation": incarnation, "hostBuild": adopted.host_build, "resumedAfter": resume_after}),
        );
        // Its loop's timers outlived the daemon that heard them (`agent_timer.rs`).
        super::agent_timer::note_adopted_goal(session);
        // Policy not kept (no gate, or narrowed while unreached): stop (`policy_mode.rs`).
        if self.refuse_unheld(session).await {
            hold.take();
            return Ok(());
        }
        let of = incarnation.clone();
        let work = self
            .read_whole_log(session, move |hub, s| hub.recovery_work(s, &of, resume_after))
            .await?;
        // Handed on before recovery, which may take the family gate itself.
        if let (Some(record), Some(hold)) = (child.host_record(), hold.take()) {
            let told = replayed && adopted.version >= agent_host::QUEUED_VERSION;
            Self::hold_unwritten(session, hold, &record, told, &work);
        }
        let intact = adopted.acked_h <= resume_after && !work.receipts_unproven;
        let recovery_complete = claude_recovery && replayed && intact;
        // Retry checks the drained journal only; an intact prefix can be rechecked.
        let recovery_retryable = intact;
        let changes = session.status_changes.load(Ordering::SeqCst);
        self.recover_work(session, &child, &incarnation, work).await;
        if recovery_complete {
            child.mark_recovery_replay_complete();
        }
        if recovery_retryable {
            child.mark_recovery_replay_retryable();
        }
        // Status after recovery: before, `ready` showed between `host_adopted` and a running turn.
        // Recovery sets turn and `running` under the spawn lock. A status recovery wrote stands;
        // else set as `turns/finish.rs` `finish_turn` does: `waiting` if something asks, else
        // `ready`, under the permissions lock.
        if session.status_changes.load(Ordering::SeqCst) == changes && session.turn().is_none() {
            let state = session.permissions.lock().unwrap_or_else(|e| e.into_inner());
            match self.open_ask(session, &state) {
                Some(reason) => self.set_waiting(session, reason),
                None => self.set_status(session, super::NotWaiting::Ready),
            }
            drop(state);
        }
        self.restart_unproven(session, proven);
        self.save_meta(session);
        // Adopted: `wait_adopted` ends for this chat.
        self.chat_adopted(&session.id);
        Ok(())
    }

    /// The remote floor's marks of an adopted host (`open_work`).
    pub(super) fn recover_floor(session: &Session, work: &OpenWork) {
        session.floor.harness_grant.store(work.harness_grant, Ordering::SeqCst);
        session.floor.unsandboxed.store(work.unsandboxed, Ordering::SeqCst);
        session
            .floor
            .mark_last_turn(work.last_control == Some(Control::Web), work.last_device.clone());
        session.floor.cloud_mobile_turn.store(work.cloud_mobile_turn, Ordering::SeqCst);
        if let Some((_, turn_id, ..)) = &work.turn
            && work.floor_cancelled.as_ref() == Some(turn_id)
        {
            *session.floor.floor_cancelled_turn.lock().unwrap_or_else(|e| e.into_inner()) =
                Some(turn_id.clone());
        }
    }

    /// Rebuild the turn and the unanswered agent requests of an adopted host.
    async fn recover_work(
        self: &Arc<Self>,
        session: &Arc<Session>,
        child: &Arc<ChildAgent>,
        incarnation: &str,
        mut work: OpenWork,
    ) {
        Self::recover_floor(session, &work);
        session.compacting.store(work.compacting, Ordering::SeqCst);
        self.recover_processes(session, work.processes.take());
        // Carried turn cut before its prompt: it goes on (`carried_turn.rs`).
        if let Some((turn_seq, turn_id, prompt_id, prompt, client, control)) = work.turn.clone()
            && work.turn_carried
            && work.prompt_request.is_none()
        {
            let mut turn = match &work.turn_line {
                Some(line) => {
                    TurnInfo::prompted_as(&client, &prompt, &turn_id, &prompt_id, control, line)
                }
                None => TurnInfo::prompted(&client, &prompt, &turn_id, &prompt_id, control),
            };
            turn.trigger = work.turn_trigger;
            turn.turn_seq = turn_seq;
            if work.turn_at > 0 {
                turn.started_at = work.turn_at;
            }
            // A continuation keeps its start's gate.
            let continues = super::carried_turn::Continues {
                trust_gate: work.turn_trust_gate,
                trigger: work.turn_trigger,
                ..Default::default()
            };
            self.recover_carried(session, child, turn, None, continues);
        } else if work.turn.is_none()
            && let Some((from, record)) = &work.carry_next
            && let Some(next) = super::carried_turn::NextTurn::from_record(record)
        {
            let super::carried_turn::NextTurn { carried, next, continues } = next;
            let begin = Some((from.clone(), carried));
            self.recover_carried(session, child, next, begin, continues);
        } else if let Some((turn_seq, turn_id, prompt_id, prompt, client, control)) =
            work.turn.clone()
        {
            // A turn-ending steer answer settles it.
            let answer = work.prompt_response.clone().or_else(|| {
                work.steers.iter().find_map(|(_, a)| a.clone().filter(steer_answer_ends_turn))
            });
            match (work.prompt_request.clone(), answer) {
                // Prompt never reached this host: no answer.
                (None, _) => {
                    let error = "the agent host never received this turn's prompt";
                    self.append_unknown_outcome(session, json!({"status": "failed", "detail": "outcome_unknown", "turnSeq": turn_seq, "turnId": turn_id, "promptId": prompt_id, "error": error, "errorText": error, "trigger": work.turn_trigger}));
                    self.save_meta(session);
                }
                (Some(request_id), answer) => {
                    let outcome = super::prompt_ledger::recover(session, &prompt_id);
                    // A cut `/compact` is resent as itself (`auto_resume::resent_command`).
                    let slash = super::auto_resume::resent_command(&prompt).map(str::to_owned);
                    // The hub's own compactions are not continued, as a live turn's are not.
                    let own_compaction = prompt_id.starts_with("cache-compact-")
                        || prompt_id.starts_with(super::cold_wake::COMPACT_ID_PREFIX);
                    let goes_on = !work.turn_trigger && !own_compaction;
                    let trust_gate = work.turn_trust_gate;
                    // Before anything can force its end (`turn_answer`).
                    let ended = session.steer_end.subscribe();
                    // Its start as logged: a restart does not make it new.
                    let started_at = if work.turn_at > 0 { work.turn_at } else { now_ms() };
                    // Line as shown (`prompt_line.rs`); older: client's.
                    let line = work
                        .turn_line
                        .clone()
                        .unwrap_or_else(|| super::prompt_line::prompt_line(&prompt, &client, None));
                    self.resume_before_turn();
                    // Keep person's-prompt protection until first token (`auto_resume::start_turn`).
                    session
                        .awaiting_reply
                        .store(work.turn_persons && !work.turn_trigger, Ordering::SeqCst);
                    *session.turn.lock().unwrap() = Some(TurnInfo {
                        trigger: work.turn_trigger,
                        started_at,
                        client,
                        masked_preview: super::auto_resume::shown_line(&line),
                        prompt_preview: prompt,
                        turn_id: turn_id.clone(),
                        prompt_id: prompt_id.clone(),
                        turn_seq,
                        // Who prompted (`turn_started`); an older record without it is Web.
                        control,
                        doing: work.doing.clone(),
                        // A restart keeps no provenance of the turn: its History line stays.
                        notice: false,
                        // As logged (`turn_started` `persons`); an older record's takes notices.
                        persons: work.turn_persons,
                        accepted: true,
                        // The paired device that sent it, as logged (`turn_started` `device`).
                        device: work.turn_device.clone().filter(|_| control == Control::Web),
                    });
                    if work.turn_trigger {
                        self.restore_trigger_background(session, &turn_id);
                    }
                    let device = work.turn_device.clone().filter(|_| control == Control::Web);
                    session.floor.mark_last_turn(control == Control::Web, device.clone());
                    // No Web turn in an unsandboxed agent.
                    if control == Control::Web && session.floor.unsandboxed.load(Ordering::SeqCst) {
                        self.remote_floor_cancel(session, "remote.unsandboxed_agent");
                    }
                    // Nor a Full-access mode its machine lost (`full_access_hold`).
                    if self.full_access_hold(&session.meta(), control, device.as_deref()).is_err() {
                        self.remote_floor_cancel(session, "remote.full_access_ended");
                    }
                    *session.open_tools.lock().unwrap_or_else(|e| e.into_inner()) =
                        work.open_tools.clone();
                    self.watch_stalled_turn(session, Some(work.heard_at.max(started_at)));
                    self.set_status(session, NotWaiting::Running);
                    // Its cap counts from its start, as logged (`turn_cap.rs`).
                    self.arm_turn_cap(session, &turn_id);
                    // Logged or awaited (`await_response` keeps early).
                    let rx = match answer {
                        Some(_) => None,
                        None => Some(child.await_response(request_id).await),
                    };
                    // Unanswered steers may end the turn; `STEER_NO_TURN` ones requeue (`unread_steer.rs`).
                    let mut steer_answers = Vec::new();
                    for (id, logged) in &work.steers {
                        let prompt = work.steer_prompts.get(&id.to_string()).cloned();
                        // Logged answer: turn ended unattached, or a shutdown cut the watch.
                        if let Some(logged) = logged {
                            self.steer_answered_unread(session, prompt.as_deref(), logged);
                            continue;
                        }
                        let answer = child.await_response(id.clone()).await;
                        let answer = self.unread_steer_runs_next(session, prompt, answer);
                        if rx.is_some() {
                            steer_answers.push(answer);
                        }
                    }
                    let hub = self.clone();
                    let next_raised = work.next_raised;
                    let s = session.clone();
                    let c = child.clone();
                    let install_turn = self.harness_turn(session).await;
                    tokio::spawn(async move {
                        // New prompts queue behind the recovered turn.
                        let guard = s.turn_lock.lock().await;
                        let result = match (answer, rx) {
                            (Some(msg), _) => response_result(&msg),
                            (None, Some(rx)) => {
                                turn_answer(rx, steer_answers, ended, &turn_id).await
                            }
                            (None, None) => Err(RpcError::internal("agent answer lost")),
                        };
                        // Steers read after: next turn starts (`carried_turn.rs`).
                        let mut carried = hub.next_carried(&s, &turn_id, &result);
                        // A Web steer raised the turn it carried into before the restart.
                        let raised = next_raised && carried.is_some();
                        if let Some(c) = carried.as_mut().filter(|_| next_raised) {
                            c.next.control = Control::Web;
                        }
                        let next = carried.as_deref();
                        // Cut turns go on (`auto_resume.rs`): census 2026-11-24, 22 restart-cut 503/529/502
                        // chats idled 12-366 min.
                        let cut_by = match &result {
                            Err(e) if carried.is_none() && goes_on => Some((
                                super::turn_errors::continuation_error(
                                    Some(e.message.as_str()),
                                    &e.message,
                                )
                                .to_owned(),
                                super::auto_resume::reset_hint::error_reset_at(
                                    e.data.as_ref(),
                                    now_ms(),
                                ),
                            )),
                            _ => None,
                        };
                        let mut result = hub
                            .finish_turn(
                                &s,
                                &c,
                                result,
                                &prompt_id,
                                &turn_id,
                                turn_seq,
                                None,
                                work.turn_trigger,
                                next,
                            )
                            .await;
                        if let Ok(value) = &mut result {
                            super::merge_mux_meta(
                                value,
                                json!({"promptId": prompt_id,
                                "turnId": turn_id, "turnSeq": turn_seq}),
                            );
                        }
                        // A notice's turn answers the messages it carried (`inbox.rs`).
                        hub.recovered_notice_done(&s, &prompt_id, &result);
                        outcome.send_replace(Some(result));
                        super::turns::release_acceptance(&s, &prompt_id, &outcome);
                        super::prompt_ledger::prune(
                            &mut s.prompts.lock().unwrap_or_else(|e| e.into_inner()),
                        );
                        let cut = cut_by.as_ref().map(|(error, not_before)| {
                            super::auto_resume::CutTurn {
                                // Its family sender is not logged: it speaks as acpmux.
                                from: None,
                                prompt_id: &prompt_id,
                                turn_id: &turn_id,
                                control,
                                trust_gate,
                                error,
                                not_before: *not_before,
                                slash: slash.as_deref(),
                            }
                        });
                        hub.schedule_auto_resume(&s, &turn_id, cut);
                        if let Some(carried) = &carried {
                            // Its task takes the turn lock once this one lets it go.
                            hub.start_carried(&s, &c, &turn_id, carried, None, install_turn);
                            if raised {
                                hub.recovered_floor(&s, Control::Web);
                            }
                            drop(guard);
                            return;
                        }
                        // Restart asked mid-turn (route_switch.rs): end now; the next prompt resumes. Not started
                        // here (inside adoption). Work below waits (`restart_waits_for_work_below`); a recovered
                        // Claude login moves first, after checking permissions and background work.
                        if s.route_switch.load(Ordering::SeqCst)
                            && !s.read_meta(super::credentials::claude_login_needs_restart)
                            && hub.route_child_is_idle(&s)
                            && !hub.restart_waits_for_work_below(&s)
                            && s.route_switch.swap(false, Ordering::SeqCst)
                        {
                            hub.detach_child(&s).await;
                        }
                        // Stop ended it (`cancel.rs`); no restart here or on a task (not `Send`). The next
                        // prompt resumes the conversation.
                        s.stop_respawn.store(0, Ordering::SeqCst);
                        drop(guard);
                    });
                }
            }
        }
        let epoch = session.permission_epoch.load(Ordering::SeqCst);
        let turn_id = session.turn().map(|t| t.turn_id);
        // Remote floor cancelled the turn: its permissions cancel too, never replayed.
        let floored = Self::web_turn(session) && self.remote_floor_breach(session).is_some();
        // Count spawning requests first so no group shows early (`AskInFlight`).
        let asks: Vec<_> = work
            .requests
            .iter()
            .map(|(id, m, _, _)| {
                (m == method::SESSION_REQUEST_PERMISSION
                    && !work.permissions.contains_key(&id.to_string()))
                .then(|| super::permission_groups::AskInFlight::new(session))
            })
            .collect();
        for ((id, m, params, _), ask) in work.requests.into_iter().zip(asks) {
            if m == method::SESSION_REQUEST_PERMISSION && work.withdrawn.contains(&id.to_string()) {
                let cancelled = json!({"outcome": {"outcome": "cancelled"}});
                let _ = child.respond(id.clone(), Ok(cancelled)).await;
                self.finish_agent_request(session, &id, Some(incarnation));
                continue;
            }
            if m == method::SESSION_REQUEST_PERMISSION
                && let Some((permission_id, request, decided)) =
                    work.permissions.get(&id.to_string()).cloned()
            {
                // The review index learns the ask as first recorded, before any reissue.
                if (decided.is_none() || work.ancestor_answers.contains(&id.to_string()))
                    && let Some((at, turn)) = work.asked_at.get(&permission_id)
                {
                    let original = json!({"permissionId": permission_id.clone(),
                                          "turnId": turn, "request": request.clone()});
                    self.review_index.note_ask(&session.id, &original, *at);
                }
                if floored {
                    let cancelled = json!({"outcome": {"outcome": "cancelled"}});
                    let _ = child.respond(id.clone(), Ok(cancelled)).await;
                    self.finish_agent_request(session, &id, Some(incarnation));
                    continue;
                }
                match decided {
                    // Unsent ancestor answer: checked under the family gate (`subsession_answer.rs`); under
                    // MDM's off or a cut, asked again (reviews 82 and 84 of #23322), else sent.
                    Some(outcome) if work.ancestor_answers.contains(&id.to_string()) => {
                        pause_replayed_answer("ACPMUX_TEST_PAUSE_RECOVERED_ANSWER").await;
                        let hold = self.family_hold().await;
                        // Pre-wait epoch/turn: Stop cancels (#23322 review 88).
                        if hold.bound.off {
                            drop(hold);
                            // Withdrawn: answered cancelled (review 130 of #23322).
                            if work.withdrawn_asks.contains(&id.to_string()) {
                                let key = super::permission_groups::AgentRequestKey::new(
                                    Some(incarnation),
                                    &id,
                                );
                                let mut state =
                                    session.permissions.lock().unwrap_or_else(|e| e.into_inner());
                                state.cancelled_requests.insert(key);
                            }
                            let asked = Some((epoch, turn_id.clone()));
                            self.reregister_permission(
                                session,
                                child,
                                id,
                                permission_id,
                                request,
                                incarnation,
                                asked,
                            )
                            .await;
                            continue;
                        }
                        pause_replayed_answer("ACPMUX_TEST_PAUSE_REPLAYED_ANSWER").await;
                        let fence = self.hold_until_written(session, hold);
                        let answer = Ok(permission_answer(outcome));
                        let _ = child.respond_fenced(id.clone(), answer, Some(&fence)).await;
                        // Finished once the fence settles (`ask_again_once_cut`).
                        let asked = Some((epoch, turn_id.clone()));
                        let again = (id, permission_id, request, incarnation.to_owned(), asked);
                        self.ask_again_once_cut(session, child, fence, again);
                    }
                    // Decided but the answer never reached the agent: send it.
                    Some(outcome) => {
                        if work.cancelled_permissions.contains(&id.to_string()) {
                            self.append(
                                session,
                                "mux",
                                "permission_decision",
                                json!({"permissionId": permission_id, "outcome": outcome.clone()}),
                            );
                        }
                        let _ = child.respond(id.clone(), Ok(permission_answer(outcome))).await;
                        self.finish_agent_request(session, &id, Some(incarnation));
                    }
                    None => {
                        self.reregister_permission(
                            session,
                            child,
                            id,
                            permission_id,
                            request,
                            incarnation,
                            None,
                        )
                        .await;
                    }
                }
                continue;
            }
            // Never answered and never asked: handle it as if it just came.
            let hub = self.clone();
            let s = session.clone();
            let turn_id = turn_id.clone();
            let request_id = id.clone();
            let incarnation = incarnation.to_owned();
            // Counted until it is answered, as a live one is (`idle.rs`).
            let busy = super::idle::AgentRequest::new(session);
            tokio::spawn(async move {
                let finish_hub = hub.clone();
                hub.on_agent_request(
                    s.clone(),
                    id,
                    m,
                    params,
                    epoch,
                    turn_id,
                    ask,
                    Some(incarnation.clone()),
                    None,
                )
                .await;
                finish_hub.finish_agent_request(&s, &request_id, Some(&incarnation));
                drop(busy);
            });
        }
    }

    /// Reshow a prior prompt, same id. `asked`: its last answer's epoch and turn; a stop or
    /// new turn since cancels it (review 86 of #23322).
    pub(super) async fn reregister_permission(
        self: &Arc<Self>,
        session: &Arc<Session>,
        child: &Arc<ChildAgent>,
        agent_request_id: Value,
        permission_id: String,
        mut request: Value,
        incarnation: &str,
        asked: Option<(u64, Option<String>)>,
    ) {
        // Old records get question normalization for checks.
        super::questions::normalize(&mut request, Self::preview_format(session));
        // Display line recomputed, never the record's.
        self.stamp_permission_display(session, &mut request);
        let (tx, rx) = oneshot::channel();
        let decision_nonce = super::person::new_nonce();
        let key =
            super::permission_groups::AgentRequestKey::new(Some(incarnation), &agent_request_id);
        let asked = {
            let mut state = session.permissions.lock().unwrap_or_else(|e| e.into_inner());
            let stopped = asked.as_ref().is_some_and(|(epoch, turn)| {
                session.permission_epoch.load(Ordering::SeqCst) != *epoch
                    || super::permissions::stale_turn(session, turn)
            });
            if stopped || state.cancelled_requests.remove(&key) {
                None
            } else {
                // Epoch/turn, under Stop's lock; a cut reasks only while held (#23322 review 88).
                let asked = asked.unwrap_or_else(|| {
                    let epoch = session.permission_epoch.load(Ordering::SeqCst);
                    (epoch, session.turn().map(|t| t.turn_id))
                });
                state.pending.insert(
                    permission_id.clone(),
                    PendingPermission {
                        // The agent's own ask, judged like a fresh one (a re-adopted AskUserQuestion).
                        ancestor_may_answer: super::questions::ancestor_answerable(&request, true),
                        request: request.clone(),
                        reply: tx,
                        decision_nonce: decision_nonce.clone(),
                        // Settled by the task below, from a turn or none (`status_after_ask`).
                        prev_status: SessionStatus::Waiting,
                        agent_request: Some(agent_request_id.clone()),
                        agent_host_incarnation: Some(incarnation.to_owned()),
                    },
                );
                Some(asked)
            }
        };
        // Withdrawn, or cancelled by stop/new turn.
        let Some(asked) = asked else {
            let outcome = json!({"outcome": "cancelled"});
            self.append(
                session,
                "mux",
                "permission_decision",
                json!({"permissionId": permission_id, "outcome": outcome}),
            );
            let _ = child.respond(agent_request_id.clone(), Ok(permission_answer(outcome))).await;
            self.finish_agent_request(session, &agent_request_id, Some(incarnation));
            return;
        };
        // Relay nonce (`person.rs`): `_acpmux/permission_pending`.
        self.append(
            session,
            "mux",
            "permission_reissued",
            json!({"permissionId": permission_id, "decisionNonce": decision_nonce,
                   "personInstance": self.person.instance(), "request": request.clone(),
                   "agentRequestId": agent_request_id.clone()}),
        );
        self.set_waiting(session, super::WaitReason::of_request(&request));
        // Restored Waiting sets no status; set the parent's asks-below now (`asks_below.rs`).
        self.refresh_parent_asks_below(session);
        let hub = self.clone();
        let s = session.clone();
        let c = child.clone();
        let incarnation = incarnation.to_owned();
        tokio::spawn(async move {
            let mut outcome = rx.await.unwrap_or_else(|_| json!({"outcome": "cancelled"}));
            // Logs who answered for the next restart; never sent (review 84 of #23322).
            let answered_by = outcome.as_object_mut().and_then(|o| o.remove(ANSWERED_BY_SLOT));
            let mut decision = json!({"permissionId": permission_id, "outcome": outcome.clone()});
            if let Some(by) = answered_by {
                decision.set("answeredBy", by);
            }
            hub.append(&s, "mux", "permission_decision", decision);
            {
                let state = s.permissions.lock().unwrap_or_else(|e| e.into_inner());
                hub.settle_after_ask(&s, &state, || {
                    if s.turn().is_some() {
                        super::NotWaiting::Running
                    } else {
                        super::NotWaiting::Ready
                    }
                });
            }
            // An ancestor's answer: written under its fence (`subsession_answer.rs`).
            let fence = hub.answer_fences.lock().unwrap().remove(&permission_id);
            let asked = Some(asked);
            let answer = Ok(permission_answer(outcome));
            let _ = c.respond_fenced(agent_request_id.clone(), answer, fence.as_ref()).await;
            if let Some(fence) = fence {
                // Finished once the fence settles (`ask_again_once_cut`).
                let again = (agent_request_id, permission_id, request, incarnation, asked);
                hub.ask_again_once_cut(&s, &c, fence, again);
            } else {
                hub.finish_agent_request(&s, &agent_request_id, Some(&incarnation));
            }
        });
    }

    /// An ancestor's answer under `fence`; if an off push cut it queued, ask again (review 84
    /// of #23322) unless a stop, new turn since `again.4`, or withdrawal cancelled it; a
    /// withdrawal meanwhile is kept (review 88, round 7).
    fn ask_again_once_cut(
        self: &Arc<Self>,
        session: &Arc<Session>,
        child: &Arc<ChildAgent>,
        fence: crate::agent::Fence,
        again: ReAsk,
    ) {
        let (hub, s, c) = (self.clone(), session.clone(), child.clone());
        // task-owner: ends once taken or cut (#23322 review 88).
        tokio::spawn(async move {
            fence.taken().await;
            // A stopped writer's agent asks nothing. Reask only the same live agent: a failover
            // restarts request ids (review 130 of #23322).
            let (id, permission_id, request, incarnation, asked) = again;
            let asking = s.child.lock().await.as_ref().is_some_and(|now| Arc::ptr_eq(now, &c));
            if fence.is_cut() && asking && c.is_alive().await {
                hub.reregister_permission(&s, &c, id, permission_id, request, &incarnation, asked)
                    .await;
            } else {
                hub.finish_agent_request(&s, &id, Some(&incarnation));
            }
        });
    }
}

/// `Hub::ask_again_once_cut` input: request/permission ids, request, incarnation, epoch/turn.
type ReAsk = (Value, String, Value, String, Option<(u64, Option<String>)>);

/// Debug only: pause 3 s after (`ACPMUX_TEST_PAUSE_REPLAYED_ANSWER`) or before
/// (`ACPMUX_TEST_PAUSE_RECOVERED_ANSWER`) the check, writing `var`'s file first.
async fn pause_replayed_answer(var: &str) {
    #[cfg(debug_assertions)]
    if let Some(marker) = std::env::var_os(var) {
        let _ = std::fs::write(marker, "");
        tokio::time::sleep(std::time::Duration::from_secs(3)).await;
    }
    #[cfg(not(debug_assertions))]
    let _ = var;
}

/// Whether a logged steer answer ended its turn: any stop reason but `steered` (`steer_end.rs`).
fn steer_answer_ends_turn(msg: &Value) -> bool {
    msg.pointer("/result/stopReason").and_then(Value::as_str).is_some_and(|r| r != "steered")
}

/// Settles a recovered turn: its prompt's answer, a turn-ending steer's, or acpmux's forced
/// end (`ended`: `cancel.rs`, `stalled_turn.rs`) for agents ignoring cancel.
async fn turn_answer(
    own: tokio::sync::oneshot::Receiver<Result<Value, RpcError>>,
    steers: Vec<tokio::sync::oneshot::Receiver<Result<Value, RpcError>>>,
    mut ended: tokio::sync::watch::Receiver<Option<(String, Value)>>,
    turn_id: &str,
) -> Result<Value, RpcError> {
    use futures::StreamExt;
    let mut ending = steers
        .into_iter()
        .map(|rx| async move {
            match rx.await {
                Ok(Ok(v)) if v.get("stopReason").and_then(Value::as_str) != Some("steered") => {
                    Some(Ok(v))
                }
                _ => None,
            }
        })
        .collect::<futures::stream::FuturesUnordered<_>>()
        .filter_map(std::future::ready);
    // acpmux's forced end (Stop, stall); may predate this task.
    let forced = async {
        loop {
            if let Some((turn, answer)) = ended.borrow_and_update().clone()
                && turn == turn_id
            {
                return answer;
            }
            if ended.changed().await.is_err() {
                return std::future::pending().await;
            }
        }
    };
    tokio::select! {
        r = own => r.unwrap_or_else(|_| Err(RpcError::internal("agent response channel dropped"))),
        Some(r) = ending.next() => r,
        answer = forced => Ok(answer),
    }
}

fn permission_answer(mut outcome: Value) -> Value {
    // Who answered is audit only (`ANSWERED_BY_SLOT`), never sent to the agent.
    if let Some(o) = outcome.as_object_mut() {
        o.remove(ANSWERED_BY_SLOT);
    }
    let mut out = json!({"outcome": outcome});
    if let Some(m) = out["outcome"].get("_meta").cloned() {
        out.set("_meta", m);
        if let Some(o) = out["outcome"].as_object_mut() {
            o.remove("_meta");
        }
    }
    out
}

fn response_result(msg: &Value) -> Result<Value, RpcError> {
    match msg.get("error") {
        Some(e) if !e.is_null() => {
            Err(serde_json::from_value(e.clone())
                .unwrap_or_else(|_| RpcError::internal("agent error")))
        }
        _ => Ok(msg.get("result").cloned().unwrap_or(Value::Null)),
    }
}

/// `agent_host::terminate_unadoptable` off the async runtime.
pub(super) async fn end_host_blocking(
    dir: std::path::PathBuf,
    session_id: String,
    nonce: Option<String>,
    host_pid: Option<u32>,
) -> bool {
    // Debug only: `ACPMUX_TEST_HOST_END_FAILS` fails nonce ends (`=once`: first only).
    #[cfg(debug_assertions)]
    if let Ok(how) = std::env::var("ACPMUX_TEST_HOST_END_FAILS") {
        static FAILED: std::sync::atomic::AtomicBool = std::sync::atomic::AtomicBool::new(false);
        if how != "once" || !FAILED.swap(true, Ordering::SeqCst) {
            return false;
        }
    }
    tokio::task::spawn_blocking(move || {
        agent_host::terminate_unadoptable(&dir, &session_id, nonce.as_deref(), host_pid)
            .unwrap_or(false)
    })
    .await
    .unwrap_or(false)
}

impl Hub {
    /// Agents run under `__agent-host` to outlive the daemon. `daemon run` turns it on
    /// (`ACPMUX_AGENT_HOSTS=0`: one-release opt-out); never in-process or memory stores.
    pub(crate) fn agent_hosts_enabled(&self) -> bool {
        self.store.session_path("probe").is_some() && self.agent_hosts.load(Ordering::SeqCst)
    }

    /// See `agent_hosts_enabled`. Windows: not ported; agents stay job-object children.
    pub fn enable_agent_hosts(&self) {
        self.agent_hosts.store(cfg!(unix), Ordering::SeqCst);
    }

    pub(super) async fn spawn_hosted_child(
        self: &Arc<Self>,
        session: &Arc<Session>,
        profile: &HarnessProfile,
        meta: &SessionMeta,
        command_line: Option<(String, Vec<String>)>,
        translator: Option<crate::agent_host::TranslatorSpec>,
        tap: crate::agent::Tap,
    ) -> Result<Arc<ChildAgent>, RpcError> {
        let internal = |e: anyhow::Error| {
            crate::launch_policy::spawn_error(e, |e| RpcError::internal(format!("{e:#}")))
        };
        // From the profile, before its CODEX_PATH picks the binary.
        let codex_bridge = command_line.is_none()
            && translator.is_none()
            && crate::codex_app_server::is_profile_launch(&profile.argv);
        // Hosts copy the env: refresh it first (credential revocation).
        if !crate::login_env::machine_env_fresh_before_spawn().await {
            return Err(RpcError::internal(
                "machine environment changed; login env refresh failed",
            ));
        }
        let (cmd, mut scratch) = crate::agent::harness_command_ready(
            &meta.harness,
            profile,
            &meta.cwd,
            command_line.clone(),
            Some((&session.id, &meta.name)),
        )
        .await
        .map_err(|error| {
            #[cfg(unix)]
            if error.is::<crate::agent::CopilotKeychainLocked>() {
                return RpcError::invalid_params(error.to_string())
                    .with_data(serde_json::json!({"reason": "subscription.keychain_locked"}));
            }
            if error.is::<crate::agent::CopilotReconnect>() {
                crate::server::connections::announce_later(self);
                return RpcError::invalid_params(error.to_string())
                    .with_data(serde_json::json!({"reason": "subscription.reauth_required"}));
            }
            internal(error)
        })?;
        self.record_preview_format(session, crate::agent::pinned_preview_format(&cmd));
        let std_cmd = cmd.as_std();
        let hosts = crate::agent_host::hosts_dir();
        let env = if meta.remote_origin {
            crate::agent::command_env_cleared(&cmd)
        } else {
            crate::agent::command_env(&cmd)
        };
        // Normal at start, then its profile's class (`cpu_class.rs`).
        let run_class = crate::cpu_class::CpuClass::for_session(
            profile.kind,
            &profile.argv,
            env.iter().map(|(k, v)| (k.as_str(), v.as_str())),
        );
        let mut spec = crate::agent_host::SpawnSpec {
            session_id: session.id.clone(),
            program: std_cmd.get_program().to_string_lossy().into_owned(),
            args: std_cmd.get_args().map(|a| a.to_string_lossy().into_owned()).collect(),
            env,
            cwd: meta.cwd.clone(),
            codex_bridge,
            codex_prompt_suggestions: codex_bridge && self.codex_suggests(session),
            translator,
            socket: crate::agent_host::socket_path(&hosts, &session.id),
            hosts_dir: hosts,
            buffer_cap: crate::agent_host::DEFAULT_BUFFER_CAP,
            cwd_pin: crate::cwd_pin::CwdPin::current(),
            orphan_exit: None,
            prompt_suggestions_managed: crate::claude_stdio::prompt_suggestions::managed(),
            holder: None,
            copilot_scratch: scratch
                .as_ref()
                .zip(profile.env.get(crate::agent_credentials::COPILOT_TOKEN))
                .map(|(dir, token)| crate::agent_host::CopilotScratch {
                    path: dir.path().to_owned(),
                    redaction: token.clone(),
                }),
            local_kimi_expiry: profile
                .env
                .get(crate::subscriptions::LOCAL_KIMI_EXPIRY)
                .and_then(|v| v.parse().ok()),
            local_chatgpt_expiry: profile
                .env
                .get(crate::chatgpt::LOCAL_EXPIRY_ENV)
                .and_then(|v| v.parse().ok()),
        };
        // `agent_host/custody.rs`: a native-ACP harness keeps its turn through a host crash.
        #[cfg(unix)]
        if crate::agent_host::custody::holder_on()
            && spec.translator.is_none()
            && !spec.codex_bridge
        {
            spec.holder = Some(crate::agent_host::HolderSpec::default());
        }
        let launcher = crate::agent_host::link::HostLauncher::current().map_err(internal)?;
        // Pre-start (`hub/idle_census.rs`).
        let launch = crate::agent::Launch::new(&spec.program, &spec.args, &spec.env, &spec.cwd);
        let servers =
            LaunchServers::read(&launch, meta.family.clone().unwrap_or_default(), profile.kind)
                .await;
        spec.orphan_exit = servers.orphan_exit(self.orphan_exit());
        let launched = |child: Arc<ChildAgent>| {
            child.record_launch(servers.clone());
            child.set_run_class(run_class);
            child
        };
        let first = match self.start_hosted(session, meta, &launcher, &spec, tap.clone()).await {
            Ok(child) => {
                if let Some(dir) = scratch {
                    dir.keep();
                }
                return Ok(launched(child));
            }
            Err(e) => e,
        };
        // Host missed `link::connect` hello: end it, retry once; never remote-origin
        // (its canary proves only that start).
        let Some(failed) = first.started else { return Err(internal(first.error)) };
        let ended = self.end_unanswered_host(session, &failed, &first.error).await;
        if !ended || meta.remote_origin {
            return Err(internal(first.error));
        }
        tracing::warn!(session = %session.id, "agent host did not answer ({:#}); starting a fresh host", first.error);
        if scratch.is_some() {
            let (_, next) = crate::agent::harness_command_ready(
                &meta.harness,
                profile,
                &meta.cwd,
                command_line,
                Some((&session.id, &meta.name)),
            )
            .await
            .map_err(internal)?;
            let dir = next
                .as_ref()
                .ok_or_else(|| RpcError::internal("missing GitHub Copilot launch folder"))?;
            if let Some(launch) = spec.copilot_scratch.as_mut() {
                launch.path = dir.path().to_owned();
            }
            if let Some((_, data_home)) =
                spec.env.iter_mut().find(|(name, _)| name == "XDG_DATA_HOME")
            {
                *data_home = dir.path().to_string_lossy().into_owned();
            }
            scratch = next;
        }
        match self.start_hosted(session, meta, &launcher, &spec, tap).await {
            Ok(child) => {
                if let Some(dir) = scratch {
                    dir.keep();
                }
                Ok(launched(child))
            }
            Err(second) => {
                if let Some(failed) = &second.started {
                    let _ = self.end_unanswered_host(session, failed, &second.error).await;
                }
                Err(RpcError::internal(format!(
                    "{:#} (a fresh agent host also failed: {:#})",
                    first.error, second.error
                )))
            }
        }
    }

    /// Post-start failures carry the record, to end it.
    async fn start_hosted(
        self: &Arc<Self>,
        session: &Arc<Session>,
        meta: &SessionMeta,
        launcher: &crate::agent_host::link::HostLauncher,
        spec: &crate::agent_host::SpawnSpec,
        tap: crate::agent::Tap,
    ) -> Result<Arc<ChildAgent>, HostStartFailed> {
        // Old host gone (`ensure_child`): clear before the new record is live, or an off
        // push may end it (#26337).
        session.floor.unjudged_host.store(false, Ordering::SeqCst);
        let record = crate::agent_host::program_wait::spawn(launcher, spec)
            .await
            .map_err(|error| HostStartFailed { error, started: None })?;
        // Undo a foreign background class (`cpu_class.rs` item 1); stale pid: ours at most.
        if let Some(pid) = record.harness_pid {
            crate::cpu_class::clear_running(pid);
        }
        self.forget_adopted_caller(&session.id, &record.incarnation);
        // First, so later controllers count every entry.
        let mut started = json!({
            "incarnation": record.incarnation.clone(),
            "hostPid": record.host_pid,
            "hostBuild": record.host_build.clone()
        });
        if meta.remote_origin {
            started.set("remoteEnvPolicy", crate::agent::REMOTE_ENV_POLICY_ID.into());
        }
        self.append(session, "mux", "host_started", started);
        // Skip full-log replay (`checkpoint.rs`).
        self.prime_adoption_checkpoint(session, &record.incarnation);
        // New host: reset its floor flags (`full_access_bound.rs`).
        session.floor.left_host_read.store(false, Ordering::SeqCst);
        session.floor.full_access_end_pending.store(false, Ordering::SeqCst);
        session.floor.unapplied_full_access.store(0, Ordering::SeqCst);
        let attached = ChildAgent::attach_hosted(
            &meta.harness,
            record.clone(),
            0,
            Vec::new(),
            session.inbound_tx().clone(),
            tap,
        )
        .await;
        match attached {
            Ok(crate::agent::Attached::Ready(child, _, _)) => Ok(child),
            Ok(crate::agent::Attached::Incompatible { .. }) => Err(HostStartFailed {
                error: anyhow::anyhow!("a host of this build refused its controller"),
                started: None,
            }),
            Err(error) => Err(HostStartFailed { error, started: Some(record) }),
        }
    }

    /// End an unattached host by nonce, freeing its files for a fresh host. True once gone.
    async fn end_unanswered_host(
        &self,
        session: &Session,
        record: &agent_host::HostRecord,
        error: &anyhow::Error,
    ) -> bool {
        let dir = agent_host::hosts_dir();
        let ended = end_host_blocking(
            dir.clone(),
            record.session_id.clone(),
            Some(record.start_nonce.clone()),
            Some(record.host_pid),
        )
        .await;
        if ended {
            agent_host::remove_artifacts(&dir, record);
        } else {
            tracing::warn!(session = %session.id, "could not end an agent host that did not answer");
        }
        self.append(
            session,
            "mux",
            "host_unanswered",
            json!({"incarnation": record.incarnation, "hostPid": record.host_pid, "ended": ended, "error": format!("{error:#}")}),
        );
        ended
    }
}

/// [`Hub::start_hosted`] failed; `started` is the host that runs anyway.
struct HostStartFailed {
    error: anyhow::Error,
    started: Option<agent_host::HostRecord>,
}

#[cfg(test)]
#[path = "hosts_tests.rs"]
mod hosts_tests;
