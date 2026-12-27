//! A turn cut by a refused connection (nobody listening: the inference gateway is down) goes on
//! by itself, from a brand-new chat's first turn too, and waits the outage out like a capacity
//! one: it never uses up its attempts (`hub/auto_resume.rs` `waits_it_out`). On 2026-11-24 three
//! fresh Claude chats ended their first turn `failed` on "API Error: Connection refused
//! (ECONNREFUSED)" and sat idle until resumed by hand (Leo: "didn't we build auto retries for
//! this? why do they fail instead of waiting it out?").
use super::*;

const REFUSED: &str = "API Error: Connection refused (ECONNREFUSED)";

fn records(hub: &Hub, id: &str, kind: &str) -> Vec<Value> {
    hub.events(id, 0, 10_000)
        .unwrap()
        .into_iter()
        .filter(|e| e.kind == kind)
        .map(|e| e.msg)
        .collect()
}

fn row(hub: &Hub, id: &str) -> Value {
    hub.session_summary(&hub.resolve(id).unwrap())
}

#[tokio::test]
async fn a_new_chats_first_turn_refused_by_the_gateway_goes_on_by_itself() {
    let (hub, mut c) = setup_queue(PermissionPolicy::ApproveAll).await;
    hub.config.write().await.auto_resume_delays_ms = Some(vec![50]);
    let id = new_session(&mut c, "refused-first").await;
    let err = c
        .request(
            method::SESSION_PROMPT,
            json!({"sessionId": id, "prompt": [{"type": "text", "text": format!("rate-fail-n:1:{REFUSED}")}], "_meta": {"acpmux": {"promptId": "p-refused"}}}),
        )
        .await
        .unwrap_err();
    assert_eq!(err, REFUSED);
    until(&hub, &id, |_| row(&hub, &id)["lastTurn"]["status"] == "completed").await;
    let scheduled = records(&hub, &id, "auto_resume_scheduled");
    assert_eq!(scheduled.len(), 1, "{:?}", kinds(&hub, &id));
    assert_eq!(scheduled[0]["reason"], "transport", "{}", scheduled[0]);
    assert_eq!(scheduled[0]["untilCapacity"], true, "{}", scheduled[0]);
    let messages = user_messages(&hub, &id);
    assert_eq!(messages.len(), 2, "{messages:?}");
    assert_eq!(messages[1]["promptId"], "p-refused~resume-1");
    let text = messages[1]["text"].as_str().unwrap();
    assert!(text.contains("ECONNREFUSED"), "{text}");
    assert_eq!(row(&hub, &id)["lastTurn"]["status"], "completed");
}

#[tokio::test]
async fn a_refused_connection_outlasts_the_configured_attempts_and_completes() {
    let (hub, mut c) = setup_queue(PermissionPolicy::ApproveAll).await;
    hub.config.write().await.auto_resume_delays_ms = Some(vec![20, 20]);
    let id = new_session(&mut c, "refused-down").await;
    let _ = c
        .request(
            method::SESSION_PROMPT,
            json!({"sessionId": id, "prompt": [{"type": "text", "text": format!("rate-fail-n:4:{REFUSED}")}], "_meta": {"acpmux": {"promptId": "p-down"}}}),
        )
        .await
        .unwrap_err();
    // Four refusals outlast the two configured waits: the chain never runs out (a dropped
    // connection's would, `automatic_continuations_stop_after_the_configured_attempts`), and the
    // fifth prompt, once the gateway listens again, completes the turn.
    until(&hub, &id, |_| row(&hub, &id)["lastTurn"]["status"] == "completed").await;
    assert!(records(&hub, &id, "auto_resume_exhausted").is_empty(), "{:?}", kinds(&hub, &id));
    let scheduled = records(&hub, &id, "auto_resume_scheduled");
    assert_eq!(scheduled.len(), 4, "{scheduled:?}");
    assert!(scheduled.iter().all(|s| s["untilCapacity"] == true), "{scheduled:?}");
    // Past the configured waits the last one doubles, capped as a capacity wait is.
    assert!(scheduled[3]["delayMs"].as_u64().unwrap() > scheduled[1]["delayMs"].as_u64().unwrap());
    assert_eq!(user_messages(&hub, &id).len(), 5);
    assert_eq!(row(&hub, &id)["retry"], Value::Null);
}

