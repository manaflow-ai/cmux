use super::*;
use crate::config::Config;
use crate::store::{MemoryStore, SessionMeta, Store, StoreOps};
use std::sync::atomic::AtomicUsize;
use std::sync::{Arc, Barrier};
use std::thread;

fn make_event(seq: u64, text: &str) -> EventRecord {
    serde_json::from_value(json!({
        "seq": seq,
        "at": seq.saturating_mul(10),
        "dir": "in",
        "kind": "agent_message_chunk",
        "msg": {"text": text},
    }))
    .expect("valid test event record")
}

fn test_hub_with_sessions(ids: &[&str]) -> (Arc<Hub>, Vec<Arc<Session>>) {
    let store = MemoryStore::default();
    for id in ids {
        let meta: SessionMeta = serde_json::from_value(json!({
            "schema": crate::store::META_SCHEMA,
            "id": id,
            "name": id,
            "harness": "fake",
            "cwd": "/tmp",
            "status": "idle",
            "createdAt": 1,
            "updatedAt": 1,
            "lastSeq": 0,
            "eventCount": 0,
        }))
        .expect("valid session meta");
        store.save(&meta).expect("save test session meta");
    }
    let mut cfg = Config::default();
    cfg.store.mode = crate::config::StoreMode::Memory;
    let hub = Hub::new(cfg, Box::new(store));
    let sessions = ids.iter().map(|id| hub.resolve(id).expect("session loaded")).collect();
    (hub, sessions)
}

#[test]
fn session_epoch_fence_is_per_session_monotonic_and_fail_closed() {
    let (hub, sessions) = test_hub_with_sessions(&["s1", "s2"]);
    let s1 = sessions.first().expect("s1");
    let s2 = sessions.get(1).expect("s2");

    assert_eq!(hub.session_ownership_epoch(s1), Ok(0));
    assert_eq!(hub.advance_session_ownership_epoch(s1, 5), Ok(5));
    assert_eq!(hub.advance_session_ownership_epoch(s1, 5), Ok(5));
    assert_eq!(hub.session_ownership_epoch(s1), Ok(5));
    assert_eq!(s1.bump_ownership_epoch(), 6);
    assert_eq!(hub.session_ownership_epoch(s1), Ok(6));
    assert_eq!(hub.session_ownership_epoch(s2), Ok(0));

    assert_eq!(
        hub.validate_session_ownership_epoch(s1, 5),
        Err(EpochFenceError::Stale(StaleEpochError { current_epoch: 6, incoming_epoch: 5 }))
    );
    assert_eq!(
        hub.advance_session_ownership_epoch(s1, 3),
        Err(EpochFenceError::Stale(StaleEpochError { current_epoch: 6, incoming_epoch: 3 }))
    );

    assert_eq!(hub.advance_session_ownership_epoch(s1, u64::MAX), Ok(u64::MAX));
    assert_eq!(hub.bump_session_ownership_epoch(s1), Err(EpochFenceError::Saturated));
    assert_eq!(s1.bump_ownership_epoch(), u64::MAX);
    assert_eq!(hub.session_ownership_epoch(s1), Ok(u64::MAX));

    s2.invalidate_ownership_epoch();
    assert_eq!(hub.session_ownership_epoch(s2), Err(EpochFenceError::Invalid));
    assert_eq!(hub.validate_session_ownership_epoch(s2, 0), Err(EpochFenceError::Invalid));
    assert_eq!(hub.advance_session_ownership_epoch(s2, 1), Err(EpochFenceError::Invalid));
    assert_eq!(hub.bump_session_ownership_epoch(s2), Err(EpochFenceError::Invalid));
    let err = hub
        .append_fenced(s2, "in", "agent_message_chunk", json!({"text": "blocked"}), 1)
        .expect_err("invalid ownership epoch must block appends");
    assert_eq!(err, EpochFenceError::Invalid);
}

