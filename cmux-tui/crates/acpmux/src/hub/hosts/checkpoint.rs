//! A chat's adoption checkpoint: where the next adoption of its host reads its log from.
//!
//! Leo, 2026-11-19: "we need to be able to have infinite chats, infinitely long chats".
//!
//! Adopting a host after a daemon restart (`hosts.rs` `adopt_held`) folds the chat's log four
//! times (`journal.rs`): the remote env check, the replay cursor, the subagents it started and
//! the work in flight. Each read every byte of the log, so a 4 GB chat read 16 GB at every
//! restart. The adoption's last fold (`recovery_work`) saves every fold's state (`Folds`) at the
//! last record it may hold in `adoption-checkpoint.json`, and the next adoption of the same host
//! incarnation resumes each fold from there: it reads the records after it, not the log.
//!
//! A checkpoint is the whole fold's state at its record, so resuming it gives what a fold of the
//! whole log gives (`hosts_tests.rs` folds both ways at every record). That holds because:
//! - each fold steps the records in order, and depends on the adopted incarnation (kept here:
//!   another one's adoption reads the log whole) and on the inputs in `FoldInputs` (the chat's
//!   native roots, whether it is a remote Claude chain, this build's sandbox profile and env
//!   policy), which must match;
//! - `open_work` parses a record of the log's last turn only while that turn is open, and the
//!   last turn moves on: a checkpoint never holds a record of an open last turn (it ends before
//!   that turn's start), so each record it holds was read as every later fold reads it;
//! - it holds only records written whole (through the log's last seq while no append ran), and
//!   is saved only when the log read to its end;
//! - the record it ends at is checked in full against the log. The log's change count and
//!   system boot must also match, so a rewrite of an earlier record drops it; that count is
//!   checked around the fold and save. A fork's log joins its parent's: read whole.
//!
//! A checkpoint that does not match is not used; the adoption reads the whole log and saves a
//! new one. A change to what any fold reads or keeps bumps `VERSION`.
//!
//! A new host is a new incarnation, and its first adoption read the whole log again: a 1 GB
//! chat's first restart after its host started spent 5.5 s in "adopt agent hosts" against 41 ms
//! on the next one (cmux#51494). So a checkpoint also keeps the folds of an incarnation that has
//! not started (`unstarted`): an incarnation enters every fold only at its own `host_started`
//! (each fold's `current`), so until then its folds are these. An adoption of a host whose
//! `host_started` comes after the checkpoint resumes from them (`kind_index.rs` keeps every
//! `host_started`, so that is read without the log). A chat with no checkpoint gets one in the
//! background when its host starts (`prime_adoption_checkpoint`), or when a daemon reads its log
//! with no host of it running (`journal.rs` `checkpoint_after_load`, saved under `UNSTARTED`),
//! so no restart reads its whole log.
//!
//! Whether a host started at or before the checkpoint's record is kept in it (`started`, every
//! incarnation whose `host_started` the fold stepped), not read again: each read of a checkpoint
//! for a new host scanned every `host_started` copy of the log (`started_through`), and each host
//! start read and parsed the checkpoint to learn whether to prime one. On a profile of a loaded
//! daemon (2026-11-30) that path was about 45% of its CPU (`Hub::adoption_checkpoint` ->
//! `scan_kinds` -> `scan_segment`). A checkpoint saved before it kept them is scanned once, and
//! its next save keeps them. A host start whose chat's checkpoint this daemon saved or read,
//! unchanged since and serving the new host, primes nothing and reads nothing (`Known`).

use super::super::processes::SavedProcesses;
use super::journal::{EnvFold, HostSeqFold, WorkFold};
use super::*;
use crate::store::LinePos;
use crate::subagents::SubagentTree;

/// The checkpoint's format and the folds' meaning. Another one is not read.
const VERSION: u32 = 5;

