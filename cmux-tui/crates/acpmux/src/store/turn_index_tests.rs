//! Tests for the per-segment turn-to-byte-offset index (`store/turn_index.rs`).

use super::*;
use serde_json::json;
use std::sync::atomic::Ordering;

struct Home(PathBuf);

impl Home {
    fn new() -> Self {
        Self(std::env::temp_dir().join(format!("acpmux-turn-index-{}", uuid::Uuid::now_v7())))
    }

    fn sessions(&self) -> PathBuf {
        self.0.join("sessions")
    }
}

impl Drop for Home {
    fn drop(&mut self) {
        let _ = std::fs::remove_dir_all(&self.0);
    }
}

fn meta(id: &str) -> SessionMeta {
    serde_json::from_value(json!({
        "schema": META_SCHEMA, "id": id, "name": "turn-index test", "harness": "claude",
        "cwd": "/tmp", "status": "idle", "createdAt": 1, "updatedAt": 2,
    }))
    .unwrap()
}

fn rec(seq: u64, dir: &str, kind: &str, msg: Value) -> EventRecord {
    EventRecord { seq, at: seq, dir: dir.into(), kind: kind.into(), msg, ..Default::default() }
}

fn fill_chat(
    store: &LocalStore,
    id: &str,
    turns: u64,
    per_turn: u64,
    steer_every: u64,
    pad: usize,
) {
    store.save(&meta(id)).unwrap();
    let filler = "x".repeat(pad);
    for t in 0..turns {
        let first = t * per_turn + 1;
        store
            .append(
                id,
                &rec(
                    first,
                    "mux",
                    "user_message",
                    json!({"text": format!("prompt {t}"), "promptId": format!("p{t}")}),
                ),
            )
            .unwrap();
        for i in 1..per_turn - 1 {
            let seq = first + i;
            if steer_every > 0 && t % steer_every == 0 && i == per_turn / 2 {
                store
                    .append(
                        id,
                        &rec(seq, "mux", "user_message", json!({"text": "steer", "steer": true})),
                    )
                    .unwrap();
            } else {
                store
                    .append(
                        id,
                        &rec(
                            seq,
                            "in",
                            "agent_message_chunk",
                            json!({"text": format!("chunk {t}.{i} {filler}")}),
                        ),
                    )
                    .unwrap();
            }
        }
        store
            .append(
                id,
                &rec(first + per_turn - 1, "mux", "turn_result", json!({"stopReason": "end_turn"})),
            )
            .unwrap();
    }
}

#[test]
fn turn_offsets_match_exact_byte_positions_and_skip_steers() {
    let home = Home::new();
    let store = LocalStore::new(home.sessions(), 64 << 10).unwrap();
    fill_chat(&store, "c", 30, 10, 3, 600);
    // Reopen fresh store so segments are indexed from disk.
    drop(store);
    let store = LocalStore::new(home.sessions(), 64 << 10).unwrap();

    let all = store.turn_offsets_before("c", u64::MAX, 100).unwrap();
    assert_eq!(all.len(), 30);
    for (t, entry) in all.iter().enumerate() {
        let expected_seq = (t as u64) * 10 + 1;
        assert_eq!(entry.seq, expected_seq);
        // Verify exact byte offset points directly to that prompt's line.
        let mut records = Vec::new();
        store
            .scan_from_offset(
                "c",
                entry.segment,
                entry.offset,
                expected_seq - 1,
                expected_seq + 10,
                None,
                &mut |r| {
                    records.push(r.seq);
                    true
                },
            )
            .unwrap();
        assert_eq!(records, (expected_seq..expected_seq + 10).collect::<Vec<_>>());
    }

    // Windowed tail read returns only the newest N turns, oldest first.
    let tail = store.turn_offsets_before("c", u64::MAX, 5).unwrap();
    let tail_seqs: Vec<u64> = tail.iter().map(|t| t.seq).collect();
    assert_eq!(tail_seqs, vec![251, 261, 271, 281, 291]);

    // Paging backwards from the oldest seq of the previous window walks every turn once.
    let older = store.turn_offsets_before("c", tail[0].seq, 5).unwrap();
    let older_seqs: Vec<u64> = older.iter().map(|t| t.seq).collect();
    assert_eq!(older_seqs, vec![201, 211, 221, 231, 241]);

    // turn_offset_at_or_before finds the opening turn for any mid-turn seq.
    let mid = store.turn_offset_at_or_before("c", 147).unwrap().unwrap();
    assert_eq!(mid.seq, 141);
    let exact = store.turn_offset_at_or_before("c", 141).unwrap().unwrap();
    assert_eq!(exact, mid);
}

