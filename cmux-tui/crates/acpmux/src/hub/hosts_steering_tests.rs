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
        let slots = crate::hub::steer_end::adopt_handoffs(&session, "t0", 1);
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
