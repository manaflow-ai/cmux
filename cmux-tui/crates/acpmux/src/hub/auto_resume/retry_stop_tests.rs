use super::*;

#[test]
fn an_exited_agent_retry_quotes_only_the_uncancelled_correction() {
    let (hub, session) = retry_chat();
    // Use the real writer for a stop outside the current turn. Resolving
    // the session already seeded its cache, so a raw append alone would
    // leave that live index stale. Also exercise reload below.
    assert_eq!(hub.stop_prompt_retry(&session, "earlier").unwrap(), None);
    hub.append(&session, "mux", "turn_started", json!({"turnId":"cut","promptId":"parent"}));
    hub.append(&session, "mux", "prompt_stop_requested", json!({"promptId":"before"}));
    for id in ["earlier", "before", "withdrawn", "kept"] {
        hub.append(
            &session,
            "mux",
            "user_message",
            json!({"steer":true,"turnId":"cut","promptId":id,"text":id}),
        );
    }
    hub.append(&session, "mux", "prompt_stop_requested", json!({"promptId":"withdrawn"}));
    hub.append(&session, "mux", "agent_exited", json!({"turnId":"cut"}));
    assert_eq!(hub.unread_steers(&session, "cut"), ["kept"]);
    *session.auto_resume.stopped_prompts.lock().unwrap() = None;
    hub.seed_prompt_stops(&session, 0, None);
    assert!(hub.prompt_is_stopped(&session, "earlier").unwrap());
    assert_eq!(hub.unread_steers(&session, "cut"), ["kept"]);
}

#[test]
fn a_returned_or_withdrawn_steer_is_not_quoted_on_exit() {
    let (hub, session) = retry_chat();
    hub.append(&session, "mux", "turn_started", json!({"turnId":"cut","promptId":"parent"}));
    for id in ["withdrawn", "separate", "kept"] {
        hub.append(
            &session,
            "mux",
            "user_message",
            json!({"steer":true,"turnId":"cut","promptId":id,"text":id}),
        );
        if id != "kept" {
            hub.append(
                &session,
                "mux",
                "queued",
                json!({"promptId":id,"turnId":format!("new-{id}"),"recoveredSteerSeq":31}),
            );
        }
    }
    hub.append(
        &session,
        "mux",
        "queue_removed",
        json!({"promptId":"withdrawn","turnId":"new-withdrawn"}),
    );
    hub.append(&session, "mux", "agent_exited", json!({"turnId":"cut"}));
    assert_eq!(hub.unread_steers(&session, "cut"), ["kept"]);
}

#[test]
fn a_refused_private_steer_is_not_quoted_on_exit() {
    let (hub, session) = retry_chat();
    hub.append(&session, "mux", "turn_started", json!({"turnId":"cut","promptId":"parent"}));
    for id in ["private", "kept"] {
        hub.append(
            &session,
            "mux",
            "user_message",
            json!({"steer":true,"turnId":"cut","promptId":id,"text":id}),
        );
    }
    hub.append(
        &session,
        "mux",
        "prompt_refused",
        json!({"promptId":"private","steerTurnId":"cut","rerunOnResend":true}),
    );
    hub.append(&session, "mux", "agent_exited", json!({"turnId":"cut"}));
    assert_eq!(hub.unread_steers(&session, "cut"), ["kept"]);
    hub.append(
        &session,
        "mux",
        "user_message",
        json!({"steer":true,"turnId":"cut","promptId":"private","text":"complete"}),
    );
    assert_eq!(hub.unread_steers(&session, "cut"), ["kept", "complete"]);
}

#[test]
fn a_hidden_correction_without_a_receipt_is_never_quoted_as_a_complete_command() {
    let (hub, session) = retry_chat();
    hub.append(&session, "mux", "turn_started", json!({"turnId":"cut","promptId":"parent"}));
    hub.append(&session, "mux", "user_message", json!({"steer":true,"turnId":"cut","promptId":"partial","hiddenContext":true,"text":"omitted-files"}));
    hub.append(&session, "mux", "agent_exited", json!({"turnId":"cut"}));
    assert!(hub.unread_steers(&session, "cut").is_empty());
}

#[tokio::test]
async fn an_exited_agent_retry_drops_a_correction_stopped_during_admission() {
    let (hub, session) = live_retry_chat().await;
    hub.append(&session, "mux", "turn_started", json!({"turnId":"cut","promptId":"original"}));
    for id in ["correction-one", "correction-two"] {
        hub.append(
            &session,
            "mux",
            "user_message",
            json!({"steer":true,"turnId":"cut","promptId":id,"text":id}),
        );
    }
    session.meta.lock().unwrap().last_turn = Some(json!({
        "turnId":"cut","promptId":"original","status":"failed","errorText":"agent process closed"
    }));
    hub.set_waiting_for_test(&session, "cut", RetryReason::Transport);
    let (entered, wait) = tokio::sync::oneshot::channel();
    let (release, gate) = tokio::sync::oneshot::channel();
    *hub.prompt_admission_seam.lock().unwrap() = Some((entered, gate));
    let retry = {
        let (hub, session) = (hub.clone(), session.clone());
        tokio::spawn(async move {
            hub.auto_resume(
                &session,
                CutTurn {
                    from: None,
                    prompt_id: "original",
                    turn_id: "cut",
                    control: Control::Local,
                    device: None,
                    trust_gate: false,
                    error: "agent process closed",
                    not_before: None,
                    slash: None,
                },
                1,
                None,
            )
            .await;
        })
    };
    let bound = Duration::from_secs(8);
    tokio::time::timeout(bound, wait).await.unwrap().unwrap();
    hub.stop_cancelled_prompt(&session, "correction-one").await;
    release.send(()).unwrap();
    tokio::time::timeout(bound, retry).await.unwrap().unwrap();
    let rows = hub.events(&session.id, 0, 1000).unwrap();
    let retries: Vec<_> = rows
        .iter()
        .filter(|r| r.kind == "user_message" && r.msg["promptId"] == "original~resume-1")
        .collect();
    assert_eq!(retries.len(), 1, "retry record missing or duplicated: {rows:?}");
    let text = retries[0].msg["text"].as_str().unwrap();
    assert!(text.contains("correction-two"), "{text}");
    assert!(!text.contains("correction-one"), "{text}");
    hub.shutdown_all().await;
}
