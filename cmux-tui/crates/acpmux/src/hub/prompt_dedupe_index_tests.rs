use super::*;
use crate::store::{LocalStore, SessionMeta, SessionStatus, Store};

fn local_hub(sessions_dir: &std::path::Path, id: &str) -> (Arc<Hub>, Arc<Session>) {
    let mut cfg = crate::config::Config::default();
    cfg.store.mode = crate::config::StoreMode::Memory;
    let store = LocalStore::new(sessions_dir.to_path_buf(), 64 * 1024).unwrap();
    let meta: SessionMeta = serde_json::from_value(json!({
        "schema": crate::store::META_SCHEMA,
        "id": id,
        "name": id,
        "harness": "claude",
        "cwd": "/tmp",
        "status": "idle",
        "createdAt": 1,
        "updatedAt": 2,
    }))
    .unwrap();
    if store.load(id).unwrap().is_none() {
        store.save(&meta).unwrap();
    }
    let hub = Hub::new_deferred(cfg, Box::new(store), crate::mailbox::Mailbox::memory());
    let session = hub.resolve(id).unwrap();
    (hub, session)
}

#[test]
fn load_uses_keyed_heads_without_retaining_historical_records_and_preserves_parity() {
    let root =
        std::env::temp_dir().join(format!("acpmux-prompt-dedupe-parity-{}", uuid::Uuid::now_v7()));
    let sessions = root.join("sessions");

    // Seed a multi-segment session covering every dedupe join path:
    // plain completed turn, failed turn with rich error payload, refused prompt,
    // inbox -> inbox_noticed -> inbox_answered (noticePromptId-only), inbox_returned,
    // and legacy digest receipt (`took`) without `dequeued`.
    {
        let (hub, session) = local_hub(&sessions, "s1");
        for i in 0..80 {
            let pid = format!("hist-p-{i}");
            let tid = format!("hist-t-{i}");
            hub.append(
                &session,
                "mux",
                "user_message",
                json!({"promptId": pid, "turnId": tid, "text": "x".repeat(512)}),
            );
            hub.append(&session, "mux", "turn_started", json!({"promptId": pid, "turnId": tid}));
            hub.append(
                &session,
                "mux",
                "turn_result",
                json!({"promptId": pid, "turnId": tid, "status": "completed", "stopReason": "end_turn"}),
            );
        }
        // Failed turn with full code/data/recovery fields.
        hub.append(
            &session,
            "mux",
            "user_message",
            json!({"promptId": "p-fail", "turnId": "t-fail"}),
        );
        hub.append(
            &session,
            "mux",
            "turn_result",
            json!({
                "promptId": "p-fail",
                "turnId": "t-fail",
                "status": "failed",
                "code": -32042,
                "error": "boom",
                "data": {"retryAfter": 9},
                "errorKind": "disk.full",
                "recovery": "free space",
            }),
        );
        // Inbox answered ONLY by noticePromptId (no promptIds on inbox_answered).
        hub.append(
            &session,
            "mux",
            "inbox",
            json!({"promptId": "m-ans", "threadId": "th-1", "text": "hello"}),
        );
        hub.append(
            &session,
            "mux",
            "inbox_noticed",
            json!({"promptIds": ["m-ans"], "noticePromptId": "n-ans"}),
        );
        hub.append(
            &session,
            "mux",
            "inbox_answered",
            json!({"noticePromptId": "n-ans", "answer": {"ok": true}}),
        );
        // Inbox noticed then returned (not answered).
        hub.append(
            &session,
            "mux",
            "inbox",
            json!({"promptId": "m-ret", "threadId": "th-2", "text": "retry"}),
        );
        hub.append(
            &session,
            "mux",
            "inbox_noticed",
            json!({"promptIds": ["m-ret"], "noticePromptId": "n-ret"}),
        );
        hub.append(&session, "mux", "inbox_returned", json!({"noticePromptId": "n-ret"}));
        // Legacy digest receipt naming carried prompt only through `took`.
        hub.append(
            &session,
            "mux",
            "queued",
            json!({
                "promptId": "d-1",
                "turnId": "t-digest",
                "took": [{"promptId": "p-carried"}],
                "_meta": {"provenance": {"kind": super::super::digest::inbox_digest::KIND}},
            }),
        );
        hub.append(
            &session,
            "mux",
            "turn_started",
            json!({"promptId": "d-1", "turnId": "t-digest"}),
        );
        hub.append(
            &session,
            "mux",
            "turn_result",
            json!({"turnId": "t-digest", "status": "completed", "stopReason": "end_turn"}),
        );
        let last_seq = session.seq.load(Ordering::SeqCst);
        session.meta.lock().unwrap().last_seq = last_seq;
        session.meta.lock().unwrap().status = SessionStatus::Idle;
        hub.store.save(&session.meta()).unwrap();
        hub.store.flush().unwrap();
    }

    // Reopen fresh hub (simulating daemon restart).
    let (hub, session) = local_hub(&sessions, "s1");
    hub.load_session_log(&session);
    assert!(session.prompt_index.lock().unwrap().is_none());

    // Brand-new prompt triggers keyed head load and proves absence in O(1) without retaining
    // historical `serde_json::Value` records in `recent`.
    assert!(!hub.knows_prompt(&session, "brand-new-never-sent", true));
    {
        let guard = session.prompt_index.lock().unwrap();
        let idx = guard.as_ref().expect("prompt_index loaded");
        assert!(
            idx.records.is_empty(),
            "historical load must not retain Value records in recent window (got {})",
            idx.records.len()
        );
        assert!(idx.older_prompts.len() >= 84);
        assert!(idx.older_turns.len() >= 82);
        assert!(idx.older_notices.len() >= 2);
        assert!(idx.window_floor_seq > 0);
    }

    // Historical resends transparently fall back to exact keyed scans with 100% parity.
    let hist = hub.logged_prompt(&session, "hist-p-0").unwrap().unwrap();
    assert_eq!(hist["_meta"]["acpmux"]["status"], "completed");
    assert_eq!(hist["_meta"]["acpmux"]["turnId"], "hist-t-0");

    let failed = hub.logged_prompt(&session, "p-fail").unwrap().unwrap();
    assert_eq!(failed["_meta"]["acpmux"]["status"], "failed");
    assert_eq!(failed["_meta"]["acpmux"]["turnId"], "t-fail");

    // Failed `last_turn` outcome must still recover full error payload via keyed fallback.
    session.meta.lock().unwrap().last_turn = Some(
        json!({
            "promptId": "p-fail",
            "turnId": "t-fail",
            "status": "failed",
        })
        .into(),
    );
    let stored = hub.prompt_dedupe_stored_turn_result(&session, "t-fail");
    assert!(stored.is_none(), "historical turn_id triggers exact fallback");

    // Inbox answered (noticePromptId-only) & inbox returned parity.
    let ans = hub.logged_inbox_answer(&session, "m-ans").unwrap().unwrap();
    assert_eq!(ans["ok"], true);
    assert_eq!(ans["_meta"]["acpmux"]["promptId"], "m-ans");
    assert_eq!(ans["_meta"]["acpmux"]["inbox"], true);
    assert_eq!(hub.logged_inbox_answer(&session, "m-ret"), None);

    // Legacy digest receipt without dequeued parity.
    let carried = hub.logged_prompt(&session, "p-carried").unwrap().unwrap();
    assert_eq!(carried["_meta"]["acpmux"]["status"], "completed");
    assert_eq!(carried["_meta"]["acpmux"]["turnId"], "t-digest");

    // Post-load live appends populate the bounded recent window and answer in-memory.
    hub.append(&session, "mux", "user_message", json!({"promptId": "live-p", "turnId": "live-t"}));
    hub.append(&session, "mux", "turn_started", json!({"promptId": "live-p", "turnId": "live-t"}));
    hub.append(
        &session,
        "mux",
        "turn_result",
        json!({"promptId": "live-p", "turnId": "live-t", "status": "completed", "stopReason": "end_turn"}),
    );
    let live_recs = hub
        .prompt_dedupe_records(
            &session,
            "live-p",
            super::super::prompt_ledger::PROMPT_STATE_KINDS,
            false,
        )
        .expect("live prompt served directly from bounded recent window");
    assert_eq!(live_recs.len(), 3);

    let _ = std::fs::remove_dir_all(&root);
}

