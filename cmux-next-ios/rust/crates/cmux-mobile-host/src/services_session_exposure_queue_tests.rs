use super::*;

#[test]
fn an_unresolved_request_gets_its_own_id_back() {
    let reply: Value = serde_json::from_str(&unresolved_reply(
        r#"{"jsonrpc":"2.0","id":"put-1","method":"_acpmux/file_put_begin","params":{"sessionId":"s"}}"#,
        &Unresolvable::default(),
    ))
    .unwrap();
    assert_eq!(reply["id"], "put-1");
    assert_eq!(reply["error"]["code"], -32602);
}

#[test]
fn an_unresolved_batch_gets_one_error_per_request() {
    let reply: Value = serde_json::from_str(&unresolved_reply(
        r#"[{"jsonrpc":"2.0","id":7,"method":"session/load","params":{"sessionId":"s"}},
               {"jsonrpc":"2.0","method":"session/cancel","params":{"sessionId":"s"}},
               {"jsonrpc":"2.0","id":"r","result":{}}]"#,
        &Unresolvable::default(),
    ))
    .unwrap();
    let ids: Vec<Value> = reply.as_array().unwrap().iter().map(|e| e["id"].clone()).collect();
    assert_eq!(ids, vec![serde_json::json!(7)]);
}

#[test]
fn an_unreachable_chat_says_which_chat_and_why() {
    let why = Unresolvable {
        method: Some("_acpmux/attach".into()),
        session: Some("fs-agent-lane-60/01a2287b".into()),
        acpmux_error: Some(serde_json::json!({
            "code": "runtime",
            "message": "fs-agent-lane-60 is not connected",
            "data": {"detail": "the request was not sent", "details": {"peer": "fs-agent-lane-60"}},
        })),
        remembered: false,
    };
    let reply: Value = serde_json::from_str(&unresolved_reply(
        r#"{"jsonrpc":"2.0","id":4,"method":"_acpmux/attach","params":{"sessionId":"fs-agent-lane-60/01a2287b"}}"#,
        &why,
    ))
    .unwrap();
    assert_eq!(reply["id"], 4);
    assert_eq!(reply["error"]["code"], -32602);
    assert_eq!(reply["error"]["message"], "fs-agent-lane-60 is not connected");
    assert_eq!(reply["error"]["data"]["reason"], "session_unreachable");
    assert_eq!(reply["error"]["data"]["sessionId"], "fs-agent-lane-60/01a2287b");
    assert_eq!(reply["error"]["data"]["acpmux"]["data"]["details"]["peer"], "fs-agent-lane-60");
    assert!(reply["error"]["data"]["retryAfterMs"].as_u64().unwrap() > 0);
}

#[test]
fn an_unreachable_session_is_remembered_for_a_while_only() {
    let sessions = UnreachableSessions(std::sync::Mutex::new(HashMap::new()));
    assert!(sessions.recent("far/chat").is_none());
    sessions.remember("far/chat", Some(serde_json::json!({"message": "down"})));
    assert_eq!(sessions.recent("far/chat"), Some(Some(serde_json::json!({"message": "down"}))));
    sessions.forget("far/chat");
    assert!(sessions.recent("far/chat").is_none());
    sessions.remember("slow/chat", None);
    sessions.0.lock().unwrap().get_mut("slow/chat").unwrap().0 -= UNREACHABLE_FOR;
    assert!(sessions.recent("slow/chat").is_none(), "an entry past UNREACHABLE_FOR is asked again");
}

#[test]
fn an_unreadable_message_still_gets_an_error() {
    let reply: Value = serde_json::from_str(&unresolved_reply("not json", &Unresolvable::default())).unwrap();
    assert!(reply["id"].is_null());
    assert_eq!(reply["error"]["code"], -32602);
}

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
