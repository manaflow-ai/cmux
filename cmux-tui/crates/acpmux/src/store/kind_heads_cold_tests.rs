//! Cold-segment regression tests for `store/kind_heads.rs`:
//! - `keyed_segment` opens cold `.zst` segments via `cold_segments::open_segment` +
//!   `Stamp::of_segment`, matching their `COLD_DEV` copies and caching `SegmentHeads`.
//! - `read_picked` reads both `Place::Copy` (including `SCHEMA_ZST` compressed copies) and
//!   `Place::Segment` (cold `.zst` and stale hot `.ndjson` paths after a concurrent cold move).

use super::*;

const SEGMENT: u64 = 64 * 1024;
const ID: &str = "c";

struct SettledReset;

impl Drop for SettledReset {
    fn drop(&mut self) {
        SETTLED_FOR.with(|s| s.set(None));
    }
}

fn keyed_record(seq: u64) -> EventRecord {
    let pad = "x".repeat((seq as usize * 37) % 900);
    if seq % 20 == 5 {
        EventRecord {
            seq,
            at: seq,
            dir: "in".into(),
            kind: "user_message".into(),
            msg: serde_json::json!({
                "promptId": format!("p-{seq}"),
                "text": format!("prompt {seq} {pad}"),
            }),
            host_seq: None,
        }
    } else {
        EventRecord {
            seq,
            at: seq,
            dir: "in".into(),
            kind: "agent_message_chunk".into(),
            msg: serde_json::json!({"text": format!("{seq} {pad}")}),
            host_seq: None,
        }
    }
}

fn chat_with_keyed_prompts(total: u64) -> (tempfile::TempDir, LocalStore) {
    let home = tempfile::tempdir().unwrap();
    let sessions = home.path().join("sessions");
    let store = LocalStore::new(sessions, SEGMENT).unwrap();
    for seq in 1..=total {
        store.append(ID, &keyed_record(seq)).unwrap();
    }
    store.close_log(ID);
    (home, store)
}

fn move_all(store: &LocalStore) -> u64 {
    let mut moved = 0;
    while let Some(staged) = store.stage_cold_segments(ID, 2, cold_segments::DEFAULT_LEVEL).unwrap()
    {
        let done = store.commit_cold_segments(ID, staged).unwrap();
        assert!(done.segments > 0, "a staged segment did not move");
        moved += done.segments;
    }
    moved
}

fn scan_prompt_keyed(store: &LocalStore, prompt_id: &str) -> Vec<EventRecord> {
    let mut out = Vec::new();
    store
        .scan_kinds_keyed_in(
            ID,
            &["user_message"],
            &mut |head| head.unread || head.prompt_id == Some(prompt_id),
            &mut |rec| {
                out.push(rec);
                true
            },
        )
        .unwrap();
    out
}

