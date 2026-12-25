//! Deterministic Simulation Testing (DST) & fault-injection chaos suite for `acpmux` storage,
//! crash recovery, takeover handover, cold archiving, segment compaction, and paginated journal
//! replay.
//!
//! Zero external RNG dependencies: uses a self-contained `SplitMix64` PRNG seeded from a fixed
//! corpus or `DST_SEED=<u64>` for exact single-seed replay. Set `DST_HISTORIES=<n>` to sweep more
//! randomized histories locally.

use acpmux::journal_replay::{self, JournalPage, PAGE_SIZE};
use acpmux::store::{
    EventRecord, INDEXED_KINDS, LocalStore, LogFilter, LogMarks, META_SCHEMA, SessionMeta,
    SessionStatus, Store,
};
use serde_json::json;
use std::collections::{BTreeMap, BTreeSet};
use std::fs::OpenOptions;
use std::io::Write;
use std::path::{Path, PathBuf};
use std::sync::Arc;
use std::time::Instant;

/// Zero-dependency deterministic PRNG (`SplitMix64`) for reproducible simulation replay.
#[derive(Clone, Copy, Debug)]
struct SplitMix64 {
    state: u64,
}

impl SplitMix64 {
    fn new(seed: u64) -> Self {
        Self { state: seed }
    }

    fn next_u64(&mut self) -> u64 {
        self.state = self.state.wrapping_add(0x9e37_79b9_7f4a_7c15);
        let mut z = self.state;
        z = (z ^ (z >> 30)).wrapping_mul(0xbf58_476d_1ce4_e5b9);
        z = (z ^ (z >> 27)).wrapping_mul(0x94d0_49bb_1331_11eb);
        z ^ (z >> 31)
    }

    fn usize(&mut self, bound: usize) -> usize {
        if bound <= 1 {
            return 0;
        }
        (self.next_u64() as usize) % bound
    }

    fn bool(&mut self, num: u64, den: u64) -> bool {
        (self.next_u64() % den) < num
    }

    fn choose<'a, T>(&mut self, slice: &'a [T]) -> &'a T {
        &slice[self.usize(slice.len())]
    }
}

const ALL_STATUSES: &[SessionStatus] = &[
    SessionStatus::Idle,
    SessionStatus::Ready,
    SessionStatus::Running,
    SessionStatus::Waiting,
    SessionStatus::Disconnected,
    SessionStatus::Closed,
];

const MIXED_KINDS: &[&str] = &[
    "user_message",
    "turn_started",
    "queued",
    "dequeued",
    "git",
    "agent_message_chunk",
    "turn_result",
    "status",
    "tool_call",
];

const HELD_SLOTS: &[&str] = &["00aa", "01bb", "02cc", "03dd"];

fn parse_env_u64(key: &str) -> Option<u64> {
    std::env::var(key).ok().and_then(|v| v.trim().parse::<u64>().ok())
}

fn make_meta(id: &str, name: &str, status: SessionStatus, at: u64, last_seq: u64) -> SessionMeta {
    serde_json::from_value(json!({
        "schema": META_SCHEMA,
        "id": id,
        "name": name,
        "harness": "stand-in",
        "cwd": "/tmp",
        "status": status.as_str(),
        "createdAt": at,
        "updatedAt": at,
        "lastSeq": last_seq,
        "eventCount": last_seq
    }))
    .expect("valid SessionMeta fixture")
}

fn make_record(
    seq: u64,
    at: u64,
    kind: &str,
    payload_len: usize,
    rng: &mut SplitMix64,
) -> EventRecord {
    let dir = match kind {
        "user_message" | "queued" => "out",
        "turn_started" | "dequeued" | "turn_result" | "status" | "git" => "mux",
        _ => "in",
    };
    let tag = rng.next_u64() & 0xffff;
    let body = "x".repeat(payload_len);
    EventRecord {
        seq,
        at,
        dir: dir.into(),
        kind: kind.into(),
        msg: json!({ "seq": seq, "tag": tag, "body": body }),
        host_seq: if rng.bool(1, 2) { Some(seq) } else { None },
    }
}

#[derive(Clone, Debug)]
struct ShadowSession {
    meta: SessionMeta,
    events: Vec<EventRecord>,
    next_seq: u64,
    clock_ms: u64,
    corrupted: bool,
    injected_seq_anomaly: bool,
    restore_point: Option<Vec<u8>>,
    parked: Option<Vec<u8>>,
    held: BTreeMap<String, Vec<u8>>,
    cold: bool,
    log_stamp: u64,
}

impl ShadowSession {
    fn new(id: &str, idx: usize, rng: &mut SplitMix64) -> Self {
        let clock_ms = 1_700_000_000_000 + (rng.next_u64() % 100_000);
        let status = *rng.choose(&ALL_STATUSES[..ALL_STATUSES.len() - 1]);
        let meta = make_meta(id, &format!("chat-{idx}"), status, clock_ms, 0);
        Self {
            meta,
            events: Vec::new(),
            next_seq: 1,
            clock_ms,
            corrupted: false,
            injected_seq_anomaly: false,
            restore_point: None,
            parked: None,
            held: BTreeMap::new(),
            cold: false,
            log_stamp: 0,
        }
    }

    fn next_clock(&mut self, rng: &mut SplitMix64) -> u64 {
        // Inject clock jumps (backward to 0/1/skew, forward near u64::MAX, or normal ticks).
        match rng.usize(16) {
            0 => {
                self.clock_ms = 0;
            }
            1 => {
                self.clock_ms = self.clock_ms.saturating_sub(10_000_000);
            }
            2 => {
                self.clock_ms = u64::MAX - (rng.next_u64() % 64);
            }
            3 => {
                self.clock_ms = 1;
            }
            _ => {
                self.clock_ms = self.clock_ms.saturating_add(1 + (rng.next_u64() % 500));
            }
        }
        self.clock_ms
    }
}

