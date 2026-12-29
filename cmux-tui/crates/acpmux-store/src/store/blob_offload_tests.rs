//! Unit, integration, backward-compatibility, corruption, and same-harness duress tests
//! for content-addressed zstd blob offload (`store/blob_offload.rs`).

use super::*;
use crate::store::StoreOps;
use crate::store::{
    ForkView, HistoryRef, LocalStore, LogFilter, LogMarks, META_SCHEMA, SessionMeta, Store,
    open_with_journal,
};
use serde_json::json;
use std::time::Instant;

const CHAT: &str = "chat-blob-test";

fn tool_output_record(seq: u64, output: String) -> EventRecord {
    EventRecord {
        seq,
        at: 1_700_000_000_000 + seq,
        dir: "in".into(),
        kind: "tool_call_update".into(),
        msg: json!({
            "jsonrpc": "2.0",
            "method": "session/update",
            "params": {
                "update": {
                    "sessionUpdate": "tool_call_update",
                    "toolCallId": format!("call-{seq}"),
                    "status": "completed",
                    "rawOutput": output,
                }
            }
        }),
        host_seq: Some(seq),
    }
}

fn dir_size_bytes(dir: &Path) -> u64 {
    let mut total = 0u64;
    let mut stack = vec![dir.to_path_buf()];
    while let Some(next) = stack.pop() {
        let Ok(entries) = std::fs::read_dir(&next) else { continue };
        for entry in entries.flatten() {
            let Ok(meta) = entry.path().symlink_metadata() else { continue };
            if meta.is_dir() {
                stack.push(entry.path());
            } else if meta.is_file() {
                total = total.saturating_add(meta.len());
            }
        }
    }
    total
}

fn list_blob_files(session_dir: &Path) -> Vec<PathBuf> {
    let mut files = Vec::new();
    let blobs = session_dir.join(BLOBS_DIR);
    let Ok(buckets) = std::fs::read_dir(&blobs) else { return files };
    for bucket in buckets.flatten() {
        let Ok(entries) = std::fs::read_dir(bucket.path()) else { continue };
        for entry in entries.flatten() {
            if entry.path().extension().is_some_and(|e| e == "zst") {
                files.push(entry.path());
            }
        }
    }
    files.sort();
    files
}

fn current_rss_kib() -> Option<u64> {
    #[cfg(target_os = "linux")]
    {
        if let Ok(status) = std::fs::read_to_string("/proc/self/status") {
            for line in status.lines() {
                if let Some(rest) = line.strip_prefix("VmHWM:") {
                    return rest.split_whitespace().next().and_then(|n| n.parse::<u64>().ok());
                }
            }
        }
    }
    #[cfg(unix)]
    {
        // SAFETY: zeroed rusage struct passed to getrusage(RUSAGE_SELF).
        let mut usage: libc::rusage = unsafe { std::mem::zeroed() };
        // SAFETY: valid pointer to initialized rusage.
        if unsafe { libc::getrusage(libc::RUSAGE_SELF, &mut usage) } == 0 {
            let raw = u64::try_from(usage.ru_maxrss).ok()?;
            // macOS reports bytes; Linux reports KiB.
            #[cfg(target_os = "macos")]
            return Some(raw / 1024);
            #[cfg(not(target_os = "macos"))]
            return Some(raw);
        }
    }
    None
}

