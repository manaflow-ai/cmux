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
    }).into());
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
    let hydrated = hub.transcript(&session, 65_536, "original~resume-1").unwrap();
    assert!(
        !hydrated.contains("correction-one") && hydrated.contains("correction-two"),
        "{hydrated}"
    );
    session.meta.lock().unwrap().agent_behind_seq = Some(0);
    let missed = hub.missed_turns(&session, 65_536).unwrap().to_string();
    assert!(!missed.contains("correction-one") && missed.contains("correction-two"), "{missed}");
    hub.shutdown_all().await;
}

#[test]
fn a_queue_wrapper_transport_failure_leaves_the_unread_correction_for_retry() {
    let (hub, session) = retry_chat();
    hub.append(&session, "mux", "turn_started", json!({"turnId":"parent","promptId":"root"}));
    hub.append(
        &session,
        "mux",
        "user_message",
        json!({"turnId":"parent","promptId":"edit","steer":true,"text":"hold publication"}),
    );
    hub.append(
        &session,
        "mux",
        "prompt_refused",
        json!({"turnId":"queue","promptId":"edit","error":"agent process closed"}),
    );
    assert_eq!(hub.unread_steers(&session, "parent"), ["hold publication"]);
}

#[test]
fn hydration_retains_read_steers_and_excludes_legacy_withdrawals() {
    let (hub, session) = retry_chat();
    hub.append(&session, "mux", "turn_started", json!({"turnId":"cut","promptId":"parent"}));
    for id in ["already-read", "withdrawn", "cancelled"] {
        hub.append(
            &session,
            "mux",
            "user_message",
            json!({"turnId":"cut","promptId":id,"steer":true,"text":id}),
        );
    }
    hub.append(&session, "mux", "steer_read", json!({"turnId":"cut","promptId":"already-read"}));
    hub.append(&session, "mux", "steer_withdrawn", json!({"turnId":"cut","promptId":"withdrawn"}));
    for id in ["already-read", "cancelled"] {
        hub.append(&session, "mux", "prompt_stop_requested", json!({"promptId":id}));
    }
    hub.append(
        &session,
        "mux",
        "user_message",
        json!({"turnId":"new","promptId":"withdrawn","steer":true,"text":"fresh correction"}),
    );
    let text = hub.transcript(&session, 65_536, "other").unwrap();
    assert!(text.contains("already-read") && text.contains("fresh correction"), "{text}");
    assert!(!text.contains("withdrawn") && !text.contains("cancelled"), "{text}");
    session.meta.lock().unwrap().agent_behind_seq = Some(0);
    let missed = hub.missed_turns(&session, 65_536).unwrap().to_string();
    assert!(missed.contains("already-read") && missed.contains("fresh correction"), "{missed}");
    assert!(!missed.contains("withdrawn") && !missed.contains("cancelled"), "{missed}");
}

#[test]
fn both_replay_paths_forget_only_the_recovered_echo_after_removal_or_edit() {
    for kind in ["queue_removed", "queue_updated"] {
        let (hub, session) = retry_chat();
        hub.append(&session, "mux", "turn_started", json!({"turnId":"cut","promptId":"parent"}));
        for id in ["withdrawn", "pending"] {
            let echo = hub.append(
                &session,
                "mux",
                "user_message",
                json!({"turnId":"cut","promptId":id,"steer":true,"text":id}),
            );
            hub.append(
                &session,
                "mux",
                "queued",
                json!({"turnId":"queue","promptId":id,"recoveredSteerSeq":echo.seq}),
            );
        }
        hub.append(
            &session,
            "mux",
            kind,
            json!({"turnId":"queue","promptId":"withdrawn","text":"edited"}),
        );
        hub.append(
            &session,
            "mux",
            "user_message",
            json!({"turnId":"new","promptId":"withdrawn","steer":true,"text":"fresh admission"}),
        );
        session.meta.lock().unwrap().agent_behind_seq = Some(0);
        let full = hub.transcript(&session, 65536, "next").unwrap();
        let missed = hub.missed_turns(&session, 65536).unwrap();
        for text in [full.as_str(), missed["text"].as_str().unwrap()] {
            assert!(!text.contains("withdrawn"), "{kind} {text}");
            assert!(text.contains("pending") && text.contains("fresh admission"), "{kind} {text}");
        }
    }
}

#[test]
fn a_steer_from_after_the_restore_point_still_obeys_an_earlier_stop() {
    let (hub, session) = retry_chat();
    let stop = hub.append(&session, "mux", "prompt_stop_requested", json!({"promptId":"never"}));
    hub.append(
        &session,
        "mux",
        "user_message",
        json!({"turnId":"cut","promptId":"never","steer":true,"text":"unread instruction"}),
    );
    hub.append(
        &session,
        "mux",
        "user_message",
        json!({"turnId":"next","promptId":"yes","text":"keep this"}),
    );
    session.meta.lock().unwrap().agent_behind_seq = Some(stop.seq);
    let full = hub.transcript(&session, 65536, "next").unwrap();
    let missed = hub.missed_turns(&session, 65536).unwrap();
    for text in [full.as_str(), missed["text"].as_str().unwrap()] {
        assert!(text.contains("keep this"), "{text}");
        assert!(!text.contains("unread instruction"), "{text}");
    }
}
