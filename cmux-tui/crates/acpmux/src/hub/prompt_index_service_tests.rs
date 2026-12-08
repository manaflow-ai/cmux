use super::*;
use std::io::Write;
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
            // Must NOT be dropped by SIMD pre-filter even though prose mentions tool_result!
            "why did the tool_result parser fail on line 42?"
        } else {
            &format!("user prompt number {i} with unicode café 日本語")
        };
        writeln!(f, "{}", user_line(prompt, "2026-12-07T01:00:01.000Z")).unwrap();
        // Heavy noise between prompts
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

    let seq = scan_native_range_with_workers(&path, 0, len, false, 1);
    assert_eq!(seq.entries.len(), 80);
    assert_eq!(seq.entries[10].text, "why did the tool_result parser fail on line 42?");
    assert!(seq.entries[25].after_compaction);
    assert!(seq.entries[55].after_compaction);
    assert!(!seq.entries[24].after_compaction);
    assert!(!seq.entries[26].after_compaction);

    for workers in [2, 3, 4, 7, 8] {
        let par = scan_native_range_with_workers(&path, 0, len, false, workers);
        assert_eq!(
            par.entries, seq.entries,
            "parallel scan with {workers} workers diverged from sequential scan"
        );
        assert_eq!(par.trailing_compaction, seq.trailing_compaction);
    }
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
        native_files: vec![(0, 1, 2, 1024)],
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