/// The most a chat's turn-end checkpoint writes on average, bytes a second. A checkpoint is the
/// whole fold state written whole (`write_atomic`), tens of MB for a long chat, and a turn-end
/// save ran every minute whatever its size: cosmic-gray, 2026-11-28, `~/.acpmux/sessions/*/
/// adoption-checkpoint.json` of 25 MB, 14 MB and 1.5 MB were each rewritten every minute, which
/// with the app's other whole-file writes was ~108 GB a day on Leo's SSD. The gap between a
/// chat's saves is now at least its last checkpoint's size over this (25 MB: about 6.5 min, 4 GB
/// a day at most for that chat); a small checkpoint keeps the one-minute gap.
const WRITE_BUDGET_BYTES_PER_SEC: u64 = 64 * 1024;
/// The longest gap the budget asks for: a restart then reads at most an hour of records.
const WRITE_GAP_MAX: std::time::Duration = std::time::Duration::from_secs(3600);

/// Bytes of each chat's last checkpoint this daemon saved.
static SAVED_BYTES: std::sync::LazyLock<std::sync::Mutex<std::collections::HashMap<String, u64>>> =
    std::sync::LazyLock::new(Default::default);

fn note_saved_bytes(id: &str, bytes: u64) {
    SAVED_BYTES.lock().unwrap_or_else(|e| e.into_inner()).insert(id.to_owned(), bytes);
}

/// The least gap between two turn-end saves of a chat whose last checkpoint was `bytes`: `floor`
/// or what keeps its writes under [`WRITE_BUDGET_BYTES_PER_SEC`], at most [`WRITE_GAP_MAX`].
pub(super) fn gap_for_bytes(bytes: u64, floor: std::time::Duration) -> std::time::Duration {
    let budgeted = std::time::Duration::from_secs(bytes / WRITE_BUDGET_BYTES_PER_SEC);
    floor.max(budgeted.min(WRITE_GAP_MAX))
}

/// [`gap_for_bytes`] for chat `id`'s last saved checkpoint (`floor` when this daemon saved none).
pub(super) fn write_gap(id: &str, floor: std::time::Duration) -> std::time::Duration {
    let bytes = SAVED_BYTES.lock().unwrap_or_else(|e| e.into_inner()).get(id).copied().unwrap_or(0);
    gap_for_bytes(bytes, floor)
}

#[cfg(all(test, acpmux_tests_hub))]
mod write_budget_tests {
    use super::gap_for_bytes;
    use std::time::Duration;

    #[test]
    fn small_checkpoints_keep_the_floor_and_big_ones_wait_longer() {
        let floor = Duration::from_secs(60);
        assert_eq!(gap_for_bytes(0, floor), floor);
        assert_eq!(gap_for_bytes(1_500_000, floor), floor);
        // 25 MB at 64 KiB/s is 381 s, 14 MB is 210 s.
        assert_eq!(gap_for_bytes(25_146_959, floor), Duration::from_secs(383));
        assert_eq!(gap_for_bytes(13_788_595, floor), Duration::from_secs(210));
        // A 4 GB checkpoint is held to the hour.
        assert_eq!(gap_for_bytes(4_000_000_000, floor), Duration::from_secs(3600));
    }
}

/// The incarnation of no host: the folds it gives are those of any incarnation not started yet.
pub(super) const UNSTARTED: &str = "\u{0}unstarted";

