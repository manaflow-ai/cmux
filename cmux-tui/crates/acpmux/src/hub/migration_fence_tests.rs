use super::*;
use crate::config::Config;
use std::sync::Arc;

fn make_record(seq: u64, dir: &str, kind: &str, msg: Value) -> EventRecord {
    serde_json::from_value(json!({
        "seq": seq, "at": seq.saturating_mul(10), "dir": dir, "kind": kind, "msg": msg,
    }))
    .unwrap()
}

fn memory_hub_with_session(id: &str) -> (Arc<Hub>, Arc<Session>) {
    let cfg: Config = serde_json::from_value(json!({"store": {"mode": "memory"}})).unwrap();
    let store = crate::store::open(&cfg.store, std::path::Path::new("/nonexistent")).unwrap();
    let meta: crate::store::SessionMeta = serde_json::from_value(json!({
        "schema": crate::store::META_SCHEMA, "id": id, "name": id, "harness": "claude",
        "family": "claude", "cwd": "/w", "status": "idle", "createdAt": 1, "updatedAt": 1,
    }))
    .unwrap();
    store.save(&meta).unwrap();
    let hub = Hub::new(cfg, store);
    let session = hub.resolve(id).unwrap();
    (hub, session)
}

#[test]
fn epoch_fence_is_monotonic_saturates_and_rejects_stale_zombies() {
    let fence = OwnershipEpochFence::default();
    assert_eq!(fence.current(), 0);
    assert_eq!(fence.validate_epoch(0), Ok(0));
    assert_eq!(fence.advance_epoch(5), Ok(5));
    assert_eq!(fence.advance_epoch(5), Ok(5));
    assert_eq!(fence.validate_epoch(6), Ok(5));
    let stale = StaleEpochError { current_epoch: 5, incoming_epoch: 4 };
    assert_eq!(fence.validate_epoch(4), Err(stale));
    assert_eq!(fence.advance_epoch(4), Err(stale));
    assert_eq!(fence.bump_epoch(), Some(6));
    assert_eq!(fence.current(), 6);

    let max_fence = OwnershipEpochFence::new(u64::MAX);
    assert_eq!(max_fence.bump_epoch(), None, "u64::MAX must saturate fail-closed");
    assert_eq!(max_fence.current(), u64::MAX);
    assert!(max_fence.validate_epoch(u64::MAX - 1).is_err());
    assert_eq!(max_fence.validate_epoch(u64::MAX), Ok(u64::MAX));
}

#[test]
fn epoch_fence_handles_concurrent_advances_and_validations() {
    let fence = Arc::new(OwnershipEpochFence::new(1));
    let mut handles = Vec::new();
    for t in 0..8u64 {
        let f = Arc::clone(&fence);
        handles.push(std::thread::spawn(move || {
            for step in 1..=100u64 {
                let _ = f.advance_epoch(step.saturating_mul(8).saturating_add(t));
                assert!(f.current() >= 1);
                assert!(f.validate_epoch(0).is_err());
            }
        }));
    }
    for h in handles {
        h.join().unwrap();
    }
    assert_eq!(fence.current(), 807);
    assert!(fence.validate_epoch(806).is_err());
}

#[test]
fn delta_sync_in_sync_partial_tail_hash_mismatch_and_pruned() {
    let events = vec![
        make_record(1, "mux", "turn_started", json!({"turnId": "t1"})),
        make_record(2, "in", "agent_message_chunk", json!({"text": "hello"})),
        make_record(3, "mux", "turn_result", json!({"status": "completed"})),
    ];
    let first_only: Vec<EventRecord> = events.iter().take(1).cloned().collect();
    let h1 = chain_hash_of(&first_only);
    let h3 = chain_hash_of(&events);

    match compute_delta(&events, &DeltaSyncCursor { after_seq: 3, after_hash: h3.clone() }) {
        DeltaResult::InSync { head_seq: 3, head_hash } => assert_eq!(head_hash, h3),
        other => panic!("expected InSync, got {other:?}"),
    }
    match compute_delta(&events, &DeltaSyncCursor { after_seq: 1, after_hash: h1 }) {
        DeltaResult::Delta { from_seq: 2, events: delta, head_seq: 3, head_hash } => {
            assert_eq!(head_hash, h3);
            let seqs: Vec<u64> = delta.iter().map(|e| e.seq).collect();
            assert_eq!(seqs, vec![2, 3]);
        }
        other => panic!("expected Delta, got {other:?}"),
    }
    match compute_delta(
        &events,
        &DeltaSyncCursor { after_seq: 1, after_hash: "deadbeef".repeat(8) },
    ) {
        DeltaResult::ResetRequired {
            reason: DeltaResetReason::HashMismatch, head_seq: 3, ..
        } => {}
        other => panic!("expected HashMismatch reset, got {other:?}"),
    }
    let pruned = vec![
        make_record(5, "mux", "turn_started", json!({"turnId": "t2"})),
        make_record(6, "mux", "turn_result", json!({"status": "completed"})),
    ];
    let pruned_first: Vec<EventRecord> = pruned.iter().take(1).cloned().collect();
    match compute_delta(
        &pruned,
        &DeltaSyncCursor { after_seq: 5, after_hash: chain_hash_of(&pruned_first) },
    ) {
        DeltaResult::ResetRequired { reason: DeltaResetReason::Pruned, head_seq: 6, .. } => {}
        other => panic!("expected Pruned reset, got {other:?}"),
    }
    match compute_delta(&[], &DeltaSyncCursor { after_seq: 0, after_hash: GENESIS_HASH.into() }) {
        DeltaResult::InSync { head_seq: 0, head_hash } => assert_eq!(head_hash, GENESIS_HASH),
        other => panic!("expected empty InSync, got {other:?}"),
    }
    match compute_delta(&[], &DeltaSyncCursor { after_seq: 2, after_hash: GENESIS_HASH.into() }) {
        DeltaResult::ResetRequired { reason: DeltaResetReason::Pruned, head_seq: 0, .. } => {}
        other => panic!("expected empty Pruned reset, got {other:?}"),
    }
}

#[test]
fn hub_fenced_append_and_delta_events_integration() {
    let (hub, session) = memory_hub_with_session("mig-1");
    assert_eq!(hub.ownership_epoch(), 0);
    hub.advance_ownership_epoch(3).unwrap();
    assert_eq!(hub.ownership_epoch(), 3);

    let err = hub.append_fenced(&session, "mux", "note", json!({"n": 1}), 2).unwrap_err();
    assert_eq!(err, StaleEpochError { current_epoch: 3, incoming_epoch: 2 });
    let rpc_err = err.into_rpc_error();
    assert_eq!(rpc_err.data.as_ref().map(|d| &d["reason"]), Some(&json!("stale_ownership_epoch")));
    assert!(hub.events(&session.id, 0, 10).unwrap().is_empty());

    hub.append_fenced(&session, "mux", "note", json!({"n": 1}), 3).unwrap();
    let after_one = chain_hash_of(&hub.events(&session.id, 0, 10).unwrap());
    hub.append_fenced(&session, "mux", "note", json!({"n": 2}), 3).unwrap();

    match hub
        .delta_events(&session.id, &DeltaSyncCursor { after_seq: 1, after_hash: after_one })
        .unwrap()
    {
        DeltaResult::Delta { from_seq: 2, events, head_seq: 2, .. } => {
            assert_eq!(events.len(), 1);
            assert_eq!(events.first().map(|e| &e.msg["n"]), Some(&json!(2)));
        }
        other => panic!("expected Delta from Hub::delta_events, got {other:?}"),
    }
}
