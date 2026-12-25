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

use super::super::processes::SavedProcesses;
use super::journal::{EnvFold, HostSeqFold, WorkFold};
use super::*;
use crate::store::LinePos;
use crate::subagents::SubagentTree;

/// The checkpoint's format and the folds' meaning. Another one is not read.
const VERSION: u32 = 14;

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

/// Bytes of each chat's last checkpoint this daemon saved (bounded LRU, max 4,096 chats).
static SAVED_BYTES: std::sync::LazyLock<
    std::sync::Mutex<(std::collections::HashMap<String, (u64, u64)>, u64)>,
> = std::sync::LazyLock::new(Default::default);

fn note_saved_bytes(id: &str, bytes: u64) {
    let mut guard = SAVED_BYTES.lock().unwrap_or_else(|e| e.into_inner());
    let (map, tick) = &mut *guard;
    *tick = tick.wrapping_add(1);
    let now = *tick;
    if !map.contains_key(id) && map.len() >= 4096 {
        let mut order: Vec<u64> = map.values().map(|(_, t)| *t).collect();
        let cut = order.len() / 4;
        let (_, &mut cutoff, _) = order.select_nth_unstable(cut);
        map.retain(|_, (_, t)| *t > cutoff);
    }
    map.insert(id.to_owned(), (bytes, now));
}

/// The least gap between two turn-end saves of a chat whose last checkpoint was `bytes`: `floor`
/// or what keeps its writes under [`WRITE_BUDGET_BYTES_PER_SEC`], at most [`WRITE_GAP_MAX`].
pub(super) fn gap_for_bytes(bytes: u64, floor: std::time::Duration) -> std::time::Duration {
    let budgeted = std::time::Duration::from_secs(bytes / WRITE_BUDGET_BYTES_PER_SEC);
    floor.max(budgeted.min(WRITE_GAP_MAX))
}

