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

/// A segment that fills while a chat streams takes its turn index from its own appends, not from
/// a second read of the segment just written: that read cost each live delta of the 256 MB god
/// chat (`stress/god_chat.rs`) 617 bytes read where the small chat read 0.
#[test]
fn a_filled_segment_is_indexed_without_reading_it_again() {
    let home = Home::new();
    let store = LocalStore::new(home.sessions(), 64 << 10).unwrap();
    fill_chat(&store, "c", 30, 10, 3, 600);
    assert!(store.dir("c").join("events").join("000002.ndjson").exists(), "no segment filled");
    assert_eq!(
        store.turn_index.segment_scans.load(Ordering::Relaxed),
        0,
        "a rotation read back the segment it had just written"
    );
    drop(store);

    // The filled segments' indexes were written: a fresh store finds every turn, scanning at
    // most the open segment.
    let store = LocalStore::new(home.sessions(), 64 << 10).unwrap();
    let all = store.turn_offsets_before("c", u64::MAX, 100).unwrap();
    let seqs: Vec<u64> = all.iter().map(|t| t.seq).collect();
    assert_eq!(seqs, (0..30).map(|t| t * 10 + 1).collect::<Vec<_>>());
    assert!(store.turn_index.segment_scans.load(Ordering::Relaxed) <= 1);
    for entry in &all {
        let mut first = None;
        store
            .scan_from_offset(
                "c",
                entry.segment,
                entry.offset,
                entry.seq - 1,
                entry.seq + 1,
                None,
                &mut |r| {
                    first.get_or_insert(r.seq);
                    false
                },
            )
            .unwrap();
        assert_eq!(first, Some(entry.seq), "turn {} points at the wrong line", entry.seq);
    }
}