#[test]
fn persisted_tidx_avoids_rescanning_segments_across_restarts() {
    let home = Home::new();
    let sessions = home.sessions();
    let store = LocalStore::new(sessions.clone(), 64 << 10).unwrap();
    fill_chat(&store, "c", 25, 10, 0, 800);
    // Warm / persist all segments' turn indexes.
    let first = store.turn_offsets_before("c", u64::MAX, 25).unwrap();
    assert_eq!(first.len(), 25);
    drop(store);

    // Fresh store (simulating daemon restart): reads `.tidx` files without scanning NDJSON.
    let reopened = LocalStore::new(sessions, 64 << 10).unwrap();
    let before_scans = reopened.turn_index.segment_scans.load(Ordering::Relaxed);
    let second = reopened.turn_offsets_before("c", u64::MAX, 25).unwrap();
    let after_scans = reopened.turn_index.segment_scans.load(Ordering::Relaxed);
    let disk_hits = reopened.turn_index.disk_hits.load(Ordering::Relaxed);
    assert_eq!(second, first);
    if disk_hits > 0 {
        assert_eq!(
            after_scans - before_scans,
            0,
            "persisted .tidx should serve reopened store with 0 segment scans"
        );
    }

    // Second query in same store hits in-memory cache (0 disk reads, 0 scans).
    let before_mem = reopened.turn_index.mem_hits.load(Ordering::Relaxed);
    let third = reopened.turn_offsets_before("c", u64::MAX, 5).unwrap();
    assert_eq!(third, first[20..]);
    assert!(reopened.turn_index.mem_hits.load(Ordering::Relaxed) > before_mem);
}

#[test]
fn corrupt_or_truncated_tidx_falls_back_and_rebuilds_cleanly() {
    let home = Home::new();
    let sessions = home.sessions();
    let store = LocalStore::new(sessions.clone(), 64 << 10).unwrap();
    fill_chat(&store, "c", 12, 8, 0, 600);
    let expected = store.turn_offsets_before("c", u64::MAX, 12).unwrap();
    drop(store);

    // Corrupt every `.tidx` file on disk (flip a byte in the entry table / header).
    let tidx_dir = sessions.join("c").join(DIR);
    if tidx_dir.exists() {
        for entry in std::fs::read_dir(&tidx_dir).unwrap() {
            let path = entry.unwrap().path();
            let mut bytes = std::fs::read(&path).unwrap();
            if let Some(last) = bytes.last_mut() {
                *last ^= 0xff;
            }
            std::fs::write(&path, bytes).unwrap();
        }
    }

    let reopened = LocalStore::new(sessions, 64 << 10).unwrap();
    let rebuilt = reopened.turn_offsets_before("c", u64::MAX, 12).unwrap();
    assert_eq!(rebuilt, expected);
}

#[test]
fn incremental_append_updates_open_segment_without_full_rescan() {
    let home = Home::new();
    let store = LocalStore::new(home.sessions(), 1 << 20).unwrap();
    fill_chat(&store, "c", 5, 6, 0, 200);
    let before = store.turn_offsets_before("c", u64::MAX, 10).unwrap();
    assert_eq!(before.len(), 5);

    // Append 3 more turns to the same open segment.
    for t in 5..8u64 {
        let first = t * 6 + 1;
        store
            .append("c", &rec(first, "mux", "user_message", json!({"text": format!("p {t}")})))
            .unwrap();
        for i in 1..6u64 {
            store
                .append("c", &rec(first + i, "in", "agent_message_chunk", json!({"text": "ok"})))
                .unwrap();
        }
    }

    let after = store.turn_offsets_before("c", u64::MAX, 10).unwrap();
    assert_eq!(after.len(), 8);
    assert_eq!(&after[..5], &before[..]);
    assert_eq!(after[7].seq, 7 * 6 + 1);
}