/// [`gap_for_bytes`] for chat `id`'s last saved checkpoint (`floor` when this daemon saved none).
pub(super) fn write_gap(id: &str, floor: std::time::Duration) -> std::time::Duration {
    let mut guard = SAVED_BYTES.lock().unwrap_or_else(|e| e.into_inner());
    let (map, tick) = &mut *guard;
    let bytes = if let Some((b, t)) = map.get_mut(id) {
        *tick = tick.wrapping_add(1);
        *t = *tick;
        *b
    } else {
        0
    };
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

    #[test]
    fn work_fold_prunes_answered_requests_in_live_fold_and_legacy_checkpoints() {
        use super::super::journal::WorkFold;
        use super::{FoldInputs, Folds};
        use crate::store::{EventRecord, RecordHead};
        let inputs = FoldInputs {
            own: None,
            roots: Vec::new(),
            remote_claude: false,
            requires_steer_read: false,
            sandbox_profile: "p".into(),
            env_policy: "e".into(),
        };
        let mut folds = Folds::new(&inputs);
        let step_rec = |folds: &mut Folds, rec: EventRecord| {
            let head = RecordHead::parsed(&rec);
            folds.step(&head, "inc1", &inputs, super::super::journal::open_work_reads, 0);
        };
        step_rec(
            &mut folds,
            EventRecord {
                seq: 1,
                at: 1,
                dir: "mux".into(),
                kind: "host_started".into(),
                msg: serde_json::json!({"incarnation": "inc1"}),
                host_seq: Some(1),
            },
        );
        let payload = "x".repeat(1024);
        let n = 1_000u64;
        for i in 0..n {
            let id = format!("tg-{i}");
            step_rec(
                &mut folds,
                EventRecord {
                    seq: 2 + i * 2,
                    at: 2 + i * 2,
                    dir: "in".into(),
                    kind: "_acpmux/claude/tool_gate".into(),
                    msg: serde_json::json!({"id": id, "method": "_acpmux/claude/tool_gate", "params": {"toolCall": payload}}),
                    host_seq: Some(2 + i * 2),
                },
            );
            step_rec(
                &mut folds,
                EventRecord {
                    seq: 3 + i * 2,
                    at: 3 + i * 2,
                    dir: "out".into(),
                    kind: "response".into(),
                    msg: serde_json::json!({"id": id, "result": {"decision": "allow"}}),
                    host_seq: Some(3 + i * 2),
                },
            );
        }
        // Leave one open request at the end.
        step_rec(
            &mut folds,
            EventRecord {
                seq: 2 + n * 2,
                at: 2 + n * 2,
                dir: "in".into(),
                kind: "_acpmux/claude/tool_gate".into(),
                msg: serde_json::json!({"id": "open-1", "method": "_acpmux/claude/tool_gate", "params": {"toolCall": payload}}),
                host_seq: Some(2 + n * 2),
            },
        );
        let serialized = serde_json::to_vec(&folds.work).unwrap();
        let raw_json: serde_json::Value = serde_json::from_slice(&serialized).unwrap();
        assert_eq!(raw_json["requests"].as_array().unwrap().len(), 1);
        assert_eq!(raw_json["requests"][0][0], "open-1");
        // Without pruning, 1000 x 1 KB requests would exceed 1 MB; pruned is ~15 KB.
        assert!(
            serialized.len() < 64 * 1024,
            "pruned WorkFold should stay small, got {} bytes",
            serialized.len()
        );
        // Simulate a legacy checkpoint on disk whose `requests` still holds all answered payloads.
        let mut legacy = raw_json.clone();
        let reqs = legacy["requests"].as_array_mut().unwrap();
        for i in 0..n {
            reqs.push(serde_json::json!([format!("tg-{i}"), "_acpmux/claude/tool_gate", {"toolCall": payload}, i]));
        }
        let legacy_bytes = serde_json::to_vec(&legacy).unwrap();
        let mut loaded: WorkFold = serde_json::from_slice(&legacy_bytes).unwrap();
        loaded.prune_answered();
        let after_bytes = serde_json::to_vec(&loaded).unwrap();
        assert!(
            after_bytes.len() * 10 < legacy_bytes.len(),
            "legacy prune should cut >90%: before={} after={}",
            legacy_bytes.len(),
            after_bytes.len()
        );
        eprintln!(
            "BENCH work_fold_checkpoint requests={} legacy_bytes={} pruned_bytes={} reduction_pct={:.1}",
            n,
            legacy_bytes.len(),
            after_bytes.len(),
            (1.0 - after_bytes.len() as f64 / legacy_bytes.len() as f64) * 100.0
        );
    }

    #[tokio::test]
    async fn durable_adoption_checkpoint_survives_reboot_with_zero_rewrites() {
        use super::UNSTARTED;
        use crate::config::{Config, StoreMode};
        use crate::hub::Hub;
        use crate::store::EventRecord;
        use serde_json::{Value, json};
        use std::sync::atomic::Ordering;

        let root =
            std::env::temp_dir().join(format!("acpmux-ckpt-reboot-{}", uuid::Uuid::now_v7()));
        let mut cfg = Config::default();
        cfg.store.mode = StoreMode::Local;
        {
            let store = crate::store::open(&cfg.store, &root).unwrap();
            store
                .save(
                    &serde_json::from_value(json!({
                        "schema": crate::store::META_SCHEMA, "id": "chat0", "name": "chat0",
                        "harness": "claude", "cwd": "/tmp", "status": "idle", "createdAt": 1,
                        "updatedAt": 2, "lastSeq": 2, "eventCount": 2,
                    }))
                    .unwrap(),
                )
                .unwrap();
            for (seq, kind, msg) in [
                (1, "turn_started", json!({"turnId": "t1"})),
                (2, "turn_result", json!({"turnId": "t1", "status": "ok"})),
            ] {
                store
                    .append(
                        "chat0",
                        &EventRecord {
                            seq,
                            at: 100 + seq,
                            dir: "mux".into(),
                            kind: kind.into(),
                            msg,
                            host_seq: None,
                        },
                    )
                    .unwrap();
            }
            store.close_log("chat0");
            store.flush().unwrap();
        }
        let hub = Hub::new(cfg.clone(), crate::store::open(&cfg.store, &root).unwrap());
        let session = hub.resolve("chat0").unwrap();
        session.seq.store(2, Ordering::SeqCst);
        hub.catch_up(&session);
        let settled = hub.settled_seq(&session);
        let point = hub.fold_checkpoint(&session, UNSTARTED, settled).expect("checkpoint");
        hub.save_adoption_checkpoint(&session, point);

        let file = hub.store.session_dir("chat0").unwrap().join("adoption-checkpoint.json");
        let raw = hub.store.adoption_checkpoint("chat0").expect("saved checkpoint");
        let mut doc: Value = serde_json::from_slice(&raw).unwrap();
        assert_eq!(doc["stampDurable"], json!(true));

        // Simulate a reboot: change `boot` while keeping `stampDurable: true`.
        doc["boot"] = json!(doc["boot"].as_u64().unwrap_or(0).wrapping_add(1));
        let rebooted = serde_json::to_vec(&doc).unwrap();
        hub.store.save_adoption_checkpoint("chat0", rebooted.clone()).unwrap();
        let mtime_before = std::fs::metadata(&file).unwrap().modified().unwrap();
        let inputs = hub.fold_inputs(&session);
        assert!(
            hub.adoption_checkpoint(&session, UNSTARTED, &inputs).is_some(),
            "durable checkpoint must remain valid across a simulated reboot"
        );

        // Calling `save_checkpoint_now` on an unchanged session must produce 0 rewrites.
        std::thread::sleep(std::time::Duration::from_millis(20));
        hub.save_checkpoint_now(&session, UNSTARTED);
        let mtime_after = std::fs::metadata(&file).unwrap().modified().unwrap();
        assert_eq!(mtime_before, mtime_after, "unchanged checkpoint must not be rewritten on boot");
        assert_eq!(hub.store.adoption_checkpoint("chat0").unwrap(), rebooted);

        // Legacy checkpoint (without `stampDurable`) still rejects a mismatched `boot`.
        doc.as_object_mut().unwrap().remove("stampDurable");
        hub.store.save_adoption_checkpoint("chat0", serde_json::to_vec(&doc).unwrap()).unwrap();
        assert!(
            hub.adoption_checkpoint(&session, UNSTARTED, &inputs).is_none(),
            "legacy checkpoint without stampDurable must still reject a different boot id"
        );

        hub.shutdown_all().await;
        let _ = std::fs::remove_dir_all(&root);
    }

    #[tokio::test]
    async fn checkpoint_after_load_never_unpacks_cold_or_rewrites_closed_sessions() {
        use super::UNSTARTED;
        use crate::config::{Config, StoreMode};
        use crate::hub::Hub;
        use crate::store::EventRecord;
        use serde_json::json;
        use std::sync::atomic::Ordering;

        let root =
            std::env::temp_dir().join(format!("acpmux-ckpt-cold-closed-{}", uuid::Uuid::now_v7()));
        let mut cfg = Config::default();
        cfg.store.mode = StoreMode::Local;
        {
            let store = crate::store::open(&cfg.store, &root).unwrap();
            for (id, status) in [("cold-idle", "idle"), ("closed-chat", "closed")] {
                store
                    .save(
                        &serde_json::from_value(json!({
                            "schema": crate::store::META_SCHEMA, "id": id, "name": id,
                            "harness": "claude", "cwd": "/tmp", "status": status, "createdAt": 1,
                            "updatedAt": 2, "lastSeq": 1, "eventCount": 1,
                        }))
                        .unwrap(),
                    )
                    .unwrap();
                store
                    .append(
                        id,
                        &EventRecord {
                            seq: 1,
                            at: 100,
                            dir: "mux".into(),
                            kind: "user_message".into(),
                            msg: json!({"text": "hello"}),
                            host_seq: None,
                        },
                    )
                    .unwrap();
                store.close_log(id);
            }
            store.flush().unwrap();
        }
        let hub = Hub::new(cfg.clone(), crate::store::open(&cfg.store, &root).unwrap());
        let cold = hub.resolve("cold-idle").unwrap();
        let closed = hub.resolve("closed-chat").unwrap();
        hub.cold_archive_request(cold.clone(), true).await.unwrap();
        assert!(hub.store.is_cold("cold-idle"));

        cold.seq.store(20_000, Ordering::SeqCst);
        closed.seq.store(20_000, Ordering::SeqCst);

        hub.checkpoint_after_load(&cold);
        hub.checkpoint_after_load(&closed);
        hub.save_checkpoint_now(&cold, UNSTARTED);
        tokio::time::sleep(std::time::Duration::from_millis(50)).await;

        assert!(
            hub.store.is_cold("cold-idle"),
            "checkpointing must never unpack a cold.zst archive"
        );
        assert!(
            hub.store.adoption_checkpoint("cold-idle").is_none(),
            "cold session must not write adoption-checkpoint.json"
        );
        assert!(
            hub.store.adoption_checkpoint("closed-chat").is_none(),
            "closed session must not write adoption-checkpoint.json on load"
        );

        hub.shutdown_all().await;
        let _ = std::fs::remove_dir_all(&root);
    }
    #[test]
    fn saved_bytes_cache_is_lru_bounded_and_keeps_hot_chats() {
        use super::{SAVED_BYTES, note_saved_bytes, write_gap};
        let floor = Duration::from_secs(60);
        let hot = "hot-chat-saved-bytes-test";
        note_saved_bytes(hot, 25_146_959);
        for i in 0..4200 {
            if i % 500 == 0 {
                let _ = write_gap(hot, floor);
            }
            note_saved_bytes(&format!("cold-chat-{i}"), 1_000_000);
        }
        let len = SAVED_BYTES.lock().unwrap_or_else(|e| e.into_inner()).0.len();
        assert!(len <= 4096, "expected SAVED_BYTES <= 4096, got {len}");
        assert_eq!(write_gap(hot, floor), Duration::from_secs(383));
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
    /// Existing records changed under this count.
    stamp: u64,
    boot: u64,
    /// True when written after `log-stamp` became fsynced across reboots (`store/log_bytes.rs`).
    /// Legacy checkpoints without this flag still require `boot` to match the current boot.
    #[serde(default, skip_serializing_if = "std::ops::Not::not")]
    stamp_durable: bool,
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
    /// Older steer records rely on the adapter's acknowledgment policy.
    #[serde(default)]
    pub(super) requires_steer_read: bool,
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
            stamp_durable: true,
            next,
            incarnation: incarnation.to_owned(),
            inputs,
            folds,
            unstarted,
            unstarted_same: false,
            processes: None,
        }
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
            roots: meta.retired_agent_session_ids.iter().cloned().collect(),
            remote_claude: self.remote_claude(session),
            requires_steer_read: super::super::steer_end::steer_wire(meta.agent_info.as_deref())
                == super::super::steer_end::SteerWire::OpenCode,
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
        let bytes = self.store.adoption_checkpoint(&session.id)?;
        let mut point: Checkpoint = serde_json::from_slice(&bytes).ok()?;
        drop(bytes);
        point.folds.work.prune_answered();
        if let Some(unstarted) = point.unstarted.as_mut() {
            unstarted.work.prune_answered();
        }
        let same = point.unstarted_same;
        if same {
            point.unstarted = Some(point.folds.clone());
            point.unstarted_same = false;
        }
        if point.incarnation != incarnation {
            // Another host's: its folds before any start of this one are this one's.
            point.unstarted.as_ref()?;
            if self.started_through(session, incarnation, point.seq) {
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
            || (!point.stamp_durable && point.boot != acpmux_core::boot::system_boot_id())
            || self.store.log_stamp(&session.id).ok() != Some(point.stamp)
            || session.read_meta(|m| m.fork_seq).is_some()
        {
            return None;
        }
        let record = self.record_at(session, point.seq)?;
        let digest = crate::sha256::sha256_hex(&serde_json::to_vec(&record).ok()?);
        (record.at == point.at && record.kind == point.kind && digest == point.digest)
            .then_some(point)
    }

    /// Whether `session`'s log holds a `host_started` of `incarnation` at `through` or before
    /// (from its kind copy); true when that does not read.
    fn started_through(&self, session: &Session, incarnation: &str, through: u64) -> bool {
        if incarnation == UNSTARTED {
            return false;
        }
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
        if session.read_meta(|m| m.fork_seq.is_some() || m.cold.is_some())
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
            crate::qos::background(|| {
                if session.read_meta(|m| m.cold.is_some()) || hub.store.is_cold(&session.id) {
                    return;
                }
                let inputs = hub.fold_inputs(&session);
                if !hub.shutting_down()
                    && hub.adoption_checkpoint(&session, &incarnation, &inputs).is_none()
                {
                    hub.catch_up(&session);
                    let settled = hub.settled_seq(&session);
                    if !hub.shutting_down()
                        && let Some(point) = hub.fold_checkpoint(&session, &incarnation, settled)
                    {
                        let _ = hub.save_adoption_checkpoint(&session, point);
                    }
                }
            });
            PRIMING
                .lock()
                .unwrap_or_else(std::sync::PoisonError::into_inner)
                .retain(|id| *id != session.id);
        });
    }

    /// Saves `point` for `session`'s next adoption. A failed write leaves the last one, which is
    /// still right. Gives back the process table it kept, saved or not, so the caller moves it
    /// on rather than keeping a copy beside it.
    pub(super) fn save_adoption_checkpoint(
        &self,
        session: &Session,
        mut point: Checkpoint,
    ) -> Option<SavedProcesses> {
        if self.shutting_down() {
            return point.processes;
        }
        let save = |point: &mut Checkpoint| {
            if self.shutting_down()
                || session.read_meta(|m| m.fork_seq).is_some()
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
            match self.store.save_adoption_checkpoint(&session.id, bytes) {
                Ok(()) => note_saved_bytes(&session.id, len),
                Err(error) => {
                    tracing::debug!(session = %session.id, "adoption checkpoint not saved: {error:#}");
                }
            }
        };
        save(&mut point);
        point.processes
    }
}
