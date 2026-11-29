use super::*;

fn exposure(blocked: &[&str]) -> SessionExposure {
    SessionExposure {
        available: true,
        configured: true,
        allowed: HashSet::new(),
        blocked: blocked.iter().map(|id| (*id).to_owned()).collect(),
    }
}

fn set_mode(mode: &str) -> String {
    json!({"jsonrpc": "2.0", "id": 7, "method": "session/set_mode", "params": {"sessionId": "s", "modeId": mode}})
        .to_string()
}

#[test]
fn a_phone_switches_agents_only_to_asking_modes() {
    for mode in PHONE_MODES {
        assert_eq!(refusal(&set_mode(mode)), None, "{mode}");
    }
    for mode in [
        "agent",
        "agent-full-access",
        "read-only",
        "acceptEdits",
        "bypassPermissions",
        "dontAsk",
        "auto",
        "build",
    ] {
        let answer: Value = serde_json::from_str(&refusal(&set_mode(mode)).expect(mode)).unwrap();
        assert_eq!(answer["id"], 7);
        assert_eq!(answer["error"]["data"]["reason"], "phone.mode_not_asking");
    }
}

#[test]
fn the_mode_config_option_is_held_to_the_same_rule() {
    let set = |id: &str, value: &str| {
        json!({"jsonrpc": "2.0", "id": 1, "method": "session/set_config_option",
               "params": {"sessionId": "s", "configId": id, "value": value}})
        .to_string()
    };
    assert_eq!(refusal(&set("mode", "ask")), None);
    assert!(refusal(&set("mode", "agent-full-access")).is_some());
    // Model and effort choose how it thinks, never what runs without asking.
    assert_eq!(refusal(&set("model", "gpt-5.5")), None);
    assert_eq!(refusal(&set("effort", "high")), None);
    // A missing or non-string mode is refused, not forwarded.
    let missing =
        json!({"jsonrpc": "2.0", "id": 2, "method": "session/set_mode", "params": {"sessionId": "s"}});
    assert!(refusal(&missing.to_string()).is_some());
}

#[test]
fn other_config_options_are_refused() {
    let set = |id: &str| {
        json!({"jsonrpc": "2.0", "id": 1, "method": "session/set_config_option",
               "params": {"sessionId": "s", "configId": id, "value": "x"}})
        .to_string()
    };
    for id in ["approval_policy", "sandbox", "approvalPolicy", "fast-mode"] {
        assert!(refusal(&set(id)).is_some(), "{id}");
    }
    let no_id = json!({"jsonrpc": "2.0", "id": 1, "method": "session/set_config_option", "params": {"sessionId": "s", "value": "x"}});
    assert!(refusal(&no_id.to_string()).is_some());
}

#[test]
fn wrapped_chat_ids_and_legacy_daemon_rows_cannot_bypass_exposure() {
    let hidden = "00000000-0000-7000-8000-000000000001";
    let state = exposure(&[hidden]);
    for reply in [
        json!({"session":{"sessionId":hidden,"text":"private"}}),
        json!({"agent_session":{"sessionId":hidden,"text":"private"}}),
    ] {
        assert!(filter_response(&reply.to_string(), &state, &HashSet::new()).is_none());
    }
    for row in [
        json!({"agent_session":hidden,"title":"private"}),
        json!({"extra":{"conversation":{"agent_session":{"session":hidden}}},"title":"private"}),
    ] {
        let reply = json!({"data":{"tabs":[row,{"title":"terminal"}]}}).to_string();
        let filtered: Value = serde_json::from_str(&filter_daemon_response(&reply, &state).unwrap()).unwrap();
        assert_eq!(filtered["data"]["tabs"], json!([{"title":"terminal"}]));
    }
    assert!(daemon_request_blocked(&json!({"agent_session":hidden}).to_string(), &state));
}

#[test]
fn catalog_queries_are_global_but_targeted_queries_are_checked() {
    for state in [SessionExposure::default(), exposure(&["00000000-0000-7000-8000-000000000001"])] {
        for method in GLOBAL_METHODS.iter().chain(["_acpmux/harnesses", "_acpmux/models"].iter()) {
            let global = json!({"id":1,"method":method,"params":{}}).to_string();
            assert!(exposure_refusal(&global, &state, &HashSet::new()).is_none());
            if state.configured {
                for key in ["sessionId", "session", "name"] {
                    let targeted =
                        json!({"id":2,"method":method,"params":{key:"00000000-0000-7000-8000-000000000001"}});
                    assert!(!global_request(&targeted));
                    assert!(exposure_refusal(&targeted.to_string(), &state, &HashSet::new()).is_some());
                    let malformed = json!({"id":3,"method":method,"params":{key:null}});
                    assert!(!global_request(&malformed));
                }
            }
        }
    }
}