/// A gateway's 5xx (Codex: "unexpected status 502 Bad Gateway: upstream request failed") is an
/// outage like a refused connection: injected five times against two configured waits, the turn
/// never runs out of attempts and completes once the gateway answers. Before, it was used up
/// after the configured attempts and the chat sat failed (2026-12-14: two Codex lanes lost their
/// work this way).
#[tokio::test]
async fn a_gateway_5xx_outlasts_the_configured_attempts_and_completes() {
    const BAD_GATEWAY: &str = "unexpected status 502 Bad Gateway: upstream request failed, url: http://gw.invalid/v1/responses";
    let (hub, mut c) = setup_queue(PermissionPolicy::ApproveAll).await;
    hub.config.write().await.auto_resume_delays_ms = Some(vec![20, 20]);
    let id = new_session(&mut c, "gateway-502").await;
    let _ = c
        .request(
            method::SESSION_PROMPT,
            json!({"sessionId": id, "prompt": [{"type": "text", "text": format!("rate-fail-n:5:{BAD_GATEWAY}")}], "_meta": {"acpmux": {"promptId": "p-502"}}}),
        )
        .await
        .unwrap_err();
    until(&hub, &id, |k| {
        k.iter().any(|k| k == "auto_resume_exhausted")
            || row(&hub, &id)["lastTurn"]["status"] == "completed"
    })
    .await;
    assert!(records(&hub, &id, "auto_resume_exhausted").is_empty(), "{:?}", kinds(&hub, &id));
    assert_eq!(row(&hub, &id)["lastTurn"]["status"], "completed", "{:?}", kinds(&hub, &id));
    let scheduled = records(&hub, &id, "auto_resume_scheduled");
    assert_eq!(scheduled.len(), 5, "{scheduled:?}");
    assert!(scheduled.iter().all(|s| s["reason"] == "transport"), "{scheduled:?}");
    assert!(scheduled.iter().all(|s| s["untilCapacity"] == true), "{scheduled:?}");
    assert_eq!(user_messages(&hub, &id).len(), 6);
    assert_eq!(row(&hub, &id)["retry"], Value::Null);
}

#[tokio::test]
async fn a_429_gateway_unreachable_outage_waits_as_transport_without_rate_hold_parking() {
    const UNREACHABLE_429: &str = "API Error: Request rejected (429) · inference gateway unreachable from this machine; retrying (dial tcp 127.0.0.1:4026: connect: connection refused)";
    let (hub, mut c) = setup_queue(PermissionPolicy::ApproveAll).await;
    hub.config.write().await.auto_resume_delays_ms = Some(vec![20, 20]);
    let id = new_session(&mut c, "gateway-unreachable-429").await;
    let _ = c
        .request(
            method::SESSION_PROMPT,
            json!({"sessionId": id, "prompt": [{"type": "text", "text": format!("rate-fail-n:4:{UNREACHABLE_429}")}], "_meta": {"acpmux": {"promptId": "p-gw429"}}}),
        )
        .await
        .unwrap_err();
    until(&hub, &id, |k| {
        k.iter().any(|k| k == "auto_resume_exhausted" || k == "rate_limit_parked")
            || row(&hub, &id)["lastTurn"]["status"] == "completed"
    })
    .await;
    assert!(records(&hub, &id, "auto_resume_exhausted").is_empty(), "{:?}", kinds(&hub, &id));
    assert!(records(&hub, &id, "rate_limit_held").is_empty(), "{:?}", kinds(&hub, &id));
    assert!(records(&hub, &id, "rate_limit_parked").is_empty(), "{:?}", kinds(&hub, &id));
    assert_eq!(hub.resolve(&id).unwrap().rate_hold_strikes(), 0);
    assert_eq!(row(&hub, &id)["lastTurn"]["status"], "completed", "{:?}", kinds(&hub, &id));
    let scheduled = records(&hub, &id, "auto_resume_scheduled");
    assert_eq!(scheduled.len(), 4, "{scheduled:?}");
    assert!(scheduled.iter().all(|s| s["reason"] == "transport"), "{scheduled:?}");
    assert!(scheduled.iter().all(|s| s["untilCapacity"] == true), "{scheduled:?}");
    assert_eq!(user_messages(&hub, &id).len(), 5);
    assert_eq!(row(&hub, &id)["retry"], Value::Null);
}