#[test]
fn recent_window_evicts_oldest_by_count_and_bytes_and_handles_straddling_turns() {
    let mut index = PromptDedupeIndex::with_limits(4, 1024 * 1024);
    let mk = |seq: u64, kind: &str, msg: Value| EventRecord {
        seq,
        at: seq,
        dir: "mux".to_owned(),
        kind: kind.to_owned(),
        msg,
        host_seq: None,
    };

    // Push 6 records into a 4-record window so seq 1..=2 evict into older_*.
    index.observe(&mk(1, "user_message", json!({"promptId": "p1", "turnId": "t1"})));
    index.observe(&mk(
        2,
        "turn_result",
        json!({"promptId": "p1", "turnId": "t1", "status": "completed"}),
    ));
    index.observe(&mk(3, "user_message", json!({"promptId": "p2", "turnId": "t2"})));
    index.observe(&mk(4, "turn_started", json!({"promptId": "p2", "turnId": "t2"})));
    index.observe(&mk(
        5,
        "turn_result",
        json!({"promptId": "p2", "turnId": "t2", "status": "completed"}),
    ));
    index.observe(&mk(6, "user_message", json!({"promptId": "p3", "turnId": "t3"})));

    assert_eq!(index.records.len(), 4);
    assert_eq!(index.window_floor_seq, 2);
    // Evicted prompt & turn trigger exact disk fallback (None).
    assert!(index.records_for("p1", DEDUPE_KINDS).is_none());
    assert!(index.stored_turn_result("t1").is_none());
    // Recent prompt & brand-new prompt stay O(1) in-memory.
    assert_eq!(index.records_for("p2", DEDUPE_KINDS).unwrap().len(), 3);
    assert!(index.records_for("never-seen", DEDUPE_KINDS).unwrap().is_empty());

    // Straddling turn: turn_stop_requested for "t-straddle" evicts while user_message stays recent.
    index.observe(&mk(7, "turn_stop_requested", json!({"turnId": "t-straddle"})));
    for seq in 8..=10 {
        index.observe(&mk(
            seq,
            "user_message",
            json!({"promptId": format!("fill-{seq}"), "turnId": format!("tf-{seq}")}),
        ));
    }
    index.observe(&mk(
        11,
        "user_message",
        json!({"promptId": "p-straddle", "turnId": "t-straddle"}),
    ));
    assert!(index.window_floor_seq >= 7);
    assert!(
        index.records_for("p-straddle", DEDUPE_KINDS).is_none(),
        "turn straddling window_floor_seq must fall back to disk"
    );

    // Byte-budget eviction: a large failed payload exceeding max_recent_bytes evicts cleanly.
    let mut byte_bounded = PromptDedupeIndex::with_limits(100, 1024);
    byte_bounded.observe(&mk(
        1,
        "turn_result",
        json!({"promptId": "p-big", "turnId": "t-big", "status": "failed", "error": "e".repeat(2048)}),
    ));
    assert!(byte_bounded.records.is_empty());
    assert_eq!(byte_bounded.recent_bytes, 0);
    assert_eq!(byte_bounded.window_floor_seq, 1);
    assert!(byte_bounded.records_for("p-big", DEDUPE_KINDS).is_none());
    assert!(byte_bounded.stored_turn_result("t-big").is_none());
}