#[test]
fn daemon_nested_projection_keeps_other_tabs_and_terminal_identity() {
    let blocked = "00000000-0000-7000-8000-000000000001";
    let visible = "sess-a";
    let state = exposure(&[blocked, "sess-blocked"]);
    let message = json!({"id":1,"data":{"session":"main","workspaces":[{"tabs":[
        {"id":"hidden","agent_session":{"session":blocked}},
        {"id":"short-hidden","extra":{"conversation":{"agent_session":{"session":"sess-blocked"}}}},
        {"id":"visible","agent_session":{"session":visible}},
        {"id":"terminal"}
    ]}]}})
    .to_string();
    let filtered: Value = serde_json::from_str(&filter_daemon_response(&message, &state).unwrap()).unwrap();
    assert_eq!(filtered["data"]["session"], "main");
    let tabs = filtered.pointer("/data/workspaces/0/tabs").unwrap().as_array().unwrap();
    assert_eq!(tabs.len(), 2);
    assert_eq!(tabs[0]["id"], "visible");
    assert_eq!(tabs[1]["id"], "terminal");
    let singleton = json!({"agent_session":{"session":blocked}}).to_string();
    assert_eq!(filter_daemon_response(&singleton, &state).as_deref(), Some("null"));
    let alias = json!({"cmd":"new-conversation-tab","agent_session":{"session":"alias"}}).to_string();
    assert!(daemon_request_blocked(&alias, &state));
}

#[test]
fn daemon_agent_rosters_events_and_projections_hide_blocked_agents() {
    let blocked = "00000000-0000-7000-8000-000000000001";
    let visible = "0b6c3f8e";
    let state = exposure(&[blocked]);
    for (key, hidden, shown) in [
        (
            "agents",
            json!({"surface":7,"state":"idle","agent_session_id":blocked,"last_prompt":"private"}),
            json!({"surface":8,"state":"idle","agent_session_id":visible}),
        ),
        (
            "agents",
            json!({"id":"hidden","extra":{"agent_session_id":blocked},"state":"idle"}),
            json!({"id":"visible","extra":{"agent_session_id":visible},"state":"idle"}),
        ),
    ] {
        let terminal = json!({"id":"terminal","session":blocked,"session_id":"main"});
        let message = json!({"id":1,"data":{key:[hidden,shown.clone(),terminal.clone()]}});
        let filtered: Value =
            serde_json::from_str(&filter_daemon_response(&message.to_string(), &state).unwrap()).unwrap();
        assert_eq!(filtered["data"][key], json!([shown, terminal]));
    }
    let event = json!({"event":"agent-changed","surface":7,"agent_session_id":blocked,
                       "state":"idle","last_prompt":"private"});
    assert_eq!(filter_daemon_response(&event.to_string(), &state).as_deref(), Some("null"));
}

#[test]
fn daemon_expected_agent_is_checked_independently_of_terminal_session() {
    let blocked = "00000000-0000-7000-8000-000000000001";
    let visible = "0b6c3f8e";
    let state = exposure(&[blocked]);
    let request = json!({"id":1,"cmd":"send","surface":7,"text":"private",
                         "expect_agent":{"session":blocked},"submit":true});
    assert!(daemon_request_blocked(&request.to_string(), &state));
    let visible_request = json!({"id":2,"cmd":"send","surface":8,"text":"hello",
                                 "expect_agent":{"session":visible},"submit":true});
    assert!(!daemon_request_blocked(&visible_request.to_string(), &state));
    let terminal = json!({"id":3,"cmd":"send","surface":9,"session":blocked,"text":"ls"});
    assert!(!daemon_request_blocked(&terminal.to_string(), &state));
}

#[test]
fn exposure_keeps_unmentioned_chats_and_rejects_blocked_batches() {
    let state = exposure(&["00000000-0000-7000-8000-000000000001"]);
    let visible = r#"{"jsonrpc":"2.0","id":1,"method":"session/prompt","params":{"sessionId":"00000000-0000-7000-8000-000000000002"}}"#;
    assert_eq!(exposure_refusal(visible, &state, &HashSet::new()), None);
    let batch = format!(
        "[{visible},{{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"session/prompt\",\"params\":{{\"sessionId\":\"00000000-0000-7000-8000-000000000001\"}}}}]"
    );
    assert!(exposure_refusal(&batch, &state, &HashSet::new()).is_some());
}

