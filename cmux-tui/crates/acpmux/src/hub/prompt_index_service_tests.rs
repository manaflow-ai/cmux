use super::super::native_history::file_identity;
use super::*;
use std::io::Write;
use std::path::PathBuf;
use std::sync::atomic::AtomicUsize;

fn user_line(text: &str, ts: &str) -> String {
    json!({
        "type": "user",
        "timestamp": ts,
        "message": { "role": "user", "content": text }
    })
    .to_string()
}

fn tool_result_line(ts: &str) -> String {
    json!({
        "type": "user",
        "timestamp": ts,
        "message": {
            "role": "user",
            "content": [{ "type": "tool_result", "tool_use_id": "t1", "content": "ok" }]
        }
    })
    .to_string()
}

fn assistant_line(text: &str, ts: &str) -> String {
    json!({
        "type": "assistant",
        "timestamp": ts,
        "message": { "role": "assistant", "content": [{ "type": "text", "text": text }] }
    })
    .to_string()
}

fn compaction_line(ts: &str) -> String {
    json!({
        "type": "user",
        "isCompactSummary": true,
        "timestamp": ts,
        "message": { "role": "user", "content": "Summary of earlier context" }
    })
    .to_string()
}

fn codex_event_user_line(text: &str, ts: &str) -> String {
    json!({
        "type": "event_msg",
        "timestamp": ts,
        "payload": { "type": "user_message", "message": text }
    })
    .to_string()
}

fn codex_item_user_line(text: &str, ts: &str, kinds: Option<&[&str]>) -> String {
    let mut payload = json!({
        "type": "message",
        "role": "user",
        "content": [{ "type": "input_text", "text": text }]
    });
    if let Some(kinds) = kinds {
        payload["internal_chat_message_metadata_passthrough"] = json!({
            "content_item_kinds": kinds
        });
    }
    json!({
        "type": "response_item",
        "timestamp": ts,
        "payload": payload
    })
    .to_string()
}

#[test]
fn parallel_scan_matches_sequential_across_chunk_boundaries_and_compactions() {
    let dir = tempfile::tempdir().unwrap();
    let path = dir.path().join("transcript.jsonl");
    let mut f = File::create(&path).unwrap();

    for i in 0..80 {
        if i == 25 || i == 55 {
            writeln!(f, "{}", compaction_line("2026-12-07T01:00:00.000Z")).unwrap();
        }
        let prompt = if i == 10 {
            "why did the tool_result parser fail on line 42?"
        } else {
            &format!("user prompt number {i} with unicode café 日本語")
        };
        writeln!(f, "{}", user_line(prompt, "2026-12-07T01:00:01.000Z")).unwrap();
        for j in 0..5 {
            writeln!(
                f,
                "{}",
                assistant_line(&format!("reply {i}-{j}"), "2026-12-07T01:00:02.000Z")
            )
            .unwrap();
            writeln!(f, "{}", tool_result_line("2026-12-07T01:00:03.000Z")).unwrap();
        }
    }
    f.flush().unwrap();
    let len = f.metadata().unwrap().len();

    let seq = scan_claude_range_with_workers(&path, 0, len, false, 1);
    assert_eq!(seq.entries.len(), 80);
    assert_eq!(seq.entries[10].text, "why did the tool_result parser fail on line 42?");
    assert!(seq.entries[25].after_compaction);
    assert!(seq.entries[55].after_compaction);
    assert!(!seq.entries[24].after_compaction);
    assert!(!seq.entries[26].after_compaction);

    for workers in [2, 3, 4, 7, 8] {
        let par = scan_claude_range_with_workers(&path, 0, len, false, workers);
        assert_eq!(
            par.entries, seq.entries,
            "parallel scan with {workers} workers diverged from sequential scan"
        );
        assert_eq!(par.trailing_compaction, seq.trailing_compaction);
    }
}

