//! Steering receipts and handoffs across host adoption.

use super::*;

#[tokio::test]
async fn codex_recovery_keeps_the_prompt_id_and_classifies_the_extension_as_a_steer() {
    let mut log = hosted_log_of(0, 0);
    let extension = json!({"jsonrpc":"2.0", "id":78, "method":"_session/steering", "params":{
        "sessionId":"own", "_meta":{"steer":true,"promptId":"p-correction","steering":{"idleBehavior":"promptRequired"}}
    }});
    log.push("out", "_session/steering", extension, true);
    let (hub, root) = hub_with(1, &log).await;
    let session = hub.resolve("chat0").unwrap();
    let work = hub.open_work(&session, "inc");
    let prompt = work.steer_prompts.get("78").cloned();
    let waiting = work.steers.contains(&(json!(78), None));
    hub.shutdown_all().await;
    let _ = std::fs::remove_dir_all(&root);
    assert_eq!(prompt.as_deref(), Some("p-correction"));
    assert!(waiting);
    assert_ne!(work.prompt_request, Some(json!(78)));
}

#[tokio::test]
async fn codex_recovery_tracks_prompt_required_after_the_turn_result() {
    let mut log = hosted_log_of(0, 0);
    log.push("out", "_session/steering", json!({"jsonrpc":"2.0","id":78,"method":"_session/steering",
        "params":{"sessionId":"own","_meta":{"steer":true,"promptId":"p-late","steering":{"idleBehavior":"promptRequired"}}}}), true);
    log.end_turn(0);
    for stage in 0..3 {
        if stage == 1 {
            log.push(
                "in",
                "response",
                json!({"jsonrpc":"2.0","id":78,"result":{"outcome":"promptRequired"}}),
                true,
            );
            log.turn(1, 0);
        } else if stage == 2 {
            log.push("mux", "queued", json!({"promptId":"p-late","turnId":"t2"}), false);
        }
        let (hub, root) = hub_with(1, &log).await;
        let session = hub.resolve("chat0").unwrap();
        let work = hub.open_work(&session, "inc");
        hub.shutdown_all().await;
        let _ = std::fs::remove_dir_all(&root);
        let pending = work.late_extensions.get("78");
        assert_eq!(pending.is_some(), stage != 2);
        if let Some((_, prompt, answer)) = pending {
            assert_eq!(prompt, "p-late");
            assert_eq!(answer.is_some(), stage == 1);
        }
    }
}

#[tokio::test]
async fn antigravity_stale_handoff_on_adoption_keeps_the_last_prompt_in_charge() {
    for stop in [false, true] {
        let (hub, root) = hub_with(1, &hosted_log_of(0, 0)).await;
        let session = hub.resolve("chat0").unwrap();
        let slots = crate::hub::steer_end::adopt_handoffs(
            &session,
            "t0",
            false,
            &[(Some("p-steer-1".to_owned()), false)],
        );
        let (first, own) = tokio::sync::oneshot::channel();
        let (last, newer) = tokio::sync::oneshot::channel();
        let answer = crate::hub::hosts::turn_answer(
            own,
            vec![newer],
            session.steer_end.subscribe(),
            "t0",
            slots,
        );
        tokio::pin!(answer);
        first.send(Ok(json!({"stopReason":"end_turn","part":1}))).unwrap();
        assert!(futures::poll!(&mut answer).is_pending(), "provisional end escaped");
        if stop {
            session
                .steer_end
                .send_replace(Some(("t0".to_owned(), json!({"stopReason":"cancelled"}))));
        }
        last.send(Ok(json!({"stopReason":"end_turn","part":2}))).unwrap();
        let result = answer.await.unwrap();
        if stop {
            assert_eq!(result["stopReason"], "cancelled");
        } else {
            assert_eq!(result["part"], 2);
        }
        hub.shutdown_all().await;
        let _ = std::fs::remove_dir_all(&root);
    }
}

#[tokio::test]
async fn adopt_handoffs_preserves_steer_prompt_ids_and_skips_logged_tap_entries() {
    let root = std::env::temp_dir().join(format!("acpmux-adopt-handoff-{}", uuid::Uuid::now_v7()));
    let mut cfg = Config::default();
    cfg.store.mode = StoreMode::Local;
    let id = format!("adopt-handoff-{}", uuid::Uuid::now_v7());
    let store = crate::store::open(&cfg.store, &root).unwrap();
    let meta = json!({
        "schema": crate::store::META_SCHEMA, "id": id, "name": id, "harness": "claude",
        "cwd": "/tmp", "status": "idle", "createdAt": 1, "updatedAt": 2,
    });
    store.save(&serde_json::from_value(meta).unwrap()).unwrap();
    drop(store);
    let hub = Hub::new(cfg.clone(), crate::store::open(&cfg.store, &root).unwrap());
    let session = hub.resolve(&id).unwrap();

    // Case 1: base and steer both unanswered at adoption -> base end_turn emits steer_read for adopted steer.
    let slots = crate::hub::steer_end::adopt_handoffs(
        &session,
        "t-adopted",
        false,
        &[(Some("p-steer-adopted".to_owned()), false)],
    );
    hub.on_steer_handoff_response(&session, &json!({"stopReason": "end_turn"}));
    let reads: Vec<String> = hub
        .events(&id, 0, 100_000)
        .unwrap()
        .into_iter()
        .filter(|e| e.dir == "mux" && e.kind == "steer_read")
        .filter_map(|e| e.msg.get("promptId").and_then(Value::as_str).map(str::to_owned))
        .collect();
    assert_eq!(reads, vec!["p-steer-adopted"]);
    drop(slots);

    // Case 2: base already logged before restart, steer1 unanswered -> new steer2 enters and steer1 end_turn emits steer_read for steer2 (not duplicating steer1).
    let slots2 = crate::hub::steer_end::adopt_handoffs(
        &session,
        "t-adopted-2",
        true,
        &[(Some("p-steer-1".to_owned()), false)],
    );
    let steer2_slot = crate::hub::steer_end::HandoffSlot::new(&session, "t-adopted-2");
    steer2_slot.enter(true, Some("p-steer-2".to_owned()));
    hub.on_steer_handoff_response(&session, &json!({"stopReason": "end_turn"}));
    let reads2: Vec<String> = hub
        .events(&id, 0, 100_000)
        .unwrap()
        .into_iter()
        .filter(|e| e.dir == "mux" && e.kind == "steer_read")
        .filter(|e| e.msg.get("turnId").and_then(Value::as_str) == Some("t-adopted-2"))
        .filter_map(|e| e.msg.get("promptId").and_then(Value::as_str).map(str::to_owned))
        .collect();
    assert_eq!(reads2, vec!["p-steer-2"]);

    drop(steer2_slot);
    drop(slots2);
    hub.shutdown_all().await;
    let _ = std::fs::remove_dir_all(&root);
}