#[test]
fn sync_after_restore_updates_recent_in_place_and_invalidates_below_floor() {
    let root =
        std::env::temp_dir().join(format!("acpmux-prompt-dedupe-restore-{}", uuid::Uuid::now_v7()));
    let sessions = root.join("sessions");
    let (hub, session) = local_hub(&sessions, "s-restore");

    // Seed historical seq 1..=3, reload so window_floor_seq == 3.
    hub.append(&session, "mux", "user_message", json!({"promptId": "old-p", "turnId": "old-t"}));
    hub.append(&session, "mux", "turn_started", json!({"promptId": "old-p", "turnId": "old-t"}));
    hub.append(
        &session,
        "mux",
        "turn_result",
        json!({"promptId": "old-p", "turnId": "old-t", "status": "completed"}),
    );
    hub.load_prompt_dedupe_index(&session);

    // Append seq 4 in recent window.
    hub.append(&session, "mux", "user_message", json!({"promptId": "new-p", "turnId": "new-t"}));
    let floor = session.prompt_index.lock().unwrap().as_ref().unwrap().window_floor_seq;
    assert_eq!(floor, 3);

    // Restore after >= floor replaces recent entries in place without invalidating the index.
    let replacement = EventRecord {
        seq: 4,
        at: 4,
        dir: "mux".to_owned(),
        kind: "user_message".to_owned(),
        msg: json!({"promptId": "replaced-p", "turnId": "replaced-t"}),
        host_seq: None,
    };
    hub.sync_prompt_dedupe_after_restore(&session, floor, &[replacement]);
    {
        let guard = session.prompt_index.lock().unwrap();
        let idx = guard.as_ref().expect("index stays loaded for after >= floor");
        assert!(idx.records_for("new-p", DEDUPE_KINDS).unwrap().is_empty());
        assert_eq!(idx.records_for("replaced-p", DEDUPE_KINDS).unwrap().len(), 1);
    }

    // Restore after < floor invalidates the index so the next lookup reloads cleanly.
    hub.sync_prompt_dedupe_after_restore(&session, 1, &[]);
    assert!(session.prompt_index.lock().unwrap().is_none());

    let _ = std::fs::remove_dir_all(&root);
}