#[test]
fn nested_lists_are_filtered_and_binary_is_not_used_as_json() {
    let state = exposure(&["00000000-0000-7000-8000-000000000001"]);
    let reply = r#"{"jsonrpc":"2.0","id":1,"result":{"data":{"sessions":[{"sessionId":"00000000-0000-7000-8000-000000000002"},{"sessionId":"00000000-0000-7000-8000-000000000001"}]}}}"#;
    let filtered = filter_response(reply, &state, &HashSet::new()).unwrap();
    assert!(filtered.contains("00000000-0000-7000-8000-000000000002"));
    assert!(!filtered.contains("00000000-0000-7000-8000-000000000001"));
    assert!(filter_response("not-json", &state, &HashSet::new()).is_none());
}

#[test]
fn server_approval_replies_are_allowed_only_when_correlated() {
    let state = exposure(&[]);
    let answer = r#"{"jsonrpc":"2.0","id":"approval-1","result":{"approved":true}}"#;
    assert!(exposure_refusal(answer, &state, &HashSet::new()).is_some());
    let mut replies = HashMap::new();
    replies.insert("\"approval-1\"".into(), "00000000-0000-7000-8000-000000000002".into());
    assert_eq!(exposure_refusal_with_replies(answer, &state, &HashSet::new(), &replies), None);
}

#[test]
fn aliases_and_conflicting_target_keys_fail_closed() {
    let state = exposure(&["00000000-0000-7000-8000-000000000001"]);
    let alias =
        json!({"jsonrpc":"2.0","id":1,"method":"session/prompt","params":{"sessionId":"short"}}).to_string();
    assert!(exposure_refusal(&alias, &state, &HashSet::new()).is_some());
    let conflicting = json!({"jsonrpc":"2.0","id":2,"method":"session/prompt","params":{"sessionId":"00000000-0000-7000-8000-000000000002","name":"00000000-0000-7000-8000-000000000001"}}).to_string();
    assert!(exposure_refusal(&conflicting, &state, &HashSet::new()).is_some());
}

#[test]
fn session_new_batch_response_binds_each_returned_chat() {
    let reply = r#"[{"jsonrpc":"2.0","id":1,"result":{"sessionId":"00000000-0000-7000-8000-000000000003"}},{"jsonrpc":"2.0","id":2,"result":{"sessionId":"00000000-0000-7000-8000-000000000004"}}]"#;
    let mut sessions = returned_sessions(reply);
    sessions.sort();
    assert_eq!(
        sessions,
        vec![
            ("1".into(), "00000000-0000-7000-8000-000000000003".into()),
            ("2".into(), "00000000-0000-7000-8000-000000000004".into())
        ]
    );
}

/// A Mac-started Codex chat in `agent` (no asking) is not driven from a phone.
#[test]
fn control_of_a_session_needs_its_current_mode_to_ask() {
    let prompt = json!({"jsonrpc": "2.0", "id": 9, "method": "session/prompt", "params": {"sessionId": "s1", "prompt": []}});
    let (id, session) = controlled_session(&prompt.to_string()).unwrap();
    assert_eq!((id.clone(), session.as_str()), (json!(9), "s1"));
    let answer: Value = serde_json::from_str(&mode_refusal(&id, Some("agent")).unwrap()).unwrap();
    assert_eq!(answer["id"], 9);
    assert_eq!(answer["error"]["data"]["reason"], "phone.mode_not_asking");
    assert!(mode_refusal(&id, Some("agent-full-access")).is_some());
    assert!(mode_refusal(&id, Some("bypassPermissions")).is_some());
    assert_eq!(mode_refusal(&id, Some("ask")), None);
    assert_eq!(mode_refusal(&id, Some("default")), None);
    assert_eq!(mode_refusal(&id, None), None);
    // acpmux also takes the session as `session` or `name`.
    for key in ["session", "name"] {
        let r = json!({"jsonrpc": "2.0", "id": 4, "method": "session/prompt", "params": {key: "s2", "prompt": []}});
        assert_eq!(controlled_session(&r.to_string()).map(|(_, s)| s).as_deref(), Some("s2"), "{key}");
    }
    // Answering a pending permission is the asking itself.
    let answer = json!({"jsonrpc": "2.0", "id": 2, "method": "_acpmux/permission_respond", "params": {"sessionId": "s1"}});
    assert!(controlled_session(&answer.to_string()).is_none());
    for m in ["session/fork", "session/load", "session/resume", "_acpmux/handoff_prepare"] {
        let r = json!({"jsonrpc": "2.0", "id": 3, "method": m, "params": {"sessionId": "s1"}});
        assert!(controlled_session(&r.to_string()).is_some(), "{m}");
    }
}