fn newest_ndjson_segment(sessions_root: &Path, id: &str) -> Option<PathBuf> {
    let dir = sessions_root.join(id).join("events");
    let entries = std::fs::read_dir(&dir).ok()?;
    let mut segs: Vec<PathBuf> = entries
        .flatten()
        .map(|e| e.path())
        .filter(|p| p.extension().and_then(|e| e.to_str()) == Some("ndjson"))
        .collect();
    segs.sort();
    segs.pop()
}

fn dir_size_bytes(path: &Path) -> u64 {
    if !path.exists() {
        return 0;
    }
    let mut total = 0u64;
    let mut stack = vec![path.to_path_buf()];
    while let Some(cur) = stack.pop() {
        let Ok(rd) = std::fs::read_dir(&cur) else {
            continue;
        };
        for entry in rd.flatten() {
            let p = entry.path();
            if let Ok(md) = std::fs::symlink_metadata(&p) {
                if md.is_dir() {
                    stack.push(p);
                } else {
                    total = total.saturating_add(md.len());
                }
            }
        }
    }
    total
}

fn verify_store_parity(
    seed: u64,
    step: usize,
    store: &LocalStore,
    oracle: &BTreeMap<String, ShadowSession>,
    rng: &mut SplitMix64,
) {
    let listed = store
        .list()
        .unwrap_or_else(|e| panic!("DST seed={seed} step={step}: list() failed: {e:#}"));
    let listed_ids: BTreeSet<String> = listed.iter().map(|m| m.id.clone()).collect();
    let expected_ids: BTreeSet<String> = oracle.keys().cloned().collect();
    assert_eq!(
        listed_ids, expected_ids,
        "DST seed={seed} step={step}: listed session ids diverged from oracle"
    );
    assert_eq!(
        listed.len(),
        listed_ids.len(),
        "DST seed={seed} step={step}: duplicate session in list()"
    );

    for (id, shadow) in oracle {
        let loaded = store
            .load(id)
            .unwrap_or_else(|e| panic!("DST seed={seed} step={step}: load({id}) failed: {e:#}"))
            .unwrap_or_else(|| panic!("DST seed={seed} step={step}: missing session {id}"));
        assert_eq!(
            loaded.id, shadow.meta.id,
            "DST seed={seed} step={step}: meta id mismatch for {id}"
        );
        assert_eq!(
            loaded.name, shadow.meta.name,
            "DST seed={seed} step={step}: meta name mismatch for {id}"
        );
        assert_eq!(
            loaded.status, shadow.meta.status,
            "DST seed={seed} step={step}: meta status mismatch for {id}"
        );
        assert_eq!(
            loaded.updated_at, shadow.meta.updated_at,
            "DST seed={seed} step={step}: meta updated_at mismatch for {id}"
        );

        assert_eq!(
            store.is_cold(id),
            shadow.cold,
            "DST seed={seed} step={step}: is_cold({id}) mismatch"
        );
        if shadow.cold {
            continue;
        }

        assert_eq!(
            store.restore_point(id),
            shadow.restore_point,
            "DST seed={seed} step={step}: restore_point({id}) mismatch"
        );
        assert_eq!(
            store.kept_parked(id).unwrap_or_else(|e| {
                panic!("DST seed={seed} step={step}: kept_parked({id}) failed: {e:#}")
            }),
            shadow.parked,
            "DST seed={seed} step={step}: kept_parked({id}) mismatch"
        );
        let actual_held: BTreeMap<String, Vec<u8>> = store
            .kept_held(id)
            .unwrap_or_else(|e| {
                panic!("DST seed={seed} step={step}: kept_held({id}) failed: {e:#}")
            })
            .into_iter()
            .collect();
        assert_eq!(
            actual_held, shadow.held,
            "DST seed={seed} step={step}: kept_held({id}) mismatch"
        );
        let actual_stamp = store.log_stamp(id).unwrap_or_else(|e| {
            panic!("DST seed={seed} step={step}: log_stamp({id}) failed: {e:#}")
        });
        assert_eq!(
            actual_stamp, shadow.log_stamp,
            "DST seed={seed} step={step}: log_stamp({id}) mismatch"
        );

        // Exercise all read APIs for panic-freedom even under duplicate/out-of-order seq anomalies.
        let got_events = store
            .events(id, 0, usize::MAX)
            .unwrap_or_else(|e| panic!("DST seed={seed} step={step}: events({id}) failed: {e:#}"));
        let mut scanned = Vec::new();
        store
            .scan(id, 0, &mut |rec| {
                scanned.push(rec);
                true
            })
            .unwrap_or_else(|e| panic!("DST seed={seed} step={step}: scan({id}) failed: {e:#}"));
        assert_eq!(
            got_events, scanned,
            "DST seed={seed} step={step}: events() vs scan() diverged for {id}"
        );

        let mut rev_scanned = Vec::new();
        store
            .scan_back(id, 0, u64::MAX, &|_, _| false, &mut |rec| {
                rev_scanned.push(rec);
                true
            })
            .unwrap_or_else(|e| {
                panic!("DST seed={seed} step={step}: scan_back({id}) failed: {e:#}")
            });
        let mut rev_expected = got_events.clone();
        rev_expected.reverse();
        assert_eq!(
            rev_scanned, rev_expected,
            "DST seed={seed} step={step}: scan_back() reverse parity failed for {id}"
        );

        if !shadow.injected_seq_anomaly {
            assert_eq!(
                got_events, shadow.events,
                "DST seed={seed} step={step}: events({id}) diverged from shadow oracle"
            );

            // Strict scan requires `events/` to exist (non-empty log); it must succeed when clean
            // and reject newline-terminated corrupt frames.
            if !shadow.events.is_empty() {
                let mut strict_count = 0usize;
                let strict_res = store.scan_strict(id, 0, &mut |_| {
                    strict_count += 1;
                    true
                });
                if shadow.corrupted {
                    assert!(
                        strict_res.is_err(),
                        "DST seed={seed} step={step}: scan_strict({id}) silently ignored corruption"
                    );
                } else {
                    strict_res.unwrap_or_else(|e| {
                        panic!(
                            "DST seed={seed} step={step}: scan_strict({id}) failed on clean log: {e:#}"
                        )
                    });
                    assert_eq!(strict_count, shadow.events.len());
                }
            }

            // Tail catch-up parity at a randomized `after` boundary.
            let after = if shadow.events.is_empty() {
                0
            } else {
                let idx = rng.usize(shadow.events.len() + 1);
                if idx == 0 { 0 } else { shadow.events[idx - 1].seq }
            };
            let (tail_count, tail_last) = store.tail_after(id, after).unwrap_or_else(|e| {
                panic!("DST seed={seed} step={step}: tail_after({id}, {after}) failed: {e:#}")
            });
            let expected_tail: Vec<&EventRecord> =
                shadow.events.iter().filter(|r| r.seq > after).collect();
            let expected_last = expected_tail.last().map_or(after, |r| r.seq);
            assert_eq!(
                (tail_count, tail_last),
                (expected_tail.len() as u64, expected_last),
                "DST seed={seed} step={step}: tail_after({id}, {after}) mismatch"
            );

            // Newest window parity.
            let win_n = 1 + (rng.next_u64() % 6);
            let win = store.newest_window(id, u64::MAX, win_n).unwrap_or_else(|e| {
                panic!("DST seed={seed} step={step}: newest_window({id}, {win_n}) failed: {e:#}")
            });
            let expected_newest = shadow.events.last().map_or(0, |r| r.seq);
            let expected_after = if (shadow.events.len() as u64) <= win_n {
                0
            } else {
                shadow.events[shadow.events.len() - (win_n as usize) - 1].seq
            };
            assert_eq!(
                (win.after, win.newest),
                (expected_after, expected_newest),
                "DST seed={seed} step={step}: newest_window({id}, n={win_n}) mismatch"
            );

            // Indexed kind scans (`scan_kinds` + `scan_back_indexed`) parity.
            let chosen_kinds: &[&str] = &["user_message", "turn_started", "queued"];
            let mut got_kinds = Vec::new();
            store
                .scan_kinds(id, chosen_kinds, &mut |rec| {
                    got_kinds.push(rec);
                    true
                })
                .unwrap_or_else(|e| {
                    panic!("DST seed={seed} step={step}: scan_kinds({id}) failed: {e:#}")
                });
            let expected_kinds: Vec<EventRecord> = shadow
                .events
                .iter()
                .filter(|r| chosen_kinds.contains(&r.kind.as_str()))
                .cloned()
                .collect();
            assert_eq!(
                got_kinds, expected_kinds,
                "DST seed={seed} step={step}: scan_kinds({id}) mismatch"
            );

            let mut got_back_idx = Vec::new();
            store
                .scan_back_indexed(
                    id,
                    0,
                    u64::MAX,
                    &|_, kind| !INDEXED_KINDS.iter().any(|k| k.as_bytes() == kind),
                    &mut |rec| {
                        got_back_idx.push(rec);
                        true
                    },
                )
                .unwrap_or_else(|e| {
                    panic!("DST seed={seed} step={step}: scan_back_indexed({id}) failed: {e:#}")
                });
            let mut expected_back_idx: Vec<EventRecord> = shadow
                .events
                .iter()
                .filter(|r| INDEXED_KINDS.contains(&r.kind.as_str()))
                .cloned()
                .collect();
            expected_back_idx.reverse();
            assert_eq!(
                got_back_idx, expected_back_idx,
                "DST seed={seed} step={step}: scan_back_indexed({id}) mismatch"
            );

            // Raw chunked `read_log` & `read_log_part` parity on clean logs.
            if !shadow.corrupted && !shadow.events.is_empty() {
                let mut marks = LogMarks::default();
                let mut out = Vec::new();
                let mut from = 1u64;
                let mut read_seqs = Vec::new();
                loop {
                    let chunk = store
                        .read_log(id, from, LogFilter::ALL, actual_stamp, &mut marks, &mut out)
                        .unwrap_or_else(|e| {
                            panic!("DST seed={seed} step={step}: read_log({id}) failed: {e:#}")
                        });
                    for line in out.split(|b| *b == b'\n').filter(|l| !l.is_empty()) {
                        let rec: EventRecord = serde_json::from_slice(line).unwrap_or_else(|e| {
                            panic!(
                                "DST seed={seed} step={step}: read_log emitted invalid JSON: {e}"
                            )
                        });
                        read_seqs.push(rec.seq);
                    }
                    if chunk.at_end || chunk.next <= from {
                        break;
                    }
                    from = chunk.next;
                }
                let expected_seqs: Vec<u64> = shadow.events.iter().map(|r| r.seq).collect();
                assert_eq!(
                    read_seqs, expected_seqs,
                    "DST seed={seed} step={step}: read_log({id}) seq stream mismatch"
                );

                // Exercise `read_log_part` slice reassembly on a random event.
                let pick = rng.choose(&shadow.events);
                let mut full_line = Vec::new();
                let mut offset = 0u64;
                let mut part_marks = LogMarks::default();
                let mut part_buf = Vec::new();
                loop {
                    let part = store
                        .read_log_part(
                            id,
                            pick.seq,
                            offset,
                            37,
                            actual_stamp,
                            &mut part_marks,
                            &mut part_buf,
                        )
                        .unwrap_or_else(|e| {
                            panic!(
                                "DST seed={seed} step={step}: read_log_part({id}, seq={}) failed: {e:#}",
                                pick.seq
                            )
                        });
                    full_line.extend_from_slice(&part_buf);
                    offset = offset.saturating_add(part_buf.len() as u64);
                    if part.ends {
                        break;
                    }
                }
                let reassembled: EventRecord =
                    serde_json::from_slice(&full_line).unwrap_or_else(|e| {
                        panic!("DST seed={seed} step={step}: read_log_part invalid JSON: {e}")
                    });
                assert_eq!(
                    &reassembled, pick,
                    "DST seed={seed} step={step}: read_log_part record mismatch"
                );
            }
        }
    }
}