/// Every adoption fold's state through one record.
#[derive(Debug, Clone, serde::Serialize, serde::Deserialize)]
#[serde(rename_all = "camelCase")]
pub(super) struct Checkpoint {
    v: u32,
    /// The last record folded, its time and kind.
    pub(super) seq: u64,
    at: u64,
    kind: String,
    digest: String,
    /// Existing records changed under this count. It is durable within a system boot.
    stamp: u64,
    boot: u64,
    /// Where the record after it starts, when the fold read it.
    pub(super) next: Option<LinePos>,
    incarnation: String,
    inputs: FoldInputs,
    pub(super) folds: Folds,
    /// The folds through `seq` of an incarnation whose `host_started` comes after it.
    #[serde(default)]
    pub(super) unstarted: Option<Folds>,
    /// `unstarted` was the same as `folds` when saved, and is left out: a checkpoint saved by a
    /// daemon with no host running (`UNSTARTED`) held the same folds twice. A reader puts it
    /// back ([`Hub::adoption_checkpoint`]).
    /// A build before it reads no `unstarted`, which is a whole read for another incarnation,
    /// never a wrong one.
    #[serde(default, skip_serializing_if = "std::ops::Not::not")]
    unstarted_same: bool,
    /// The chat's process table (`processes.rs`) through `seq` or an earlier record; one an
    /// incarnation does not change. None in a checkpoint saved before it was kept: the next
    /// adoption reads the table from the log's copies, then keeps it.
    #[serde(default)]
    pub(super) processes: Option<SavedProcesses>,
    /// Every incarnation whose `host_started` is at `seq` or before, sorted: whether a host
    /// started through it, read without the log. None in a checkpoint saved before it was kept
    /// (`started_through` scans the log's copies then).
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub(super) started: Option<Vec<String>>,
}

/// What the folds read besides the log; a checkpoint is good only under the same.
#[derive(Debug, Clone, PartialEq, serde::Serialize, serde::Deserialize)]
#[serde(rename_all = "camelCase")]
pub(super) struct FoldInputs {
    /// The chat's native root and its earlier ones (never subagents).
    own: Option<String>,
    roots: Vec<String>,
    /// A remote chain's Claude chat (`remote_sandbox.rs` `remote_claude`).
    pub(super) remote_claude: bool,
    /// This build's sandbox profile (`remote_sandbox::profile_id`) and remote env policy.
    pub(super) sandbox_profile: String,
    env_policy: String,
}

impl FoldInputs {
    /// A subagent tree that knows the chat's roots, as the tap seeds one.
    pub(super) fn tree(&self) -> SubagentTree {
        let mut tree = SubagentTree::default();
        tree.set_own(self.own.as_deref());
        tree.set_roots(self.own.iter().chain(&self.roots).map(String::as_str));
        tree
    }
}

/// The adoption's folds (`journal.rs`), stepped together by `recovery_work`.
#[derive(Debug, Clone, serde::Serialize, serde::Deserialize)]
pub(super) struct Folds {
    pub(super) env: EnvFold,
    pub(super) host_seq: HostSeqFold,
    pub(super) subagents: SubagentTree,
    pub(super) work: WorkFold,
}

impl Folds {
    pub(super) fn new(inputs: &FoldInputs) -> Self {
        Self {
            env: EnvFold::default(),
            host_seq: HostSeqFold::default(),
            subagents: inputs.tree(),
            work: WorkFold::new(inputs),
        }
    }
}

impl Checkpoint {
    pub(super) fn new(
        seq: u64,
        next: Option<LinePos>,
        incarnation: &str,
        inputs: FoldInputs,
        folds: Folds,
        unstarted: Option<Folds>,
        stamp: u64,
    ) -> Self {
        Self {
            v: VERSION,
            seq,
            at: 0,
            kind: String::new(),
            digest: String::new(),
            stamp,
            boot: acpmux_core::boot::system_boot_id(),
            next,
            incarnation: incarnation.to_owned(),
            inputs,
            folds,
            unstarted,
            unstarted_same: false,
            processes: None,
            started: None,
        }
    }

    /// With the incarnations started through its record (`started`).
    pub(super) fn with_started(
        mut self,
        started: Option<std::collections::BTreeSet<String>>,
    ) -> Self {
        self.started = started.map(|s| s.into_iter().collect());
        self
    }

    /// Whether `incarnation` started at or before its record; None when it does not know.
    fn knows_started(&self, incarnation: &str) -> Option<bool> {
        let started = self.started.as_ref()?;
        Some(started.binary_search_by(|i| i.as_str().cmp(incarnation)).is_ok())
    }

