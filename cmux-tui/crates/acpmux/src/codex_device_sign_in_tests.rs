use super::*;

#[test]
fn the_refusal_names_the_device_code_sign_in_the_card_can_start() {
    let e = needed("devbox", "codex", "chat-1");
    assert!(e.message.starts_with(crate::codex_cloud_auth::NOT_SIGNED_IN), "{}", e.message);
    assert!(e.message.contains("devbox"), "{}", e.message);
    let data = e.data.unwrap();
    // The two the chat's sign-in card already reads.
    assert_eq!(data["errorKind"], "auth.signed_out");
    assert_eq!(data["reason"], "agent.sign_in_required");
    assert_eq!(data["details"]["harness"], "codex");
    assert_eq!(
        data["signIn"],
        json!({
            "agent": "codex",
            "kind": "device_code",
            "method": "_acpmux/agent_login/start",
            "params": {"agent": "codex", "sessionId": "chat-1"},
        })
    );
    // Never the words the pane reads as "open cmux on your Mac" only.
    assert!(!e.message.contains("needs the Mac to sign in"), "{}", e.message);
}

#[test]
fn a_start_with_no_chat_names_none() {
    assert_eq!(action(None)["params"], json!({"agent": "codex"}));
}

/// The kind survives the typing every failure gets (`recovery::annotate`).
#[test]
fn the_kind_stays_a_sign_in_through_annotate() {
    let mut e = needed("devbox", "codex", "chat-1");
    crate::recovery::annotate(&mut e, None);
    let data = e.data.unwrap();
    assert_eq!(data["errorKind"], "auth.signed_out");
    assert_eq!(data["signIn"]["kind"], "device_code");
}