#[test]
fn large_payload_offloads_atomically_and_hydrates_losslessly() {
    let home = tempfile::tempdir().unwrap();
    let sessions = home.path().join("sessions");
    let store = LocalStore::new(sessions.clone(), 1 << 20)
        .unwrap()
        .with_blob_offload_min_bytes(DEFAULT_MIN_BYTES);

    let payload = format!(
        "HEAD-START-0001\n{}\nTAIL-END-9999",
        "compiling crate acpmux module store::blob_offload line=ok\n".repeat(600)
    );
    assert!(payload.len() >= DEFAULT_MIN_BYTES);
    let rec = tool_output_record(1, payload.clone());
    store.append(CHAT, &rec).unwrap();
    store.flush_session(CHAT).unwrap();

    // On-disk JSONL line is compact and carries bounded head/tail preview + BLAKE3 hash.
    let seg_path = sessions.join(CHAT).join("events").join("000001.ndjson");
    let raw_line = std::fs::read_to_string(&seg_path).unwrap();
    assert!(raw_line.len() < 4096, "expected compact JSONL line, got {} bytes", raw_line.len());
    assert!(raw_line.contains("\"$acpmuxBlob\":1"));

    // Exactly one .zst blob exists under <session>/blobs/<hh>/<blake3>.zst, with no leftover .tmp.
    let blobs = list_blob_files(&sessions.join(CHAT));
    assert_eq!(blobs.len(), 1);
    let expected_hash = blake3::hash(payload.as_bytes()).to_hex().to_string();
    assert_eq!(blobs[0].file_name().unwrap().to_str().unwrap(), format!("{expected_hash}.zst"));

    // 1. events() / scan() hydrate transparently and match byte-for-byte.
    let got = store.events(CHAT, 0, 10).unwrap();
    assert_eq!(got, vec![rec.clone()]);

    // 2. scan_back() hydrates transparently and matches byte-for-byte.
    let mut back = Vec::new();
    store
        .scan_back(CHAT, 0, u64::MAX, &|_, _| false, &mut |r| {
            back.push(r);
            true
        })
        .unwrap();
    assert_eq!(back, vec![rec.clone()]);

    // 3. scan_raw() hydrates line bytes transparently.
    let mut raw_records = Vec::new();
    store
        .scan_raw(CHAT, 0, &mut |line| {
            raw_records.push(serde_json::from_slice::<EventRecord>(line).unwrap());
            true
        })
        .unwrap();
    assert_eq!(raw_records, vec![rec.clone()]);

    // 4. read_log() hydrates line bytes transparently.
    let mut marks = LogMarks::default();
    let mut out = Vec::new();
    let stamp = store.log_stamp(CHAT).unwrap();
    let chunk = store.read_log(CHAT, 1, LogFilter::ALL, stamp, &mut marks, &mut out).unwrap();
    assert_eq!(chunk.next, 2);
    let line = out.strip_suffix(b"\n").unwrap();
    let from_log: EventRecord = serde_json::from_slice(line).unwrap();
    assert_eq!(from_log, rec);

    // 5. read_log_part() hydrates and slices cleanly across offsets.
    let mut part_marks = LogMarks::default();
    let mut part_buf = Vec::new();
    let mut reconstructed = Vec::new();
    let mut offset = 0u64;
    loop {
        let part = store
            .read_log_part(CHAT, 1, offset, 4096, stamp, &mut part_marks, &mut part_buf)
            .unwrap();
        reconstructed.extend_from_slice(&part_buf);
        offset += part_buf.len() as u64;
        if part.ends {
            break;
        }
    }
    let from_parts: EventRecord = serde_json::from_slice(&reconstructed).unwrap();
    assert_eq!(from_parts, rec);

    // 6. scan_heads() reads metadata without touching blobs and hydrates lazily on .record().
    let mut from_heads = Vec::new();
    store
        .scan_heads(CHAT, &mut |head| {
            assert_eq!(head.seq, 1);
            assert_eq!(head.kind, "tool_call_update");
            from_heads.push(head.record().unwrap());
            true
        })
        .unwrap();
    assert_eq!(from_heads, vec![rec]);
}

#[test]
fn identical_outputs_deduplicate_idempotently() {
    let home = tempfile::tempdir().unwrap();
    let sessions = home.path().join("sessions");
    let store = LocalStore::new(sessions.clone(), 1 << 20)
        .unwrap()
        .with_blob_offload_min_bytes(DEFAULT_MIN_BYTES);

    let payload = "warning: repeated build diagnostic line 0123456789abcdef\n".repeat(1000);
    for seq in 1..=50 {
        store.append(CHAT, &tool_output_record(seq, payload.clone())).unwrap();
    }

    // 50 identical 55 KiB outputs -> exactly ONE compressed blob file!
    let blobs = list_blob_files(&sessions.join(CHAT));
    assert_eq!(blobs.len(), 1);
    let total_bytes = dir_size_bytes(&sessions.join(CHAT));
    assert!(
        total_bytes < 128 * 1024,
        "expected deduplicated store < 128 KiB for 50 x 55 KiB outputs, got {total_bytes} bytes"
    );

    let all = store.events(CHAT, 0, 100).unwrap();
    assert_eq!(all.len(), 50);
    for (idx, rec) in all.iter().enumerate() {
        assert_eq!(rec.seq, (idx + 1) as u64);
        assert_eq!(rec.msg["params"]["update"]["rawOutput"].as_str(), Some(payload.as_str()));
    }
}