#[test]
fn scan_from_offset_falls_back_safely_on_stale_offset() {
    let home = Home::new();
    let store = LocalStore::new(home.sessions(), 64 << 10).unwrap();
    fill_chat(&store, "c", 6, 8, 0, 200);
    let turns = store.turn_offsets_before("c", u64::MAX, 6).unwrap();
    let target = turns[3];

    // Passing a bogus offset (mid-line or past EOF) falls back cleanly to exact results.
    for bogus_offset in [target.offset + 5, 99_999_999] {
        let mut seqs = Vec::new();
        store
            .scan_from_offset(
                "c",
                target.segment,
                bogus_offset,
                target.seq - 1,
                target.seq + 8,
                None,
                &mut |r| {
                    seqs.push(r.seq);
                    true
                },
            )
            .unwrap();
        assert_eq!(seqs, (target.seq..target.seq + 8).collect::<Vec<_>>());
    }
}

#[test]
fn turn_index_cuts_forward_seek_bytes_and_lines_on_long_chat() {
    let home = Home::new();
    let sessions = home.sessions();
    let store = LocalStore::new(sessions.clone(), 512 << 10).unwrap();
    // 120 turns × 20 records × ~500 B ≈ 1.4 MiB across multiple segments.
    fill_chat(&store, "c", 120, 20, 0, 500);
    let target_turn_seq = 95 * 20 + 1;

    // Baseline: raw forward scan from seq 0 to reach target turn.
    FORWARD_READ_BYTES.with(|c| c.set(0));
    let t0 = std::time::Instant::now();
    let mut baseline_seqs = Vec::new();
    store
        .scan("c", 0, &mut |r| {
            if r.seq >= target_turn_seq + 20 {
                return false;
            }
            if r.seq >= target_turn_seq {
                baseline_seqs.push(r.seq);
            }
            true
        })
        .unwrap();
    let baseline_us = t0.elapsed().as_micros();
    let baseline_bytes = FORWARD_READ_BYTES.with(|c| c.get());
    assert_eq!(baseline_seqs, (target_turn_seq..target_turn_seq + 20).collect::<Vec<_>>());

    // Warm the turn index (as rotation / prior reads do).
    let turn = store.turn_offset_at_or_before("c", target_turn_seq).unwrap().unwrap();
    assert_eq!(turn.seq, target_turn_seq);

    // After: direct seek via turn-to-byte-offset index.
    FORWARD_READ_BYTES.with(|c| c.set(0));
    let t1 = std::time::Instant::now();
    let mut direct_seqs = Vec::new();
    store
        .scan_from_offset(
            "c",
            turn.segment,
            turn.offset,
            target_turn_seq - 1,
            target_turn_seq + 20,
            None,
            &mut |r| {
                direct_seqs.push(r.seq);
                true
            },
        )
        .unwrap();
    let direct_us = t1.elapsed().as_micros();
    let direct_bytes = FORWARD_READ_BYTES.with(|c| c.get());
    assert_eq!(direct_seqs, baseline_seqs);

    eprintln!(
        "TURN_INDEX_BENCH baseline_bytes={baseline_bytes} direct_bytes={direct_bytes} baseline_us={baseline_us} direct_us={direct_us}"
    );
    // Direct seek reads only that single turn (~12 KiB) vs ~1.1 MiB full scan.
    assert!(
        direct_bytes < 32 * 1024 && direct_bytes * 20 < baseline_bytes,
        "direct turn seek read {direct_bytes} bytes vs baseline {baseline_bytes} bytes"
    );
}

#[test]
fn scan_from_offset_validates_zero_offset_in_non_first_segment() {
    let home = Home::new();
    let store = LocalStore::new(home.sessions(), 64 * 1024).unwrap();
    fill_chat(&store, "c", 20, 12, 0, 512);
    let segments = store.segments("c").unwrap();
    assert!(segments.len() >= 2, "expected multi-segment log, got {}", segments.len());
    let (seg1_index, _) = segments[1];
    let mut seqs = Vec::new();
    // Stale hint: byte 0 of segment 1 when `after` lies in segment 0. Without `pos > 0`
    // validation, `scan_from_offset` would skip segment 0's records after `after`.
    store
        .scan_from_offset("c", seg1_index, 0, 2, 15, None, &mut |r| {
            seqs.push(r.seq);
            true
        })
        .unwrap();
    assert_eq!(seqs, (3..15).collect::<Vec<_>>());
}