    /// Takes `unstarted` out when it is the same as `folds` (marking `unstarted_same`), for the
    /// write; gives it back so the caller restores it. An unstarted checkpoint's are the same by
    /// construction (`journal.rs` `fold_open_work` marks them, `unstarted_is_folds`): it was written twice. A host's
    /// are not compared, which would serialize them twice more on every save.
    /// An unstarted checkpoint, whose unstarted folds are its folds: marked so, not copied
    /// (`leave_out_same_unstarted` would leave the copy out of the write anyway).
    pub(super) fn unstarted_is_folds(mut self) -> Self {
        self.unstarted = None;
        self.unstarted_same = self.incarnation == UNSTARTED;
        self
    }

    fn leave_out_same_unstarted(&mut self) -> Option<Folds> {
        let same = self.unstarted.is_some() && self.incarnation == UNSTARTED;
        if !same {
            return None;
        }
        self.unstarted_same = true;
        self.unstarted.take()
    }
}

impl Hub {
    /// What `session`'s adoption folds read besides its log, now.
    pub(super) fn fold_inputs(&self, session: &Session) -> FoldInputs {
        let meta = session.meta();
        FoldInputs {
            own: meta.agent_session_id.clone(),
            roots: meta.retired_agent_session_ids.clone(),
            remote_claude: self.remote_claude(session),
            sandbox_profile: super::super::remote_sandbox::profile_id(),
            env_policy: crate::agent::REMOTE_ENV_POLICY_ID.to_owned(),
        }
    }

    /// `session`'s adoption checkpoint for host `incarnation`, when it matches its log and
    /// `inputs`; none for a log read whole.
    pub(super) fn adoption_checkpoint(
        &self,
        session: &Session,
        incarnation: &str,
        inputs: &FoldInputs,
    ) -> Option<Checkpoint> {
        #[cfg(test)]
        CHECKPOINT_READS.with(|n| n.set(n.get() + 1));
        let bytes = self.store.adoption_checkpoint(&session.id)?;
        let mut point: Checkpoint = serde_json::from_slice(&bytes).ok()?;
        drop(bytes);
        let same = point.unstarted_same;
        if same {
            point.unstarted = Some(point.folds.clone());
            point.unstarted_same = false;
        }
        let known = Known::of(&point, self.store.compacted_seq(&session.id));
        if point.incarnation != incarnation {
            // Another host's: its folds before any start of this one are this one's.
            point.unstarted.as_ref()?;
            let started = match point.knows_started(incarnation) {
                Some(started) => started,
                None => self.started_through(session, incarnation, point.seq),
            };
            if started {
                return None;
            }
            // Left out as the same, they are its folds already: no second copy.
            if !same {
                point.folds = point.unstarted.clone()?;
            }
            point.incarnation = incarnation.to_owned();
        }
        if point.v != VERSION
            || point.seq == 0
            || point.seq > session.seq.load(Ordering::SeqCst)
            || point.inputs != *inputs
            || point.boot != acpmux_core::boot::system_boot_id()
            || self.store.log_stamp(&session.id).ok() != Some(point.stamp)
            || session.read_meta(|m| m.fork_seq).is_some()
        {
            Known::forget(&session.id);
            return None;
        }
        let record = self.record_at(session, point.seq)?;
        let digest = crate::sha256::sha256_hex(&serde_json::to_vec(&record).ok()?);
        if record.at == point.at && record.kind == point.kind && digest == point.digest {
            Known::keep(&session.id, known);
            Some(point)
        } else {
            Known::forget(&session.id);
            None
        }
    }