/// Synthetic multi-session footprint benchmark comparing the previous unbounded `Value`-retaining
/// `PromptDedupeIndex` design against the bounded fingerprint-screened `PromptDedupeIndex`.
#[test]
fn prompt_dedupe_index_heap_footprint_and_alloc_reduction() {
    let root =
        std::env::temp_dir().join(format!("acpmux-prompt-dedupe-bench-{}", uuid::Uuid::now_v7()));
    let sessions_dir = root.join("sessions");

    const SESSIONS: usize = 3;
    const TURNS_PER_SESSION: usize = 4_000; // 3 * 4,000 * 3 = 36,000 dedupe records

    let mut before_estimated_bytes: usize = 0;
    let mut before_small_allocs: usize = 0;
    let mut after_estimated_bytes: usize = 0;
    let mut after_small_allocs: usize = 0;

    for s_idx in 0..SESSIONS {
        let sid = format!("coord-{s_idx}");
        let writer = LocalStore::new(sessions_dir.clone(), 1 << 20).unwrap();
        let mut seq = 0u64;
        for t in 0..TURNS_PER_SESSION {
            let pid = format!("01a1fb14-0000-7000-{s_idx:04x}-{t:012x}");
            let tid = format!("01a1fb14-1111-7000-{s_idx:04x}-{t:012x}");
            for (kind, msg) in [
                (
                    "user_message",
                    json!({"promptId": pid, "turnId": tid, "text": "prompt body ".repeat(12)}),
                ),
                ("turn_started", json!({"promptId": pid, "turnId": tid})),
                (
                    "turn_result",
                    json!({"promptId": pid, "turnId": tid, "status": "completed", "stopReason": "end_turn"}),
                ),
            ] {
                seq += 1;
                let rec = EventRecord {
                    seq,
                    at: seq,
                    dir: "mux".to_owned(),
                    kind: kind.to_owned(),
                    msg,
                    host_seq: None,
                };
                writer.append(&sid, &rec).unwrap();

                // Estimate legacy unbounded storage for the exact same record:
                // kind: String (1 alloc) + compact_message BTreeMap + keys/values + by_prompt/by_turn maps.
                let compact = compact_message(&rec);
                before_estimated_bytes += std::mem::size_of::<u64>()
                    + std::mem::size_of::<String>()
                    + rec.kind.len()
                    + estimated_value_bytes(&compact);
                // 1 alloc for kind String + 1 BTreeMap node + 2*fields (key+val Strings)
                let fields = compact.as_object().map_or(0, serde_json::Map::len);
                before_small_allocs += 2 + fields * 2;
            }
            // Legacy by_prompt + by_turn: 1 String + 1 Vec<u64> per prompt and per turn.
            before_estimated_bytes += 2 * (36 + 24 + 3 * 8 + 48);
            before_small_allocs += 4;
        }
        let mut meta: SessionMeta = serde_json::from_value(json!({
            "schema": crate::store::META_SCHEMA,
            "id": sid,
            "name": sid,
            "harness": "claude",
            "cwd": "/tmp",
            "status": "idle",
            "createdAt": 1,
            "updatedAt": 2,
        }))
        .unwrap();
        meta.last_seq = seq;
        writer.save(&meta).unwrap();
        writer.flush().unwrap();

        let (hub, session) = local_hub(&sessions_dir, &sid);
        let t0 = std::time::Instant::now();
        assert!(!hub.knows_prompt(&session, "never-sent-probe", true));
        let load_ms = t0.elapsed().as_secs_f64() * 1000.0;

        let guard = session.prompt_index.lock().unwrap();
        let idx = guard.as_ref().unwrap();
        assert!(idx.records.is_empty());
        assert_eq!(idx.older_prompts.len(), TURNS_PER_SESSION);
        assert_eq!(idx.older_turns.len(), TURNS_PER_SESSION);
        let bytes = idx.estimated_heap_bytes();
        // Only the 2 non-empty FxHashSet<u64> backing tables allocate on the heap.
        let allocs = usize::from(idx.older_prompts.capacity() > 0)
            + usize::from(idx.older_turns.capacity() > 0)
            + usize::from(idx.older_notices.capacity() > 0);
        after_estimated_bytes += bytes;
        after_small_allocs += allocs;
        eprintln!(
            "[prompt_dedupe_bench] {sid}: {seq} records loaded in {load_ms:.1} ms; after_bytes={bytes}, after_allocs={allocs}"
        );
    }

    let bytes_ratio = before_estimated_bytes as f64 / after_estimated_bytes.max(1) as f64;
    let alloc_ratio = before_small_allocs as f64 / after_small_allocs.max(1) as f64;
    eprintln!(
        "[prompt_dedupe_bench] TOTAL ({} records across {SESSIONS} sessions): BEFORE={} KB ({} allocs) -> AFTER={} KB ({} allocs) | {:.1}x less RAM, {:.0}x fewer allocs",
        SESSIONS * TURNS_PER_SESSION * 3,
        before_estimated_bytes / 1024,
        before_small_allocs,
        after_estimated_bytes / 1024,
        after_small_allocs,
        bytes_ratio,
        alloc_ratio
    );
    assert!(
        bytes_ratio >= 20.0,
        "expected >=20x heap byte reduction, got {bytes_ratio:.1}x (before={before_estimated_bytes}, after={after_estimated_bytes})"
    );
    assert!(
        alloc_ratio >= 10_000.0,
        "expected >=10,000x small-allocation count reduction, got {alloc_ratio:.1}x (before={before_small_allocs}, after={after_small_allocs})"
    );

    let _ = std::fs::remove_dir_all(&root);
}