#[test]
fn append_fenced_linearizes_with_epoch_advance_no_toctou() {
    let (hub, sessions) = test_hub_with_sessions(&["s1"]);
    let session = Arc::clone(sessions.first().expect("s1"));
    assert_eq!(hub.advance_session_ownership_epoch(&session, 1), Ok(1));

    let barrier = Arc::new(Barrier::new(5));
    let mut handles = Vec::new();
    for worker in 0..4u64 {
        let h = Arc::clone(&hub);
        let s = Arc::clone(&session);
        let b = Arc::clone(&barrier);
        handles.push(thread::spawn(move || {
            b.wait();
            for i in 0..64u64 {
                let _ = h.append_fenced(
                    &s,
                    "in",
                    "agent_message_chunk",
                    json!({"epoch": 1, "worker": worker, "i": i}),
                    1,
                );
            }
        }));
    }

    let adv_hub = Arc::clone(&hub);
    let adv_session = Arc::clone(&session);
    let adv_barrier = Arc::clone(&barrier);
    let advancer = thread::spawn(move || {
        adv_barrier.wait();
        thread::yield_now();
        assert_eq!(adv_session.bump_ownership_epoch(), 2);
        adv_hub
            .append_fenced(
                &adv_session,
                "in",
                "agent_message_chunk",
                json!({"epoch": 2, "marker": "after_advance"}),
                2,
            )
            .expect("epoch 2 append succeeds")
            .seq
    });

    for handle in handles {
        handle.join().expect("writer thread");
    }
    let marker_seq = advancer.join().expect("advancer thread");

    let records = hub.events(&session.id, 0, usize::MAX).expect("read persisted events");
    for rec in &records {
        if rec.seq > marker_seq {
            let rec_epoch = rec.msg.get("epoch").and_then(Value::as_u64).unwrap_or(0);
            assert!(
                rec_epoch >= 2,
                "stale epoch-{rec_epoch} record committed at seq {} after epoch-2 marker at seq {marker_seq}",
                rec.seq
            );
        }
    }
}

#[test]
fn compute_delta_page_handles_sync_tamper_prune_and_oversized() {
    let events = vec![make_event(1, "a"), make_event(2, "b"), make_event(3, "c")];
    let head_hex = chain_hash_of(&events);
    let head_bytes = parse_hex_digest(&head_hex).expect("hex");

    let res = compute_delta_page(
        &events,
        &DeltaSyncCursor { after_seq: 3, after_hash: head_bytes },
        10,
        super::super::paging::DEFAULT_PAGE_BYTES,
    );
    assert!(
        matches!(res, DeltaResult::InSync { head_seq: 3, ref head_hash } if head_hash == &head_hex)
    );

    let mut bad = head_bytes;
    if let Some(first) = bad.first_mut() {
        *first ^= 0xff;
    }
    let res = compute_delta_page(
        &events,
        &DeltaSyncCursor { after_seq: 3, after_hash: bad },
        10,
        super::super::paging::DEFAULT_PAGE_BYTES,
    );
    assert!(matches!(
        res,
        DeltaResult::ResetRequired { reason: DeltaResetReason::HashMismatch, head_seq: 3, .. }
    ));

    let pruned = vec![make_event(2, "b"), make_event(3, "c")];
    let res = compute_delta_page(
        &pruned,
        &DeltaSyncCursor { after_seq: 0, after_hash: GENESIS_DIGEST },
        10,
        super::super::paging::DEFAULT_PAGE_BYTES,
    );
    assert!(matches!(
        res,
        DeltaResult::ResetRequired { reason: DeltaResetReason::Pruned, head_seq: 3, .. }
    ));

    let huge_text = "x".repeat(super::super::paging::MAX_RECORD_BYTES.saturating_add(64));
    let huge = vec![make_event(1, &huge_text)];
    let res = compute_delta_page(
        &huge,
        &DeltaSyncCursor { after_seq: 0, after_hash: GENESIS_DIGEST },
        10,
        super::super::paging::DEFAULT_PAGE_BYTES,
    );
    assert!(matches!(
        res,
        DeltaResult::ResetRequired { reason: DeltaResetReason::Oversized, head_seq: 1, .. }
    ));
}

