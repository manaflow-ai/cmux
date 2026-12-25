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
        let pending = work.late_steers.get("78");
        assert_eq!(pending.is_some(), stage != 2);
        if let Some(receipt) = pending {
            let (prompt, answer) = (&receipt.1, &receipt.2);
            assert!(!receipt.3);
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
        assert!(futures_util::poll!(&mut answer).is_pending(), "provisional end escaped");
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
async fn a_text_interrupt_adopts_a_stop_before_the_cancel_reached_the_host() {
    for turn in ["t0", "other"] {
        let mut log = hosted_log_of(0, 0);
        log.push("mux", "turn_stop_requested", json!({"turnId":turn}), false);
        let (hub, root) = hub_with(1, &log).await;
        let session = hub.resolve("chat0").unwrap();
        let work = hub.open_work(&session, "inc");
        hub.shutdown_all().await;
        let _ = std::fs::remove_dir_all(&root);
        assert_eq!(work.stopped, turn == "t0");
    }
}

#[tokio::test]
async fn a_text_interrupt_adopts_the_receipt_across_internal_cancels() {
    use crate::hub::stop_cause::{StopCause, settles};
    for bare_first in [false, true] {
        for explicit in [false, true] {
            let mut log = hosted_log_of(0, 0);
            for bare in [bare_first, !bare_first] {
                let params = if bare {
                    json!({"sessionId":"own"})
                } else {
                    json!({"sessionId":"own","_meta":{"acpmux":{"yieldedTurn":"t0"}}})
                };
                log.push(
                    "out",
                    "session/cancel",
                    json!({"jsonrpc":"2.0","method":"session/cancel","params":params}),
                    true,
                );
            }
            if explicit {
                log.push("mux", "turn_stop_requested", json!({"turnId":"t0"}), false);
            }
            let (hub, root) = hub_with(1, &log).await;
            let session = hub.resolve("chat0").unwrap();
            let work = hub.open_work(&session, "inc");
            // Adoption installs the exact live turn before restoring
            // its cause. Stale receipts do not apply to another turn.
            *session.turn.lock().unwrap() = Some(crate::hub::TurnInfo {
                trigger: false,
                started_at: 1,
                client: "cli".into(),
                prompt_preview: "go".into(),
                masked_preview: "go".into(),
                turn_id: "t0".into(),
                prompt_id: "p0".into(),
                turn_seq: work.turn.as_ref().unwrap().0,
                control: crate::hub::Control::Web,
                doing: Default::default(),
                notice: false,
                persons: false,
                accepted: true,
                device: None,
            });
            work.restore_interrupt(&session, "t0");
            let settled = settles(&session, "t0");
            let cause = hub.take_stop_cause(&session, "t0", false);
            *session.turn.lock().unwrap() = None;
            hub.shutdown_all().await;
            let _ = std::fs::remove_dir_all(&root);
            assert!(settled, "{cause:?}, bare_first={bare_first}, explicit={explicit}");
            assert_eq!(
                cause,
                if explicit { StopCause::RestoredStop } else { StopCause::TextYield }
            );
        }
    }
}

#[tokio::test]
async fn a_delayed_yield_during_recovery_survives_installation_and_a_retryable_cut() {
    use crate::hub::stop_cause::{StopCause, note_interrupt, settles};
    for (receipt, explicit) in [("t0", false), ("t0", true), ("stale", false)] {
        let mut log = hosted_log_of(0, 0);
        if explicit {
            log.push("mux", "turn_stop_requested", json!({"turnId":"t0"}), false);
        }
        let (hub, root) = hub_with(1, &log).await;
        let session = hub.resolve("chat0").unwrap();
        let _restoring = ToolGap::begin(&session);
        let s = session.clone();
        crate::hub::hosts::journal::AFTER_RECOVERY_FOLD.with(|hook| {
            hook.set(Some(Box::new(move || {
                assert!(s.turn().is_none());
                note_interrupt(&s, receipt, StopCause::TextYield);
            })))
        });
        let mut work = hub.recovery_work(&session, "inc", log.host_seq);
        session.restoring_tools.lock().unwrap().take().unwrap().apply(&mut work);
        *session.turn.lock().unwrap() = Some(crate::hub::TurnInfo {
            trigger: false,
            started_at: 1,
            client: "cli".into(),
            prompt_preview: "go".into(),
            masked_preview: "go".into(),
            turn_id: "t0".into(),
            prompt_id: "p0".into(),
            turn_seq: work.turn.as_ref().unwrap().0,
            control: crate::hub::Control::Web,
            doing: Default::default(),
            notice: false,
            persons: false,
            accepted: true,
            device: None,
        });

        work.restore_interrupt(&session, "t0");
        let retry_fenced = settles(&session, "t0");
        let cause = hub.take_stop_cause(&session, "t0", false);
        *session.turn.lock().unwrap() = None;
        hub.shutdown_all().await;
        let _ = std::fs::remove_dir_all(&root);
        assert_eq!(retry_fenced, receipt == "t0");
        if explicit {
            assert_eq!(cause, StopCause::RestoredStop);
        } else if receipt == "t0" {
            assert_eq!(cause, StopCause::TextYield);
        }
    }
}

#[tokio::test]
async fn a_native_steer_refusal_survives_a_yielded_result_before_fallback_admission() {
    for before in [true, false] {
        let mut log = hosted_log_of(0, 0);
        log.push(
            "out",
            "session/prompt",
            json!({"jsonrpc":"2.0","id":78,"method":"session/prompt",
            "params":{"sessionId":"own","_meta":{"steer":true,"promptId":"p-native"}}}),
            true,
        );
        for first in [true, false] {
            if first == before {
                log.push("in","response",json!({"jsonrpc":"2.0","id":78,"error":{"code":-32602,"message":crate::claude_stdio::STEER_NO_TURN}}),true);
            } else {
                log.push("mux","turn_result",json!({"turnId":"t0","status":"cancelled","stopReason":"cancelled","textYield":true,"stopCause":"requested"}),false);
            }
        }
        for settled in [false, true] {
            if settled {
                log.push("mux", "queued", json!({"turnId":"t2","promptId":"p-native"}), false);
            }
            let (hub, root) = hub_with(1, &log).await;
            let session = hub.resolve("chat0").unwrap();
            let work = hub.open_work(&session, "inc");
            hub.shutdown_all().await;
            let _ = std::fs::remove_dir_all(&root);
            assert_eq!(
                work.late_steers.get("78").is_some_and(|receipt| receipt.1 == "p-native"
                    && receipt.2.is_some()
                    && receipt.3),
                !settled,
                "native refusal before end={before}"
            );
        }
    }
}

#[tokio::test]
async fn a_native_steer_refusal_can_be_written_after_the_turn_already_closed() {
    let mut log = hosted_log_of(0, 0);
    log.end_turn(0);
    log.push(
        "out",
        "session/prompt",
        json!({"jsonrpc":"2.0","id":78,"method":"session/prompt",
        "params":{"sessionId":"own","_meta":{"steer":true,"promptId":"late-native"}}}),
        true,
    );
    log.push("in","response",json!({"jsonrpc":"2.0","id":78,"error":{"code":-32602,"message":crate::claude_stdio::STEER_NO_TURN}}),true);
    let (hub, root) = hub_with(1, &log).await;
    let session = hub.resolve("chat0").unwrap();
    let work = hub.open_work(&session, "inc");
    hub.shutdown_all().await;
    let _ = std::fs::remove_dir_all(&root);
    assert!(work.turn.is_none());
    assert!(
        work.late_steers.get("78").is_some_and(|r| r.1 == "late-native" && r.2.is_some() && r.3)
    );
}

#[tokio::test]
async fn a_native_steer_refusal_is_rebuilt_from_the_log_across_v8() {
    let mut log = hosted_log_of(0, 0);
    log.push(
        "out",
        "session/prompt",
        json!({"jsonrpc":"2.0","id":78,"method":"session/prompt",
        "params":{"sessionId":"own","_meta":{"steer":true,"promptId":"upgrade-native"}}}),
        true,
    );
    log.end_turn(0);
    let (hub, root) = hub_with(1, &log).await;
    let session = hub.resolve("chat0").unwrap();
    hub.recovery_work(&session, "inc", u64::MAX);
    let bytes = hub.store.adoption_checkpoint("chat0").unwrap();
    let mut point: Value = serde_json::from_slice(&bytes).unwrap();
    // Version 8 retained only extension request IDs.
    point["v"] = json!(8);
    let work = point["folds"]["work"]["work"].as_object_mut().unwrap();
    let requests = work.remove("late_steers").expect("checkpointed requests");
    assert_eq!(requests["78"][1], "upgrade-native");
    work.insert("late_extensions".into(), json!({}));
    hub.store.save_adoption_checkpoint("chat0", serde_json::to_vec(&point).unwrap()).unwrap();
    let inputs = hub.fold_inputs(&session);
    assert!(
        hub.adoption_checkpoint(&session, "inc", &inputs).is_none(),
        "a version 8 checkpoint lost the native prompt"
    );
    log.push("in","response",json!({"jsonrpc":"2.0","id":78,"error":{"code":-32602,"message":crate::claude_stdio::STEER_NO_TURN}}),true);
    hub.store.append("chat0", log.records.last().unwrap()).unwrap();
    let work = hub.open_work(&session, "inc");
    hub.shutdown_all().await;
    let _ = std::fs::remove_dir_all(&root);
    assert!(
        work.late_steers.get("78").is_some_and(|r| r.1 == "upgrade-native" && r.2.is_some() && r.3)
    );
}

#[tokio::test]
async fn a_targeted_steer_stop_does_not_cancel_the_host_turn_on_adoption() {
    for id in ["only-this-steer", "p0"] {
        let mut log = hosted_log_of(0, 0);
        log.push("mux", "turn_stop_requested", json!({"turnId":"t0","promptId":id}), false);
        let (hub, root) = hub_with(1, &log).await;
        let session = hub.resolve("chat0").unwrap();
        let work = hub.open_work(&session, "inc");
        hub.shutdown_all().await;
        let _ = std::fs::remove_dir_all(&root);
        assert_eq!(work.stop_requested, id == "p0", "{id}");
        assert_eq!(work.stopped, id == "p0", "{id}");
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

#[tokio::test]
async fn adoption_does_not_apply_a_refusal_to_a_later_same_id_steer() {
    let mut log = hosted_log_of(0, 0);
    for id in [78, 79] {
        log.push("mux", "user_message", json!({"promptId":"replace","steer":true}), false);
        log.push(
            "out",
            "_session/steering",
            json!({"jsonrpc":"2.0","id":id,"method":"_session/steering",
            "params":{"sessionId":"own","_meta":{"steer":true,"promptId":"replace"}}}),
            true,
        );
        if id == 78 {
            log.push(
                "in",
                "response",
                json!({"jsonrpc":"2.0","id":78,"result":{"outcome":"promptRequired"}}),
                true,
            );
            log.push(
                "mux",
                "prompt_refused",
                json!({"promptId":"replace","rerunOnResend":true}),
                false,
            );
        }
    }
    let (hub, root) = hub_with(1, &log).await;
    let session = hub.resolve("chat0").unwrap();
    let work = hub.open_work(&session, "inc");
    hub.shutdown_all().await;
    let _ = std::fs::remove_dir_all(&root);
    // hosted_log_of starts with request 77. Preserve all handoff slots.
    assert_eq!(
        work.steers.iter().map(|(id, _)| id.clone()).collect::<Vec<_>>(),
        [json!(77), json!(78), json!(79)]
    );
    assert_eq!(work.steer_prompts.get("79").map(String::as_str), Some("replace"));
    assert!(!work.steer_prompts.contains_key("78"));
}

#[test]
fn a_checkpoint_rebuilds_steer_settlement_by_prompt_including_late_requests() {
    let mut work = OpenWork::default();
    for (i, prompt) in [(1, "old"), (2, "kept"), (3, "old")] {
        work.pending_steer(&json!(i), prompt, false);
        work.steer_prompts.insert(i.to_string(), prompt.into());
    }
    let mut restored: OpenWork =
        serde_json::from_value(serde_json::to_value(&work).unwrap()).unwrap();
    restored.settle_steer("old");
    assert_eq!(restored.steer_prompts, HashMap::from([("2".into(), "kept".into())]));
    assert_eq!(restored.late_steers.len(), 1);
    restored.clear_current_steers();
    restored.pending_steer(&json!(4), "replacement", true);
    restored.settle_steer("kept");
    assert_eq!(restored.late_steers.len(), 1);
    assert!(restored.late_steers.contains_key("4"));
    restored.settle_steer("replacement");
    assert!(restored.late_steers.is_empty());
}

fn private_log(stage: &str) -> Log {
    let mut log = Log { records: Vec::new(), host_seq: 0 };
    log.push("mux", "host_started", json!({"incarnation":"inc"}), false);
    log.turn(0, 0);
    log.push("mux","user_message",json!({"turnId":"t0","client":"acpmux","promptId":"private","steer":true,
        "text":"missing context","hiddenContext":true,"requiresSteerRead":stage.starts_with("opencode")}),false);
    if stage != "missing" {
        log.push(
            "out",
            "_session/steering",
            json!({"jsonrpc":"2.0","id":78,"method":"_session/steering",
            "params":{"sessionId":"own","_meta":{"steer":true,"promptId":"private"}}}),
            true,
        );
        if stage != "pending" {
            let outcome = if stage == "bad" { "unknown" } else { "injected" };
            log.push(
                "in",
                "response",
                json!({"jsonrpc":"2.0","id":78,"result":{"outcome":outcome}}),
                true,
            );
        }
        if stage == "opencode-read" {
            log.push("mux", "steer_read", json!({"promptId":"private","turnId":"t0"}), false);
        }
    }
    log.end_turn(0);
    log
}
#[tokio::test]
async fn adoption_must_settle_unconfirmed_private_inputs_before_retiring_a_host() {
    for (stage, can_end) in [
        ("ack", true),
        ("opencode-read", true),
        ("pending", false),
        ("missing", false),
        ("opencode", false),
        ("bad", false),
    ] {
        let log = private_log(stage);
        let (hub, root) = hub_with(1, &log).await;
        let session = hub.resolve("chat0").unwrap();
        let work = hub.open_work(&session, "inc");
        hub.shutdown_all().await;
        let _ = std::fs::remove_dir_all(&root);
        assert_eq!(work.can_end_replayed_host(), can_end, "{stage}: {work:?}");
    }
}

#[tokio::test]
async fn adoption_produces_one_uncertain_receipt_only_if_delivery_is_ambiguous() {
    for stage in ["ack", "missing", "pending", "bad", "opencode", "opencode-read"] {
        let log = private_log(stage);
        let (hub, root) = hub_with(1, &log).await;
        let session = hub.resolve("chat0").unwrap();
        let work = hub.recovery_work(&session, "inc", log.host_seq);
        work.settle_private_steers(&hub, &session);
        work.settle_private_steers(&hub, &session);
        let events = hub.events(&session.id, 0, 100000).unwrap();
        assert!(!events.iter().any(|r| r.kind == "queued"));
        let receipts: Vec<_> = events.iter().filter(|r| r.kind == "prompt_refused").collect();
        let uncertain = matches!(stage, "missing" | "bad" | "opencode");
        assert_eq!(receipts.len(), usize::from(uncertain), "{stage}: {receipts:?}");
        for rec in receipts {
            assert_eq!(rec.msg["promptId"], "private");
            assert_eq!(rec.msg["rerunOnResend"], false);
            assert_eq!(rec.msg["errorCode"], "correction_unconfirmed");
        }
        hub.shutdown_all().await;
        let _ = std::fs::remove_dir_all(&root);
    }
}

#[tokio::test]
async fn a_late_private_delivery_receipt_owns_only_its_original_input() {
    for (kind, uncertain) in [
        ("lost", true),
        ("malformed", true),
        ("injected", false),
        ("needs-read", true),
        ("already-read", false),
        ("reused", false),
    ] {
        let log = private_log("pending");
        let (hub, root) = hub_with(1, &log).await;
        let session = hub.resolve("chat0").unwrap();
        let work = hub.recovery_work(&session, "inc", log.host_seq);
        let (seq, _) = work.private_steers["private"];
        let (sender, response) = tokio::sync::oneshot::channel();
        let watch = hub.unread_steer_runs_next(
            &session,
            Some("private".into()),
            response,
            true,
            Some((seq, matches!(kind, "needs-read" | "already-read"))),
        );
        match kind {
            "lost" => drop(sender),
            "reused" => {
                hub.append(
                    &session,
                    "mux",
                    "user_message",
                    json!({
                        "turnId":"next","client":"acpmux","promptId":"private","steer":true,
                        "text":"a different correction","hiddenContext":true
                    }),
                );
                sender
                    .send(Err(crate::rpc::RpcError::invalid_params(
                        crate::claude_stdio::STEER_NO_TURN,
                    )))
                    .unwrap();
            }
            "malformed" => sender.send(Ok(json!({"outcome":"unknown"}))).unwrap(),
            _ => {
                if kind == "already-read" {
                    hub.append(
                        &session,
                        "mux",
                        "steer_read",
                        json!({"promptId":"private","turnId":"t0"}),
                    );
                }
                sender.send(Ok(json!({"outcome":"injected"}))).unwrap();
            }
        }
        let _ = watch.await;
        let events = hub.events(&session.id, 0, 100000).unwrap();
        let receipts: Vec<_> = events
            .iter()
            .filter(|r| matches!(r.kind.as_str(), "queued" | "prompt_refused" | "steer_withdrawn"))
            .collect();
        hub.shutdown_all().await;
        let _ = std::fs::remove_dir_all(&root);
        assert_eq!(receipts.len(), usize::from(uncertain), "{kind}: {receipts:?}");
        for receipt in receipts {
            assert_eq!(receipt.msg["promptId"], "private");
            assert_eq!(receipt.msg["errorCode"], "correction_unconfirmed");
            assert_eq!(receipt.msg["rerunOnResend"], false);
        }
    }
}

#[tokio::test]
async fn a_parent_completion_cannot_prove_a_pending_private_correction_was_delivered() {
    let log = private_log("pending");
    let (hub, root) = hub_with(1, &log).await;
    let session = hub.resolve("chat0").unwrap();
    let work = hub.recovery_work(&session, "inc", log.host_seq);
    let (seq, read) = work.private_steers["private"];
    let (tx, rx) = tokio::sync::oneshot::channel();
    let watch =
        hub.unread_steer_runs_next(&session, Some("private".into()), rx, true, Some((seq, read)));
    let before = hub.logged_prompt(&session, "private").unwrap().unwrap();
    let mut wait = Box::pin(hub.prompt_outcome(&session, "private"));
    let early = tokio::time::timeout(std::time::Duration::from_millis(90), &mut wait).await;
    tx.send(Ok(json!({"outcome":"unknown"}))).unwrap();
    let _ = watch.await;
    let outcome = match early {
        Ok(value) => value,
        Err(_) => tokio::time::timeout(std::time::Duration::from_secs(3), wait).await.unwrap(),
    };
    hub.shutdown_all().await;
    let _ = std::fs::remove_dir_all(&root);
    assert_ne!(before["_meta"]["acpmux"]["status"], "completed", "{before:?}");
    let err = outcome.expect_err("the late failure settles the prompt");
    assert_eq!(err.data.unwrap()["errorCode"], "correction_unconfirmed");
}

#[tokio::test]
async fn a_private_steer_reusing_a_finished_direct_id_waits_for_its_own_outcome() {
    let mut log = Log { records: Vec::new(), host_seq: 0 };
    log.push("mux", "host_started", json!({"incarnation":"inc"}), false);
    log.push(
        "mux",
        "user_message",
        json!({"promptId":"private","turnId":"t0","client":"acpmux","text":"old"}),
        false,
    );
    log.push(
        "mux",
        "turn_started",
        json!({"turnId":"t0","promptId":"private","client":"acpmux","prompt":"old"}),
        false,
    );
    log.end_turn(0);
    let (hub, root) = hub_with(1, &log).await;
    let session = hub.resolve("chat0").unwrap();
    hub.append(&session,"mux","user_message",json!({"promptId":"private","turnId":"second","steer":true,"hiddenContext":true,"client":"acpmux","text":"new"}));
    hub.append(&session, "mux", "turn_result", json!({"turnId":"second","status":"completed"}));
    let read = hub.logged_prompt(&session, "private").unwrap().unwrap();
    hub.shutdown_all().await;
    let _ = std::fs::remove_dir_all(&root);
    assert_eq!(read["_meta"]["acpmux"]["turnId"], "second", "{read:?}");
    assert_ne!(read["_meta"]["acpmux"]["status"], "completed", "{read:?}");
}

#[tokio::test]
async fn a_withdrawn_private_correction_is_absent_from_rehydration() {
    let (hub, root) = hub_with(1, &private_log("ack")).await;
    let session = hub.resolve("chat0").unwrap();
    let seq = hub
        .append(
            &session,
            "mux",
            "user_message",
            json!({"steer":true,"steerOnly":true,
        "client":"acpmux","promptId":"private-next","turnId":"next",
        "hiddenContext":true,"text":"redacted-fragment-88gg"}),
        )
        .seq;
    hub.unconfirmed_steer(&session, "private-next", seq);
    let withdrawn = hub.logged_prompt(&session, "private-next").unwrap().unwrap();
    assert_eq!(withdrawn["_meta"]["acpmux"]["status"], "withdrawn", "{withdrawn:?}");
    let transcript = hub.transcript(&session, 50000, "another").unwrap_or_default();
    let kept = hub.kept_hidden_input(&session, seq - 1, vec![seq]);
    let log = hub.events(&session.id, 0, 1000).unwrap();
    hub.shutdown_all().await;
    let _ = std::fs::remove_dir_all(&root);
    assert!(log.iter().any(|r| r.kind == "steer_withdrawn" && r.msg["promptId"] == "private-next"));
    assert!(!transcript.contains("redacted-fragment-88gg"), "{transcript:?}");
    assert_eq!(kept, Some(false));
}

#[tokio::test]
async fn a_second_replay_can_close_orphaned_receipts_but_never_forge_an_acknowledgement() {
    for stage in ["missing", "ack", "bad", "pending", "opencode"] {
        let log = private_log(stage);
        let (hub, root) = hub_with(1, &log).await;
        let session = hub.resolve("chat0").unwrap();
        // An incomplete scan must neither authorize retirement nor
        // write a refusal before a later read can supply the ack.
        let mut work = hub.recovery_work(&session, "inc", log.host_seq);
        work.receipts_unproven = true;
        assert!(!work.settle_private_steers(&hub, &session));
        assert!(!work.can_end_replayed_host());
        for _ in 0..2 {
            let idle = hub.check_drained_replay(&session, "inc".into()).await;
            assert_eq!(idle, stage != "pending", "{stage}");
        }
        let rows = hub.events(&session.id, 0, 10000).unwrap();
        let refused = rows.iter().filter(|r| r.kind == "prompt_refused").collect::<Vec<_>>();
        assert!(!rows.iter().any(|r| r.kind == "queued"));
        assert_eq!(
            refused.len(),
            usize::from(matches!(stage, "missing" | "bad" | "opencode")),
            "{stage}"
        );
        for r in refused {
            assert_eq!(r.msg["rerunOnResend"], false);
            assert_eq!(r.msg["errorCode"], "correction_unconfirmed");
        }
        hub.shutdown_all().await;
        let _ = std::fs::remove_dir_all(root);
    }
}

#[tokio::test]
async fn a_withdrawn_correction_keeps_its_outcome_when_the_parent_later_finishes() {
    for rerun in [true, false] {
        let (hub, root) = hub_with(1, &private_log("ack")).await;
        let session = hub.resolve("chat0").unwrap();
        let input = json!({"turnId":"open","promptId":"line","text":"local","client":"acpmux","steer":true,"steerOnly":true,"hiddenContext":true});
        let seq = hub.append(&session, "mux", "user_message", input).seq;
        hub.unconfirmed_steer(&session, "line", seq);
        hub.append(&session,"mux","turn_result",json!({"turnId":"open","promptId":"parent","status":"completed","stopReason":"end_turn","rerunOnResend":rerun}));
        let logged = hub.logged_prompt(&session, "line");
        hub.shutdown_all().await;
        let _ = std::fs::remove_dir_all(root);
        assert_eq!(logged.unwrap().unwrap()["_meta"]["acpmux"]["status"], "withdrawn");
    }
}

#[tokio::test]
async fn a_concurrent_outcome_reader_skips_a_duplicate_still_waiting_for_a_receipt() {
    let log = private_log("pending");
    let (hub, root) = hub_with(1, &log).await;
    let session = hub.resolve("chat0").unwrap();
    let (seq, _) = hub.recovery_work(&session, "inc", log.host_seq).private_steers["private"];
    let snapshot = hub.logged_prompt(&session, "private").unwrap().unwrap();
    let (tx, rx) = tokio::sync::watch::channel(None);
    drop(rx);
    let tx = std::sync::Arc::new(tx);
    session.prompts.lock().unwrap().push_back(("private".into(), tx.clone()));
    let mut wait = Box::pin(hub.prompt_outcome(&session, "private"));
    let first = tokio::time::timeout(std::time::Duration::from_millis(100), &mut wait).await;
    assert!(first.is_err() && tx.receiver_count() > 0);
    session.prompts.lock().unwrap().retain(|(id, _)| id != "private");
    tx.send_replace(Some(Ok(snapshot)));
    hub.unconfirmed_steer(&session, "private", seq);
    let result = tokio::time::timeout(std::time::Duration::from_secs(3), wait).await.unwrap();
    hub.shutdown_all().await;
    let _ = std::fs::remove_dir_all(root);
    assert_eq!(
        result.expect_err("must await the failure").data.unwrap()["errorCode"],
        "correction_unconfirmed"
    );
}

#[tokio::test]
async fn a_late_refusal_on_the_second_drain_cannot_leave_a_private_steer_hanging() {
    let mut log = private_log("pending");
    log.push(
        "in",
        "response",
        json!({"jsonrpc":"2.0","id":78,"result":{"outcome":"promptRequired"}}),
        true,
    );
    let (hub, root) = hub_with(1, &log).await;
    let session = hub.resolve("chat0").unwrap();
    let mut idle = vec![];
    for _ in 0..2 {
        idle.push(hub.check_drained_replay(&session, "inc".into()).await);
    }
    let rows = hub.events(&session.id, 0, 1000).unwrap();
    hub.shutdown_all().await;
    let _ = std::fs::remove_dir_all(root);
    assert_eq!(idle, [true, true]);
    let refusals: Vec<_> = rows
        .iter()
        .filter(|r| r.kind == "prompt_refused" && r.msg["promptId"] == "private")
        .collect();
    assert_eq!(refusals.len(), 1);
    assert_eq!(refusals[0].msg["errorCode"], "correction_incomplete");
}

#[tokio::test]
async fn a_settlement_after_a_private_index_snapshot_is_not_a_parent_delivery_ack() {
    for withdraw in [true, false] {
        let log = private_log("pending");
        let (hub, root) = hub_with(1, &log).await;
        let session = hub.resolve("chat0").unwrap();
        let (seq, _) = hub.recovery_work(&session, "inc", log.host_seq).private_steers["private"];
        let kind = if withdraw { "steer_withdrawn" } else { "prompt_refused" };
        hub.append(&session,"mux",kind,json!({"promptId":"private","steerSeq":seq,"turnId":"t0","errorCode":"correction_unconfirmed"}));
        // Simulate a duplicate lookup that already read the parent's
        // completed result but has not yet read the wire receipts.
        let unsafe_to_cache = hub.waiting_for_steer(&session, "private", seq);
        let logged = hub.logged_prompt(&session, "private");
        hub.shutdown_all().await;
        let _ = std::fs::remove_dir_all(root);
        assert!(unsafe_to_cache, "a terminal decision cannot validate an earlier stale result");
        let after = logged.unwrap().unwrap();
        assert_eq!(
            after["_meta"]["acpmux"]["status"],
            if withdraw { "withdrawn" } else { "failed" }
        );
    }
}

#[tokio::test]
async fn a_cancelled_private_correction_settles_on_either_drain() {
    let mut log = private_log("pending");
    log.push("mux", "prompt_stop_requested", json!({"promptId":"private"}), false);
    log.push(
        "in",
        "response",
        json!({"jsonrpc":"2.0","id":78,"result":{"outcome":"promptRequired"}}),
        true,
    );
    let (hub, root) = hub_with(1, &log).await;
    let session = hub.resolve("chat0").unwrap();
    let mut idle = vec![];
    for _ in 0..2 {
        idle.push(hub.check_drained_replay(&session, "inc".into()).await);
    }
    let rows = hub.events(&session.id, 0, 1000).unwrap();
    let outcome = tokio::time::timeout(
        std::time::Duration::from_secs(1),
        hub.prompt_outcome(&session, "private"),
    )
    .await;
    hub.shutdown_all().await;
    let _ = std::fs::remove_dir_all(root);
    assert_eq!(idle, [true, true]);
    assert_eq!(
        rows.iter()
            .filter(|r| r.kind == "steer_withdrawn" && r.msg["promptId"] == "private")
            .count(),
        1
    );
    assert_eq!(outcome.unwrap().unwrap()["_meta"]["acpmux"]["status"], "withdrawn");
}

#[tokio::test]
async fn a_resend_snapshot_cannot_erase_an_already_settled_correction_failure() {
    let log = private_log("pending");
    let (hub, root) = hub_with(1, &log).await;
    let session = hub.resolve("chat0").unwrap();
    let (seq, _) = hub.recovery_work(&session, "inc", log.host_seq).private_steers["private"];
    hub.unconfirmed_steer(&session, "private", seq);
    let snapshot = hub.logged_prompt(&session, "private").unwrap().unwrap();
    assert_eq!(snapshot["_meta"]["acpmux"]["status"], "failed");
    let (tx, _) = tokio::sync::watch::channel(Some(Ok(snapshot)));
    session.prompts.lock().unwrap().push_back(("private".into(), std::sync::Arc::new(tx)));
    let outcome = tokio::time::timeout(
        std::time::Duration::from_secs(1),
        hub.prompt_outcome(&session, "private"),
    )
    .await;
    hub.shutdown_all().await;
    let _ = std::fs::remove_dir_all(root);
    assert_eq!(outcome.unwrap().unwrap_err().data.unwrap()["errorCode"], "correction_unconfirmed");
}

#[tokio::test]
async fn a_targeted_stop_between_dequeue_and_steering_survives_both_drains() {
    let mut log = Log { records: Vec::new(), host_seq: 0 };
    log.push("mux", "host_started", json!({"incarnation":"inc"}), false);
    log.turn(0, 0);
    for kind in ["queued", "dequeued", "prompt_stop_requested"] {
        log.push("mux", kind, json!({"promptId":"private","turnId":"queue-target"}), false);
    }
    log.push("mux","user_message",json!({"turnId":"t0","client":"acpmux","promptId":"private","steer":true,"text":"partial","hiddenContext":true}),false);
    log.push("out","_session/steering",json!({"jsonrpc":"2.0","id":78,"method":"_session/steering","params":{"sessionId":"own","_meta":{"steer":true,"promptId":"private"}}}),true);
    log.end_turn(0);
    log.push(
        "in",
        "response",
        json!({"jsonrpc":"2.0","id":78,"result":{"outcome":"promptRequired"}}),
        true,
    );
    let (hub, root) = hub_with(1, &log).await;
    let session = hub.resolve("chat0").unwrap();
    for _ in 0..2 {
        assert!(hub.check_drained_replay(&session, "inc".into()).await);
    }
    let rows = hub.events(&session.id, 0, 1000).unwrap();
    hub.shutdown_all().await;
    let _ = std::fs::remove_dir_all(root);
    let decisions: Vec<_> = rows
        .iter()
        .filter(|r| {
            r.msg["promptId"] == "private"
                && matches!(r.kind.as_str(), "steer_withdrawn" | "prompt_refused")
        })
        .map(|r| r.kind.as_str())
        .collect();
    assert_eq!(decisions, ["steer_withdrawn"]);
}

#[tokio::test]
async fn a_recovered_stop_keeps_only_its_unanswered_writes_after_the_next_prompt() {
    let mut log = Log { records: Vec::new(), host_seq: 0 };
    log.push("mux", "host_started", json!({"incarnation":"inc"}), false);
    let write = |log: &mut Log, id: u64| {
        log.push("in","fs/write_text_file",
        json!({"jsonrpc":"2.0","id":id,"method":"fs/write_text_file","params":{"sessionId":"own","path":"out","content":"data"}}), true)
    };
    write(&mut log, 77);
    log.turn(0, 0);
    // Already logged but still waiting on the inbound loop at Stop.
    write(&mut log, 78);
    log.push("mux", "stopping", json!({"turnId":"t0","promptId":"p0","promptScoped":true}), false);
    write(&mut log, 79);
    write(&mut log, 80);
    log.push(
        "out",
        "response",
        json!({"jsonrpc":"2.0","id":79,"error":{"code":-32000,"message":"stopped"}}),
        true,
    );
    log.end_turn(0);
    log.turn(1, 0);
    write(&mut log, 81);
    let (hub, root) = hub_with(1, &log).await;
    let session = hub.resolve("chat0").unwrap();
    hub.recovery_work(&session, "inc", u64::MAX);
    let bytes = hub.store.adoption_checkpoint("chat0").unwrap();
    let mut point: Value = serde_json::from_slice(&bytes).unwrap();
    point["v"] = json!(10);
    // Older builds indexed the request but forgot its stopped owner.
    let expected = std::collections::HashSet::from(["78".to_string(), "80".to_string()]);
    assert_eq!(
        serde_json::from_value::<std::collections::HashSet<String>>(
            point["folds"]["work"]["work"]
                .as_object_mut()
                .unwrap()
                .remove("stopped_requests")
                .unwrap()
        )
        .unwrap(),
        expected
    );
    hub.store.save_adoption_checkpoint("chat0", serde_json::to_vec(&point).unwrap()).unwrap();
    let inputs = hub.fold_inputs(&session);
    assert!(hub.adoption_checkpoint(&session, "inc", &inputs).is_none());
    for _ in 0..2 {
        let work = hub.open_work(&session, "inc");
        assert_eq!(work.stopped_requests, expected);
        assert!(work.requests.iter().any(|(id, ..)| id == 80));
    }
    hub.shutdown_all().await;
    let _ = std::fs::remove_dir_all(&root);
}

#[tokio::test]
async fn a_recovered_stop_reserves_steers_even_before_the_carried_prompt_is_written() {
    let mut log = hosted_log_of(0, 0);
    log.push(
        "mux",
        "turn_result",
        json!({"turnId":"t0","carriedTo":{"turnId":"b","promptId":"next","seq":3}}),
        false,
    );
    log.push(
        "mux",
        "turn_started",
        json!({"turnId":"b","promptId":"next","carried":{"fromTurnId":"t0","promptIds":["next"]}}),
        false,
    );
    log.push("out","session/prompt",json!({"id":94,"method":"session/prompt","params":{"sessionId":"own","_meta":{"steer":true,"promptId":"c"}}}),true);
    log.push("out","_session/steering",json!({"id":95,"method":"_session/steering","params":{"sessionId":"own","_meta":{"steer":true,"promptId":"d"}}}),true);
    log.push("in", "response", json!({"id":95,"result":{"outcome":"promptRequired"}}), true);
    let (hub, root) = hub_with(1, &log).await;
    let session = hub.resolve("chat0").unwrap();
    let work = hub.open_work(&session, "inc");
    assert!(work.turn_carried && work.prompt_request.is_none());
    assert_eq!(work.turn_carry_seq, Some(3));
    super::super::turn_answer::restore_steers(&session, "b", &work, false);
    let guard = session.steer_now.lock().unwrap().adopted_steer.clone().unwrap();
    assert_eq!(guard.0, "b");
    assert_eq!(guard.1, std::collections::HashSet::from(["94".to_string(), "95".to_string()]));
    hub.shutdown_all().await;
    let _ = std::fs::remove_dir_all(&root);
}

#[tokio::test]
async fn a_recovered_stop_before_the_wire_is_final_even_without_an_answer() {
    for fenced in [false, true] {
        let mut log = Log { records: Vec::new(), host_seq: 0 };
        log.push("mux", "host_started", json!({"incarnation":"inc"}), false);
        log.push(
            "mux",
            "turn_started",
            json!({"turnId":"t","promptId":"p","prompt":"work","client":"cli"}),
            false,
        );
        log.push(
            "mux",
            "stopping",
            json!({"turnId":"t","promptId":"p","promptScoped":true,"fencedBeforeSend":fenced}),
            false,
        );
        let (hub, root) = hub_with(1, &log).await;
        let session = hub.resolve("chat0").unwrap();
        let work = hub.open_work(&session, "inc");
        assert!(work.exact_stop_active() && work.prompt_request.is_none());
        assert_eq!(work.stopped_before_send(), fenced);
        if fenced {
            hub.settle_unwritten_stop(&session, &work);
            let events = hub.events("chat0", 0, 100).unwrap();
            let end = events.iter().find(|e| e.kind == "turn_result").unwrap();
            assert_eq!(end.msg["status"], "cancelled");
            assert_eq!(end.msg["promptId"], "p");
            assert!(hub.open_work(&session, "inc").turn.is_none());
        }
        hub.shutdown_all().await;
        let _ = std::fs::remove_dir_all(&root);
    }
}

#[tokio::test]
async fn a_recovered_stop_reserves_steers_in_the_carry_publication_gap() {
    for when in 0..=2 {
        let mut log = hosted_log_of(0, 0);
        for stage in 0..=2 {
            if stage == when {
                log.push(
                    "mux",
                    "user_message",
                    json!({"turnId":"b","promptId":"c","text":"correction","steer":true}),
                    false,
                );
                log.push("out","session/prompt",json!({"id":94,"method":"session/prompt","params":{"sessionId":"own","_meta":{"steer":true,"promptId":"c"}}}),true);
            }
            if stage == 0 {
                log.push(
                    "mux",
                    "turn_result",
                    json!({"turnId":"t0","carriedTo":{"turnId":"b","promptId":"next","seq":3}}),
                    false,
                );
            }
            if stage == 1 {
                log.push("mux","turn_started",json!({"turnId":"b","promptId":"next","carried":{"fromTurnId":"t0","promptIds":["next"]}}),false);
            }
        }
        let (hub, root) = hub_with(1, &log).await;
        let session = hub.resolve("chat0").unwrap();
        let work = hub.open_work(&session, "inc");
        assert_eq!(work.steers, vec![(json!(94), None)], "stage {when}");
        assert_eq!(work.steer_prompts["94"], "c");
        hub.shutdown_all().await;
        let _ = std::fs::remove_dir_all(&root);
    }
}

#[tokio::test]
async fn a_recovered_stop_does_not_discard_a_correction_before_the_resumed_prompt() {
    let mut log = Log { records: Vec::new(), host_seq: 0 };
    log.push("mux", "host_started", json!({"incarnation":"inc"}), false);
    log.push("mux", "turn_started", json!({"turnId":"t","promptId":"p"}), false);
    log.push(
        "mux",
        "user_message",
        json!({"turnId":"t","promptId":"c","text":"correction","steer":true}),
        false,
    );
    log.push("out","session/prompt",json!({"id":94,"method":"session/prompt","params":{"sessionId":"own","_meta":{"steer":true,"promptId":"c"}}}),true);
    log.push("out","session/prompt",json!({"id":95,"method":"session/prompt","params":{"sessionId":"own","_meta":{"carried":true}}}),true);
    let (hub, root) = hub_with(1, &log).await;
    let session = hub.resolve("chat0").unwrap();
    let work = hub.open_work(&session, "inc");
    assert_eq!(work.steers, vec![(json!(94), None)]);
    assert_eq!(work.prompt_request, Some(json!(95)));
    hub.shutdown_all().await;
    let _ = std::fs::remove_dir_all(&root);
}

#[tokio::test]
async fn a_recovered_stop_reserves_a_successor_before_the_previous_result_is_durable() {
    let mut log = hosted_log_of(0, 0);
    log.push("in","response",json!({"id":0,"result":{"stopReason":"end_turn","_meta":{"claude":{"carried":{"seq":3,"promptIds":["next"]}}}}}),true);
    log.push(
        "mux",
        "user_message",
        json!({"turnId":"b","promptId":"c","text":"correction","steer":true}),
        false,
    );
    log.push("out","session/prompt",json!({"id":94,"method":"session/prompt","params":{"sessionId":"own","_meta":{"steer":true,"promptId":"c"}}}),true);
    let (hub, root) = hub_with(1, &log).await;
    let session = hub.resolve("chat0").unwrap();
    let mut work = hub.open_work(&session, "inc");
    let result = response_result(work.prompt_response.as_ref().unwrap());
    *session.turn.lock().unwrap() =
        Some(crate::hub::TurnInfo::prompted("cli", "go", "t0", "p0", Control::Local));
    let mut unclaimed = std::mem::take(&mut work.late_steers);
    let mut early = work.take_successor(&mut unclaimed);
    let next = hub.recovered_next(&session, "t0", &result, &mut early).unwrap();
    assert!(!unclaimed.contains_key("94"));
    let (_, carried) = early.unwrap();
    assert_eq!(carried.steer_prompts["94"], "c");
    assert_eq!(carried.carry_next.unwrap().1["seq"], 3);
    hub.take_turn(&session, "t0", Some(next.next.clone()));
    assert_eq!(next.next.turn_id, "b");
    assert_eq!(next.next.prompt_id, "next");
    assert_eq!(
        session.steer_now.lock().unwrap().adopted_steer.clone(),
        Some(("b".to_owned(), std::collections::HashSet::from(["94".to_string()])))
    );
    hub.shutdown_all().await;
    let _ = std::fs::remove_dir_all(&root);
}

#[tokio::test]
async fn a_recovered_stop_cannot_resurrect_a_delayed_steers_completed_owner() {
    for (ended, fresh) in [(false, false), (true, false), (true, true)] {
        let mut log = hosted_log_of(0, 0);
        log.push(
            "mux",
            "turn_result",
            json!({"turnId":"t0","carriedTo":{"turnId":"b","promptId":"next","seq":3}}),
            false,
        );
        log.push("mux","turn_started",json!({"turnId":"b","promptId":"next","carried":{"fromTurnId":"t0","promptIds":["next"]}}),false);
        log.push("out","session/prompt",json!({"id":93,"method":"session/prompt","params":{"sessionId":"own","_meta":{"carried":true,"promptId":"next"}}}),true);
        if ended {
            log.push("in","response",json!({"id":93,"result":{"stopReason":"end_turn","_meta":{"claude":{"carried":{"seq":4,"promptIds":["real"]}}}}}),true);
        }
        log.push(
            "mux",
            "user_message",
            json!({"turnId":"t0","promptId":"delayed","text":"correction","steer":true}),
            false,
        );
        log.push("out","session/prompt",json!({"id":94,"method":"session/prompt","params":{"sessionId":"own","_meta":{"steer":true,"promptId":"delayed"}}}),true);
        if fresh {
            log.push(
                "mux",
                "user_message",
                json!({"turnId":"c","promptId":"fresh","text":"more","steer":true}),
                false,
            );
            log.push("out","session/prompt",json!({"id":95,"method":"session/prompt","params":{"sessionId":"own","_meta":{"steer":true,"promptId":"fresh"}}}),true);
        }
        let (hub, root) = hub_with(1, &log).await;
        let session = hub.resolve("chat0").unwrap();
        for _ in 0..2 {
            let mut work = hub.recovery_work(&session, "inc", u64::MAX);
            assert_eq!(work.turn.as_ref().unwrap().1, "b");
            let mut unclaimed = std::mem::take(&mut work.late_steers);
            let mut early = work.take_successor(&mut unclaimed);
            if !ended {
                assert_eq!(work.steer_prompts.get("94").map(String::as_str), Some("delayed"));
                assert!(early.is_none());
                continue;
            }
            let result = response_result(work.prompt_response.as_ref().unwrap());
            *session.turn.lock().unwrap() =
                Some(crate::hub::TurnInfo::prompted("cli", "next", "b", "next", Control::Local));
            let next = hub.recovered_next(&session, "b", &result, &mut early).unwrap();
            assert_ne!(next.next.turn_id, "t0");
            assert_ne!(next.next.turn_id, "b");
            if fresh {
                assert_eq!(next.next.turn_id, "c");
            }
            hub.take_turn(&session, "b", Some(next.next.clone()));
            let mut ids = std::collections::HashSet::from(["94".to_string()]);
            if fresh {
                ids.insert("95".into());
            }
            assert_eq!(
                session.steer_now.lock().unwrap().adopted_steer.clone(),
                Some((next.next.turn_id, ids))
            );
            assert!(!unclaimed.contains_key("94"));
        }
        hub.shutdown_all().await;
        let _ = std::fs::remove_dir_all(&root);
    }
}

#[tokio::test]
async fn a_recovered_stop_keeps_a_crossing_wire_after_the_carry_id_is_durable() {
    for stage in 0..=2 {
        let mut log = hosted_log_of(0, 0);
        log.push("in","response",json!({"id":0,"result":{"stopReason":"end_turn","_meta":{"claude":{"carried":{"seq":3,"promptIds":["next"]}}}}}),true);
        for n in 0..=2 {
            if n == stage {
                log.push(
                    "mux",
                    "user_message",
                    json!({"turnId":"t0","promptId":"slow","text":"oops","steer":true}),
                    false,
                );
                log.push("out","session/prompt",json!({"id":99,"method":"session/prompt","params":{"sessionId":"own","_meta":{"steer":true,"promptId":"slow"}}}),true);
            }
            if n == 0 {
                log.push(
                    "mux",
                    "turn_result",
                    json!({"turnId":"t0","carriedTo":{"turnId":"b","promptId":"next","seq":3}}),
                    false,
                );
            } else if n == 1 {
                log.push("mux","turn_started",json!({"turnId":"b","promptId":"next","carried":{"fromTurnId":"t0","promptIds":["next"]}}),false);
            }
        }
        let (hub, root) = hub_with(1, &log).await;
        let session = hub.resolve("chat0").unwrap();
        for _ in 0..2 {
            let work = hub.recovery_work(&session, "inc", u64::MAX);
            assert_eq!(
                work.steer_prompts.get("99").map(String::as_str),
                Some("slow"),
                "stage {stage}"
            );
        }
        hub.shutdown_all().await;
        let _ = std::fs::remove_dir_all(&root);
    }
}
