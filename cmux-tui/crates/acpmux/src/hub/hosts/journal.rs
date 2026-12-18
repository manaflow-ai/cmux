//! Reconstruct in-flight host work and replay cursors from the durable journal.
//!
//! Each read is a fold of the log's records ([`EnvFold`], [`HostSeqFold`], the seeded
//! [`SubagentTree`], [`WorkFold`]), stepped one head at a time, so an adoption resumes them from
//! the chat's adoption checkpoint (`checkpoint.rs`) and reads only the records after it.

use super::checkpoint::{Checkpoint, FoldInputs, Folds, UNSTARTED};
use super::*;
use crate::hub::{stalled_turn::TurnProgress, tap};
use crate::store::RecordHead;
use crate::subagents::SubagentTree;
use std::collections::{HashMap, HashSet};

#[path = "journal_fold.rs"]
mod journal_fold;

impl Hub {
    pub(super) fn recovery_work(
        &self,
        session: &Session,
        incarnation: &str,
        resume_after: u64,
    ) -> OpenWork {
        // Every record through it is whole: no append was under way. Read (and the log's tail
        // past the saved meta counted) before the permissions lock, which an append may hold
        // the append lock to take.
        self.catch_up(session);
        let settled = self.settled_seq(session);
        // The fold reads the log from the adoption checkpoint (the whole log when there is none)
        // with no lock held. It ran under the chat's permissions lock, which every row of the
        // chat reads (`Session::pending_permissions` in `waiting_cut`): after a restart every
        // runtime worker parked on it, delivering rows, for as long as one log's fold took, and
        // the fold itself waited on the store's shared lock behind a writer (four stall samples of
        // a daemon with ~45 chats, 2026-12-07: 14 or 15 of 15 workers there, 5 to 7 s, no task).
        // A withdrawal, a handler's end or a cancel of every pending ask that lands while the
        // fold runs is kept by the lock's state (`PermissionState::recovering`) and applied below,
        // under the lock, as it would have been had it waited for the lock: a withdrawal either
        // precedes this snapshot in the log or is applied once its recovered request is admitted.
        let epoch = session.permission_epoch.load(Ordering::SeqCst);
        let recovering = RecoveryFold::begin(session);
        let (mut work, checkpoint) =
            self.fold_open_work(session, incarnation, Fold::Resume { settled: Some(settled) });
        #[cfg(test)]
        AFTER_RECOVERY_FOLD.with(|hook| hook.take().map(|hook| hook()));
        // Requests after the resume point were replayed into the live
        // inbound loop and are handled there; only earlier ones were the
        // previous daemon's to answer.
        work.requests.retain(|(_, _, _, h)| h.is_none_or(|h| h <= resume_after));
        let mut state = recovering.end();
        // A cancel of every pending ask (`cancel_pending_permissions`, which bumps the epoch)
        // during the fold would have cleared these after they were admitted.
        let cleared = session.permission_epoch.load(Ordering::SeqCst) != epoch;
        for (id, kind, _, _) in &work.requests {
            if !cleared
                && (kind == method::SESSION_REQUEST_PERMISSION
                    || kind == super::super::elicitation::METHOD)
            {
                let key =
                    super::super::permission_groups::AgentRequestKey::new(Some(incarnation), id);
                if state.unseen_finished.contains(&key) {
                    continue;
                }
                if state.unseen_withdrawn.contains(&key) {
                    state.cancelled_requests.insert(key.clone());
                }
                state.active_requests.insert(key);
            }
        }
        if state.recovering == 0 {
            state.unseen_withdrawn.clear();
            state.unseen_finished.clear();
        }
        drop(state);
        // The next adoption of this host reads only what follows it. The table it keeps is
        // saved, then moved to the adoption's rebuild (`recover_work`), never copied: a long
        // chat's is its every process (32 MB of a 4 GB chat's checkpoint), and each copy was
        // the restart's peak (cmux#51494).
        if let Some(checkpoint) = self.keep_processes(session, &mut work, checkpoint) {
            work.processes = self.save_adoption_checkpoint(session, checkpoint);
        }
        work
    }

    /// `checkpoint` with the chat's process table through its record, from the one the resumed
    /// checkpoint kept (taken from `work.processes`): no read covers more than the records after
    /// a checkpoint.
    pub(super) fn keep_processes(
        &self,
        session: &Session,
        work: &mut OpenWork,
        checkpoint: Option<Checkpoint>,
    ) -> Option<Checkpoint> {
        let mut checkpoint = checkpoint?;
        checkpoint.processes =
            Some(self.processes_through(session, work.processes.take(), checkpoint.seq));
        Some(checkpoint)
    }

    /// Folds `session`'s log for host `incarnation` once, from its adoption checkpoint when it
    /// has one, and saves the checkpoint it reaches: the adoption's later reads (`last_host_seq`,
    /// `subagents_from_log`, `recovery_work`) resume from it. Without it, the first adoption after
    /// a host started read the whole log once per read (three for a local chat: 1.48x the 1M
    /// chat's restart peak RSS at 1G, against 1.12x for the next restart, which resumed).
    pub(super) fn save_checkpoint_now(&self, session: &Session, incarnation: &str) {
        if session.read_meta(|m| m.fork_seq).is_some() {
            return;
        }
        self.catch_up(session);
        let settled = self.settled_seq(session);
        // With the process table, so the adoption that resumes it reads no copy of it either.
        let (checkpoint, read) = self.fold_checkpoint_reading(session, incarnation, settled);
        if !self.shutting_down()
            && let Some(checkpoint) = checkpoint
        {
            let _ = self.save_adoption_checkpoint(session, checkpoint);
        }
        // A fold of a long stretch freed what it read; its pages go back once, not kept for
        // reuse. A turn-end save resumes the last checkpoint and reads a minute of records: it
        // trimmed every arena under each arena's lock all the same, as the chat's sends ran. A
        // 100M chat's send p95 read 1.38x the 1M chat's (median of three ladders) while a 1G
        // chat's, whose bigger checkpoint spaces its saves past the sends, read 1.0x.
        if read > crate::hub::processes::FOLD_WINDOW {
            crate::heap_return::return_freed();
        }
    }