/// `scan_kinds_keyed` must match cold segments' `Stamp::cold` copies, read kept `Place::Copy`
/// records from `SCHEMA_ZST` compressed copies without decoding the cold `.zst` segment, and
/// retain cached `SegmentHeads` so subsequent scans hit `SEALED_HITS`.
#[test]
fn scan_kinds_keyed_uses_cold_segment_copy_and_caches_heads() {
    let _reset = SettledReset;
    let (_home, store) = chat_with_keyed_prompts(1200);

    // Populate plain kind copies before moving sealed segments cold so `carry_copy_cold` carries
    // them into compressed `SCHEMA_ZST` copies stamped with `COLD_DEV`.
    let mut all_prompts = Vec::new();
    store
        .scan_kinds(ID, &["user_message"], &mut |rec| {
            all_prompts.push(rec);
            true
        })
        .unwrap();
    assert!(all_prompts.len() >= 10, "expected keyed user_message records");

    let moved = move_all(&store);
    assert!(moved >= 3, "expected >= 3 sealed segments moved cold, got {moved}");

    // Ensure the first segment is cold.
    let (_first_idx, first_seg_path) =
        store.segments(ID).unwrap().into_iter().next().expect("first segment present");
    assert!(cold_segments::is_cold(&first_seg_path), "first segment must be cold");

    let first_prompt = all_prompts[0].clone();
    let second_prompt = all_prompts[1].clone();
    let first_id = first_prompt.msg["promptId"].as_str().unwrap().to_owned();
    let second_id = second_prompt.msg["promptId"].as_str().unwrap().to_owned();

    SETTLED_FOR.with(|s| s.set(Some(std::time::Duration::ZERO)));
    cold_segments::DECODED.with(|n| n.set(0));
    COPY_READS.with(|n| n.set(0));
    SEALED_HITS.with(|n| n.set(0));

    let got_first = scan_prompt_keyed(&store, &first_id);
    assert_eq!(got_first, vec![first_prompt]);
    assert_eq!(
        cold_segments::DECODED.with(std::cell::Cell::get),
        0,
        "keyed scan decoded cold segment bytes instead of using its compressed kind copy"
    );
    assert!(
        COPY_READS.with(std::cell::Cell::get) >= moved,
        "keyed_segment did not match cold segments' copies (COPY_READS={})",
        COPY_READS.with(std::cell::Cell::get)
    );
    assert!(
        store.kind_heads.held_bytes() > 0,
        "read_picked failed on SCHEMA_ZST copy and dropped cached kind_heads"
    );

    // Second keyed scan should hit `SEALED_HITS` on every cold sealed segment with zero copy reads
    // and zero cold segment chunk decodes.
    cold_segments::DECODED.with(|n| n.set(0));
    COPY_READS.with(|n| n.set(0));
    SEALED_HITS.with(|n| n.set(0));

    let got_second = scan_prompt_keyed(&store, &second_id);
    assert_eq!(got_second, vec![second_prompt]);
    assert_eq!(cold_segments::DECODED.with(std::cell::Cell::get), 0);
    assert_eq!(COPY_READS.with(std::cell::Cell::get), 0);
    assert!(
        SEALED_HITS.with(std::cell::Cell::get) >= moved,
        "expected >= {moved} SEALED_HITS on cold segments, got {}",
        SEALED_HITS.with(std::cell::Cell::get)
    );
}

/// If a hot `.ndjson` segment listed by `self.segments(id)` moves cold before `keyed_segment`
/// opens it, `keyed_segment` must fall back to the cold `.zst` archive via `open_segment` instead
/// of failing with `NotFound`.
#[test]
fn keyed_segment_recovers_when_hot_segment_moves_cold_concurrently() {
    let (_home, store) = chat_with_keyed_prompts(800);
    let (seg_idx, stale_hot_path) =
        store.segments(ID).unwrap().into_iter().next().expect("first segment present");
    assert!(!cold_segments::is_cold(&stale_hot_path), "first segment must start hot");

    let want = keyed_record(5);
    assert!(move_all(&store) >= 2, "expected sealed segments moved cold");
    assert!(!stale_hot_path.exists(), "hot segment must be removed after cold commit");

    let mut got = Vec::new();
    let keep_going = store
        .keyed_segment(
            ID,
            seg_idx,
            &stale_hot_path,
            &["user_message"],
            &mut |head| head.unread || head.prompt_id == Some("p-5"),
            &mut |rec| {
                got.push(rec);
                true
            },
            None,
        )
        .expect("keyed_segment must recover from concurrent hot->cold move");
    assert!(keep_going);
    assert_eq!(got, vec![want]);
}