#[test]
fn small_strings_stay_inline_with_no_blobs_dir() {
    let home = tempfile::tempdir().unwrap();
    let sessions = home.path().join("sessions");
    let store = LocalStore::new(sessions.clone(), 1 << 20)
        .unwrap()
        .with_blob_offload_min_bytes(DEFAULT_MIN_BYTES);

    let small = "short output\n".repeat(100);
    assert!(small.len() < DEFAULT_MIN_BYTES);
    let rec = tool_output_record(1, small);
    store.append(CHAT, &rec).unwrap();

    assert!(!sessions.join(CHAT).join(BLOBS_DIR).exists());
    assert_eq!(store.events(CHAT, 0, 10).unwrap(), vec![rec]);
}

#[test]
fn utf8_multibyte_head_tail_previews_never_split_codepoints() {
    let home = tempfile::tempdir().unwrap();
    let sessions = home.path().join("sessions");
    let store = LocalStore::new(sessions.clone(), 1 << 20)
        .unwrap()
        .with_blob_offload_min_bytes(DEFAULT_MIN_BYTES);

    // 4-byte emoji + 3-byte CJK spanning every possible boundary around 512 bytes.
    let payload =
        format!("{}{}{}", "🚀".repeat(200), "日本語テスト".repeat(1200), "🎉".repeat(200));
    assert!(payload.len() >= DEFAULT_MIN_BYTES);
    let rec = tool_output_record(1, payload.clone());
    store.append(CHAT, &rec).unwrap();

    let previews = store.events_preview(CHAT, 0, 10).unwrap();
    let blob_ref = parse_blob_ref(&previews[0].msg["params"]["update"]["rawOutput"]).unwrap();
    assert!(blob_ref.head.len() <= PREVIEW_HEAD_BYTES);
    assert!(blob_ref.tail.len() <= PREVIEW_TAIL_BYTES);
    assert!(payload.starts_with(&blob_ref.head));
    assert!(payload.ends_with(&blob_ref.tail));
    assert_eq!(blob_ref.raw_bytes, payload.len() as u64);

    // Full hydration restores exact UTF-8 bytes.
    let mut hydrated = previews[0].clone();
    assert_eq!(store.hydrate_record(CHAT, &mut hydrated).unwrap(), 1);
    assert_eq!(hydrated, rec);
}

#[test]
fn backward_compatibility_with_legacy_inline_and_mixed_logs() {
    let home = tempfile::tempdir().unwrap();
    let sessions = home.path().join("sessions");
    let legacy = LocalStore::new(sessions.clone(), 1 << 20).unwrap().with_blob_offload_min_bytes(0);

    let legacy_payload = "LEGACY-INLINE-OUTPUT-".repeat(1500);
    let legacy_rec = tool_output_record(1, legacy_payload);
    legacy.append(CHAT, &legacy_rec).unwrap();
    legacy.close_log(CHAT);
    assert!(!sessions.join(CHAT).join(BLOBS_DIR).exists());

    // Reopen with blob offload enabled and append a new large payload to the same chat.
    let modern = LocalStore::new(sessions.clone(), 1 << 20)
        .unwrap()
        .with_blob_offload_min_bytes(DEFAULT_MIN_BYTES);
    let modern_payload = "MODERN-OFFLOADED-OUTPUT-".repeat(1500);
    let modern_rec = tool_output_record(2, modern_payload);
    modern.append(CHAT, &modern_rec).unwrap();

    let all = modern.events(CHAT, 0, 10).unwrap();
    assert_eq!(all, vec![legacy_rec, modern_rec]);
}