#[derive(Default, Debug, PartialEq, Eq)]
struct HistoryDigest {
    ops: usize,
    restarts: usize,
    takeovers: usize,
    torn_injections: usize,
    corrupt_injections: usize,
    seq_anomalies: usize,
    cold_archives: usize,
    cold_segments: usize,
    truncations: usize,
    deletes: usize,
    final_events: usize,
}

fn run_single_store_history(seed: u64, steps: usize) -> HistoryDigest {
    let mut rng = SplitMix64::new(seed);
    let tmp = tempfile::tempdir().expect("tempdir");
    let sessions_root = tmp.path().join("sessions");
    let segment_bytes = 320 + (rng.next_u64() % 640);
    let mut store = LocalStore::new(sessions_root.clone(), segment_bytes).expect("open LocalStore");
    let mut oracle: BTreeMap<String, ShadowSession> = BTreeMap::new();
    let mut next_session_num = 0usize;
    let mut digest = HistoryDigest::default();

    // Seed 2 initial sessions so the very first steps exercise active multi-session traffic.
    for _ in 0..2 {
        let id = format!("sess-{next_session_num}");
        let shadow = ShadowSession::new(&id, next_session_num, &mut rng);
        store.save(&shadow.meta).expect("initial save");
        oracle.insert(id, shadow);
        next_session_num += 1;
    }

    for step in 0..steps {
        digest.ops += 1;
        let ids: Vec<String> = oracle.keys().cloned().collect();
        let action = if ids.is_empty() { 0 } else { rng.usize(100) };

        match action {
            // Create a new session (up to 4 active).
            0..=5 if ids.len() < 4 => {
                let id = format!("sess-{next_session_num}");
                let shadow = ShadowSession::new(&id, next_session_num, &mut rng);
                store.save(&shadow.meta).expect("save new session");
                oracle.insert(id, shadow);
                next_session_num += 1;
            }
            // Append 1..=3 records (forces multi-segment rollovers + clock jumps).
            6..=42 => {
                let id = rng.choose(&ids).clone();
                let shadow = oracle.get_mut(&id).unwrap();
                let burst = 1 + rng.usize(3);
                for _ in 0..burst {
                    let seq = shadow.next_seq;
                    let at = shadow.next_clock(&mut rng);
                    let kind = *rng.choose(MIXED_KINDS);
                    let payload_len = 24 + rng.usize(120);
                    let rec = make_record(seq, at, kind, payload_len, &mut rng);
                    store.append(&id, &rec).unwrap_or_else(|e| {
                        panic!("DST seed={seed} step={step}: append({id}, seq={seq}) failed: {e:#}")
                    });
                    // Appending to a cold-archived session transparently rehydrates it.
                    shadow.cold = false;
                    shadow.events.push(rec);
                    shadow.next_seq += 1;
                }
            }
            // Save updated SessionMeta (status transition + rename + clock jump).
            43..=52 => {
                let id = rng.choose(&ids).clone();
                let shadow = oracle.get_mut(&id).unwrap();
                shadow.meta.status = if shadow.events.is_empty() {
                    *rng.choose(&ALL_STATUSES[..ALL_STATUSES.len() - 1])
                } else {
                    *rng.choose(ALL_STATUSES)
                };
                shadow.meta.updated_at = shadow.next_clock(&mut rng);
                shadow.meta.name = format!("chat-{id}-s{step}");
                shadow.meta.last_seq = shadow.events.last().map_or(0, |r| r.seq);
                shadow.meta.event_count = shadow.events.len() as u64;
                store.save(&shadow.meta).unwrap_or_else(|e| {
                    panic!("DST seed={seed} step={step}: save({id}) failed: {e:#}")
                });
            }
            // Abrupt crash-restart mid-turn (drop without flush, reopen, verify full parity).
            53..=62 => {
                drop(store);
                store = LocalStore::new(sessions_root.clone(), segment_bytes).unwrap_or_else(|e| {
                    panic!("DST seed={seed} step={step}: reopen failed: {e:#}")
                });
                digest.restarts += 1;
                verify_store_parity(seed, step, &store, &oracle, &mut rng);
            }
            // Daemon `--take-over` / shutdown seal: verify post-seal writes are rejected.
            63..=67 => {
                let id = rng.choose(&ids).clone();
                store.seal();
                let probe_rec = make_record(999_999, 1, "status", 4, &mut rng);
                assert!(
                    store.append(&id, &probe_rec).is_err(),
                    "DST seed={seed} step={step}: sealed store accepted append"
                );
                assert!(
                    store.save(&oracle[&id].meta).is_err(),
                    "DST seed={seed} step={step}: sealed store accepted save"
                );
                assert!(
                    store.delete(&id).is_err(),
                    "DST seed={seed} step={step}: sealed store accepted delete"
                );
                drop(store);
                store = LocalStore::new(sessions_root.clone(), segment_bytes).unwrap_or_else(|e| {
                    panic!("DST seed={seed} step={step}: takeover reopen failed: {e:#}")
                });
                digest.takeovers += 1;
                verify_store_parity(seed, step, &store, &oracle, &mut rng);
            }
            // Inject torn JSONL line (partial bytes without newline) -> crash-restart -> append!
            68..=74 => {
                let id = rng.choose(&ids).clone();
                let shadow = oracle.get_mut(&id).unwrap();
                if !shadow.cold && !shadow.events.is_empty() {
                    store.flush_session(&id).expect("flush before torn injection");
                    drop(store);
                    if let Some(seg) = newest_ndjson_segment(&sessions_root, &id) {
                        let mut f = OpenOptions::new().append(true).open(&seg).expect("open seg");
                        let torn_bytes: &[u8] = match rng.usize(3) {
                            0 => br#"{"seq":99999,"at":1000,"dir":"in","kind":"agent"#,
                            1 => b"{\"seq\":88888,\"at\":10",
                            _ => &[b'{', b'"', b's', 0xff, 0xfe],
                        };
                        f.write_all(torn_bytes).expect("write torn tail");
                        digest.torn_injections += 1;
                    }
                    store = LocalStore::new(sessions_root.clone(), segment_bytes)
                        .expect("reopen after torn tail");
                    // Before the next append heals the torn tail, scan_strict MUST detect it.
                    assert!(
                        store.scan_strict(&id, 0, &mut |_| true).is_err(),
                        "DST seed={seed} step={step}: scan_strict missed unhealed torn tail"
                    );
                    // Immediately append a new valid record: LocalStore self-heals the torn tail
                    // by cutting back to the last newline, so the new record survives intact!
                    let seq = shadow.next_seq;
                    let at = shadow.next_clock(&mut rng);
                    let rec = make_record(seq, at, "user_message", 32, &mut rng);
                    store.append(&id, &rec).unwrap_or_else(|e| {
                        panic!("DST seed={seed} step={step}: append after torn tail failed: {e:#}")
                    });
                    shadow.events.push(rec);
                    shadow.next_seq += 1;
                    verify_store_parity(seed, step, &store, &oracle, &mut rng);
                }
            }
            // Inject blank lines / corrupt frames into active segment + reopen.
            75..=79 => {
                let id = rng.choose(&ids).clone();
                let shadow = oracle.get_mut(&id).unwrap();
                if !shadow.cold && !shadow.events.is_empty() {
                    store.flush_session(&id).expect("flush before corrupt frame");
                    drop(store);
                    if let Some(seg) = newest_ndjson_segment(&sessions_root, &id) {
                        let mut f = OpenOptions::new().append(true).open(&seg).expect("open seg");
                        f.write_all(b"\n   \n{not-valid-json}\n").expect("write corrupt frame");
                        shadow.corrupted = true;
                        digest.corrupt_injections += 1;
                    }
                    store = LocalStore::new(sessions_root.clone(), segment_bytes)
                        .expect("reopen after corrupt frame");
                    verify_store_parity(seed, step, &store, &oracle, &mut rng);
                }
            }
            // Inject duplicate / out-of-order seq line directly into segment -> verify panic-free.
            80..=82 => {
                let id = rng.choose(&ids).clone();
                let shadow = oracle.get_mut(&id).unwrap();
                if !shadow.cold && shadow.events.len() >= 2 {
                    store.flush_session(&id).expect("flush before seq anomaly");
                    drop(store);
                    if let Some(seg) = newest_ndjson_segment(&sessions_root, &id) {
                        let dup = shadow.events[0].clone();
                        let line = serde_json::to_string(&dup).expect("serialize dup");
                        let mut f = OpenOptions::new().append(true).open(&seg).expect("open seg");
                        writeln!(f, "{line}").expect("write duplicate/out-of-order seq");
                        shadow.injected_seq_anomaly = true;
                        digest.seq_anomalies += 1;
                    }
                    store = LocalStore::new(sessions_root.clone(), segment_bytes)
                        .expect("reopen after seq anomaly");
                    verify_store_parity(seed, step, &store, &oracle, &mut rng);
                }
            }
            // Cold archive (`stage_cold` + `commit_cold`) & rehydrate (plus stale-stage test!).
            83..=87 => {
                let id = rng.choose(&ids).clone();
                let shadow = oracle.get_mut(&id).unwrap();
                if shadow.cold {
                    let did = store.rehydrate(&id).unwrap_or_else(|e| {
                        panic!("DST seed={seed} step={step}: rehydrate({id}) failed: {e:#}")
                    });
                    assert!(did, "DST seed={seed} step={step}: expected rehydrate({id}) == true");
                    shadow.cold = false;
                    verify_store_parity(seed, step, &store, &oracle, &mut rng);
                } else if !shadow.events.is_empty()
                    && !shadow.corrupted
                    && !shadow.injected_seq_anomaly
                    && let Some(staged) = store.stage_cold(&id).unwrap_or_else(|e| {
                        panic!("DST seed={seed} step={step}: stage_cold({id}) failed: {e:#}")
                    })
                {
                    // One-third of the time, race an append before commit_cold to verify stale rejection!
                    if rng.bool(1, 3) {
                        let seq = shadow.next_seq;
                        let at = shadow.next_clock(&mut rng);
                        let rec = make_record(seq, at, "status", 16, &mut rng);
                        store.append(&id, &rec).expect("interleaved append");
                        shadow.events.push(rec);
                        shadow.next_seq += 1;
                        let committed = store.commit_cold(&id, staged).expect("stale commit_cold");
                        assert!(
                            !committed,
                            "DST seed={seed} step={step}: stale cold archive overwrote newer append!"
                        );
                    } else {
                        let committed = store.commit_cold(&id, staged).expect("commit_cold");
                        assert!(
                            committed,
                            "DST seed={seed} step={step}: commit_cold failed unexpectedly"
                        );
                        shadow.cold = true;
                        digest.cold_archives += 1;
                    }
                }
            }
            // Cold segments lifecycle (`stage_cold_segments` -> `commit_cold_segments` -> `warm_cold_segments`).
            88..=90 => {
                let id = rng.choose(&ids).clone();
                let shadow = oracle.get_mut(&id).unwrap();
                if !shadow.cold
                    && !shadow.corrupted
                    && !shadow.injected_seq_anomaly
                    && let Some(staged) = store.stage_cold_segments(&id, 4, 1).unwrap_or_else(|e| {
                        panic!("DST seed={seed} step={step}: stage_cold_segments failed: {e:#}")
                    })
                {
                    let moved = store.commit_cold_segments(&id, staged).unwrap_or_else(|e| {
                        panic!("DST seed={seed} step={step}: commit_cold_segments failed: {e:#}")
                    });
                    if moved.segments > 0 {
                        digest.cold_segments += moved.segments as usize;
                    }
                    store.settle_cold_segments(&id).expect("settle_cold_segments");
                    if rng.bool(1, 2) {
                        store.warm_cold_segments(&id).expect("warm_cold_segments");
                    }
                }
            }
            // Compaction truncation (`truncate_after`).
            91..=93 => {
                let id = rng.choose(&ids).clone();
                let shadow = oracle.get_mut(&id).unwrap();
                if !shadow.cold
                    && !shadow.corrupted
                    && !shadow.injected_seq_anomaly
                    && shadow.events.len() >= 2
                {
                    let keep_len = 1 + rng.usize(shadow.events.len() - 1);
                    let cut_seq = shadow.events[keep_len - 1].seq;
                    let truncated = store.truncate_after(&id, cut_seq).unwrap_or_else(|e| {
                        panic!(
                            "DST seed={seed} step={step}: truncate_after({id}, {cut_seq}) failed: {e:#}"
                        )
                    });
                    if truncated {
                        shadow.events.truncate(keep_len);
                        shadow.log_stamp = store.log_stamp(&id).expect("log_stamp after truncate");
                        digest.truncations += 1;
                    }
                }
            }
            // Sidecars: restore_point, keep_parked, keep_held, bump_log_stamp, close_log.
            94..=96 => {
                let id = rng.choose(&ids).clone();
                let shadow = oracle.get_mut(&id).unwrap();
                match rng.usize(5) {
                    0 => {
                        let bytes = format!("rp-{seed}-{step}").into_bytes();
                        store.save_restore_point(&id, &bytes).expect("save_restore_point");
                        shadow.restore_point = Some(bytes);
                    }
                    1 => {
                        let val = if rng.bool(2, 3) {
                            Some(format!("parked-{seed}-{step}").into_bytes())
                        } else {
                            None
                        };
                        store.keep_parked(&id, val.as_deref()).expect("keep_parked");
                        shadow.parked = val;
                    }
                    2 => {
                        let slot = *rng.choose(HELD_SLOTS);
                        if rng.bool(2, 3) {
                            let bytes = format!("held-{seed}-{step}").into_bytes();
                            store.keep_held(&id, slot, Some(&bytes)).expect("keep_held set");
                            shadow.held.insert(slot.to_string(), bytes);
                        } else {
                            store.keep_held(&id, slot, None).expect("keep_held clear");
                            shadow.held.remove(slot);
                        }
                    }
                    3 => {
                        let by = 1 + (rng.next_u64() % 3);
                        store.bump_log_stamp(&id, by).expect("bump_log_stamp");
                        shadow.log_stamp += by;
                    }
                    _ => {
                        store.close_log(&id);
                    }
                }
            }
            // Delete session -> assert 0 leaked bytes on disk and immediate removal from list/load.
            _ => {
                if ids.len() > 1 {
                    let id = rng.choose(&ids).clone();
                    store.delete(&id).unwrap_or_else(|e| {
                        panic!("DST seed={seed} step={step}: delete({id}) failed: {e:#}")
                    });
                    oracle.remove(&id);
                    assert!(
                        store.load(&id).expect("load after delete").is_none(),
                        "DST seed={seed} step={step}: deleted session {id} still loadable"
                    );
                    let leaked = dir_size_bytes(&sessions_root.join(&id));
                    assert_eq!(
                        leaked, 0,
                        "DST seed={seed} step={step}: delete({id}) leaked {leaked} bytes on disk"
                    );
                    digest.deletes += 1;
                }
            }
        }
    }

    // Final crash-restart + rehydrate any cold sessions + exhaustive parity verification.
    drop(store);
    let reopened = LocalStore::new(sessions_root, segment_bytes).expect("final reopen");
    for (id, shadow) in &mut oracle {
        if shadow.cold {
            assert!(reopened.rehydrate(id).expect("final rehydrate"));
            shadow.cold = false;
        }
    }
    verify_store_parity(seed, steps, &reopened, &oracle, &mut rng);
    digest.final_events = oracle.values().map(|s| s.events.len()).sum();
    digest
}