/// A daemon restarted mid-segment opens that segment part-written and goes on appending: when it
/// fills, its index is not built by reading it whole. That read was the 8 MiB inside the 256 MB
/// god chat's stream (`stress/god_chat.rs`: 617 bytes read per delta, 151 before indexes).
#[test]
fn a_segment_filled_after_a_restart_is_not_read_again() {
    let home = Home::new();
    let store = LocalStore::new(home.sessions(), 64 << 10).unwrap();
    fill_chat(&store, "c", 3, 10, 0, 600);
    drop(store);

    let store = LocalStore::new(home.sessions(), 64 << 10).unwrap();
    let events = store.dir("c").join("events");
    store.append("c", &rec(31, "mux", "user_message", json!({"text": "prompt 3"}))).unwrap();
    let filler = "x".repeat(600);
    let mut seq = 32;
    while !events.join("000003.ndjson").exists() {
        let chunk = json!({"text": format!("chunk {seq} {filler}")});
        store.append("c", &rec(seq, "in", "agent_message_chunk", chunk)).unwrap();
        seq += 1;
    }
    assert_eq!(
        store.turn_index.segment_scans.load(Ordering::Relaxed),
        0,
        "a segment opened part-written was read back when it filled"
    );
    drop(store);

    // Every turn is still found, from its own line.
    let store = LocalStore::new(home.sessions(), 64 << 10).unwrap();
    let all = store.turn_offsets_before("c", u64::MAX, 100).unwrap();
    assert_eq!(all.iter().map(|t| t.seq).collect::<Vec<_>>(), vec![1, 11, 21, 31]);
    for entry in &all {
        let mut first = None;
        let visit = &mut |r: EventRecord| {
            first.get_or_insert(r.seq);
            false
        };
        let (segment, offset, seq) = (entry.segment, entry.offset, entry.seq);
        store.scan_from_offset("c", segment, offset, seq - 1, seq + 1, None, visit).unwrap();
        assert_eq!(first, Some(entry.seq), "turn {} points at the wrong line", entry.seq);
    }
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

#[test]
fn decode_index_rejects_zero_birth_time_and_trailing_bytes() {
    let valid_stamp = Stamp { id: (1, 2, 3), len: 1024 };
    let entries = vec![TurnEntry { seq: 1, offset: 0 }];
    let mut encoded = encode_index(&valid_stamp, 512, &entries);
    assert!(decode_index(&encoded, &valid_stamp).is_some());

    // Trailing garbage past `HEADER_LEN + count * ENTRY_LEN` must be rejected.
    encoded.push(0);
    assert!(decode_index(&encoded, &valid_stamp).is_none());

    // Zero birth time (`born_ns == 0`) must never be trusted on decode.
    let zero_birth = Stamp { id: (1, 2, 0), len: 1024 };
    let encoded_zero = encode_index(&zero_birth, 512, &entries);
    assert!(decode_index(&encoded_zero, &zero_birth).is_none());
}

#[test]
fn torn_trailing_line_is_rescanned_and_force_persist_writes_tidx() {
    let home = Home::new();
    let store = LocalStore::new(home.sessions(), 8 << 20).unwrap();
    fill_chat(&store, "c", 2, 2, 0, 16);
    let (seg, seg_path) = store.segments("c").unwrap()[0].clone();

    // Append a torn trailing user_message without a terminating newline.
    let torn = r#"{"seq":10,"at":10,"dir":"mux","kind":"user_message","msg":{"text":"torn"}}"#;
    {
        let mut f = std::fs::OpenOptions::new().append(true).open(&seg_path).unwrap();
        std::io::Write::write_all(&mut f, torn.as_bytes()).unwrap();
    }
    let before_finish = store.turn_offsets_before("c", u64::MAX, 10).unwrap();
    assert!(before_finish.iter().all(|t| t.seq != 10), "torn line must not be indexed yet");

    // Finish the torn line with `\n`: because cached `stamp.len == covered`, the next read must
    // rescan the completed line rather than falsely hitting on the pre-torn file length.
    {
        let mut f = std::fs::OpenOptions::new().append(true).open(&seg_path).unwrap();
        std::io::Write::write_all(&mut f, b"\n").unwrap();
    }
    let after_finish = store.turn_offsets_before("c", u64::MAX, 10).unwrap();
    assert!(after_finish.iter().any(|t| t.seq == 10), "completed torn line must be indexed");

    // Small append (< PERSIST_AFTER) followed by a non-persisting read caches the new turn in
    // memory without rewriting `.tidx`; a subsequent `force_persist` (`index_filled_segment_turns`)
    // must NOT be bypassed by that cache hit and must persist the new turn to `.tidx`.
    let tidx = store.turn_index_path("c", seg);
    let stamp = Stamp::of_segment(&super::cold_segments::open_segment(&seg_path).unwrap()).unwrap();
    if stamp.id.2 != 0 {
        store.index_filled_segment_turns("c", seg);
        store
            .append("c", &rec(11, "mux", "user_message", json!({"text": "small append"})))
            .unwrap();
        let mem = store.segment_turn_entries("c", seg, &seg_path, false).unwrap();
        assert!(mem.iter().any(|t| t.seq == 11));
        store.index_filled_segment_turns("c", seg);
        let new_stamp =
            Stamp::of_segment(&super::cold_segments::open_segment(&seg_path).unwrap()).unwrap();
        let (_, disk_entries) =
            store.read_turn_index_disk("c", seg, &new_stamp).expect(".tidx persisted on force");
        assert!(
            disk_entries.iter().any(|t| t.seq == 11),
            "force_persist must flush newly appended turns to .tidx even after a cached read"
        );
        assert!(tidx.exists());
    }
}

#[test]
fn scan_from_offset_falls_back_on_mid_line_offset() {
    let home = Home::new();
    let store = LocalStore::new(home.sessions(), 8 << 20).unwrap();
    fill_chat(&store, "c", 5, 4, 0, 32);
    let (seg, _) = store.segments("c").unwrap()[0].clone();
    let mut seqs = Vec::new();
    // Offset 5 lands inside line 1 (preceded by a non-newline byte): must fall back to scan_lines.
    store
        .scan_from_offset("c", seg, 5, 2, 12, None, &mut |r| {
            seqs.push(r.seq);
            true
        })
        .unwrap();
    assert_eq!(seqs, (3..12).collect::<Vec<_>>());
}

#[test]
fn decode_index_survives_shifted_st_dev_across_reboot() {
    let entries = vec![TurnEntry { seq: 1, offset: 0 }, TurnEntry { seq: 5, offset: 256 }];
    let before = Stamp { id: (16_777_230, 42_001, 1_793_665_237_000_000_001), len: 512 };
    let after = Stamp { id: (16_777_232, 42_001, 1_793_665_237_000_000_001), len: 512 };
    let wrong_ino = Stamp { id: (16_777_232, 42_002, 1_793_665_237_000_000_001), len: 512 };
    let wrong_birth = Stamp { id: (16_777_232, 42_001, 1_793_665_237_000_000_002), len: 512 };
    let cold = Stamp { id: (u64::MAX, 42_001, 1_793_665_237_000_000_001), len: 512 };

    let encoded = encode_index(&before, 512, &entries);
    let (covered, decoded) =
        decode_index(&encoded, &after).expect("shifted st_dev must decode existing turn index");
    assert_eq!(covered, 512);
    assert_eq!(decoded, entries);
    assert!(decode_index(&encoded, &wrong_ino).is_none());
    assert!(decode_index(&encoded, &wrong_birth).is_none());
    assert!(decode_index(&encoded, &cold).is_none());
}

#[test]
fn turn_opener_seq_does_not_treat_array_msg_as_steer() {
    let line = br#"{"seq":9,"at":1,"dir":"mux","kind":"user_message","msg":[true]}
"#;
    assert_eq!(turn_opener_seq(line), Some(9));
}