    /// [`Self::save_checkpoint_now`] for a live host at a turn's end, off the executor, so the
    /// next daemon's adoption of it reads only what follows. One a minute: each reads the records
    /// since the last.
    pub(in crate::hub) fn checkpoint_at_turn_end(
        self: &Arc<Self>,
        session: &Arc<Session>,
        child: &crate::agent::ChildAgent,
    ) {
        // timeout: not a wait; how often a chat's turn ends refresh its checkpoint.
        const EVERY: std::time::Duration = std::time::Duration::from_secs(60);
        let Some(record) = child.host_record() else { return };
        let hub = self.clone();
        self.spawn_checkpoint_save(session, Some(EVERY), move |session| {
            hub.save_checkpoint_now(session, &record.incarnation);
        });
    }

    /// A chat's log as a daemon read it with no host of it running: its checkpoint saved in the
    /// background under [`UNSTARTED`], which the first adoption of a host started after it
    /// resumes from (`adoption_checkpoint`). Without it that adoption read the whole log on the
    /// restart's critical path: 1.46x the 1M chat's restart peak RSS at 1G, against 1.10x for
    /// the next restart, which resumed. One such fold runs at a time on the machine, and only
    /// for a log long enough that reading it whole weighs on a restart.
    pub(in crate::hub) fn checkpoint_after_load(self: &Arc<Self>, session: &Arc<Session>) {
        // A log this short folds whole in milliseconds.
        const FROM_RECORDS: u64 = 10_000;
        static ONE_AT_A_TIME: std::sync::Mutex<()> = std::sync::Mutex::new(());
        if session.read_meta(|m| m.fork_seq).is_some()
            || session.seq.load(Ordering::SeqCst) < FROM_RECORDS
            || Self::host_record_live(&session.id)
        {
            return;
        }
        let hub = self.clone();
        self.spawn_checkpoint_save(session, None, move |session| {
            let _one = ONE_AT_A_TIME.lock().unwrap_or_else(|e| e.into_inner());
            // A host that started meanwhile saves its own; this one would hold its start.
            if !hub.shutting_down() && !Self::host_record_live(&session.id) {
                crate::qos::background(|| hub.save_checkpoint_now(session, UNSTARTED));
            }
        });
    }

    /// Runs `save` off the executor unless a save of `session`'s checkpoint runs, or one ended
    /// within `every`: one at a time per chat, so none overwrites a later one with its own.
    fn spawn_checkpoint_save(
        &self,
        session: &Arc<Session>,
        every: Option<std::time::Duration>,
        save: impl FnOnce(&Arc<Session>) + Send + 'static,
    ) {
        type Saving = HashMap<String, Option<std::time::Instant>>;
        static SAVING: std::sync::LazyLock<std::sync::Mutex<Saving>> =
            std::sync::LazyLock::new(Default::default);
        {
            let mut saving = SAVING.lock().unwrap_or_else(|e| e.into_inner());
            match (saving.get(&session.id), every) {
                // One runs.
                (Some(None), _) => return,
                // A big checkpoint waits longer (`checkpoint::write_gap`): it is written whole.
                (Some(Some(at)), Some(every))
                    if at.elapsed() < super::checkpoint::write_gap(&session.id, every) =>
                {
                    return;
                }
                _ => {}
            }
            saving.insert(session.id.clone(), None);
        }
        let session = session.clone();
        let save = move || {
            save(&session);
            SAVING
                .lock()
                .unwrap_or_else(|e| e.into_inner())
                .insert(session.id.clone(), Some(std::time::Instant::now()));
        };
        match tokio::runtime::Handle::try_current() {
            // bare blocking (daemon): owned startup, loader, probe, timer, or restore work
            Ok(rt) => drop(rt.spawn_blocking(save)),
            Err(_) => save(),
        }
    }

    pub(super) fn remote_host_env_current(&self, session: &Session, incarnation: &str) -> bool {
        let (from, mut fold) = self.resume_fold(session, incarnation, |f| f.env);
        let _ = self.scan_adoption(session, from, &mut |head| {
            fold.step(head, incarnation);
            true
        });
        fold.current
    }

    /// Largest `hostSeq` logged under host `incarnation`.
    pub(super) fn last_host_seq(&self, session: &Session, incarnation: &str) -> u64 {
        let (from, mut fold) = self.resume_fold(session, incarnation, |f| f.host_seq);
        let _ = self.scan_adoption(session, from, &mut |head| {
            fold.step(head, incarnation);
            true
        });
        // And the `seq` of the record that holds it.
        let (last, at) = (fold.last, fold.at);
        if last > 0 && !self.logs_host_seq(session, at, last) {
            return self.last_host_seq_parsed(session, incarnation);
        }
        last
    }