#[test]
fn dst_local_store_crash_corruption_and_lifecycle_chaos() {
    let started = Instant::now();
    if let Some(seed) = parse_env_u64("DST_SEED") {
        let digest = run_single_store_history(seed, 48);
        eprintln!(
            "dst-store-chaos replay seed={seed} elapsed_ms={} {digest:?}",
            started.elapsed().as_millis()
        );
        return;
    }

    let histories = parse_env_u64("DST_HISTORIES").unwrap_or(60) as usize;
    let mut totals = HistoryDigest::default();
    for i in 0..histories {
        let seed = 0x51a7_c0de_0000_0000u64.wrapping_add(i as u64);
        let d = run_single_store_history(seed, 32);
        totals.ops += d.ops;
        totals.restarts += d.restarts;
        totals.takeovers += d.takeovers;
        totals.torn_injections += d.torn_injections;
        totals.corrupt_injections += d.corrupt_injections;
        totals.seq_anomalies += d.seq_anomalies;
        totals.cold_archives += d.cold_archives;
        totals.cold_segments += d.cold_segments;
        totals.truncations += d.truncations;
        totals.deletes += d.deletes;
        totals.final_events += d.final_events;
    }
    let elapsed = started.elapsed();
    let rate = histories as f64 / elapsed.as_secs_f64().max(1e-6);
    assert!(totals.restarts > 0 && totals.torn_injections > 0 && totals.takeovers > 0);
    eprintln!(
        "dst-store-chaos: histories={histories} ops={} restarts={} takeovers={} torn={} corrupt={} \
         seq_anomalies={} cold_archives={} cold_segments={} truncations={} deletes={} \
         elapsed_ms={} rate={rate:.1}/s",
        totals.ops,
        totals.restarts,
        totals.takeovers,
        totals.torn_injections,
        totals.corrupt_injections,
        totals.seq_anomalies,
        totals.cold_archives,
        totals.cold_segments,
        totals.truncations,
        totals.deletes,
        elapsed.as_millis()
    );
}

