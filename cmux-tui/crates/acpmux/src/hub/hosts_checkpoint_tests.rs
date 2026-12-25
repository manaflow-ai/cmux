#![cfg(acpmux_tests_hub)]

use super::*;
use std::sync::{Arc, atomic::Ordering};

/// A long background checkpoint fold stops at a bounded interval when its shutdown signal fires,
/// rather than holding the daemon's handoff persistence open until the whole chat is read.
#[tokio::test]
async fn a_checkpoint_fold_cancels_without_saving_after_shutdown() {
    let log = hosted_log_of(500, 2);
    let (hub, root) = hub_with(1, &log).await;
    let session = hub.resolve("chat0").unwrap();
    hub.catch_up(&session);
    let settled = hub.settled_seq(&session);
    let checks = Arc::new(std::sync::atomic::AtomicUsize::new(0));
    let signal = checks.clone();
    let (point, read) = hub.fold_checkpoint_reading_until(&session, "inc", settled, move || {
        signal.fetch_add(1, Ordering::SeqCst) > 0
    });
    assert!(point.is_none(), "a cancelled fold must not produce a checkpoint");
    assert_eq!(read, 0, "a cancelled fold must report no completed read");
    assert!(
        checks.load(Ordering::SeqCst) >= 2,
        "the fold should check again after starting: {}",
        checks.load(Ordering::SeqCst)
    );
    hub.shutdown_all().await;
    let _ = std::fs::remove_dir_all(&root);
}

/// Regression: when a long-running chat's `host_started` record lives in a sealed segment that
/// moved cold (`cold-segments/NNNNNN.zst`), host adoption without a checkpoint (e.g. a forked chat
/// or first adoption after cold migration) and checkpoint-hinted adoption must still read the cold
/// segment via `scan_heads_from` instead of silently skipping it (which left `current = false`,
/// `resumedAfter = 0`, and `work.prompt_request = None`, causing a false `outcome_unknown`:
/// "the agent host never received this turn's prompt" while the live host was still streaming).
#[tokio::test]
async fn adoption_recovers_open_turn_and_host_seq_when_host_started_is_in_a_cold_segment() {
    let mut log = Log { records: Vec::new(), host_seq: 0 };
    log.push("mux", "host_started", json!({"incarnation": "inc"}), false);
    for turn in 0..10 {
        log.turn(turn, 2);
        log.end_turn(turn);
    }
    let ckpt_split = log.records.len();
    for turn in 10..40 {
        log.turn(turn, 2);
        log.end_turn(turn);
    }
    // Open turn in the active hot segment, with an answered opening prompt and an active steer
    // (the Antigravity steer-handoff shape observed live during a daemon update restart).
    log.push(
        "mux",
        "turn_started",
        json!({"turnId": "t-live", "promptId": "p-live", "prompt": "go", "client": "cli"}),
        false,
    );
    log.push(
        "out",
        "session/prompt",
        json!({"jsonrpc": "2.0", "id": 30, "method": "session/prompt", "params": {"sessionId": "own"}}),
        true,
    );
    log.push(
        "out",
        agent_host::QUEUED_METHOD,
        json!({"jsonrpc": "2.0", "method": agent_host::QUEUED_METHOD, "params": {"receipt": 1}}),
        true,
    );
    log.push(
        "out",
        "session/prompt",
        json!({"jsonrpc": "2.0", "id": 31, "method": "session/prompt", "params": {"sessionId": "own", "_meta": {"steer": true, "promptId": "p-steer"}}}),
        true,
    );
    log.push(
        "out",
        agent_host::WRITTEN_METHOD,
        json!({"jsonrpc": "2.0", "method": agent_host::WRITTEN_METHOD, "params": {"receipt": 1, "written": true}}),
        true,
    );
    log.push(
        "in",
        "response",
        json!({"jsonrpc": "2.0", "id": 30, "result": {"stopReason": "end_turn"}}),
        true,
    );
    log.update(json!({"sessionUpdate": "agent_message_chunk", "content": {"type": "text", "text": "streaming reply"}}));
    let expected_host_seq = log.host_seq;

    let root = std::env::temp_dir().join(format!("acpmux-adopt-cold-seg-{}", uuid::Uuid::now_v7()));
    let mut cfg = Config::default();
    cfg.store.mode = StoreMode::Local;
    cfg.store.segment_bytes = 64 * 1024;
    let store = crate::store::open(&cfg.store, &root).unwrap();
    store
        .save(
            &serde_json::from_value(json!({
                "schema": crate::store::META_SCHEMA, "id": "chat0", "name": "chat0",
                "harness": "antigravity", "cwd": "/tmp", "status": "running",
                "createdAt": 1, "updatedAt": 2,
            }))
            .unwrap(),
        )
        .unwrap();
    for record in &log.records[..ckpt_split] {
        store.append("chat0", record).unwrap();
    }
    store.close_log("chat0");
    drop(store);

    let hub = Hub::new(cfg.clone(), crate::store::open(&cfg.store, &root).unwrap());
    let session = hub.resolve("chat0").unwrap();
    session.seq.store(ckpt_split as u64, Ordering::SeqCst);
    hub.catch_up(&session);
    // Capture a checkpoint inside segment 1 before subsequent turns roll it and move it cold.
    let pre_cold_point =
        hub.fold_checkpoint(&session, "inc", ckpt_split as u64).expect("checkpoint");
    for record in &log.records[ckpt_split..] {
        hub.store.append("chat0", record).unwrap();
    }
    session.seq.store(log.records.len() as u64, Ordering::SeqCst);
    hub.catch_up(&session);

    let before_state = adoption_state(&hub, &session, "inc");
    assert_eq!(hub.last_host_seq(&session, "inc"), expected_host_seq);

    // Move every sealed segment (including segment 1 containing `host_started` and `pre_cold_point`) cold.
    let mut moved = 0;
    while let Some(staged) = hub
        .store
        .stage_cold_segments("chat0", 4, crate::store::cold_segments::DEFAULT_LEVEL)
        .unwrap()
    {
        let done = hub.store.commit_cold_segments("chat0", staged).unwrap();
        assert!(done.segments > 0);
        moved += done.segments;
    }
    assert!(moved >= 2, "expected host_started segment to move cold, moved={moved}");

    // 1. Adoption with NO checkpoint (forked chat or first adoption after cold migration).
    assert_eq!(
        hub.last_host_seq(&session, "inc"),
        expected_host_seq,
        "last_host_seq must not reset to 0 when host_started is in a cold segment"
    );
    assert_eq!(adoption_state(&hub, &session, "inc"), before_state);
    let work = hub.recovery_work(&session, "inc", expected_host_seq);
    assert!(work.turn.is_some(), "open turn must be recovered");
    assert_eq!(
        work.prompt_request,
        Some(json!(30)),
        "opening prompt id must be recovered so recover_work does not emit false outcome_unknown"
    );
    assert_eq!(work.prompt_response.as_ref().and_then(|m| m.get("id")), Some(&json!(30)));
    assert_eq!(work.steers, vec![(json!(31), None)]);
    assert!(!work.receipts_unproven);

    // 2. Adoption resuming from a checkpoint whose LinePos points into a now-cold segment.
    let _ = hub.save_adoption_checkpoint(&session, pre_cold_point);
    assert_eq!(hub.last_host_seq(&session, "inc"), expected_host_seq);
    assert_eq!(adoption_state(&hub, &session, "inc"), before_state);

    hub.shutdown_all().await;
    let _ = std::fs::remove_dir_all(&root);
}