#[test]
fn lazy_preview_reads_without_touching_blobs_and_hydrates_on_demand() {
    let home = tempfile::tempdir().unwrap();
    let sessions = home.path().join("sessions");
    let store = LocalStore::new(sessions.clone(), 1 << 20)
        .unwrap()
        .with_blob_offload_min_bytes(DEFAULT_MIN_BYTES);

    let payload = format!("HEADER\n{}FOOTER", "body-line-xyz\n".repeat(2000));
    let rec = tool_output_record(1, payload.clone());
    store.append(CHAT, &rec).unwrap();

    let previews = store.events_preview(CHAT, 0, 10).unwrap();
    assert_eq!(previews.len(), 1);
    assert!(has_blob_refs(&previews[0].msg));
    let hashes = list_blob_hashes(&previews[0].msg);
    assert_eq!(hashes.len(), 1);
    let blob_ref = parse_blob_ref(&previews[0].msg["params"]["update"]["rawOutput"]).unwrap();
    assert!(blob_ref.head.starts_with("HEADER\n"));
    assert!(blob_ref.tail.ends_with("FOOTER"));

    // On-demand single-blob read matches byte-for-byte.
    let exact = store.read_blob(CHAT, &hashes[0]).unwrap();
    assert_eq!(exact, payload);

    // On-demand single-record hydration matches byte-for-byte.
    let mut lazy_rec = previews[0].clone();
    assert_eq!(store.hydrate_record(CHAT, &mut lazy_rec).unwrap(), 1);
    assert!(!has_blob_refs(&lazy_rec.msg));
    assert_eq!(lazy_rec, rec);
}

#[test]
fn missing_or_corrupt_blob_returns_clear_error() {
    let home = tempfile::tempdir().unwrap();
    let sessions = home.path().join("sessions");
    let store = LocalStore::new(sessions.clone(), 1 << 20)
        .unwrap()
        .with_blob_offload_min_bytes(DEFAULT_MIN_BYTES);

    let payload = "corrupt-check-payload\n".repeat(1500);
    store.append(CHAT, &tool_output_record(1, payload.clone())).unwrap();
    let blob_file = list_blob_files(&sessions.join(CHAT)).pop().unwrap();

    // 1. Corrupt compressed bytes -> zstd checksum / decode fails clearly.
    let orig_bytes = std::fs::read(&blob_file).unwrap();
    let mut flipped = orig_bytes.clone();
    let mid = flipped.len() / 2;
    flipped[mid] ^= 0xFF;
    std::fs::write(&blob_file, &flipped).unwrap();
    assert!(store.events(CHAT, 0, 10).is_err());

    // 2. Valid zstd frame with wrong content -> BLAKE3 digest mismatch fails clearly.
    let wrong_content = "wrong-content-payload\n".repeat(1500);
    let wrong_zst = compress_zstd_checksummed(wrong_content.as_bytes()).unwrap();
    std::fs::write(&blob_file, &wrong_zst).unwrap();
    let err = store.events(CHAT, 0, 10).unwrap_err();
    assert!(
        err.to_string().contains("digest mismatch") || err.to_string().contains("hydrate"),
        "unexpected error: {err:#}"
    );

    // 3. Missing blob file -> clear error, while lazy preview STILL reads head/tail!
    std::fs::remove_file(&blob_file).unwrap();
    assert!(store.events(CHAT, 0, 10).is_err());
    let preview = store.events_preview(CHAT, 0, 10).unwrap();
    assert_eq!(preview.len(), 1);
    assert!(has_blob_refs(&preview[0].msg));

    // Restore original bytes -> lossless read succeeds again.
    std::fs::write(&blob_file, &orig_bytes).unwrap();
    let ok = store.events(CHAT, 0, 10).unwrap();
    assert_eq!(ok[0].msg["params"]["update"]["rawOutput"].as_str(), Some(payload.as_str()));
}

fn open_test_journal(home: &Path, journal: &cmux_journal::SimStorage) -> Box<dyn Store> {
    let config = crate::config::StoreConfig {
        segment_bytes: 1 << 20,
        blob_offload_min_bytes: Some(DEFAULT_MIN_BYTES),
        ..Default::default()
    };
    let journal_config = cmux_journal::Config {
        retry_min: std::time::Duration::from_millis(1),
        retry_max: std::time::Duration::from_millis(5),
        ..cmux_journal::Config::default()
    };
    open_with_journal(&config, home, Arc::new(journal.clone()), journal_config).unwrap()
}