#[test]
fn dst_journal_replay_paginated_chaos() {
    let started = Instant::now();
    let seeds: Vec<u64> = match parse_env_u64("DST_SEED") {
        Some(seed) => vec![seed],
        None => {
            let n = parse_env_u64("DST_HISTORIES").unwrap_or(1_000);
            (0..n).map(|i| 0x7e57_beef_0000_0000u64.wrapping_add(i)).collect()
        }
    };

    let mut total_events = 0usize;
    let mut total_dups = 0usize;
    let mut fault_rejects = 0usize;

    for &seed in &seeds {
        let mut rng = SplitMix64::new(seed);
        let n_unique = 1 + rng.usize(40);
        let mut ground_truth: BTreeMap<u64, EventRecord> = BTreeMap::new();
        let mut seq = 1u64;
        for _ in 0..n_unique {
            // Random sparse gaps simulate filtered-out records.
            seq += rng.next_u64() % 4;
            let kind = *rng.choose(MIXED_KINDS);
            let rec = make_record(seq, 1_000 + seq, kind, 12, &mut rng);
            ground_truth.insert(seq, rec);
            seq += 1;
        }
        let all_seqs: Vec<u64> = ground_truth.keys().copied().collect();

        // Partition into randomized pages with overlapping duplicates, intra-page shuffling,
        // empty intermediate pages, and forward `page_through` jumps.
        let mut pages: Vec<JournalPage> = Vec::new();
        let mut pos = 0usize;
        let mut sim_cursor = 0u64;
        let mut prev_emitted: Vec<EventRecord> = Vec::new();
        while pos < all_seqs.len() {
            let can_emit_empty_gap = all_seqs[pos] > sim_cursor + 1;
            let take = if can_emit_empty_gap && rng.bool(1, 4) {
                0
            } else {
                (1 + rng.usize(8)).min(all_seqs.len() - pos)
            };
            let mut batch: Vec<EventRecord> =
                all_seqs[pos..pos + take].iter().map(|s| ground_truth[s].clone()).collect();
            let max_new = batch.last().map_or(sim_cursor, |r| r.seq);
            // Inject duplicates from earlier pages AND duplicates within the same page.
            if !prev_emitted.is_empty() && rng.bool(2, 3) {
                let dup_count = 1 + rng.usize(3);
                for _ in 0..dup_count {
                    batch.push(rng.choose(&prev_emitted).clone());
                }
            }
            if !batch.is_empty() && rng.bool(1, 2) {
                let d = rng.choose(&batch).clone();
                batch.push(d);
            }
            // Shuffle intra-page order (Fisher-Yates).
            for i in (1..batch.len()).rev() {
                let j = rng.usize(i + 1);
                batch.swap(i, j);
            }
            for s in &all_seqs[pos..pos + take] {
                prev_emitted.push(ground_truth[s].clone());
            }
            pos += take;
            let page_through = if take == 0 { all_seqs[pos] - 1 } else { max_new };
            sim_cursor = sim_cursor.max(page_through);
            pages.push(JournalPage { events: batch, has_more: pos < all_seqs.len(), page_through });
        }

        let mut page_idx = 0usize;
        let mut visited: Vec<EventRecord> = Vec::new();
        let work = journal_replay::read(
            |_cursor, limit| {
                assert_eq!(limit, PAGE_SIZE);
                let p = pages[page_idx].clone();
                page_idx += 1;
                Ok(p)
            },
            |ev| visited.push(ev),
        )
        .unwrap_or_else(|e| panic!("DST journal_replay seed={seed} failed: {e:#}"));

        // Invariant: visited is strictly increasing by seq and equals ground_truth exactly.
        let expected: Vec<EventRecord> = ground_truth.values().cloned().collect();
        assert_eq!(
            visited, expected,
            "DST journal_replay seed={seed}: visited events diverged from ground truth"
        );
        assert_eq!(work.reduced, expected.len());
        assert_eq!(work.first_seq, all_seqs.first().copied());
        assert_eq!(work.last_seq, all_seqs.last().copied());
        total_events += work.reduced;
        total_dups += work.duplicates;

        // Adversarial negative-fault injection on every 10th seed:
        // zero seq, unseen record behind cursor, or oversize page MUST return Err, never panic.
        if seed % 10 == 0 {
            let fault_kind = (seed / 10) % 3;
            let bad_res = match fault_kind {
                0 => {
                    let bad = make_record(0, 100, "status", 4, &mut rng);
                    journal_replay::read(
                        |_, _| {
                            Ok(JournalPage {
                                events: vec![bad.clone()],
                                has_more: false,
                                page_through: 1,
                            })
                        },
                        |_| {},
                    )
                }
                1 => {
                    let mut step = 0usize;
                    let r1 = make_record(10, 100, "status", 4, &mut rng);
                    let r2 = make_record(5, 101, "status", 4, &mut rng);
                    journal_replay::read(
                        |_, _| {
                            step += 1;
                            if step == 1 {
                                Ok(JournalPage {
                                    events: vec![r1.clone()],
                                    has_more: true,
                                    page_through: 10,
                                })
                            } else {
                                Ok(JournalPage {
                                    events: vec![r2.clone()],
                                    has_more: false,
                                    page_through: 10,
                                })
                            }
                        },
                        |_| {},
                    )
                }
                _ => {
                    let big: Vec<EventRecord> = (1..=(PAGE_SIZE as u64 + 1))
                        .map(|s| make_record(s, s, "status", 1, &mut rng))
                        .collect();
                    journal_replay::read(
                        |_, _| {
                            Ok(JournalPage {
                                events: big.clone(),
                                has_more: false,
                                page_through: PAGE_SIZE as u64 + 1,
                            })
                        },
                        |_| {},
                    )
                }
            };
            assert!(
                bad_res.is_err(),
                "DST journal_replay seed={seed} fault_kind={fault_kind}: expected Err"
            );
            fault_rejects += 1;
        }
    }

    let elapsed = started.elapsed();
    let rate = seeds.len() as f64 / elapsed.as_secs_f64().max(1e-6);
    eprintln!(
        "dst-journal-replay: histories={} reduced_events={} deduped={} fault_rejects={} \
         elapsed_ms={} rate={rate:.1}/s",
        seeds.len(),
        total_events,
        total_dups,
        fault_rejects,
        elapsed.as_millis()
    );
}