    /// Whether `session`'s checkpoint, as this daemon last saved or read it, still serves host
    /// `incarnation`'s adoption: the log was not changed in place or compacted since, the folds'
    /// inputs are the same, and it is that host's, or one with unstarted folds that knows the
    /// host did not start through it. A host start then has nothing to prime and reads nothing;
    /// any doubt reads the checkpoint (`adoption_checkpoint`).
    pub(super) fn known_serves(
        &self,
        session: &Session,
        incarnation: &str,
        inputs: &FoldInputs,
    ) -> bool {
        let id = &session.id;
        let known = KNOWN.lock().unwrap_or_else(std::sync::PoisonError::into_inner);
        let Some(k) = known.get(id) else { return false };
        k.stamp == self.store.log_stamp(id).ok()
            && k.compacted == self.store.compacted_seq(id)
            && k.inputs == *inputs
            && k.boot == acpmux_core::boot::system_boot_id()
            && k.seq <= session.seq.load(Ordering::SeqCst)
            && (k.incarnation == incarnation
                || (k.unstarted
                    && k.started.as_ref().is_some_and(|s| {
                        s.binary_search_by(|i| i.as_str().cmp(incarnation)).is_err()
                    })))
    }

    /// Every incarnation whose `host_started` `session`'s log holds at `through` or before (from
    /// its kind copies): once per chat whose checkpoint was saved before it kept them. None when
    /// that does not read.
    pub(super) fn started_set(
        &self,
        session: &Session,
        through: u64,
    ) -> Option<std::collections::BTreeSet<String>> {
        #[cfg(test)]
        STARTED_SCANS.with(|n| n.set(n.get() + 1));
        let mut started = std::collections::BTreeSet::new();
        self.store
            .scan_kinds(&session.id, &["host_started"], &mut |e| {
                if e.seq <= through
                    && e.dir == "mux"
                    && let Some(i) = e.msg.get("incarnation").and_then(Value::as_str)
                {
                    started.insert(i.to_owned());
                }
                e.seq <= through
            })
            .ok()?;
        Some(started)
    }

    /// Whether `session`'s log holds a `host_started` of `incarnation` at `through` or before
    /// (from its kind copy); true when that does not read.
    fn started_through(&self, session: &Session, incarnation: &str, through: u64) -> bool {
        if incarnation == UNSTARTED {
            return false;
        }
        #[cfg(test)]
        STARTED_SCANS.with(|n| n.set(n.get() + 1));
        let mut started = false;
        let read = self.store.scan_kinds(&session.id, &["host_started"], &mut |e| {
            started |= e.seq <= through
                && e.msg.get("incarnation").and_then(Value::as_str) == Some(incarnation);
            !started
        });
        started || read.is_err()
    }

    /// A host of `session` started: with no checkpoint its adoption could resume from, one is
    /// folded in the background now, at low priority, so the restart that adopts this host reads
    /// only the records after it. It is this incarnation's own (its `host_started` is already in
    /// the log, so unstarted folds would not serve it), with the unstarted folds beside it for
    /// the hosts after. Once a chat has one, each adoption saves the next.
    pub(in crate::hub) fn prime_adoption_checkpoint(
        self: &Arc<Self>,
        session: &Arc<Session>,
        incarnation: &str,
    ) {
        static PRIMING: std::sync::Mutex<Vec<String>> = std::sync::Mutex::new(Vec::new());
        if session.read_meta(|m| m.fork_seq).is_some()
            || tokio::runtime::Handle::try_current().is_err()
        {
            return;
        }
        let (hub, session, incarnation) = (self.clone(), session.clone(), incarnation.to_owned());
        // bare blocking (daemon): a background fold of one chat's log, once per chat at a time
        tokio::task::spawn_blocking(move || {
            {
                let mut priming = PRIMING.lock().unwrap_or_else(std::sync::PoisonError::into_inner);
                if priming.contains(&session.id) {
                    return;
                }
                priming.push(session.id.clone());
            }
            crate::qos::background(|| hub.prime_now(&session, &incarnation));
            PRIMING
                .lock()
                .unwrap_or_else(std::sync::PoisonError::into_inner)
                .retain(|id| *id != session.id);
        });
    }