#[test]
fn journal_store_offloads_and_replays_losslessly() {
    let home = tempfile::tempdir().unwrap();
    let sessions = home.path().join("sessions");
    let journal = cmux_journal::SimStorage::new(1);
    let payload = "journal-tool-output-line\n".repeat(1200);
    let rec1 = tool_output_record(1, payload.clone());
    let rec2 = tool_output_record(2, payload);

    {
        let store = open_test_journal(home.path(), &journal);
        store.append(CHAT, &rec1).unwrap();
        store.append(CHAT, &rec2).unwrap();
        store.flush_session(CHAT).unwrap();
        assert_eq!(store.events(CHAT, 0, 10).unwrap(), vec![rec1.clone(), rec2.clone()]);
    }

    // Exactly one deduplicated blob survives reopen.
    assert_eq!(list_blob_files(&sessions.join(CHAT)).len(), 1);
    let reopened = open_test_journal(home.path(), &journal);
    assert_eq!(reopened.events(CHAT, 0, 10).unwrap(), vec![rec1, rec2]);
}

#[test]
fn fork_view_reads_parent_and_child_blobs_losslessly() {
    let home = tempfile::tempdir().unwrap();
    let sessions = home.path().join("sessions");
    let inner =
        LocalStore::new(sessions, 1 << 20).unwrap().with_blob_offload_min_bytes(DEFAULT_MIN_BYTES);
    let view = ForkView::new(Box::new(inner));

    let parent_out = "PARENT-BUILD-LOG\n".repeat(1500);
    let child_out = "CHILD-TEST-LOG\n".repeat(1500);
    let parent_rec = tool_output_record(1, parent_out);
    let child_rec = tool_output_record(2, child_out);

    let make_meta = |id: &str, history_from: Option<HistoryRef>| -> SessionMeta {
        let mut meta: SessionMeta = serde_json::from_value(json!({
            "schema": META_SCHEMA,
            "id": id,
            "name": id,
            "harness": "fake",
            "cwd": "/tmp",
            "status": "idle",
            "createdAt": 1,
            "updatedAt": 1,
        }))
        .unwrap();
        meta.history_from = history_from;
        meta
    };
    view.save(&make_meta("parent", None)).unwrap();
    view.append("parent", &parent_rec).unwrap();
    view.save(&make_meta("child", Some(HistoryRef { session: "parent".into(), through_seq: 1 })))
        .unwrap();
    view.append("child", &child_rec).unwrap();

    // Full read hydrates parent blob from parent dir and child blob from child dir.
    let all = view.events("child", 0, 10).unwrap();
    assert_eq!(all, vec![parent_rec.clone(), child_rec.clone()]);

    // Lazy preview + on-demand hydrate_record works across the fork boundary too.
    let mut previews = view.events_preview("child", 0, 10).unwrap();
    assert_eq!(previews.len(), 2);
    assert_eq!(view.hydrate_record("child", &mut previews[0]).unwrap(), 1);
    assert_eq!(view.hydrate_record("child", &mut previews[1]).unwrap(), 1);
    assert_eq!(previews, vec![parent_rec, child_rec]);
}

#[test]
fn parse_min_bytes_handles_env_variants() {
    assert_eq!(parse_min_bytes(None), DEFAULT_MIN_BYTES);
    assert_eq!(parse_min_bytes(Some("")), DEFAULT_MIN_BYTES);
    assert_eq!(parse_min_bytes(Some("0")), 0);
    assert_eq!(parse_min_bytes(Some("off")), 0);
    assert_eq!(parse_min_bytes(Some("false")), 0);
    assert_eq!(parse_min_bytes(Some("32768")), 32768);
    assert_eq!(parse_min_bytes(Some("invalid")), DEFAULT_MIN_BYTES);
}

#[test]
fn cold_archive_and_rehydrate_preserve_blobs() {
    let home = tempfile::tempdir().unwrap();
    let sessions = home.path().join("sessions");
    let store =
        LocalStore::new(sessions, 1 << 20).unwrap().with_blob_offload_min_bytes(DEFAULT_MIN_BYTES);

    let payload = "COLD-ARCHIVE-OUTPUT-LINE\n".repeat(1200);
    let rec = tool_output_record(1, payload);
    store.append(CHAT, &rec).unwrap();
    store.close_log(CHAT);

    let staged = store.stage_cold(CHAT).unwrap().unwrap();
    assert!(store.commit_cold(CHAT, staged).unwrap());
    assert!(store.is_cold(CHAT));

    assert!(store.rehydrate(CHAT).unwrap());
    assert_eq!(store.events(CHAT, 0, 10).unwrap(), vec![rec]);
}

