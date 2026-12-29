//! Cold-segment index cache and sequential read_log benchmark tests.

use super::*;

#[test]
fn read_index_cached_hits_on_unchanged_index_and_invalidates_on_rewrite() {
    let tmp = tempfile::tempdir().unwrap();
    let store = LocalStore::new(tmp.path().to_owned(), 64 * 1024).unwrap();
    let id = "cold-idx-cache";
    let payload = "x".repeat(4000);
    for seq in 1..=40u64 {
        let rec = EventRecord {
            seq,
            at: seq * 10,
            dir: "in".into(),
            kind: "agent_message_chunk".into(),
            msg: serde_json::json!({"text": payload}),
            host_seq: None,
        };
        store.append(id, &rec).unwrap();
    }
    store.flush_session(id).unwrap();
    let staged = store.stage_cold_segments(id, 10, DEFAULT_LEVEL).unwrap().expect("sealed seg");
    assert!(store.commit_cold_segments(id, staged).unwrap().segments >= 1);
    let session_dir = tmp.path().join(id);

    let first = read_index_cached(&session_dir, 1).unwrap();
    let second = read_index_cached(&session_dir, 1).unwrap();
    assert!(
        std::sync::Arc::ptr_eq(&first, &second),
        "repeated reads of an unchanged cold index must hit the Arc<Index> cache"
    );

    // Warm and re-archive segment 1: new inode/metadata invalidates the cache entry.
    store.warm_cold_segments(id).unwrap();
    let staged = store.stage_cold_segments(id, 10, DEFAULT_LEVEL).unwrap().expect("re-sealed seg");
    assert!(store.commit_cold_segments(id, staged).unwrap().segments >= 1);
    let third = read_index_cached(&session_dir, 1).unwrap();
    assert!(
        !std::sync::Arc::ptr_eq(&first, &third),
        "re-archived cold index must invalidate the cached Arc<Index>"
    );
    assert_eq!(first.raw_len, third.raw_len);
}

#[test]
#[ignore = "paired BEFORE->AFTER microbenchmark for sequential read_log over a cold segment"]
fn bench_cold_segment_sequential_read_log_before_after() {
    use std::time::Instant;

    let tmp = tempfile::tempdir().unwrap();
    // Make a single ~16 MiB sealed cold segment (~128 chunks of 128 KiB each).
    let store = LocalStore::new(tmp.path().to_owned(), 16 << 20).unwrap();
    let id = "cold-seq-bench";
    let body = "abcdefghij".repeat(400);
    for seq in 1..=4500u64 {
        let rec = EventRecord {
            seq,
            at: seq,
            dir: "in".into(),
            kind: "agent_message_chunk".into(),
            msg: serde_json::json!({"seq": seq, "body": body}),
            host_seq: None,
        };
        store.append(id, &rec).unwrap();
    }
    store.flush_session(id).unwrap();
    let staged = store.stage_cold_segments(id, 10, DEFAULT_LEVEL).unwrap().expect("sealed seg");
    let moved = store.commit_cold_segments(id, staged).unwrap();
    assert!(moved.segments >= 1, "expected at least one cold segment");
    let session_dir = tmp.path().join(id);
    let idx = read_index(&session_dir, 1).unwrap();
    let chunks = idx.chunks.len();

    // BEFORE: calling uncached read_index + ZSTD_createDCtx on every 256 KiB read_log chunk.
    let opens = (idx.raw_len / (256 * 1024)).max(1) as usize;
    let t_before = Instant::now();
    for _ in 0..opens {
        let doc = read_index(&session_dir, 1).unwrap();
        let dec = zstd::bulk::Decompressor::new().unwrap();
        std::hint::black_box((doc.chunks.len(), dec));
    }
    let before_ms = t_before.elapsed().as_secs_f64() * 1000.0;

    // AFTER: cached read_index_cached + pooled ChunkDecoder across all 256 KiB chunk opens.
    let zst = zst_path(&session_dir, 1);
    let t_after = Instant::now();
    for _ in 0..opens {
        let doc = read_index_cached(&session_dir, 1).unwrap();
        let f = crate::config::private_state_file(&zst).unwrap();
        let dec = ChunkDecoder::new(&f).unwrap();
        std::hint::black_box((doc.chunks.len(), dec));
    }
    let after_ms = t_after.elapsed().as_secs_f64() * 1000.0;

    eprintln!(
        "BENCH cold_segment open+index ({} MB, {chunks} cold chunks, {opens} read_log opens): before={before_ms:.2}ms after={after_ms:.2}ms speedup={:.1}x",
        idx.raw_len >> 20,
        before_ms / after_ms.max(0.001)
    );
}