#[test]
fn hub_delta_events_page_paginates_with_page_hash_max_bytes_and_cache() {
    let (hub, sessions) = test_hub_with_sessions(&["s1"]);
    let session = sessions.first().expect("s1");
    for i in 1..=5u64 {
        let payload = format!("chunk-{i}-{}", "a".repeat(256));
        hub.append(session, "in", "agent_message_chunk", json!({"text": payload}));
    }

    let mut cursor = DeltaSyncCursor { after_seq: 0, after_hash: GENESIS_DIGEST };
    let mut collected = Vec::new();
    let expected_head;
    loop {
        let page = hub
            .delta_events_page(session, &cursor, 2, super::super::paging::DEFAULT_PAGE_BYTES)
            .expect("delta page");
        match page.result {
            DeltaResult::Delta {
                events,
                page_through,
                page_hash,
                head_seq,
                head_hash,
                has_more,
                ..
            } => {
                assert_eq!(head_seq, 5);
                if has_more {
                    assert_ne!(page_hash, head_hash);
                } else {
                    assert_eq!(page_through, 5);
                    assert_eq!(page_hash, head_hash);
                }
                collected.extend(events.iter().map(|e| e.seq));
                cursor = DeltaSyncCursor {
                    after_seq: page_through,
                    after_hash: parse_hex_digest(&page_hash).expect("valid page_hash"),
                };
                if !has_more {
                    expected_head = head_hash;
                    break;
                }
            }
            other => panic!("expected Delta page, got {other:?}"),
        }
    }
    assert_eq!(collected, vec![1, 2, 3, 4, 5]);

    let rebuilds_before = hub.delta_hashes.full_rebuilds.load(Ordering::Relaxed);
    let hits_before = hub.delta_hashes.cache_hits.load(Ordering::Relaxed);
    let sync = hub
        .delta_events_page(session, &cursor, 10, super::super::paging::DEFAULT_PAGE_BYTES)
        .expect("in_sync poll");
    assert!(
        matches!(sync.result, DeltaResult::InSync { head_seq: 5, ref head_hash } if head_hash == &expected_head)
    );
    assert_eq!(hub.delta_hashes.full_rebuilds.load(Ordering::Relaxed), rebuilds_before);
    assert_eq!(hub.delta_hashes.cache_hits.load(Ordering::Relaxed), hits_before.saturating_add(1));

    let small_res = hub
        .delta_events_page(
            session,
            &DeltaSyncCursor { after_seq: 0, after_hash: GENESIS_DIGEST },
            100,
            400,
        )
        .expect("byte-bounded page");
    match small_res.result {
        DeltaResult::Delta { events, page_through, page_hash, head_hash, has_more, .. } => {
            assert_eq!(events.len(), 1);
            assert_eq!(page_through, 1);
            assert!(has_more);
            assert_ne!(page_hash, head_hash);
        }
        other => panic!("expected byte-bounded Delta, got {other:?}"),
    }

    hub.append(session, "in", "agent_message_chunk", json!({"text": "chunk-6"}));
    hub.append(session, "in", "agent_message_chunk", json!({"text": "chunk-7"}));
    let inc_before = hub.delta_hashes.incremental_advances.load(Ordering::Relaxed);
    let tail = hub
        .delta_events_page(session, &cursor, 10, super::super::paging::DEFAULT_PAGE_BYTES)
        .expect("incremental tail");
    match tail.result {
        DeltaResult::Delta { from_seq, events, page_through, has_more, head_seq, .. } => {
            assert_eq!(from_seq, 6);
            assert_eq!(events.len(), 2);
            assert_eq!(page_through, 7);
            assert_eq!(head_seq, 7);
            assert!(!has_more);
        }
        other => panic!("expected incremental Delta, got {other:?}"),
    }
    assert_eq!(hub.delta_hashes.full_rebuilds.load(Ordering::Relaxed), rebuilds_before);
    assert_eq!(
        hub.delta_hashes.incremental_advances.load(Ordering::Relaxed),
        inc_before.saturating_add(1)
    );

    // Zero-copy Arc hit + no-regress put + stamp invalidation.
    let mut newer = SessionHashState::empty(Some(1));
    newer.push_record(&make_event(1, "a"));
    newer.push_record(&make_event(2, "b"));
    let mut older = SessionHashState::empty(Some(1));
    older.push_record(&make_event(1, "a"));
    hub.delta_hashes.put("stamp-test", Arc::new(newer));
    hub.delta_hashes.put("stamp-test", Arc::new(older));
    let hit1 = hub.delta_hashes.get_if_valid("stamp-test", 1, 2).expect("hit 1");
    let hit2 = hub.delta_hashes.get_if_valid("stamp-test", 1, 2).expect("hit 2");
    assert_eq!(hit1.head_seq, 2);
    assert!(Arc::ptr_eq(&hit1, &hit2));
    assert!(hub.delta_hashes.get_if_valid("stamp-test", 2, 2).is_none());
}