#[test]
fn claude_zero_dom_preserves_pasted_tool_result_json_and_image_only_prompts() {
    let dir = tempfile::tempdir().unwrap();
    let path = dir.path().join("edge_cases.jsonl");
    let mut f = File::create(&path).unwrap();

    // 1. User pasted raw JSON containing `"type":"tool_result"` — must NOT be dropped!
    writeln!(
        f,
        "{}",
        user_line(
            r#"fix this bug: {"type":"tool_result","tool_use_id":"abc","content":"err"}"#,
            "2026-12-07T01:00:00.000Z",
        )
    )
    .unwrap();
    // 2. Genuine tool_result block — must be skipped!
    writeln!(f, "{}", tool_result_line("2026-12-07T01:00:01.000Z")).unwrap();
    // 3. Screenshot-only user message with large base64 payload — must emit `[image]` without DOM bloat!
    let fake_b64 = "A".repeat(300_000);
    writeln!(
        f,
        "{}",
        json!({
            "type": "user",
            "timestamp": "2026-12-07T01:00:02.000Z",
            "message": {
                "role": "user",
                "content": [{
                    "type": "image",
                    "source": { "type": "base64", "media_type": "image/png", "data": fake_b64 }
                }]
            }
        })
    )
    .unwrap();
    // 4. Image + text user message — keeps the text!
    writeln!(
        f,
        "{}",
        json!({
            "type": "user",
            "timestamp": "2026-12-07T01:00:03.000Z",
            "message": {
                "role": "user",
                "content": [
                    { "type": "image", "source": { "type": "base64", "media_type": "image/png", "data": "BBBB" } },
                    { "type": "text", "text": "look at this screenshot" }
                ]
            }
        })
    )
    .unwrap();
    f.flush().unwrap();

    let len = f.metadata().unwrap().len();
    let scanned = scan_claude_range_with_workers(&path, 0, len, false, 4);
    assert_eq!(scanned.entries.len(), 3);
    assert!(scanned.entries[0].text.contains(r#""type":"tool_result""#));
    assert_eq!(scanned.entries[1].text, "[image]");
    assert_eq!(scanned.entries[2].text, "look at this screenshot");
}

#[test]
fn codex_parallel_scan_matches_sequential_across_legacy_and_annotated_rollouts() {
    let dir = tempfile::tempdir().unwrap();
    let path = dir.path().join("rollout-codex.jsonl");
    let mut f = File::create(&path).unwrap();

    // Legacy prefix: both event_msg and unannotated response_item exist; event_msg wins without duplicates.
    for i in 0..30 {
        writeln!(
            f,
            "{}",
            codex_item_user_line(
                "<environment_context>cwd=/tmp</environment_context>",
                "2026-12-07T01:00:00.000Z",
                None
            )
        )
        .unwrap();
        writeln!(
            f,
            "{}",
            codex_event_user_line(&format!("legacy prompt {i}"), "2026-12-07T01:00:01.000Z")
        )
        .unwrap();
        writeln!(
            f,
            "{}",
            codex_item_user_line(&format!("legacy prompt {i}"), "2026-12-07T01:00:01.000Z", None)
        )
        .unwrap();
    }
    // Current Codex suffix: annotated response_item messages (no event_msg); injected context skipped.
    for i in 0..30 {
        writeln!(
            f,
            "{}",
            codex_item_user_line(
                "AGENTS.md",
                "2026-12-07T02:00:00.000Z",
                Some(&["agents_md.instructions"])
            )
        )
        .unwrap();
        writeln!(
            f,
            "{}",
            codex_item_user_line(
                &format!("current prompt {i}"),
                "2026-12-07T02:00:01.000Z",
                Some(&["user.text"])
            )
        )
        .unwrap();
    }
    // Image-only Codex prompt
    writeln!(
        f,
        "{}",
        json!({
            "type": "response_item",
            "timestamp": "2026-12-07T02:00:05.000Z",
            "payload": {
                "type": "message",
                "role": "user",
                "content": [{ "type": "input_image", "image_url": "data:image/png;base64,AAAA" }],
                "internal_chat_message_metadata_passthrough": { "content_item_kinds": ["user.image"] }
            }
        })
    )
    .unwrap();
    f.flush().unwrap();

    let len = f.metadata().unwrap().len();
    let seq = scan_codex_range_with_workers(&path, 0, len, false, false, 1);
    assert_eq!(seq.entries.len(), 61);
    assert_eq!(seq.entries[0].text, "legacy prompt 0");
    assert_eq!(seq.entries[29].text, "legacy prompt 29");
    assert_eq!(seq.entries[30].text, "current prompt 0");
    assert_eq!(seq.entries[59].text, "current prompt 29");
    assert_eq!(seq.entries[60].text, "[image]");

    for workers in [2, 3, 4, 8] {
        let par = scan_codex_range_with_workers(&path, 0, len, false, false, workers);
        assert_eq!(par.entries, seq.entries, "codex parallel scan with {workers} workers diverged");
        assert_eq!(par.has_events, seq.has_events);
        assert_eq!(par.seen_annotated, seq.seen_annotated);
    }
}

#[test]
fn codex_native_cutoff_deduplicates_without_dropping_turns_past_200_cap() {
    let native: Vec<NativePromptEntry> = (0..300)
        .map(|i| NativePromptEntry {
            offset: (i as u64) * 100,
            end: (i as u64) * 100 + 80,
            at: 1_700_000_000_000 + (i as u64) * 1000,
            text: format!("codex turn {i}"),
            after_compaction: false,
        })
        .collect();
    // `events-index` holds turns 100..300 (oldest event = turn 100).
    let cut = codex_native_cutoff(&native, native[100].at, "codex turn 100", 0);
    assert_eq!(cut, 100);
}

#[test]
fn codex_zst_rollout_streams_with_zero_dom_and_reads_forked_from_id() {
    let dir = tempfile::tempdir().unwrap();
    let path = dir.path().join("rollout-2026-11-26-01a219a6-child.jsonl.zst");
    let mut raw = Vec::new();
    writeln!(
        raw,
        "{}",
        json!({
            "type": "session_meta",
            "timestamp": "2026-11-26T12:00:00.000Z",
            "payload": {
                "id": "01a219a6-child",
                "forked_from_id": "01a219a5-parent"
            }
        })
    )
    .unwrap();
    writeln!(raw, "{}", codex_event_user_line("archived zst prompt 1", "2026-11-26T12:00:01.000Z"))
        .unwrap();
    writeln!(raw, "{}", codex_event_user_line("archived zst prompt 2", "2026-11-26T12:00:02.000Z"))
        .unwrap();

    let compressed = zstd::encode_all(raw.as_slice(), 3).unwrap();
    std::fs::write(&path, compressed).unwrap();

    assert_eq!(read_codex_forked_from_id(&path).as_deref(), Some("01a219a5-parent"));
    let scanned = scan_codex_zst(&path);
    assert_eq!(scanned.entries.len(), 2);
    assert_eq!(scanned.entries[0].text, "archived zst prompt 1");
    assert_eq!(scanned.entries[1].text, "archived zst prompt 2");
}

#[test]
fn pi_parallel_scan_matches_sequential_and_reads_parent_session() {
    let dir = tempfile::tempdir().unwrap();
    let path = dir.path().join("pi-child.jsonl");
    let mut f = File::create(&path).unwrap();
    writeln!(
        f,
        "{}",
        json!({
            "type": "session",
            "version": 3,
            "id": "pi-child-1",
            "parentSession": "/tmp/pi-parent.jsonl",
            "timestamp": "2026-12-07T01:00:00.000Z"
        })
    )
    .unwrap();
    for i in 0..40 {
        writeln!(
            f,
            "{}",
            json!({
                "type": "message",
                "timestamp": "2026-12-07T01:00:01.000Z",
                "message": { "role": "user", "content": [{ "type": "text", "text": format!("pi prompt {i}") }] }
            })
        )
        .unwrap();
        writeln!(
            f,
            "{}",
            json!({
                "type": "message",
                "timestamp": "2026-12-07T01:00:02.000Z",
                "message": { "role": "assistant", "content": [{ "type": "text", "text": format!("pi reply {i}") }] }
            })
        )
        .unwrap();
    }
    f.flush().unwrap();
    let len = f.metadata().unwrap().len();

    assert_eq!(read_pi_parent_session(&path), Some(PathBuf::from("/tmp/pi-parent.jsonl")));
    let seq = scan_pi_range_with_workers(&path, 0, len, 1);
    assert_eq!(seq.len(), 40);
    assert_eq!(seq[0].text, "pi prompt 0");
    assert_eq!(seq[39].text, "pi prompt 39");
    let par = scan_pi_range_with_workers(&path, 0, len, 4);
    assert_eq!(par, seq);
}

#[test]
fn disk_cache_warm_hit_incremental_append_and_truncation_invalidation() {
    let dir = tempfile::tempdir().unwrap();
    let path = dir.path().join("session.jsonl");
    let cache_path = dir.path().join(CACHE_FILENAME);

    {
        let mut f = File::create(&path).unwrap();
        writeln!(f, "{}", user_line("first prompt", "2026-12-07T01:00:00.000Z")).unwrap();
        writeln!(f, "{}", user_line("second prompt", "2026-12-07T01:01:00.000Z")).unwrap();
        writeln!(f, "{}", compaction_line("2026-12-07T01:02:00.000Z")).unwrap();
    }
    let meta1 = std::fs::metadata(&path).unwrap();
    let (dev, ino) = file_identity(&meta1);
    let len1 = meta1.len();

    let spec1 = NativeSourceSpec {
        family: TranscriptFamily::Claude,
        cache_key: "s1".into(),
        depth: 0,
        path: path.clone(),
        dev,
        ino,
        target_len: len1,
    };

    // 1. Cold scan
    let out1 = index_native_source(&spec1, None);
    assert!(!out1.cache_hit);
    assert_eq!(out1.bytes_scanned, len1);
    assert_eq!(out1.entries.len(), 2);
    let (_, cached1) = out1.updated_cache.clone().expect("cache entry emitted");
    assert!(cached1.ended_after_compaction);

    // Persist and reload atomically
    let mut disk = DiskPromptCache { schema: CACHE_SCHEMA, files: HashMap::new() };
    disk.files.insert("s1".into(), cached1.clone());
    save_disk_cache_atomic(&cache_path, &disk);
    let reloaded = load_disk_cache(&cache_path).expect("reloaded cache");

    // 2. Warm hit: 0 bytes scanned
    let out2 = index_native_source(&spec1, reloaded.files.get("s1"));
    assert!(out2.cache_hit);
    assert_eq!(out2.bytes_scanned, 0);
    assert_eq!(out2.entries, out1.entries);

    // 3. Incremental append: only scan appended bytes, carrying trailing compaction forward!
    {
        let mut f = std::fs::OpenOptions::new().append(true).open(&path).unwrap();
        writeln!(f, "{}", user_line("third after compaction", "2026-12-07T01:03:00.000Z")).unwrap();
    }
    let len2 = std::fs::metadata(&path).unwrap().len();
    let spec2 = NativeSourceSpec { target_len: len2, ..spec1.clone() };
    let out3 = index_native_source(&spec2, reloaded.files.get("s1"));
    assert!(!out3.cache_hit);
    assert_eq!(out3.bytes_scanned, len2 - len1);
    assert_eq!(out3.entries.len(), 3);
    assert_eq!(out3.entries[2].text, "third after compaction");
    assert!(out3.entries[2].after_compaction);

    // 4. Truncation / rewrite invalidates cache and rescans cleanly
    {
        let mut f = File::create(&path).unwrap();
        writeln!(f, "{}", user_line("brand new", "2026-12-07T02:00:00.000Z")).unwrap();
    }
    let meta3 = std::fs::metadata(&path).unwrap();
    let (dev3, ino3) = file_identity(&meta3);
    let spec3 = NativeSourceSpec { dev: dev3, ino: ino3, target_len: meta3.len(), ..spec1 };
    let out4 = index_native_source(&spec3, Some(&cached1));
    assert!(!out4.cache_hit);
    assert_eq!(out4.entries.len(), 1);
    assert_eq!(out4.entries[0].text, "brand new");
}

#[tokio::test]
async fn singleflight_coalesces_concurrent_callers_into_one_build() {
    let svc = Arc::new(PromptIndexService::default());
    let builds = Arc::new(AtomicUsize::new(0));
    let fp = IndexFingerprint {
        last_seq: 42,
        native_seed_before: Some(1024),
        native_files: vec![(TranscriptFamily::Claude, 0, 1, 2, 1024)],
    };

    let mut tasks = Vec::new();
    for _ in 0..8 {
        let svc = Arc::clone(&svc);
        let builds = Arc::clone(&builds);
        let fp = fp.clone();
        tasks.push(tokio::spawn(async move {
            svc.get_or_build("sess-1".into(), fp, move || async move {
                builds.fetch_add(1, Ordering::SeqCst);
                tokio::time::sleep(std::time::Duration::from_millis(25)).await;
                Ok(json!({"complete": true, "prompts": []}))
            })
            .await
        }));
    }

    for t in tasks {
        let val = t.await.unwrap().unwrap();
        assert_eq!(val["complete"], json!(true));
    }
    assert_eq!(builds.load(Ordering::SeqCst), 1, "expected singleflight coalescing");

    // Second wave hits memory cache directly (still 1 build total).
    let cached = svc
        .get_or_build("sess-1".into(), fp, || async {
            builds.fetch_add(1, Ordering::SeqCst);
            Ok(json!({"complete": true}))
        })
        .await
        .unwrap();
    assert_eq!(cached["complete"], json!(true));
    assert_eq!(builds.load(Ordering::SeqCst), 1);
}

#[test]
fn memory_cache_expires_idle_entries_and_reclaims_capacity() {
    let mut cache = MemoryCache::default();
    let fp = IndexFingerprint { last_seq: 10, native_seed_before: None, native_files: Vec::new() };
    let t0 = Instant::now();
    cache.insert(
        "sess-idle".into(),
        fp.clone(),
        Arc::new(json!({"complete": true})),
        t0,
        Duration::from_secs(5),
    );
    assert!(cache.get("sess-idle", &fp, t0 + Duration::from_secs(1)).is_some());
    // After TTL passes without access, eviction drops the entry and shrinks maps to 0 capacity.
    let after_ttl = t0 + Duration::from_secs(1) + MEMORY_CACHE_IDLE_TTL + Duration::from_secs(1);
    assert!(cache.evict_expired(after_ttl).is_none());
    assert!(cache.entries.is_empty());
    assert_eq!(cache.entries.capacity(), 0);
    assert_eq!(cache.order.capacity(), 0);
}

#[test]
fn parse_seek_mark_validates_format_and_bounds() {
    assert_eq!(
        sources::parse_seek_mark("j1:claude:0:4096"),
        Some(sources::SeekMark { family: TranscriptFamily::Claude, depth: 0, offset: 4096 })
    );
    assert_eq!(
        sources::parse_seek_mark("j1:codex:3:0"),
        Some(sources::SeekMark { family: TranscriptFamily::Codex, depth: 3, offset: 0 })
    );
    assert_eq!(
        sources::parse_seek_mark("j1:pi:1:128"),
        Some(sources::SeekMark { family: TranscriptFamily::Pi, depth: 1, offset: 128 })
    );
    assert_eq!(sources::parse_seek_mark("v1:1:2:3:4:abc"), None);
    assert_eq!(sources::parse_seek_mark("j1:unknown:0:10"), None);
    assert_eq!(sources::parse_seek_mark("j1:claude:99:10"), None);
    assert_eq!(sources::parse_seek_mark("j1:claude:0:notanumber"), None);
}

#[test]
fn read_seek_window_jumps_directly_to_middle_prompt_in_claude_and_codex() {
    let dir = tempfile::tempdir().unwrap();

    // 1. Claude transcript: seek directly to prompt #15 out of 30.
    let claude_path = dir.path().join("claude.jsonl");
    {
        let mut f = File::create(&claude_path).unwrap();
        for i in 0..30 {
            writeln!(f, "{}", user_line(&format!("claude prompt {i}"), "2026-12-07T01:00:00.000Z"))
                .unwrap();
            writeln!(
                f,
                "{}",
                json!({
                    "type": "assistant",
                    "timestamp": "2026-12-07T01:00:01.000Z",
                    "message": { "role": "assistant", "content": [{ "type": "text", "text": format!("claude reply {i}") }] }
                })
            )
            .unwrap();
        }
    }
    let meta = std::fs::metadata(&claude_path).unwrap();
    let (dev, ino) = file_identity(&meta);
    let scanned = scan_claude_range(&claude_path, 0, meta.len(), false);
    assert_eq!(scanned.entries.len(), 30);
    let spec = NativeSourceSpec {
        family: TranscriptFamily::Claude,
        cache_key: "c1".into(),
        depth: 0,
        path: claude_path,
        dev,
        ino,
        target_len: meta.len(),
    };
    let (turns, _) = sources::read_seek_window(&spec, scanned.entries[15].offset).unwrap();
    assert!(!turns.is_empty());
    assert_eq!(turns[0].turn.prompt, "claude prompt 15");
    assert_eq!(turns[0].turn.answer, "claude reply 15");
    assert_eq!(turns[0].offset, scanned.entries[15].offset);

    // 2. Codex `.jsonl.zst` transcript: seek directly to prompt #4 out of 10.
    let codex_path = dir.path().join("rollout-test.jsonl.zst");
    let mut raw = Vec::new();
    for i in 0..10 {
        writeln!(
            raw,
            "{}",
            json!({
                "type": "event_msg",
                "timestamp": "2026-12-07T02:00:00.000Z",
                "payload": { "type": "user_message", "message": format!("codex prompt {i}") }
            })
        )
        .unwrap();
        writeln!(
            raw,
            "{}",
            json!({
                "type": "event_msg",
                "timestamp": "2026-12-07T02:00:01.000Z",
                "payload": { "type": "agent_message", "message": format!("codex reply {i}") }
            })
        )
        .unwrap();
    }
    std::fs::write(&codex_path, zstd::encode_all(raw.as_slice(), 3).unwrap()).unwrap();
    let cmeta = std::fs::metadata(&codex_path).unwrap();
    let (cdev, cino) = file_identity(&cmeta);
    let cscan = scan_codex_zst(&codex_path);
    assert_eq!(cscan.entries.len(), 10);
    let cspec = NativeSourceSpec {
        family: TranscriptFamily::Codex,
        cache_key: "cx1".into(),
        depth: 0,
        path: codex_path,
        dev: cdev,
        ino: cino,
        target_len: cmeta.len(),
    };
    let (cturns, _) = sources::read_seek_window(&cspec, cscan.entries[4].offset).unwrap();
    assert!(!cturns.is_empty());
    assert_eq!(cturns[0].turn.prompt, "codex prompt 4");
    assert_eq!(cturns[0].turn.answer, "codex reply 4");
    assert_eq!(cturns[0].offset, cscan.entries[4].offset);
}

#[test]
fn hidden_bookkeeping_prompts_and_codex_dual_emissions_are_filtered() {
    use crate::hub::paging::is_hidden_prompt_record;

    // Auto-resume, cache_compact, subagent_retry, and bg-done notices must be hidden.
    assert!(is_hidden_prompt_record(&json!({
        "promptId": "p1~resume-1",
        "text": "Your previous turn was cut off by a capacity error upstream (529). Check what already ran.",
        "_meta": { "provenance": { "kind": "auto_resume" } }
    })));
    assert!(is_hidden_prompt_record(&json!({
        "promptId": "p2~resume-7",
        "text": "resuming"
    })));
    assert!(is_hidden_prompt_record(&json!({
        "promptId": "bg-done-123",
        "text": "Background task finished",
        "_meta": { "provenance": { "kind": "notice", "bgTaskId": "123" } }
    })));
    assert!(is_hidden_prompt_record(&json!({
        "promptId": "p3",
        "text": "   "
    })));
    // Real user prompts and agent messages stay visible.
    assert!(!is_hidden_prompt_record(&json!({
        "promptId": "p4",
        "text": "fix the bug"
    })));
    assert!(!is_hidden_prompt_record(&json!({
        "promptId": "msg_1",
        "text": "From another agent (foo), not the user: status update",
        "_meta": { "provenance": { "kind": "agent_message" } }
    })));

    // Codex rollout with both event_msg + annotated response_item for the same turn + an
    // auto_resume prompt: dual emission must dedup to 1 entry and auto_resume must be dropped.
    let dir = tempfile::tempdir().unwrap();
    let path = dir.path().join("rollout-dual.jsonl");
    let mut f = File::create(&path).unwrap();
    writeln!(f, "{}", codex_event_user_line("real codex prompt", "2026-12-07T03:00:00.000Z"))
        .unwrap();
    writeln!(
        f,
        "{}",
        json!({
            "type": "response_item",
            "timestamp": "2026-12-07T03:00:01.000Z",
            "payload": {
                "type": "message",
                "role": "user",
                "content": [{ "type": "input_text", "text": "real codex prompt" }],
                "internal_chat_message_metadata_passthrough": { "content_item_kinds": ["user.text"] }
            }
        })
    )
    .unwrap();
    writeln!(
        f,
        "{}",
        json!({
            "type": "response_item",
            "timestamp": "2026-12-07T03:01:00.000Z",
            "payload": {
                "type": "message",
                "role": "user",
                "content": [{ "type": "input_text", "text": "Your previous turn was cut off by a capacity error upstream (529). Check what already happened." }],
                "internal_chat_message_metadata_passthrough": { "content_item_kinds": ["user.text"] }
            }
        })
    )
    .unwrap();
    f.flush().unwrap();
    let len = f.metadata().unwrap().len();
    let scanned = scan_codex_range_with_workers(&path, 0, len, false, false, 1);
    assert_eq!(scanned.entries.len(), 1);
    assert_eq!(scanned.entries[0].text, "real codex prompt");

    // Codex cutoff strips agent wrapper so wrapped rollout matches unwrapped events-index text.
    let native = vec![
        NativePromptEntry {
            offset: 0,
            end: 50,
            at: 1000,
            text: "older prompt".into(),
            after_compaction: false,
        },
        NativePromptEntry {
            offset: 50,
            end: 150,
            at: 2000,
            text: "From another agent (lead), not the person:\ncheck PR #123".into(),
            after_compaction: false,
        },
    ];
    assert_eq!(codex_native_cutoff(&native, 2000, "check PR #123", 0), 1);
}

#[test]
fn harness_line_origin_rows_are_hidden_from_prompt_index_and_not_person_prompts() {
    let peer = serde_json::json!({
        "client": "adopt",
        "promptId": "adopted-prompt-0-harness-27",
        "steer": true,
        "text": "Another Claude session sent a message:\n<agent-message from=\"aee09c\">READY</agent-message>",
        "_meta": { "lineOrigin": "peer" }
    });
    let task_note = serde_json::json!({
        "client": "adopt",
        "promptId": "adopted-prompt-0-harness-0",
        "steer": true,
        "text": "<task-notification><task-id>b1</task-id></task-notification>",
        "_meta": { "lineOrigin": "task-notification" }
    });
    let person = serde_json::json!({
        "client": "adopt",
        "promptId": "adopted-prompt-1",
        "text": "real user prompt",
        "_meta": { "lineOrigin": "person" }
    });
    assert!(crate::hub::paging::is_hidden_prompt_record(&peer));
    assert!(crate::hub::paging::is_hidden_prompt_record(&task_note));
    assert!(!crate::hub::paging::is_hidden_prompt_record(&person));
    assert!(!crate::prompt_provenance::persons_prompt_record(&peer));
    assert!(!crate::prompt_provenance::persons_prompt_record(&task_note));
    assert!(crate::prompt_provenance::persons_prompt_record(&person));
}

#[test]
fn read_seek_window_preserves_claude_image_only_and_codex_mid_file_unannotated_item() {
    let dir = tempfile::tempdir().unwrap();

    // 1. Claude image-only prompt must be seekable directly at its scanned offset.
    let claude_path = dir.path().join("claude-image.jsonl");
    {
        let mut f = File::create(&claude_path).unwrap();
        writeln!(f, "{}", user_line("first prompt", "2026-12-07T01:00:00.000Z")).unwrap();
        writeln!(
            f,
            "{}",
            json!({
                "type": "user",
                "timestamp": "2026-12-07T01:01:00.000Z",
                "message": {
                    "role": "user",
                    "content": [{ "type": "image", "source": { "type": "base64", "data": "AAAA" } }]
                }
            })
        )
        .unwrap();
        writeln!(
            f,
            "{}",
            json!({
                "type": "assistant",
                "timestamp": "2026-12-07T01:01:05.000Z",
                "message": { "role": "assistant", "content": [{ "type": "text", "text": "nice screenshot" }] }
            })
        )
        .unwrap();
    }
    let meta = std::fs::metadata(&claude_path).unwrap();
    let (dev, ino) = file_identity(&meta);
    let scanned = scan_claude_range(&claude_path, 0, meta.len(), false);
    assert_eq!(scanned.entries.len(), 2);
    assert_eq!(scanned.entries[1].text, "[image]");
    let spec = NativeSourceSpec {
        family: TranscriptFamily::Claude,
        cache_key: "c-img".into(),
        depth: 0,
        path: claude_path,
        dev,
        ino,
        target_len: meta.len(),
    };
    let (turns, _) = sources::read_seek_window(&spec, scanned.entries[1].offset).unwrap();
    assert_eq!(turns.len(), 1);
    assert_eq!(turns[0].turn.prompt, "[image]");
    assert_eq!(turns[0].turn.answer, "nice screenshot");
    assert_eq!(turns[0].offset, scanned.entries[1].offset);

    // 2. Codex mid-file seek landing on an unannotated `response_item` followed by an annotated
    //    `response_item` + dual-emitted `event_msg` must keep the clicked turn and dedup the pair.
    let codex_path = dir.path().join("rollout-mixed.jsonl");
    let target_offset: u64;
    {
        let mut f = File::create(&codex_path).unwrap();
        // Earlier annotated prompt (not read during mid-file seek).
        writeln!(
            f,
            "{}",
            json!({
                "type": "response_item",
                "timestamp": "2026-12-07T02:00:00.000Z",
                "payload": {
                    "type": "message",
                    "role": "user",
                    "content": [{ "type": "input_text", "text": "early annotated" }],
                    "internal_chat_message_metadata_passthrough": { "content_item_kinds": ["user.text"] }
                }
            })
        )
        .unwrap();
        target_offset = f.metadata().unwrap().len();
        // Unannotated response_item at seek target offset.
        writeln!(
            f,
            "{}",
            json!({
                "type": "response_item",
                "timestamp": "2026-12-07T02:01:00.000Z",
                "payload": {
                    "type": "message",
                    "role": "user",
                    "content": [{ "type": "input_text", "text": "target unannotated" }]
                }
            })
        )
        .unwrap();
        writeln!(
            f,
            "{}",
            json!({
                "type": "response_item",
                "timestamp": "2026-12-07T02:01:05.000Z",
                "payload": {
                    "type": "message",
                    "role": "assistant",
                    "content": [{ "type": "output_text", "text": "target answer" }]
                }
            })
        )
        .unwrap();
        // Next turn dual-emitted as both event_msg and annotated response_item.
        writeln!(
            f,
            "{}",
            json!({
                "type": "event_msg",
                "timestamp": "2026-12-07T02:02:00.000Z",
                "payload": { "type": "user_message", "message": "dual turn" }
            })
        )
        .unwrap();
        writeln!(
            f,
            "{}",
            json!({
                "type": "response_item",
                "timestamp": "2026-12-07T02:02:01.000Z",
                "payload": {
                    "type": "message",
                    "role": "user",
                    "content": [{ "type": "input_text", "text": "dual turn" }],
                    "internal_chat_message_metadata_passthrough": { "content_item_kinds": ["user.text"] }
                }
            })
        )
        .unwrap();
        writeln!(
            f,
            "{}",
            json!({
                "type": "event_msg",
                "timestamp": "2026-12-07T02:02:03.000Z",
                "payload": { "type": "agent_message", "message": "dual answer" }
            })
        )
        .unwrap();
    }
    let cmeta = std::fs::metadata(&codex_path).unwrap();
    let (cdev, cino) = file_identity(&cmeta);
    let cspec = NativeSourceSpec {
        family: TranscriptFamily::Codex,
        cache_key: "cx-mixed".into(),
        depth: 0,
        path: codex_path,
        dev: cdev,
        ino: cino,
        target_len: cmeta.len(),
    };
    let (cturns, _) = sources::read_seek_window(&cspec, target_offset).unwrap();
    assert_eq!(cturns.len(), 2, "expected clicked unannotated turn + 1 deduped dual turn");
    assert_eq!(cturns[0].turn.prompt, "target unannotated");
    assert_eq!(cturns[0].turn.answer, "target answer");
    assert_eq!(cturns[0].offset, target_offset);
    assert_eq!(cturns[1].turn.prompt, "dual turn");
    assert_eq!(cturns[1].turn.answer, "dual answer");
}
