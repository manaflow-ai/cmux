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