#[test]
fn both_fork_names_have_identical_phone_controls() {
    for key in ["sessionId", "session", "name"] {
        for method in ["session/fork", "acp.session.fork"] {
            let request = json!({"jsonrpc": "2.0", "id": 17, "method": method,
                "params": {key: "source", "throughSeq": 12}});
            let text = request.to_string();
            let (id, session) = controlled_session(&text).expect(method);
            assert_eq!((id.clone(), session.as_str()), (json!(17), "source"));
            for mode in PHONE_MODES {
                assert_eq!(mode_refusal(&id, Some(mode)), None, "{method}: {mode}");
            }
            for mode in ["agent", "agent-full-access", "bypassPermissions"] {
                let refused: Value =
                    serde_json::from_str(&mode_refusal(&id, Some(mode)).expect(method)).unwrap();
                assert_eq!(refused["id"], 17);
                assert_eq!(refused["error"]["data"]["reason"], "phone.mode_not_asking");
                let marked: Value = serde_json::from_str(&marked(&text).unwrap()).unwrap();
                assert_eq!(marked["params"]["_meta"]["acpmux"]["requireFullAccess"], true);
                assert_eq!(marked["params"][key], "source");
                assert_eq!(marked["params"]["throughSeq"], 12);
                assert_eq!(marked["method"], method);
            }
        }
    }
}

#[test]
fn retry_checks_the_current_mode_and_requires_full_access_when_it_does_not_ask() {
    let retry = json!({"jsonrpc": "2.0", "id": 12, "method": "_acpmux/retry",
                       "params": {"sessionId": "s1"}})
    .to_string();
    let (id, session) = controlled_session(&retry).expect("retry controls the existing session");
    assert_eq!(session, "s1");
    assert_eq!(mode_refusal(&id, Some("ask")), None);
    let refusal: Value = serde_json::from_str(
        &mode_refusal(&id, Some("agent-full-access")).expect("refused on the dashboard token"),
    )
    .unwrap();
    assert_eq!(refusal["id"], 12);
    assert_eq!(refusal["error"]["data"]["reason"], "phone.mode_not_asking");
    let marked_retry: Value = serde_json::from_str(&marked(&retry).unwrap()).unwrap();
    assert_eq!(marked_retry["params"]["_meta"]["acpmux"]["requireFullAccess"], true);
    assert_eq!(marked_retry["method"], "_acpmux/retry");
    assert_eq!(marked_retry["params"]["sessionId"], "s1");
}

/// On a phone's own credential, what the filter refuses goes on marked, for acpmux to
/// run only when that phone's Full-access setting covers it.
#[test]
fn a_refused_request_is_marked_for_acpmux_to_decide() {
    let marked_set: Value = serde_json::from_str(&marked(&set_mode("agent-full-access")).unwrap()).unwrap();
    assert_eq!(marked_set["params"]["_meta"]["acpmux"]["requireFullAccess"], true);
    assert_eq!(marked_set["params"]["modeId"], "agent-full-access");
    let prompt = json!({"jsonrpc": "2.0", "id": 3, "method": "session/prompt",
                        "params": {"sessionId": "s", "prompt": [], "_meta": {"acpmux": {"via": "x"}}}});
    let batch = Value::Array(vec![prompt, serde_json::from_str(&set_mode("agent")).unwrap()]);
    let marked_batch: Value = serde_json::from_str(&marked(&batch.to_string()).unwrap()).unwrap();
    for request in marked_batch.as_array().unwrap() {
        assert_eq!(request["params"]["_meta"]["acpmux"]["requireFullAccess"], true, "{request}");
    }
    assert_eq!(marked_batch[0]["params"]["_meta"]["acpmux"]["via"], "x", "the rest of _meta stays");
    // A brief steer prompts a chat the filter cannot check: refused, or marked.
    let steer = json!({"jsonrpc": "2.0", "id": 5, "method": "_acpmux/steer", "params": {"briefId": "b", "text": "go"}});
    assert!(refusal(&steer.to_string()).is_some(), "refused on the dashboard token");
    let marked_steer: Value = serde_json::from_str(&marked(&steer.to_string()).unwrap()).unwrap();
    assert_eq!(marked_steer["params"]["_meta"]["acpmux"]["requireFullAccess"], true);
    // No params object to mark: not forwarded.
    let bare = json!({"jsonrpc": "2.0", "id": 1, "method": "session/set_mode"});
    assert_eq!(marked(&bare.to_string()), None);
    assert_eq!(marked("not json"), None);
}

#[test]
fn other_messages_and_batches() {
    let prompt = json!({"jsonrpc": "2.0", "id": 3, "method": "session/prompt", "params": {"sessionId": "s", "prompt": []}});
    assert_eq!(refusal(&prompt.to_string()), None);
    assert_eq!(refusal(r#"{"jsonrpc":"2.0","id":4,"result":{}}"#), None);
    let batch = Value::Array(vec![prompt, serde_json::from_str(&set_mode("agent")).unwrap()]);
    assert!(refusal(&batch.to_string()).is_some());
}