struct BenchMetrics {
    store_bytes: u64,
    events_bytes: u64,
    blobs_bytes: u64,
    blob_count: usize,
    write_ms: f64,
    heads_ms: f64,
    preview_ms: f64,
    full_replay_ms: f64,
    rss_kib_after: Option<u64>,
}

fn run_duress_workload(min_bytes: usize) -> BenchMetrics {
    // 500 large tool/command outputs (32 KiB .. 192 KiB each) across 100 distinct realistic
    // build/test/diff payloads (5x repetition modeling retries, polling, and re-runs) plus
    // 500 interleaved prompt/status records (1,000 records total).
    let distinct: Vec<String> = (0..100usize)
        .map(|i| {
            let mut out = format!("=== TASK #{i:03} BUILD / DIFF / TEST OUTPUT START ===\n");
            let lines = 450 + (i % 5) * 350; // ~36 KiB to ~160 KiB per payload
            for line in 0..lines {
                out.push_str(&format!(
                    "[{i:03}:{line:04}] cargo test::module_{:02} file=src/store/part_{:02}.rs status=ok elapsed={}ms diff=+{} -{}\n",
                    line % 17,
                    (i + line) % 23,
                    (line * 7 + i) % 97,
                    (line % 13) + 1,
                    line % 5,
                ));
            }
            out.push_str(&format!("=== TASK #{i:03} END ===\n"));
            out
        })
        .collect();

    let home = tempfile::tempdir().unwrap();
    let sessions = home.path().join("sessions");
    let store =
        LocalStore::new(sessions.clone(), 8 << 20).unwrap().with_blob_offload_min_bytes(min_bytes);

    let t_write = Instant::now();
    let mut seq = 0u64;
    let mut expected_hashes: Vec<(u64, blake3::Hash, usize)> = Vec::with_capacity(500);
    for i in 0..500usize {
        seq += 1;
        let prompt = EventRecord {
            seq,
            at: 1_700_000_000_000 + seq,
            dir: "out".into(),
            kind: "session/prompt".into(),
            msg: json!({"prompt": [{"type": "text", "text": format!("run step {i}")}]}),
            host_seq: Some(seq),
        };
        store.append(CHAT, &prompt).unwrap();

        seq += 1;
        let payload = &distinct[i % distinct.len()];
        expected_hashes.push((seq, blake3::hash(payload.as_bytes()), payload.len()));
        store.append(CHAT, &tool_output_record(seq, payload.clone())).unwrap();
    }
    store.close_log(CHAT);
    let write_ms = t_write.elapsed().as_secs_f64() * 1000.0;

    let session_dir = sessions.join(CHAT);
    let events_bytes = dir_size_bytes(&session_dir.join("events"));
    let blobs_bytes = dir_size_bytes(&session_dir.join(BLOBS_DIR));
    let store_bytes = dir_size_bytes(&session_dir);
    let blob_count = list_blob_files(&session_dir).len();

    // 1. Metadata/head scan (no msg parse, no blob reads).
    let t_heads = Instant::now();
    let mut head_count = 0usize;
    store
        .scan_heads(CHAT, &mut |_| {
            head_count += 1;
            true
        })
        .unwrap();
    let heads_ms = t_heads.elapsed().as_secs_f64() * 1000.0;
    assert_eq!(head_count, 1000);

    // 2. Lazy preview replay (bounded inline head/tail preview, zero blob reads).
    let t_preview = Instant::now();
    let mut preview_count = 0usize;
    let mut preview_refs = 0usize;
    store
        .scan_preview(CHAT, 0, &mut |rec| {
            preview_count += 1;
            if has_blob_refs(&rec.msg) {
                preview_refs += 1;
            }
            true
        })
        .unwrap();
    let preview_ms = t_preview.elapsed().as_secs_f64() * 1000.0;
    assert_eq!(preview_count, 1000);
    if min_bytes > 0 {
        assert_eq!(preview_refs, 500);
    } else {
        assert_eq!(preview_refs, 0);
    }

    // 3. Full lossless replay + 100% byte-for-byte BLAKE3 verification of all 500 outputs!
    let t_full = Instant::now();
    let mut verified = 0usize;
    store
        .scan(CHAT, 0, &mut |rec| {
            if rec.kind == "tool_call_update" {
                let (want_seq, want_hash, want_len) = expected_hashes[verified];
                assert_eq!(rec.seq, want_seq);
                let out = rec.msg["params"]["update"]["rawOutput"].as_str().unwrap();
                assert_eq!(out.len(), want_len);
                assert_eq!(blake3::hash(out.as_bytes()), want_hash);
                verified += 1;
            }
            true
        })
        .unwrap();
    let full_replay_ms = t_full.elapsed().as_secs_f64() * 1000.0;
    assert_eq!(verified, 500);

    BenchMetrics {
        store_bytes,
        events_bytes,
        blobs_bytes,
        blob_count,
        write_ms,
        heads_ms,
        preview_ms,
        full_replay_ms,
        rss_kib_after: current_rss_kib(),
    }
}