/// `read_picked` with `file = None` (the `SEALED_HITS` path) must read `Place::Segment` lines
/// directly from both a cold `.zst` segment and a stale hot `.ndjson` path that moved cold.
#[test]
fn read_picked_reads_place_segment_lines_from_cold_segment_and_stale_hot_path() {
    let _reset = SettledReset;
    let (_home, store) = chat_with_keyed_prompts(800);
    // Warm kind copies so later segments do not create new files in `events-index/` during the
    // first keyed scan and invalidate `Folders::copies`.
    store.scan_kinds(ID, &["user_message"], &mut |_| true).unwrap();
    let (seg_idx, stale_hot_path) =
        store.segments(ID).unwrap().into_iter().next().expect("first segment present");

    assert!(move_all(&store) >= 2, "expected sealed segments moved cold");
    assert!(!stale_hot_path.exists(), "hot segment must be removed after cold commit");

    let cold_seg = store
        .segments(ID)
        .unwrap()
        .into_iter()
        .find(|(idx, _)| *idx == seg_idx)
        .map(|(_, p)| p)
        .expect("cold first segment present");
    assert!(cold_segments::is_cold(&cold_seg), "first segment must be cold");

    // Write a valid partial cold kind copy covering only the first line (seq 1, non-keyed),
    // forcing `keyed_segment` to seek/read the rest of the cold segment as `Place::Segment`.
    let mut seg_file = cold_segments::open_segment(&cold_seg).unwrap();
    let stamp = kind_index::Stamp::of_segment(&seg_file).unwrap();
    let mut first_line = Vec::new();
    std::io::BufRead::read_until(&mut BufReader::new(&mut seg_file), b'\n', &mut first_line)
        .unwrap();
    let prefix_len = first_line.len() as u64;
    assert!(prefix_len > 0 && prefix_len < stamp.len);
    store.write_kind_index(ID, seg_idx, &stamp, prefix_len, true, &[]).unwrap();

    SETTLED_FOR.with(|s| s.set(Some(std::time::Duration::ZERO)));

    // First scan populates `SegmentHeads` with `Place::Segment` for seq 5 & seq 25.
    let got_5 = scan_prompt_keyed(&store, "p-5");
    assert_eq!(got_5, vec![keyed_record(5)]);

    // Second scan hits `SEALED_HITS` on the first segment, calling `read_picked` with `file = None`
    // on the cold `.zst` path for a `Place::Segment` record (seq 25).
    SEALED_HITS.with(|n| n.set(0));
    let got_25 = scan_prompt_keyed(&store, "p-25");
    assert_eq!(got_25, vec![keyed_record(25)]);
    assert!(
        SEALED_HITS.with(std::cell::Cell::get) >= 1,
        "expected SEALED_HITS on cold first segment"
    );

    // Cached heads must still be held (read_picked succeeded without dropping them) and must
    // contain `Place::Segment` entries.
    let heads = store
        .kind_heads
        .get(ID, seg_idx, &stamp)
        .expect("segment heads must stay cached after read_picked");
    assert!(
        heads.heads.iter().any(|h| h.place == Place::Segment),
        "expected Place::Segment heads past partial cold copy"
    );

    // Direct `read_picked` with `file = None` and the stale hot `.ndjson` path must fall back to
    // the cold `.zst` archive via `open_segment`.
    let from_stale = store
        .read_picked(ID, seg_idx, &stale_hot_path, None, &heads, &["user_message"], &mut |head| {
            head.unread || head.prompt_id == Some("p-5")
        })
        .expect("read_picked must fall back to cold segment for stale hot path");
    assert_eq!(from_stale, vec![keyed_record(5)]);
}