#[test]
fn dst_multi_thread_concurrent_sessions_chaos() {
    let started = Instant::now();
    let rounds = if parse_env_u64("DST_SEED").is_some() { 1 } else { 12 };
    let base_seed = parse_env_u64("DST_SEED").unwrap_or(0xdead_c0de_0000_0000);

    for round in 0..rounds {
        let seed = base_seed.wrapping_add(round as u64);
        let tmp = tempfile::tempdir().expect("tempdir");
        let sessions_root = tmp.path().join("sessions");
        let store = Arc::new(LocalStore::new(sessions_root.clone(), 512).expect("open LocalStore"));

        let n_threads = 4usize;
        let expected_per_session: Arc<std::sync::Mutex<BTreeMap<String, Vec<EventRecord>>>> =
            Arc::new(std::sync::Mutex::new(BTreeMap::new()));

        let mut handles = Vec::new();
        for tid in 0..n_threads {
            let store = Arc::clone(&store);
            let expected = Arc::clone(&expected_per_session);
            let id = format!("mt-sess-{tid}");
            handles.push(std::thread::spawn(move || {
                let mut rng = SplitMix64::new(seed ^ ((tid as u64 + 1).wrapping_mul(0x9e37_79b9)));
                let meta =
                    make_meta(&id, &format!("worker-{tid}"), SessionStatus::Running, 1000, 0);
                store.save(&meta).expect("thread save");
                let mut local_events = Vec::new();
                for seq in 1..=25u64 {
                    let kind = *rng.choose(MIXED_KINDS);
                    let rec = make_record(seq, 1_000 + seq * 10, kind, 40, &mut rng);
                    store.append(&id, &rec).expect("thread append");
                    local_events.push(rec);

                    match rng.usize(6) {
                        0 => {
                            let _ = store.events(&id, seq.saturating_sub(5), 10).expect("events");
                        }
                        1 => {
                            let _ = store.tail_after(&id, seq / 2).expect("tail_after");
                        }
                        2 => {
                            let _ = store.newest_window(&id, u64::MAX, 4).expect("newest_window");
                        }
                        3 => {
                            store.close_log(&id);
                        }
                        4 => {
                            let b = format!("rp-{tid}-{seq}").into_bytes();
                            store.save_restore_point(&id, &b).expect("save_restore_point");
                        }
                        _ => {
                            let _ = store.flush_session(&id);
                        }
                    }
                }
                expected.lock().unwrap().insert(id, local_events);
            }));
        }

        for h in handles {
            h.join().expect("worker thread panicked");
        }
        drop(store);

        // Reopen after concurrent burst without explicit global flush and verify exact parity.
        let reopened = LocalStore::new(sessions_root, 512).expect("reopen after concurrent burst");
        let expected = expected_per_session.lock().unwrap();
        for (id, want) in expected.iter() {
            let got = reopened.events(id, 0, usize::MAX).expect("reopened events");
            assert_eq!(
                &got, want,
                "DST concurrent seed={seed} session={id}: event log diverged after crash-restart"
            );
            let mut strict_n = 0usize;
            reopened
                .scan_strict(id, 0, &mut |_| {
                    strict_n += 1;
                    true
                })
                .expect("scan_strict after concurrent burst");
            assert_eq!(strict_n, want.len());
        }
    }
    eprintln!("dst-mt-concurrent: rounds={rounds} elapsed_ms={}", started.elapsed().as_millis());
}