    /// `last_host_seq` from whole records only: the largest `hostSeq` of the records that follow
    /// the log's last `host_started` of `incarnation` and come before the next `host_started`.
    /// Read back from the end, so it costs the records since that start, not the whole log
    /// (`last_host_seq_parsed_forward` in the tests is the same fold from the start).
    pub(super) fn last_host_seq_parsed(&self, session: &Session, incarnation: &str) -> u64 {
        // The largest `hostSeq` of the records read since (newer than) the start last passed.
        let mut segment = 0;
        let mut last = 0;
        let _ = self.store.scan_back(&session.id, 0, u64::MAX, &|_, _| false, &mut |e| {
            if e.dir == "mux" && e.kind == "host_started" {
                if e.msg.get("incarnation").and_then(Value::as_str) == Some(incarnation) {
                    last = segment;
                    return false;
                }
                segment = 0;
            } else if host_seq_matches(&e, incarnation)
                && let Some(h) = e.host_seq
            {
                segment = segment.max(h);
            }
            true
        });
        last
    }

    /// Whether record `seq` is whole and logs host entry `host_seq`. A head is read from the
    /// line's bytes; a line a crash cut short reads none of its own, or another record's
    /// `hostSeq`, which a whole-record read skips. Reads back from the end of the records
    /// through `seq` (`record_at`), not `seq`'s segment from its start: a resumed adoption reads
    /// what follows its checkpoint, and up to a segment more here.
    pub(super) fn logs_host_seq(&self, session: &Session, seq: u64, host_seq: u64) -> bool {
        seq > 0 && self.record_at(session, seq).is_some_and(|e| e.host_seq == Some(host_seq))
    }

    /// The subagents `session`'s log started and which of them still run, as the tap followed
    /// them live (`work_below.rs` `seed_subagents`).
    pub(in crate::hub) fn subagents_from_log(
        &self,
        session: &Session,
        incarnation: &str,
    ) -> SubagentTree {
        let (from, mut tree) = self.resume_fold(session, incarnation, |f| f.subagents);
        let _ = self.scan_adoption(session, from, &mut |head| {
            seed_step(&mut tree, head);
            true
        });
        tree
    }

    /// Fold `F` of `session`'s adoption checkpoint for `incarnation` and the seq to read on
    /// from; a new fold and 0 without one.
    fn resume_fold<F>(
        &self,
        session: &Session,
        incarnation: &str,
        fold: impl FnOnce(Folds) -> F,
    ) -> ((u64, Option<crate::store::LinePos>), F) {
        // A checkpoint past the seq the chat knows is not used: its log ran ahead of its saved
        // meta after a hard stop, counted once here as the first append would.
        self.catch_up(session);
        let inputs = self.fold_inputs(session);
        match self.adoption_checkpoint(session, incarnation, &inputs) {
            Some(Checkpoint { seq, next, folds, .. }) => ((seq + 1, next), fold(folds)),
            None => ((0, None), fold(Folds::new(&inputs))),
        }
    }