/// `kind_index::open_copy` must reject corrupted or truncated `SCHEMA_ZST` copies (bad seal,
/// unpadded header, or chunk extents exceeding `file_len` such as a multi-GB `comp_len`) by
/// returning `None` instead of allocating past EOF, and `scan_kinds_keyed` must fall back cleanly.
#[test]
fn open_copy_rejects_corrupt_or_truncated_zst_copy_and_falls_back_cleanly() {
    let _reset = SettledReset;
    let (_home, store) = chat_with_keyed_prompts(800);
    store.scan_kinds(ID, &["user_message"], &mut |_| true).unwrap();
    assert!(move_all(&store) >= 2, "expected sealed segments moved cold");

    let (seg_idx, _cold_seg) =
        store.segments(ID).unwrap().into_iter().next().expect("first segment present");
    let copy_path = store.kind_index_path(ID, seg_idx);
    let orig = std::fs::read(&copy_path).expect("cold copy exists");
    let header_end = orig.iter().position(|b| *b == b'\n').expect("header newline");
    assert_eq!(header_end + 1, kind_index::HEADER_WIDTH);
    let orig_header: serde_json::Value = serde_json::from_slice(&orig[..header_end]).unwrap();
    let lines_len = orig_header["linesLen"].as_u64().unwrap();
    assert!(lines_len > 0);

    // Helper to build a padded HEADER_WIDTH header line from a JSON object.
    let pad_header = |val: &serde_json::Value| -> Vec<u8> {
        let mut h = serde_json::to_vec(val).unwrap();
        assert!(h.len() < kind_index::HEADER_WIDTH);
        h.resize(kind_index::HEADER_WIDTH - 1, b' ');
        h.push(b'\n');
        h
    };

    // 1. Valid seal/kinds, but chunk table claims a 100 GiB compressed frame on a tiny file.
    //    `table` is not in the header seal, so `Lines::open` MUST reject via `file_len`.
    let huge_table = format!("[[{lines_len},107374182400]]").into_bytes();
    let mut huge_header = orig_header.clone();
    huge_header["table"] = serde_json::json!(huge_table.len() as u64);
    let mut huge_bytes = pad_header(&huge_header);
    huge_bytes.extend_from_slice(&huge_table);
    std::fs::write(&copy_path, &huge_bytes).unwrap();
    assert!(
        kind_index::open_copy(&copy_path).is_none(),
        "open_copy must reject a SCHEMA_ZST copy whose chunk comp_len exceeds file_len"
    );

    // 2. Truncated valid SCHEMA_ZST copy (missing final 4 bytes of compressed frame).
    std::fs::write(&copy_path, &orig[..orig.len() - 4]).unwrap();
    assert!(
        kind_index::open_copy(&copy_path).is_none(),
        "open_copy must reject a truncated SCHEMA_ZST copy"
    );

    // 3. Tampered header seal on otherwise valid SCHEMA_ZST copy.
    let mut bad_seal_header = orig_header.clone();
    bad_seal_header["seal"] = serde_json::json!(orig_header["seal"].as_u64().unwrap() ^ 1);
    let mut bad_seal_bytes = pad_header(&bad_seal_header);
    bad_seal_bytes.extend_from_slice(&orig[kind_index::HEADER_WIDTH..]);
    std::fs::write(&copy_path, &bad_seal_bytes).unwrap();
    assert!(
        kind_index::open_copy(&copy_path).is_none(),
        "open_copy must reject a copy with an invalid seal"
    );

    // 4. Unpadded short header line (`end + 1 < HEADER_WIDTH`) on SCHEMA_ZST.
    let mut short_bytes = serde_json::to_vec(&orig_header).unwrap();
    short_bytes.push(b'\n');
    short_bytes.extend_from_slice(&orig[kind_index::HEADER_WIDTH..]);
    std::fs::write(&copy_path, &short_bytes).unwrap();
    assert!(
        kind_index::open_copy(&copy_path).is_none(),
        "open_copy must reject a SCHEMA_ZST copy whose header is not HEADER_WIDTH bytes"
    );

    // 5. End-to-end: restore original copy, cache SegmentHeads, then overwrite with the 100 GiB
    //    corrupt SCHEMA_ZST copy and verify `scan_kinds_keyed` falls back cleanly to `keyed_whole`.
    std::fs::write(&copy_path, &orig).unwrap();
    SETTLED_FOR.with(|s| s.set(Some(std::time::Duration::ZERO)));
    assert_eq!(scan_prompt_keyed(&store, "p-5"), vec![keyed_record(5)]);

    std::fs::write(&copy_path, &huge_bytes).unwrap();
    assert_eq!(scan_prompt_keyed(&store, "p-25"), vec![keyed_record(25)]);
}