#[test]
fn delta_hash_cache_invalidates_on_local_store_log_stamp_bump() {
    let dir = tempfile::tempdir().expect("tempdir");
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt as _;
        std::fs::set_permissions(dir.path(), std::fs::Permissions::from_mode(0o700))
            .expect("chmod 700");
    }
    let mut cfg = Config::default();
    cfg.store.mode = crate::config::StoreMode::Local;
    let store = Box::new(
        crate::store::LocalStore::new(dir.path().to_path_buf(), 1 << 20).expect("local store"),
    );
    let meta: SessionMeta = serde_json::from_value(json!({
        "schema": crate::store::META_SCHEMA,
        "id": "disk-s1",
        "name": "disk-s1",
        "harness": "fake",
        "cwd": "/tmp",
        "status": "idle",
        "createdAt": 1,
        "updatedAt": 1,
        "lastSeq": 0,
        "eventCount": 0,
    }))
    .expect("valid meta");
    store.save(&meta).expect("save meta");
    let hub = Hub::new(cfg, store);
    let session = hub.resolve("disk-s1").expect("resolve disk session");
    hub.append(&session, "in", "agent_message_chunk", json!({"text": "one"}));

    let cursor = DeltaSyncCursor { after_seq: 0, after_hash: GENESIS_DIGEST };
    let first = hub
        .delta_events_page(&session, &cursor, 10, super::super::paging::DEFAULT_PAGE_BYTES)
        .expect("first disk poll");
    assert_eq!(first.log_stamp, Some(0));
    assert_eq!(hub.delta_hashes.full_rebuilds.load(Ordering::Relaxed), 1);

    hub.store.bump_log_stamp(&session.id, 1).expect("bump disk log_stamp");
    let second = hub
        .delta_events_page(&session, &cursor, 10, super::super::paging::DEFAULT_PAGE_BYTES)
        .expect("poll after bump");
    assert_eq!(second.log_stamp, Some(1));
    assert_eq!(hub.delta_hashes.full_rebuilds.load(Ordering::Relaxed), 2);
}

struct StampRacingStore {
    inner: MemoryStore,
    stamp: Arc<AtomicU64>,
    remaining_races: Arc<AtomicUsize>,
}

impl StoreOps for StampRacingStore {}
impl Store for StampRacingStore {
    fn list(&self) -> Result<Vec<SessionMeta>> {
        self.inner.list()
    }
    fn load(&self, id: &str) -> Result<Option<SessionMeta>> {
        self.inner.load(id)
    }
    fn save(&self, meta: &SessionMeta) -> Result<()> {
        self.inner.save(meta)
    }
    fn append(&self, id: &str, record: &EventRecord) -> Result<()> {
        self.inner.append(id, record)
    }
    fn events(&self, id: &str, after: u64, limit: usize) -> Result<Vec<EventRecord>> {
        self.inner.events(id, after, limit)
    }
    fn delete(&self, id: &str) -> Result<()> {
        self.inner.delete(id)
    }
    fn log_stamp(&self, _id: &str) -> Result<u64> {
        Ok(self.stamp.load(Ordering::SeqCst))
    }
    fn scan(&self, id: &str, after: u64, visit: &mut dyn FnMut(EventRecord) -> bool) -> Result<()> {
        self.inner.scan(id, after, visit)?;
        if self
            .remaining_races
            .fetch_update(Ordering::SeqCst, Ordering::SeqCst, |n| n.checked_sub(1))
            .is_ok()
        {
            self.stamp.fetch_add(1, Ordering::SeqCst);
        }
        Ok(())
    }
}