    /// One host start's check, on the calling thread: a checkpoint that serves `incarnation`
    /// (known from this daemon's last save or read, else read and verified) primes nothing;
    /// otherwise the log is folded to a new one. `prime_adoption_checkpoint` runs it in the
    /// background; the host-start bench runs it inline.
    pub(in crate::hub) fn prime_now(&self, session: &Arc<Session>, incarnation: &str) {
        let inputs = self.fold_inputs(session);
        if !self.shutting_down()
            && !self.known_serves(session, incarnation, &inputs)
            && self.adoption_checkpoint(session, incarnation, &inputs).is_none()
        {
            self.catch_up(session);
            let settled = self.settled_seq(session);
            if let Some(point) = self.fold_checkpoint(session, incarnation, settled) {
                let _ = self.save_adoption_checkpoint(session, point);
            }
        }
    }

    /// Saves `point` for `session`'s next adoption. A failed write leaves the last one, which is
    /// still right. Gives back the process table it kept, saved or not, so the caller moves it
    /// on rather than keeping a copy beside it.
    pub(super) fn save_adoption_checkpoint(
        &self,
        session: &Session,
        mut point: Checkpoint,
    ) -> Option<SavedProcesses> {
        let save = |point: &mut Checkpoint| {
            if session.read_meta(|m| m.fork_seq).is_some()
                || self.store.log_stamp(&session.id).ok() != Some(point.stamp)
            {
                return;
            }
            let Some(record) = self.record_at(session, point.seq) else { return };
            let Ok(record_bytes) = serde_json::to_vec(&record) else { return };
            point.digest = crate::sha256::sha256_hex(&record_bytes);
            point.at = record.at;
            point.kind = record.kind;
            if self.store.log_stamp(&session.id).ok() != Some(point.stamp) {
                return;
            }
            let left_out = point.leave_out_same_unstarted();
            let written = serde_json::to_vec(&*point);
            if left_out.is_some() {
                point.unstarted = left_out;
            }
            point.unstarted_same = false;
            let Ok(bytes) = written else { return };
            let len = bytes.len() as u64;
            let known = Known::of(point, self.store.compacted_seq(&session.id));
            match self.store.save_adoption_checkpoint(&session.id, bytes) {
                Ok(()) => {
                    note_saved_bytes(&session.id, len);
                    Known::keep(&session.id, known);
                }
                Err(error) => {
                    Known::forget(&session.id);
                    tracing::debug!(session = %session.id, "adoption checkpoint not saved: {error:#}");
                }
            }
        };
        save(&mut point);
        point.processes
    }
}

/// What this daemon last saved or read whole of a chat's checkpoint (`Hub::known_serves`): the
/// facts a host start's check reads, so it does not read and parse the file (tens of MB in a
/// long chat) on every start.
struct Known {
    stamp: Option<u64>,
    compacted: Option<u64>,
    boot: u64,
    seq: u64,
    incarnation: String,
    inputs: FoldInputs,
    unstarted: bool,
    started: Option<Vec<String>>,
}

static KNOWN: std::sync::LazyLock<std::sync::Mutex<std::collections::HashMap<String, Known>>> =
    std::sync::LazyLock::new(Default::default);

impl Known {
    fn of(point: &Checkpoint, compacted: Option<u64>) -> Self {
        Self {
            stamp: Some(point.stamp),
            compacted,
            boot: point.boot,
            seq: point.seq,
            incarnation: point.incarnation.clone(),
            inputs: point.inputs.clone(),
            unstarted: point.unstarted.is_some() || point.unstarted_same,
            started: point.started.clone(),
        }
    }

    fn keep(id: &str, known: Self) {
        KNOWN
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner)
            .insert(id.to_owned(), known);
    }

    fn forget(id: &str) {
        KNOWN.lock().unwrap_or_else(std::sync::PoisonError::into_inner).remove(id);
    }
}

#[cfg(test)]
thread_local! {
    /// Checkpoint files this thread read (`Hub::adoption_checkpoint`), and `host_started` scans
    /// of the log (`Hub::started_through`, `Hub::started_set`).
    pub(super) static CHECKPOINT_READS: std::cell::Cell<u64> = const { std::cell::Cell::new(0) };
    pub(super) static STARTED_SCANS: std::cell::Cell<u64> = const { std::cell::Cell::new(0) };
}
