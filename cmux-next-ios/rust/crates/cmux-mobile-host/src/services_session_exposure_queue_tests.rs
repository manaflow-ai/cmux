use super::*;

const CHAT: &str = "00000000-0000-7000-8000-000000000001";

#[test]
fn queued_daemon_command_and_reply_use_current_policy() {
    let (tx, rx) = tokio::sync::watch::channel(crate::control::SessionExposure::default());
    let request = serde_json::json!({"id":"queued","cmd":"new-conversation-tab",
        "agent_session":{"session":CHAT}})
    .to_string()
    .into_bytes();
    let reply = serde_json::json!({"id":"list","data":{"tabs":[
        {"id":"hidden","agent_session":{"session":CHAT}}, {"id":"terminal"}
    ]}})
    .to_string()
    .into_bytes();
    assert!(daemon_exposure_refusal(&request, Some(&rx)).is_none());
    assert!(
        String::from_utf8(exposed_daemon_line(reply.clone(), Some(&rx)).unwrap()).unwrap().contains("hidden")
    );
    // The side worker/reply queue was waiting while the person revoked this chat.
    tx.send_replace(crate::control::SessionExposure {
        configured: true,
        blocked: [CHAT.to_owned()].into_iter().collect(),
        ..crate::control::SessionExposure::default()
    });
    let refused: Value =
        serde_json::from_slice(&daemon_exposure_refusal(&request, Some(&rx)).unwrap()).unwrap();
    assert_eq!(refused["id"], "queued");
    let filtered: Value = serde_json::from_slice(&exposed_daemon_line(reply, Some(&rx)).unwrap()).unwrap();
    assert_eq!(filtered.pointer("/data/tabs").unwrap().as_array().unwrap().len(), 1);
    assert_eq!(filtered["data"]["tabs"][0]["id"], "terminal");
}
