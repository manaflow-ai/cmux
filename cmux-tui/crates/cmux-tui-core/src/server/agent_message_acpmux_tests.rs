use super::session_info;
use serde_json::json;

#[test]
fn peer_session_info_is_allowed_only_for_forwarding() {
    assert!(session_info(&json!({"sessionId": "chat"}), "chat", true));
    assert!(session_info(&json!({"sessionId": "chat", "peer": null}), "chat", true));
    assert!(!session_info(&json!({"sessionId": "chat", "peer": "other"}), "chat", true));
    assert!(!session_info(&json!({"sessionId": "other"}), "chat", true));
    assert!(session_info(&json!({"sessionId": "chat", "peer": "other"}), "chat", false));
}

/// A named agent message a local sender sent with its host sender token
/// (`agent_message_sender_token.rs`) reaches acpmux with that token, which acpmux takes out first
/// and checks: `cmux agents chat send` from a Chief turn's shell went out with none, and the chat
/// drew it as "Unverified sender" (2026-12-16). An acpmux that does not take the token out is
/// never sent it, a message with no name presents none, and the token is dropped once handed over.
#[test]
fn a_named_message_presents_its_senders_host_token_to_an_acpmux_that_takes_it() {
    use crate::mux::agent_message_pump::Handover;
    use crate::server::agent_session_attach_tests::{FakeAcpmux, Fixture, SESSION, mux_with};
    let token = "a".repeat(64);
    let cases = [
        ("named", true, Some("Chief"), true),
        ("old", false, Some("Chief"), false),
        ("nameless", true, None, false),
    ];
    for (label, feature, name, presented) in cases {
        let fake = FakeAcpmux::start_with(
            &format!("amsg-tok-{label}"),
            Fixture { sender_token_feature: feature, ..Fixture::default() },
        );
        let mux = mux_with(&fake, &format!("amsg-tok-{label}"));
        let id = format!("msg-token-{label}-{}", std::process::id());
        crate::agent_message_sender_token::keep(&id, &token);
        let mut message =
            json!({"id": id, "sender": "cli", "thread_id": "thread-1", "body": "status: green"});
        if let Some(name) = name {
            message["sender_name"] = json!(name);
        }
        let handover = mux.acp_prompt_message(&message, &format!("acp:{SESSION}"));
        assert!(matches!(handover, Handover::Delivered), "{label}");
        let prompt = loop {
            let frame = fake.raw_frame();
            if frame["method"] == "session/prompt" {
                break frame;
            }
        };
        let mux_meta = &prompt["params"]["_meta"]["acpmux"];
        assert_eq!(mux_meta.get("senderToken").is_some(), presented, "{label}: {prompt}");
        if presented {
            assert_eq!(mux_meta["senderToken"], json!(token), "{label}");
            assert_eq!(mux_meta["provenance"]["fromName"], json!("Chief"), "{label}");
        }
        assert_eq!(crate::agent_message_sender_token::presented(&id), None, "{label}: kept");
    }
}