/// Same-harness duress benchmark: 500 large tool/command outputs (1,000 total records) with
/// realistic repetition, comparing Before (inline JSONL) vs After (BLAKE3 content-addressed
/// zstd blob offload >= 16 KiB) with 100% byte-for-byte lossless readback verification.
#[test]
fn duress_benchmark_500_large_tool_outputs() {
    let before = run_duress_workload(0);
    let after = run_duress_workload(DEFAULT_MIN_BYTES);

    let mib = |b: u64| b as f64 / (1024.0 * 1024.0);
    let ratio = before.store_bytes as f64 / after.store_bytes.max(1) as f64;

    eprintln!(
        "\n=== ACPMUX BLOB OFFLOAD DURESS BENCHMARK (500 large tool outputs, 1000 records) ===\n\
         | Metric | Before (inline) | After (zstd BLAKE3 >= 16 KiB) | Delta |\n\
         |---|---|---|---|\n\
         | Total store | {:.2} MiB | {:.2} MiB ({} blobs) | {:.1}x smaller |\n\
         | `events/` JSONL | {:.2} MiB | {:.2} MiB | {:.1}x smaller |\n\
         | `blobs/` zstd | {:.2} MiB | {:.2} MiB | deduplicated |\n\
         | Append 1000 records | {:.1} ms | {:.1} ms | {:.2}x |\n\
         | `scan_heads` (1000 records) | {:.2} ms | {:.2} ms | {:.1}x faster |\n\
         | `scan_preview` (lazy replay) | {:.2} ms | {:.2} ms | {:.1}x faster |\n\
         | `scan` (full lossless replay + BLAKE3 verify) | {:.2} ms | {:.2} ms | {:.2}x |\n\
         | Peak RSS | {:?} KiB | {:?} KiB | 100% lossless (500/500 verified) |\n",
        mib(before.store_bytes),
        mib(after.store_bytes),
        after.blob_count,
        ratio,
        mib(before.events_bytes),
        mib(after.events_bytes),
        before.events_bytes as f64 / after.events_bytes.max(1) as f64,
        mib(before.blobs_bytes),
        mib(after.blobs_bytes),
        before.write_ms,
        after.write_ms,
        before.write_ms / after.write_ms.max(0.01),
        before.heads_ms,
        after.heads_ms,
        before.heads_ms / after.heads_ms.max(0.01),
        before.preview_ms,
        after.preview_ms,
        before.preview_ms / after.preview_ms.max(0.01),
        before.full_replay_ms,
        after.full_replay_ms,
        before.full_replay_ms / after.full_replay_ms.max(0.01),
        before.rss_kib_after,
        after.rss_kib_after,
    );

    // Deterministic size & dedup invariants (no flaky wall-clock assertions).
    assert_eq!(after.blob_count, 100);
    assert!(
        after.store_bytes * 10 < before.store_bytes,
        "expected >=10x store reduction: before={} after={}",
        before.store_bytes,
        after.store_bytes
    );
    assert!(
        after.events_bytes * 20 < before.events_bytes,
        "expected >=20x events/ JSONL reduction: before={} after={}",
        before.events_bytes,
        after.events_bytes
    );
}
