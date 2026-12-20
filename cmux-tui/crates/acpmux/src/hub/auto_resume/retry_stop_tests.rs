use super::*;

#[test]
fn an_exited_agent_retry_quotes_only_the_uncancelled_correction() {
    let (hub, session) = retry_chat();
    hub.append(&session, "mux", "turn_started", json!({"turnId":"cut","promptId":"parent"}));
    for id in ["withdrawn", "kept"] {
        hub.append(
            &session,
            "mux",
            "user_message",
            json!({"steer":true,"turnId":"cut","promptId":id,"text":id}),
        );
    }
    hub.append(&session, "mux", "prompt_stop_requested", json!({"promptId":"withdrawn"}));
    hub.append(&session, "mux", "agent_exited", json!({"turnId":"cut"}));
    assert_eq!(hub.unread_steers(&session.id, "cut"), ["kept"]);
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
    assert_eq!(hub.unread_steers(&session.id, "cut"), ["kept"]);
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
    assert_eq!(hub.unread_steers(&session.id, "cut"), ["kept"]);
    hub.append(
        &session,
        "mux",
        "user_message",
        json!({"steer":true,"turnId":"cut","promptId":"private","text":"complete"}),
    );
    assert_eq!(hub.unread_steers(&session.id, "cut"), ["kept", "complete"]);
}

#[test]
fn a_hidden_correction_without_a_receipt_is_never_quoted_as_a_complete_command() {
    let (hub, session) = retry_chat();
    hub.append(&session, "mux", "turn_started", json!({"turnId":"cut","promptId":"parent"}));
    hub.append(&session, "mux", "user_message", json!({"steer":true,"turnId":"cut","promptId":"partial","hiddenContext":true,"text":"omitted-files"}));
    hub.append(&session, "mux", "agent_exited", json!({"turnId":"cut"}));
    assert!(hub.unread_steers(&session.id, "cut").is_empty());
}