#[test]
fn dst_open_logs_and_space_growth_invariants() {
    let mut rng = SplitMix64::new(0x0000_face_b00c_1234);
    let tmp = tempfile::tempdir().expect("tempdir");
    let sessions_root = tmp.path().join("sessions");
    let store = LocalStore::new(sessions_root.clone(), 512).expect("open LocalStore");

    // 48 concurrent sessions exceed typical open-log cache sizes; verify zero FD errors and
    // bounded sidecar overwrite footprint.
    let n_sessions = 48usize;
    for i in 0..n_sessions {
        let id = format!("churn-{i:02}");
        let meta = make_meta(&id, &id, SessionStatus::Idle, 100 + i as u64, 0);
        store.save(&meta).expect("save");
        for seq in 1..=6u64 {
            let kind = *rng.choose(MIXED_KINDS);
            let rec = make_record(seq, 200 + seq, kind, 32, &mut rng);
            store.append(&id, &rec).expect("append");
        }
    }

    // Overwrite sidecars repeatedly on session 0: disk usage must stay bounded (in-place replace).
    let target = "churn-00";
    for iter in 0..50u64 {
        let payload = vec![b'a'; 128];
        store.save_restore_point(target, &payload).expect("overwrite restore_point");
        store.keep_parked(target, Some(&payload)).expect("overwrite parked");
        store.keep_held(target, "00aa", Some(&payload)).expect("overwrite held");
        if iter % 5 == 0 {
            store.keep_held(target, "00aa", None).expect("clear held");
        }
    }
    let bytes_after_overwrites = dir_size_bytes(&sessions_root.join(target));
    assert!(
        bytes_after_overwrites < 16 * 1024,
        "sidecar overwrites grew session dir unexpectedly: {bytes_after_overwrites} bytes"
    );

    // Delete all 48 sessions -> total on-disk bytes under sessions_root must return to 0.
    for i in 0..n_sessions {
        let id = format!("churn-{i:02}");
        store.delete(&id).expect("delete");
    }
    assert!(store.list().expect("list after full delete").is_empty());
    let residual = dir_size_bytes(&sessions_root);
    assert_eq!(residual, 0, "deleted sessions leaked {residual} residual bytes");
}

#[test]
fn dst_seed_replay_determinism() {
    let seed = 0x1234_5678_9abc_def0;
    let first = run_single_store_history(seed, 40);
    let second = run_single_store_history(seed, 40);
    assert_eq!(first, second, "SplitMix64 DST replay must be 100% deterministic");
}