    /// The heads of `session`'s records from `from.0` on (its line at `from.1` when known).
    fn scan_adoption(
        &self,
        session: &Session,
        from: (u64, Option<crate::store::LinePos>),
        visit: &mut dyn FnMut(&RecordHead<'_>) -> bool,
    ) -> anyhow::Result<()> {
        self.store.scan_heads_from(&session.id, from.0, from.1, &mut |head, _| visit(head))
    }

    /// Under the host link lease, verify a previously incomplete adoption without replaying
    /// any work handlers. The inbound loop has handled the late host entries normally.
    pub(in crate::hub) async fn verify_recovery_replay(
        self: &Arc<Self>,
        session: &Arc<Session>,
        child: &ChildAgent,
    ) -> bool {
        if !child.recovery_replay_retryable() || replay_stalls() {
            return false;
        }
        let Some(record) = child.host_record() else { return false };
        let Some(end) = child.learn_replay_end(REPLAY_STALL).await else { return false };
        if !child.wait_replayed(end, REPLAY_STALL, REPLAY_CEILING).await
            || !Self::drain_inbound(session).await
        {
            return false;
        }
        let incarnation = record.incarnation;
        let idle = self
            .read_whole_log(session, move |hub, s| {
                hub.catch_up(s);
                hub.fold_open_work(s, &incarnation, Fold::Resume { settled: None })
                    .0
                    .can_end_replayed_host()
            })
            .await
            .unwrap_or(false);
        if idle {
            child.mark_recovery_replay_complete();
        }
        idle
    }

    /// Scan the log for the work in flight under host `incarnation`. Agent
    /// requests, answers and permission records count only within this
    /// incarnation: every harness restarts its own request ids.
    #[cfg(test)]
    pub(in crate::hub) fn open_work(&self, session: &Session, incarnation: &str) -> OpenWork {
        self.fold_open_work(session, incarnation, Fold::Resume { settled: None }).0
    }

    /// `open_work`, parsing the records `reads` asks for (tests: every one), from the start.
    pub(super) fn open_work_reading(
        &self,
        session: &Session,
        incarnation: &str,
        reads: fn(&RecordHead<'_>, bool, bool) -> bool,
    ) -> OpenWork {
        self.fold_open_work(session, incarnation, Fold::Whole(reads)).0
    }
}

impl Hub {
    /// The checkpoint of an incarnation not started yet through `settled`.
    #[cfg(test)]
    pub(super) fn fold_unstarted(&self, session: &Session, settled: u64) -> Option<Checkpoint> {
        self.fold_checkpoint(session, UNSTARTED, settled)
    }
}

impl Folds {
    /// Every fold steps `head`, as adopting `incarnation` reads it.
    pub(super) fn step(
        &mut self,
        head: &RecordHead<'_>,
        incarnation: &str,
        inputs: &FoldInputs,
        reads: Reads,
        last_turn: u64,
    ) {
        self.env.step(head, incarnation);
        self.host_seq.step(head, incarnation);
        seed_step(&mut self.subagents, head);
        self.work.step(head, incarnation, inputs, reads, last_turn);
    }
}

/// `open_work_reads`, or a reader that parses more (tests).
pub(super) type Reads = fn(&RecordHead<'_>, bool, bool) -> bool;

/// How `fold_open_work` reads the log.
pub(super) enum Fold {
    /// From the start, parsing what `Reads` asks for.
    Whole(Reads),
    /// From the adoption checkpoint, parsing what `open_work_reads` asks for; with `settled`
    /// (the log's last seq while no append was under way), the checkpoint to save.
    Resume { settled: Option<u64> },
}

/// `remote_host_env_current`'s fold: whether the adopted incarnation's last start ran under
/// the remote env policy of this build.
#[derive(Debug, Clone, Default, serde::Serialize, serde::Deserialize)]
pub(super) struct EnvFold {
    current: bool,
}

impl EnvFold {
    fn step(&mut self, head: &RecordHead<'_>, incarnation: &str) {
        if head.dir == "mux"
            && head.kind == "host_started"
            && let Some(event) = head.record()
            && event.msg.get("incarnation").and_then(Value::as_str) == Some(incarnation)
        {
            self.current = event.msg.get("remoteEnvPolicy").and_then(Value::as_str)
                == Some(crate::agent::REMOTE_ENV_POLICY_ID);
        }
    }
}

/// `last_host_seq`'s fold: the largest `hostSeq` under the adopted incarnation and the `seq`
/// of the record that holds it.
#[derive(Debug, Clone, Default, serde::Serialize, serde::Deserialize)]
pub(super) struct HostSeqFold {
    last: u64,
    at: u64,
    current: bool,
}

impl HostSeqFold {
    fn step(&mut self, head: &RecordHead<'_>, incarnation: &str) {
        // Only starts and deferred withdrawals need their incarnation parsed.
        if head.dir == "mux" && head.kind == "host_started" {
            if let Some(e) = head.record() {
                self.current =
                    e.msg.get("incarnation").and_then(Value::as_str) == Some(incarnation);
                if self.current {
                    (self.last, self.at) = (0, 0);
                }
            }
        } else if self.current
            && (head.kind != "permission_withdrawn"
                || head.record().is_some_and(|e| host_seq_matches(&e, incarnation)))
            && let Some(h) = head.host_seq.filter(|&h| h > self.last)
        {
            (self.last, self.at) = (h, head.seq);
        }
    }
}

/// Claude's logged lines that say a task ended and that one started (`subagents::expiry`).
const TASK_NOTIFICATION: &str = "claude.system.task_notification";
const TASK_STARTED: &str = "claude.system.task_started";

/// `subagents_from_log`'s fold of one head. A harness start ends the background subagents of
/// the one before, and a turn start the foreground ones, as live.
pub(super) fn seed_step(tree: &mut SubagentTree, head: &RecordHead<'_>) {
    // Expiry ages each subagent from its logged stamp (`subagents::expiry`).
    tree.set_log_clock(head.at);
    if head.dir == "mux" {
        match head.kind {
            "host_started" | "stopped" | "exited" => tree.end_background(),
            "turn_started" => tree.end_foreground(),
            _ => {}
        }
        return;
    }
    // How Claude said a task ended, and that one started again, as the tap heard them live: a
    // subagent the log left running past a harness exit ends as it really did, `completed`
    // mostly, not `disconnected` (`subagents::expiry`).
    if head.dir == "in"
        && matches!(head.kind, TASK_NOTIFICATION | TASK_STARTED)
        && let Some(e) = head.record()
        && let Some(task) = e.msg.get("task_id").and_then(Value::as_str)
    {
        if head.kind == TASK_NOTIFICATION {
            let status = e.msg.get("status").and_then(Value::as_str).unwrap_or("completed");
            tree.note_task_ended(task, status);
        } else {
            tree.note_task_started(task);
        }
        return;
    }
    if head.dir != "in" || !super::super::work_below::names_subagents(head) {
        return;
    }
    let replay = head.kind.ends_with(".replay");
    if let Some(mut e) = head.record()
        && let Some(params) = e.msg.get_mut("params")
    {
        tree.annotate_at(params, !replay, e.at);
    }
}

/// `open_work`'s fold: the work it recovers so far and what it keeps to decide the rest.
#[derive(Debug, Clone, Default, serde::Serialize, serde::Deserialize)]
pub(super) struct WorkFold {
    work: OpenWork,
    current: bool,
    requests: Vec<(Value, String, Option<Value>, Option<u64>)>,
    answered: HashSet<String>,
    asked: HashMap<String, (String, Value, Option<Value>)>,
    by_permission: HashMap<String, String>,
    open_request_ids: HashSet<String>,
    ancestors: HashSet<String>,
    /// permissionId -> the ids of its "allow always" options.
    lasting: HashMap<String, Vec<String>>,
    /// Only the adopted incarnation's own start counts; missing: unsandboxed.
    canary_passed: bool,
    /// Which logged updates are a subagent's, by the subagents the log itself started.
    subagents: SubagentTree,
    /// The `seq` of the record whose head alone gave `last_host_seq`, proven whole at the end.
    host_seq_at: Option<u64>,
    started: bool,
}

/// The ids of the "allow always" options of a permission request.
fn always(request: Option<&Value>) -> Vec<String> {
    request
        .and_then(|r| r.get("options"))
        .and_then(Value::as_array)
        .into_iter()
        .flatten()
        .filter(|o| o.get("kind").and_then(Value::as_str) == Some("allow_always"))
        .filter_map(|o| o.get("optionId").and_then(Value::as_str).map(str::to_owned))
        .collect()
}

impl WorkFold {
    pub(super) fn new(inputs: &FoldInputs) -> Self {
        let mut fold = Self::default();
        fold.work.unsandboxed = inputs.remote_claude;
        fold.subagents = inputs.tree();
        fold
    }

    pub(super) fn prune_answered(&mut self) {
        if !self.requests.is_empty() && !self.answered.is_empty() {
            self.requests.retain(|(r, ..)| !self.answered.contains(&r.to_string()));
        }
    }

    fn step(
        &mut self,
        head: &RecordHead<'_>,
        incarnation: &str,
        inputs: &FoldInputs,
        reads: fn(&RecordHead<'_>, bool, bool) -> bool,
        last_turn: u64,
    ) {
        let work = &mut self.work;
        // A record the fold would leave as it is counts by its head's `hostSeq` alone.
        let last_turn_open = work.turn.as_ref().is_some_and(|t| t.0 >= last_turn);
        // A Codex extension receipt can follow turn_result. Limit the
        // extra journal work to its own responses and settlement records.
        let extension = self.current
            && ((head.dir == "out" && head.kind == method::CODEX_STEERING)
                || (!work.late_codex.is_empty()
                    && ((head.dir == "in" && head.kind == "response")
                        || (head.dir == "mux"
                            && matches!(
                                head.kind,
                                "queued"
                                    | "steer_read"
                                    | "steer_withdrawn"
                                    | "steer_returned"
                                    | "queue_removed"
                                    | "prompt_refused"
                                    | "user_message"
                            )))));
        if !extension && !reads(head, self.current, last_turn_open) {
            if self.current
                && head.kind != "permission_withdrawn"
                && let Some(h) = head.host_seq.filter(|&h| h > work.last_host_seq)
            {
                work.last_host_seq = h;
                self.host_seq_at = Some(head.seq);
            }
            return;
        }
        let Some(mut e) = head.record() else {
            // A receipt note that can not be read proves nothing: fail closed.
            work.receipts_unproven |= self.current
                && head.dir == "out"
                && matches!(head.kind, agent_host::QUEUED_METHOD | agent_host::WRITTEN_METHOD);
            return;
        };
        let subagents_own = e.dir == "in"
            && e.msg.get("method").and_then(Value::as_str) == Some(method::SESSION_UPDATE)
            && e.msg
                .get_mut("params")
                .is_some_and(|p| self.subagents.annotate_at(p, true, e.at).is_some());
        if e.dir == "mux" {
            let text = |k: &str| e.msg.get(k).and_then(Value::as_str).map(str::to_owned);
            match e.kind.as_str() {
                "host_started" => {
                    self.lasting.clear();
                    work.harness_grant = false;
                    if text("incarnation").as_deref() == Some(incarnation) {
                        work.unsandboxed = inputs.remote_claude && !self.canary_passed;
                    }
                    self.canary_passed = false;
                }
                "remote_sandbox" => {
                    self.canary_passed = e.msg.get("canary").and_then(Value::as_str)
                        == Some("passed")
                        && text("profile").as_deref() == Some(inputs.sandbox_profile.as_str());
                }
                "permission_request" => {
                    if let Some(pid) = text("permissionId") {
                        self.lasting.insert(pid, always(e.msg.get("request")));
                    }
                }
                "permission_decision" => {
                    let chosen = e.msg.pointer("/outcome/optionId").and_then(Value::as_str);
                    if let (Some(pid), Some(o)) = (text("permissionId"), chosen)
                        && self.lasting.get(&pid).is_some_and(|ids| ids.iter().any(|i| i == o))
                    {
                        work.harness_grant = true;
                    }
                }
                "permission_auto" => {
                    if let Some(o) = text("optionId")
                        && always(e.msg.get("request")).contains(&o)
                    {
                        work.harness_grant = true;
                    }
                }
                "turn_started" => {
                    work.last_control =
                        Some(Control::from_recorded(e.msg.get("control").and_then(Value::as_str)));
                    work.last_device = text("device");
                }
                "turn_control" => {
                    work.last_control = Some(Control::Web);
                    work.last_device = text("device");
                }
                "remote_floor_cancel" => work.floor_cancelled = text("turnId"),
                _ => {}
            }
        }
        let current = self.current;
        match (e.dir.as_str(), e.kind.as_str()) {
            ("mux", "host_started") => {
                self.current =
                    e.msg.get("incarnation").and_then(Value::as_str) == Some(incarnation);
                self.started |= self.current;
                // A new harness: its ids and answers start over.
                self.requests.clear();
                self.answered.clear();
                self.asked.clear();
                self.by_permission.clear();
                work.withdrawn.clear();
                work.withdrawn_asks.clear();
                work.cancelled_permissions.clear();
                work.unwritten.clear();
                work.receipts_unproven = false;
                self.open_request_ids.clear();
                work.prompt_request = None;
                work.prompt_response = None;
                work.steers.clear();
                work.steer_prompts.clear();
                work.codex_steers.clear();
                work.late_codex.clear();
                // A new harness runs no carried turn of the old one's.
                work.carry_next = None;
                work.turn_carried = false;
                work.cloud_mobile_turn = false;
                work.next_raised = false;
                work.last_host_seq = 0;
                self.host_seq_at = None;
                work.doing = Default::default();
            }
            ("mux", "turn_started") => {
                let field =
                    |k: &str| e.msg.get(k).and_then(Value::as_str).unwrap_or_default().to_owned();
                // A carried turn raised to Web before its start was logged keeps it.
                let raised = work.carry_next.as_ref().is_some_and(|(_, next, _)| {
                    next.get("turnId") == e.msg.get("turnId")
                        && next.get("control").and_then(Value::as_str) == Some("web")
                });
                work.cloud_mobile_turn =
                    e.msg.get("cloudMobile").and_then(Value::as_bool).unwrap_or(false);
                work.turn = Some((
                    e.seq,
                    field("turnId"),
                    field("promptId"),
                    field("prompt"),
                    field("client"),
                    if raised {
                        Control::Web
                    } else {
                        Control::from_recorded(e.msg.get("control").and_then(Value::as_str))
                    },
                ));
                work.turn_line = e.msg.get("promptLine").and_then(Value::as_str).map(str::to_owned);
                work.turn_device = e.msg.get("device").and_then(Value::as_str).map(str::to_owned);
                work.turn_trigger = e.msg.get("trigger") == Some(&Value::Bool(true));
                work.turn_trust_gate = e.msg.get("trustGate") != Some(&Value::Bool(false));
                work.turn_persons = e.msg.get("persons") == Some(&Value::Bool(true));
                work.turn_at = e.at;
                work.turn_carried = e.msg.get("carried").is_some_and(|c| !c.is_null());
                work.carry_next = None;
                work.next_raised = false;
                work.turn_activity = TurnActivity::default();
                work.open_tools.clear();
                work.prompt_request = None;
                work.prompt_response = None;
                work.steers.clear();
                work.steer_prompts.clear();
                work.codex_steers.clear();
                work.doing = Default::default();
            }
            ("mux", "turn_control") => {
                if let Some(t) = work.turn.as_mut() {
                    if e.msg.get("turnId").and_then(Value::as_str) == Some(t.1.as_str()) {
                        t.5 = Control::from_recorded(e.msg.get("control").and_then(Value::as_str));
                        work.turn_device =
                            e.msg.get("device").and_then(Value::as_str).map(str::to_owned);
                    } else {
                        // The turn it carried into, put in place before its end was logged.
                        work.next_raised = true;
                    }
                }
                // A Web steer into a carried turn not started yet (`carried_turn.rs`).
                if let Some((_, next, _)) = work.carry_next.as_mut()
                    && e.msg.get("turnId") == next.get("turnId")
                {
                    next.set("control", json!(Control::Web.as_str()));
                }
            }
            (
                "mux",
                "queued" | "steer_read" | "steer_withdrawn" | "steer_returned" | "queue_removed"
                | "prompt_refused" | "user_message",
            ) if current => {
                if let Some(prompt) = e.msg.get("promptId").and_then(Value::as_str) {
                    work.late_codex.retain(|_, (_, id, _)| id != prompt);
                }
            }
            ("mux", "turn_result") => {
                if e.msg.get("stopReason").and_then(Value::as_str) == Some("cancelled")
                    || e.msg.get("status").and_then(Value::as_str) == Some("cancelled")
                {
                    work.late_codex.retain(|id, _| !work.codex_steers.contains(id));
                }
                work.carry_next = e.msg.get("carriedTo").filter(|c| !c.is_null()).map(|c| {
                    let from = work.turn.as_ref().map(|t| t.1.clone());
                    let from = from
                        .or_else(|| e.msg.get("turnId").and_then(Value::as_str).map(str::to_owned));
                    (from.unwrap_or_default(), c.clone(), e.at)
                });
                work.turn = None;
                work.turn_device = None;
                work.turn_line = None;
                work.turn_carried = false;
                work.turn_persons = false;
                work.next_raised = false;
                work.compacting = false;
                // No turn, no turn state: an ended turn's records are not read
                // (`open_work_reads`), so none of them may outlive it here.
                work.turn_activity = TurnActivity::default();
                work.open_tools.clear();
                work.prompt_request = None;
                work.prompt_response = None;
                work.steers.clear();
                work.steer_prompts.clear();
                work.codex_steers.clear();
                work.doing = Default::default();
            }
            // A subagent's updates are not the turn's own (`permissions.rs` `on_update`).
            ("in", "tool_call" | "tool_call_update" | "plan")
                if current && work.turn.is_some() && !subagents_own =>
            {
                work.doing.note(e.msg.pointer("/params/update").unwrap_or(&Value::Null), e.at);
            }
            ("in", "compaction") if current && work.turn.is_some() && !subagents_own => {
                match e.msg.pointer("/params/update/state").and_then(Value::as_str) {
                    Some("running") => work.compacting = true,
                    Some("completed") | Some("failed") => work.compacting = false,
                    _ => {}
                }
            }
            ("mux", "permission_request") if current => {
                if let (Some(pid), Some(aid)) = (
                    e.msg.get("permissionId").and_then(Value::as_str),
                    e.msg.get("agentRequestId").filter(|v| !v.is_null()),
                ) {
                    let request = e.msg.get("request").cloned().unwrap_or(Value::Null);
                    let key = aid.to_string();
                    let decided = work.withdrawn.remove(&key).then(|| {
                        work.withdrawn_asks.insert(key.clone());
                        work.cancelled_permissions.insert(key.clone());
                        json!({"outcome": "cancelled"})
                    });
                    self.asked.insert(aid.to_string(), (pid.to_owned(), request, decided));
                    self.by_permission.insert(pid.to_owned(), aid.to_string());
                    let turn = e.msg.get("turnId").and_then(Value::as_str).map(str::to_owned);
                    work.asked_at.insert(pid.to_owned(), (e.at, turn));
                }
            }
            ("mux", "permission_withdrawn")
                if current
                    && e.msg.get("incarnation").and_then(Value::as_str) == Some(incarnation) =>
            {
                if let Some(aid) = e.msg.get("agentRequestId")
                    && self.open_request_ids.contains(&aid.to_string())
                {
                    if let Some(entry) = self.asked.get_mut(&aid.to_string()) {
                        work.withdrawn_asks.insert(aid.to_string());
                        // A decision already logged won the race before
                        // the withdrawal reached the hub.
                        if entry.2.is_none() {
                            entry.2 = Some(json!({"outcome": "cancelled"}));
                            work.cancelled_permissions.insert(aid.to_string());
                        }
                    } else {
                        work.withdrawn.insert(aid.to_string());
                    }
                }
            }
            ("mux", "permission_decision") if current => {
                if let Some(aid) = e
                    .msg
                    .get("permissionId")
                    .and_then(Value::as_str)
                    .and_then(|pid| self.by_permission.get(pid))
                    && let Some(entry) = self.asked.get_mut(aid)
                {
                    entry.2 = e.msg.get("outcome").cloned();
                    work.cancelled_permissions.remove(aid);
                    // Beside the outcome, or inside it as a re-asked prompt's answer was
                    // logged before review 84 of #23322.
                    let inside = format!("/outcome/{ANSWERED_BY_SLOT}/session");
                    if e.msg.pointer("/answeredBy/session").is_some()
                        || e.msg.pointer(&inside).is_some()
                    {
                        self.ancestors.insert(aid.clone());
                    } else {
                        self.ancestors.remove(aid);
                    }
                }
            }
            ("out", method::SESSION_PROMPT | method::CODEX_STEERING)
                if current && work.turn.is_some() =>
            {
                let id = e.msg.get("id").cloned();
                // A steer into the running turn is not the turn's prompt: its
                // answer (Claude Code's `steered`) does not end the turn.
                let steer =
                    e.msg.pointer("/params/_meta/steer").and_then(Value::as_bool) == Some(true);
                if e.kind == method::CODEX_STEERING
                    || (steer && (work.prompt_request.is_some() || work.turn_carried))
                {
                    if e.kind == method::CODEX_STEERING
                        && let Some(id) = &id
                    {
                        work.codex_steers.insert(id.to_string());
                    }
                    let prompt = e.msg.pointer("/params/_meta/promptId").and_then(Value::as_str);
                    if let (Some(id), Some(prompt)) = (&id, prompt) {
                        work.steer_prompts.insert(id.to_string(), prompt.to_owned());
                        if e.kind == method::CODEX_STEERING {
                            work.late_codex
                                .insert(id.to_string(), (id.clone(), prompt.to_owned(), None));
                        }
                    }
                    work.steers.extend(id.map(|id| (id, None)));
                } else {
                    work.prompt_request = id;
                    // A carried turn's steers may go in before its prompt.
                    if !work.turn_carried {
                        work.steers.clear();
                        work.steer_prompts.clear();
                        work.codex_steers.clear();
                    }
                }
            }
            ("in", "response") if current => {
                let id = e.msg.get("id");
                if !work.late_codex.is_empty()
                    && let Some(wire) = id
                {
                    let key = wire.to_string();
                    if let Some((_, _, answer)) = work.late_codex.get_mut(&key) {
                        if super::super::unread_steer::refused(&e.msg, true) {
                            *answer = Some(e.msg.clone());
                        } else {
                            work.late_codex.remove(&key);
                        }
                    }
                }
                if work.prompt_request.is_some() && id == work.prompt_request.as_ref() {
                    work.prompt_response = Some(e.msg.clone());
                } else if let Some(steer) =
                    work.steers.iter_mut().find(|(steer, _)| id == Some(steer))
                {
                    steer.1 = Some(e.msg.clone());
                }
            }
            ("out", agent_host::QUEUED_METHOD | agent_host::WRITTEN_METHOD) if current => {
                match e.msg.pointer("/params/receipt").and_then(Value::as_u64) {
                    Some(r) if e.kind == agent_host::QUEUED_METHOD => {
                        work.unwritten.insert(r);
                    }
                    Some(r) => {
                        work.unwritten.remove(&r);
                    }
                    None => work.receipts_unproven = true,
                }
            }
            ("out", "response") if current => {
                if let Some(id_value) = e.msg.get("id") {
                    // The request's own id, as JSON: `Value == String` compares a string id's
                    // text with the quoted key `to_string` gives, so it never matched.
                    let id = id_value.to_string();
                    self.open_request_ids.remove(&id);
                    self.requests.retain(|(r, ..)| r != id_value);
                    self.answered.insert(id);
                }
            }
            ("in", kind)
                if current && e.msg.get("id").is_some() && e.msg.get("method").is_some() =>
            {
                let id = e.msg.get("id").cloned().unwrap_or_default();
                let key = id.to_string();
                let params = (!self.answered.contains(&key)).then(|| e.msg.get("params").cloned());
                self.open_request_ids.insert(key);
                if let Some(params) = params {
                    self.requests.push((id, kind.to_owned(), params, e.host_seq));
                }
            }
            _ => {}
        }
        if self.current
            && host_seq_matches(&e, incarnation)
            && let Some(h) = e.host_seq.filter(|&h| h > work.last_host_seq)
        {
            work.last_host_seq = h;
            self.host_seq_at = None;
        }
        let Some((_, turn_id, ..)) = work.turn.as_ref() else { return };
        if e.dir == "mux"
            && e.msg.get("turnId").and_then(Value::as_str).is_some_and(|id| id != turn_id)
        {
            return;
        }
        // Old heartbeats carry no answer marker. Keep their request window unless the log
        // independently proves a model answer. New heartbeats preserve the live deadline class.
        let progress = match (e.dir.as_str(), e.kind.as_str()) {
            ("mux", "turn_heard") => TurnProgress::ModelAnswered,
            ("mux", "turn_alive") => e
                .msg
                .get("progress")
                .cloned()
                .and_then(|value| serde_json::from_value(value).ok())
                .unwrap_or(TurnProgress::RequestStarted),
            _ if tap::logged_harness_beat(&e) => TurnProgress::RequestStarted,
            _ if tap::logged_from_the_model(&e) => {
                if let Some(update) = e.msg.pointer("/params/update") {
                    super::super::stalled_turn::track_tool(&mut work.open_tools, update);
                }
                TurnProgress::ModelAnswered
            }
            _ => return,
        };
        work.turn_activity.at = work.turn_activity.at.max(e.at);
        work.turn_activity.progress = work.turn_activity.progress.max(progress);
    }

    /// The work recovered once every record is folded, and `host_seq_at` when head-only.
    fn finish(mut self, scan_failed: bool) -> (OpenWork, Option<u64>) {
        self.prune_answered();
        let mut work = self.work;
        work.receipts_unproven |= scan_failed || !self.started;
        work.requests = self.requests;
        work.permissions = self.asked;
        work.ancestor_answers = self.ancestors;
        (work, self.host_seq_at)
    }
}

/// The `mux` kinds `open_work` folds.
const OPEN_WORK_MUX_KINDS: [&str; 10] = [
    "host_started",
    "remote_sandbox",
    "permission_request",
    "permission_decision",
    "permission_withdrawn",
    "permission_auto",
    "turn_started",
    "turn_control",
    "turn_result",
    "remote_floor_cancel",
];

/// The hub's own records of an open turn's signs of work, read back into its stalled count.
const OPEN_TURN_SIGN_KINDS: [&str; 3] = ["turn_heard", "turn_alive", "turn_retrying"];

/// A deferred withdrawal may be logged after its host was replaced. Its
/// checkpoint belongs only to the incarnation named in the durable marker.
fn host_seq_matches(e: &crate::store::EventRecord, incarnation: &str) -> bool {
    e.kind != "permission_withdrawn"
        || e.msg.get("incarnation").and_then(Value::as_str) == Some(incarnation)
}

/// Whether `open_work` must parse a record to fold it, judged from its head and the scan so far:
/// whether the adopted incarnation is current and the log's last turn is open (`turn_open`; an
/// earlier turn's records are folded away when it ends). A record it passes is one the fold would
/// leave as it is but for its `hostSeq`, which the head holds; one it cannot rule out is read.
/// Most of a long log is closed turns' agent output, which is passed unparsed.
pub(super) fn open_work_reads(head: &RecordHead<'_>, current: bool, turn_open: bool) -> bool {
    match head.dir {
        "mux" => {
            OPEN_WORK_MUX_KINDS.contains(&head.kind)
                // An open turn's signs the hub logged for it.
                || (turn_open && OPEN_TURN_SIGN_KINDS.contains(&head.kind))
        }
        "out" => {
            current
                && (matches!(
                    head.kind,
                    "response" | agent_host::QUEUED_METHOD | agent_host::WRITTEN_METHOD
                ) || (turn_open
                    && matches!(head.kind, method::SESSION_PROMPT | method::CODEX_STEERING)))
        }
        "in" => {
            // An open turn's records: the model's signs of work, its tools, steers' answers.
            turn_open
                // Every subagent the log starts, which a later turn's update may belong to.
                || super::super::work_below::names_subagents(head)
                // An agent request (an `id` and a `method`), answered or not.
                || (current && head.may_contain(&ID_KEY) && head.may_contain(&METHOD_KEY))
        }
        _ => true,
    }
}

/// An agent request's keys, each searcher built once (`crate::store::Needle`).
static ID_KEY: std::sync::LazyLock<crate::store::Needle> =
    std::sync::LazyLock::new(|| crate::store::Needle::new(b"\"id\":"));
static METHOD_KEY: std::sync::LazyLock<crate::store::Needle> =
    std::sync::LazyLock::new(|| crate::store::Needle::new(b"\"method\":"));

/// A recovery's fold of a chat's log under way with the permissions lock let go
/// ([`Hub::recovery_work`]): while one runs, the lock's state keeps the withdrawals and handler
/// ends of requests not yet active (`PermissionState::recovering`). Dropped without
/// [`Self::end`] (a fold that panicked), it still lets go of its count.
struct RecoveryFold<'a> {
    session: &'a Session,
    ended: bool,
}

impl<'a> RecoveryFold<'a> {
    fn begin(session: &'a Session) -> Self {
        session.permissions.lock().unwrap_or_else(|e| e.into_inner()).recovering += 1;
        Self { session, ended: false }
    }

    /// The permissions lock, this fold no longer counted: what it kept is still there for the
    /// caller to apply, and cleared by the caller once no fold runs.
    fn end(
        mut self,
    ) -> std::sync::MutexGuard<'a, super::super::permission_groups::PermissionState> {
        self.ended = true;
        let mut state = self.session.permissions.lock().unwrap_or_else(|e| e.into_inner());
        state.recovering = state.recovering.saturating_sub(1);
        state
    }
}

impl Drop for RecoveryFold<'_> {
    fn drop(&mut self) {
        if self.ended {
            return;
        }
        let mut state = self.session.permissions.lock().unwrap_or_else(|e| e.into_inner());
        state.recovering = state.recovering.saturating_sub(1);
        if state.recovering == 0 {
            state.unseen_withdrawn.clear();
            state.unseen_finished.clear();
        }
    }
}

#[cfg(test)]
thread_local! {
    /// Tests: run on the recovering thread after its fold, before it takes the permissions lock.
    pub(super) static AFTER_RECOVERY_FOLD: std::cell::Cell<Option<Box<dyn FnOnce()>>> =
        const { std::cell::Cell::new(None) };
}