#[test]
fn delta_events_page_retries_once_on_log_stamp_race_and_fails_closed_when_persistent() {
    let make_racing_hub = || {
        let inner = MemoryStore::default();
        let meta: SessionMeta = serde_json::from_value(json!({
            "schema": crate::store::META_SCHEMA,
            "id": "race-s1",
            "name": "race-s1",
            "harness": "fake",
            "cwd": "/tmp",
            "status": "idle",
            "createdAt": 1,
            "updatedAt": 1,
            "lastSeq": 0,
            "eventCount": 0,
        }))
        .expect("valid meta");
        inner.save(&meta).expect("save meta");
        let stamp = Arc::new(AtomicU64::new(10));
        let races = Arc::new(AtomicUsize::new(0));
        let store = StampRacingStore {
            inner,
            stamp: Arc::clone(&stamp),
            remaining_races: Arc::clone(&races),
        };
        let mut cfg = Config::default();
        cfg.store.mode = crate::config::StoreMode::Memory;
        let hub = Hub::new(cfg, Box::new(store));
        let session = hub.resolve("race-s1").expect("resolve");
        hub.append(&session, "in", "agent_message_chunk", json!({"text": "m1"}));
        hub.append(&session, "in", "agent_message_chunk", json!({"text": "m2"}));
        (hub, session, stamp, races)
    };

    // Single mid-flight stamp bump during delta_events_page: retries cleanly and returns post-bump stamp.
    let (hub, session, stamp, races) = make_racing_hub();
    races.store(1, Ordering::SeqCst);
    let cursor = DeltaSyncCursor { after_seq: 0, after_hash: GENESIS_DIGEST };
    let page = hub
        .delta_events_page(&session, &cursor, 10, super::super::paging::DEFAULT_PAGE_BYTES)
        .expect("retried delta page");
    assert_eq!(stamp.load(Ordering::SeqCst), 11);
    assert_eq!(page.log_stamp, Some(11));
    assert!(matches!(page.result, DeltaResult::Delta { page_through: 2, head_seq: 2, .. }));

    // Continuous mid-flight stamp racing across both attempts: fails closed (no torn hash).
    let (hub2, session2, stamp2, races2) = make_racing_hub();
    races2.store(10, Ordering::SeqCst);
    let page2 = hub2
        .delta_events_page(&session2, &cursor, 10, super::super::paging::DEFAULT_PAGE_BYTES)
        .expect("fail-closed racing page");
    assert!(stamp2.load(Ordering::SeqCst) >= 12);
    assert!(matches!(
        page2.result,
        DeltaResult::ResetRequired { reason: DeltaResetReason::Pruned, .. }
    ));
}

#[test]
fn deferred_unloaded_session_fails_closed_for_sync_epoch_and_append_fenced() {
    let store = MemoryStore::default();
    let meta: SessionMeta = serde_json::from_value(json!({
        "schema": crate::store::META_SCHEMA,
        "id": "def-s1",
        "name": "def-s1",
        "harness": "fake",
        "cwd": "/tmp",
        "status": "idle",
        "createdAt": 1,
        "updatedAt": 1,
        "lastSeq": 1,
        "eventCount": 1,
    }))
    .expect("valid meta");
    store.save(&meta).expect("save meta");
    let transfer_ev: EventRecord = serde_json::from_value(json!({
        "seq": 1,
        "at": 10,
        "dir": "mux",
        "kind": "transferred_in",
        "msg": {"epoch": 7},
    }))
    .expect("transfer event");
    store.append("def-s1", &transfer_ev).expect("append transfer event");

    let mut cfg = Config::default();
    cfg.store.mode = crate::config::StoreMode::Memory;
    let hub = Hub::new_deferred(cfg, Box::new(store), crate::mailbox::Mailbox::memory());
    let session = hub.resolve("def-s1").expect("resolve deferred session");
    assert!(!hub.session_log_loaded(&session));

    // Sync callers must never trust unloaded epoch 0 before session_log finishes.
    assert_eq!(hub.session_ownership_epoch(&session), Err(EpochFenceError::Invalid));
    assert_eq!(hub.validate_session_ownership_epoch(&session, 0), Err(EpochFenceError::Invalid));
    assert_eq!(hub.advance_session_ownership_epoch(&session, 1), Err(EpochFenceError::Invalid));
    assert_eq!(hub.bump_session_ownership_epoch(&session), Err(EpochFenceError::Invalid));
    assert_eq!(
        hub.append_fenced(&session, "in", "agent_message_chunk", json!({"text": "stale"}), 0),
        Err(EpochFenceError::Invalid)
    );
}
