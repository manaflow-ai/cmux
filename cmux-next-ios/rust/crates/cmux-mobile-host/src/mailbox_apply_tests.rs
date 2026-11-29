use super::*;
use crate::mailbox::Target;

fn reply(kind: &str, action: ActionKind) -> Reply {
    Reply {
        id: "r1".into(),
        phone: "phone-1".into(),
        kind: kind.into(),
        target: Target {
            session_id: Some("s1".into()),
            permission_id: Some("p1".into()),
            conversation_id: Some("conv_A".into()),
            tab_id: Some("s7".into()),
            notification_id: Some("12".into()),
        },
        action,
        option_id: Some("allow".into()),
        answers: None,
        text: Some("ship it".into()),
        approval: Some(json!({"acpmux": {"decisionNonce": "n", "approverDecision": {"approver": "phone-1",
                              "expiresAt": 1, "signature": "ab"}}})),
        steer: true,
        queue: None,
        nonce: "n".repeat(16),
        expires_at: 1,
    }
}

fn pending() -> Value {
    json!({"permissionId": "p1", "request": {"options": [
        {"optionId": "allow", "kind": "allow_once"}, {"optionId": "always", "kind": "allow_always"},
        {"optionId": "no", "kind": "reject_once"}]}})
}

#[test]
fn an_info_answer_must_name_a_canonical_session() {
    assert_eq!(resolved_session(&json!({"sessionId": "s-canonical"})).unwrap(), "s-canonical");
    assert!(resolved_session(&json!({"sessionId": ""})).is_err());
    assert!(resolved_session(&json!({"pending": []})).is_err());
}

#[test]
fn exposure_checks_use_the_resolved_session_id() {
    let (tx, exposure) = tokio::sync::watch::channel(crate::control::SessionExposure {
        available: true,
        configured: true,
        allowed: Default::default(),
        blocked: ["s-canonical".to_owned()].into_iter().collect(),
    });
    assert!(exposure_allows(Some(&exposure), Some("s-canonical")).is_err());
    assert!(exposure_allows(Some(&exposure), Some("visible-alias")).is_ok());
    let previous = exposure.borrow().clone();
    tx.send_replace(crate::control::SessionExposure { available: false, ..previous });
    assert!(exposure_allows(Some(&exposure), Some("visible-alias")).is_err());
}

#[test]
fn an_allow_carries_the_phones_approval_and_a_deny_none() {
    let allow = permission_params(&reply("permission", ActionKind::Allow), &pending()).unwrap();
    assert_eq!(allow["optionId"], "allow");
    assert_eq!(allow["_meta"]["acpmux"]["approverDecision"]["approver"], "phone-1");
    // Without the approval, or with another phone's: refused before acpmux.
    let mut bare = reply("permission", ActionKind::Allow);
    bare.approval = None;
    assert!(permission_params(&bare, &pending()).is_err());
    let mut borrowed = reply("permission", ActionKind::Allow);
    borrowed.approval = Some(json!({"acpmux": {"approverDecision": {"approver": "phone-2"}}}));
    assert!(permission_params(&borrowed, &pending()).is_err());
    // A deny names a reject option and carries no approval.
    let mut deny = reply("permission", ActionKind::Deny);
    deny.option_id = Some("no".into());
    let params = permission_params(&deny, &pending()).unwrap();
    assert!(params.get("_meta").is_none());
    // A "deny" that names an allow option, an allow that names a reject one, an unknown option: refused.
    let mut sneaky = reply("permission", ActionKind::Deny);
    sneaky.option_id = Some("always".into());
    assert!(permission_params(&sneaky, &pending()).is_err());
    let mut backwards = reply("permission", ActionKind::Allow);
    backwards.option_id = Some("no".into());
    assert!(permission_params(&backwards, &pending()).is_err());
    let mut unknown = reply("permission", ActionKind::Allow);
    unknown.option_id = Some("other".into());
    assert!(permission_params(&unknown, &pending()).is_err());
}

#[test]
fn a_deny_with_no_option_takes_the_prompts_own_reject() {
    let mut deny = reply("permission", ActionKind::Deny);
    deny.option_id = None;
    assert_eq!(permission_params(&deny, &pending()).unwrap()["optionId"], "no");
    let only_always = json!({"permissionId": "p1", "request": {"options": [
        {"optionId": "allow", "kind": "allow_once"}, {"optionId": "never", "kind": "reject_always"}]}});
    assert_eq!(permission_params(&deny, &only_always).unwrap()["optionId"], "never");
    let none =
        json!({"permissionId": "p1", "request": {"options": [{"optionId": "allow", "kind": "allow_once"}]}});
    assert!(permission_params(&deny, &none).is_err());
    // An allow never picks an option for itself.
    let mut allow = reply("permission", ActionKind::Allow);
    allow.option_id = None;
    assert!(permission_params(&allow, &pending()).is_err());
}

#[test]
fn a_prompt_is_run_once_whichever_way_it_came() {
    // The link sends `resend: true` too: acpmux finds the id in its log even after a restart.
    // It steers a running turn, as the link's reply and Send in the chat do.
    let params = prompt_params(&reply("completed", ActionKind::Text));
    assert_eq!(params["_meta"]["acpmux"], json!({"promptId": "r1", "steer": true, "resend": true}));
}

#[test]
fn a_send_is_the_chats_own_send_keyed_by_its_client_message_id() {
    // The link copy of the chat's Send (`session/prompt` with the composer's client message
    // id as `promptId`) and its mailbox copy name one prompt: acpmux runs it once.
    let mut send = reply("send", ActionKind::Text);
    send.id = "msg-7f3a".into();
    let mailbox_copy = prompt_params(&send);
    let link_copy = json!({"sessionId": "s1", "prompt": [{"type": "text", "text": "ship it"}],
                           "_meta": {"acpmux": {"promptId": "msg-7f3a", "steer": true}}});
    assert_eq!(mailbox_copy["_meta"]["acpmux"]["promptId"], link_copy["_meta"]["acpmux"]["promptId"]);
    assert_eq!(mailbox_copy["_meta"]["acpmux"]["resend"], true);
    assert_eq!(mailbox_copy["prompt"], link_copy["prompt"]);
    // `steer: false` from the phone queues it as the next turn.
    send.steer = false;
    assert_eq!(prompt_params(&send)["_meta"]["acpmux"]["steer"], false);
    let request =
        json!({"jsonrpc": "2.0", "id": 1, "method": "session/prompt", "params": prompt_params(&send)});
    assert!(crate::acpmux_policy::refusal(&request.to_string()).is_none());
}

#[test]
fn a_compose_is_a_queue_edit_or_remove_and_a_gone_prompt_is_not_pending() {
    let compose = |op: &str, text: Option<&str>, index: Option<u64>| {
        let mut r = reply("compose", ActionKind::Queue);
        r.queue = Some(crate::mailbox::QueueAction {
            op: op.into(),
            prompt_id: "q1".into(),
            text: text.map(str::to_owned),
            index,
        });
        compose_request(&r).unwrap()
    };
    assert_eq!(
        compose("update", Some("new words"), None),
        (
            "_acpmux/queue_edit",
            json!({"sessionId": "s1", "promptId": "q1", "op": "update", "text": "new words"})
        )
    );
    assert_eq!(
        compose("move", None, Some(0)),
        ("_acpmux/queue_edit", json!({"sessionId": "s1", "promptId": "q1", "op": "move", "index": 0}))
    );
    assert_eq!(
        compose("send_now", None, None),
        ("_acpmux/queue_edit", json!({"sessionId": "s1", "promptId": "q1", "op": "send_now"}))
    );
    assert_eq!(
        compose("remove", None, None),
        ("_acpmux/queue_remove", json!({"sessionId": "s1", "promptId": "q1"}))
    );
    assert!(compose_request(&reply("compose", ActionKind::Queue)).is_err());
    // Both pass the phone's acpmux narrowing.
    for (method, params) in [compose("update", Some("x"), None), compose("remove", None, None)] {
        let request = json!({"jsonrpc": "2.0", "id": 1, "method": method, "params": params});
        assert!(crate::acpmux_policy::refusal(&request.to_string()).is_none(), "{method}");
    }
    // acpmux's answers: changed, or the prompt no longer waits.
    assert_eq!(compose_outcome("_acpmux/queue_edit", &json!({"ok": true, "op": "update"})), Ok(()));
    assert_eq!(compose_outcome("_acpmux/queue_edit", &json!({"ok": false})), Err(Rejection::NotPending));
    assert_eq!(compose_outcome("_acpmux/queue_remove", &json!({"removed": true})), Ok(()));
    assert_eq!(
        compose_outcome("_acpmux/queue_remove", &json!({"removed": false})),
        Err(Rejection::NotPending)
    );
    assert!(matches!(compose_outcome("_acpmux/queue_edit", &json!({})), Err(Rejection::Refused(_))));
}

#[test]
fn an_unreachable_acpmux_is_unavailable_not_a_gone_prompt() {
    // A lost socket or a timeout is not an answer: the item stays held and is retried.
    assert!(matches!(gone_unless_unreachable(unavailable("acpmux closed")), Rejection::Unavailable(_)));
    // An answer that the session or prompt is not there is final.
    assert_eq!(gone_unless_unreachable(Rejection::Refused("no such session".into())), Rejection::NotPending);
    assert_eq!(gone_unless_unreachable(Rejection::NotPending), Rejection::NotPending);
}

#[test]
fn a_terminal_reply_goes_only_to_the_program_that_asked() {
    const NOW_MS: u64 = 1_792_540_900_000;
    let row = json!({"notification": 12, "surface": 7, "reply": true, "created_at_ms": NOW_MS - 60_000,
                     "poster_pid": 4242, "poster_executable": "/usr/bin/vim"});
    let info = json!({"data": {"foreground_pid": 4242, "foreground_executable": "/usr/bin/vim"}});
    assert_eq!(reply_target(&row, &info, NOW_MS).unwrap(), "/usr/bin/vim");
    // Another program holds the terminal now (ssh, sudo, psql...), or the same name in a new process.
    let other = json!({"data": {"foreground_pid": 5000, "foreground_executable": "/usr/bin/ssh"}});
    assert_eq!(reply_target(&row, &other, NOW_MS), Err(Rejection::NotPending));
    let restarted = json!({"data": {"foreground_pid": 5001, "foreground_executable": "/usr/bin/vim"}});
    assert_eq!(reply_target(&row, &restarted, NOW_MS), Err(Rejection::NotPending));
    // A poster that never asked for replies, a row too old, a daemon that records no poster.
    let mut no_reply = row.clone();
    no_reply["reply"] = json!(false);
    assert!(matches!(reply_target(&no_reply, &info, NOW_MS), Err(Rejection::Refused(_))));
    let old = NOW_MS + TERMINAL_REPLY_AGE.as_millis() as u64;
    assert_eq!(reply_target(&row, &info, old), Err(Rejection::NotPending));
    let mut anonymous = row;
    anonymous.as_object_mut().unwrap().remove("poster_pid");
    assert!(matches!(reply_target(&anonymous, &info, NOW_MS), Err(Rejection::Refused(_))));
    // The shell that posted it (`cmux notify --reply` typed at a prompt) gets nothing.
    let shell_row = json!({"notification": 12, "surface": 7, "reply": true, "created_at_ms": NOW_MS,
                           "poster_pid": 10, "poster_executable": "/bin/zsh"});
    let shell = json!({"data": {"foreground_pid": 10, "foreground_executable": "/bin/zsh"}});
    assert!(matches!(reply_target(&shell_row, &shell, NOW_MS), Err(Rejection::Refused(_))));
}

#[test]
fn an_agents_notification_uses_expect_agent_where_the_daemon_has_it() {
    let identify = json!({"id": "x", "ok": true, "data": {"capabilities": ["send-expect-foreground-v1", SEND_EXPECT_AGENT]}});
    assert!(has_capability(&identify, SEND_EXPECT_AGENT));
    assert!(!has_capability(
        &json!({"data": {"capabilities": ["send-expect-foreground-v1"]}}),
        SEND_EXPECT_AGENT
    ));
    let line = agent_reply_line(7, "run the tests", "/usr/local/bin/claude", "0b6c3f8e");
    assert_eq!(line["submit"], true);
    // The daemon refuses `expect_agent` without the agent's session (review 2, N1).
    assert_eq!(line["expect_agent"], json!({"session": "0b6c3f8e"}));
    assert_eq!(line["expect_foreground"], "/usr/local/bin/claude");
    // `identify` passes this host's policy.
    let daemon = DaemonPolicy::new("phone-1");
    let identify = serde_json::to_vec(&json!({"id": "i", "cmd": "identify"})).unwrap();
    assert!(!matches!(daemon.evaluate(&identify), Verdict::Refuse(_)));
}

/// Review 2, N2: a reply to any notification on a terminal where an agent runs (a hook's,
/// or `cmux notify --reply` posted from inside the agent) goes only through
/// `expect_agent` with that agent's session; without the daemon capability it is
/// refused, never typed blind onto an approval dialog.
#[test]
fn an_agent_on_the_terminal_needs_its_session_or_nothing_is_typed() {
    let agents = json!({"ok": true, "data": {"agents": [
        {"surface": 7, "state": "blocked", "agent": "claude", "agent_session_id": "0b6c3f8e"},
        {"surface": 9, "state": "idle", "agent": "codex"}]}});
    assert_eq!(agent_session(&agents, 7), AgentOnTerminal::Session("0b6c3f8e".into()));
    // An agent whose session is unknown: nothing to bind the write to.
    assert_eq!(agent_session(&agents, 9), AgentOnTerminal::Unknown);
    assert_eq!(agent_session(&agents, 3), AgentOnTerminal::None);
    assert_eq!(agent_session(&json!({"ok": true, "data": {}}), 7), AgentOnTerminal::None);
    // The request asks for that terminal (`list-agents {surface}`): a terminal shown in
    // two tabs reports its agent under another placement's surface, and it still counts
    // (review 3).
    let filtered = json!({"ok": true, "data": {"agents": [
        {"surface": 12, "state": "blocked", "agent": "claude", "agent_session_id": "s-1"}]}});
    assert_eq!(agent_session(&filtered, 7), AgentOnTerminal::Session("s-1".into()));
    assert_eq!(agents_line(7)["surface"], 7);
    let daemon = DaemonPolicy::new("phone-1");
    assert!(!matches!(daemon.evaluate(&serde_json::to_vec(&agents_line(7)).unwrap()), Verdict::Refuse(_)));
}

#[test]
fn requests_pass_the_policies_a_link_uses() {
    // The prompt keeps the session's mode (no mode change in it).
    let prompt = json!({"jsonrpc": "2.0", "id": 1, "method": "session/prompt", "params": prompt_params(&reply("completed", ActionKind::Text))});
    assert!(crate::acpmux_policy::refusal(&prompt.to_string()).is_none());
    assert_eq!(prompt["params"]["_meta"]["acpmux"]["promptId"], "r1");
    // Chief: message.send of the phone's text.
    let line = serde_json::to_vec(&chief_line(&reply("chief", ActionKind::Text))).unwrap();
    let policy = ChiefPolicy::new();
    // Unknown conversation: refused until the list put it in scope.
    assert!(matches!(policy.evaluate(&line), Verdict::Refuse(_)));
    let list = br#"{"id":"mailbox-list","cmd":"conversation-list"}"#;
    assert!(matches!(policy.evaluate(list), Verdict::Forward));
    let listed = json!({"id": "mailbox-list", "ok": true, "data": {"conversations": [{"id": "conv_A", "participants": [
        {"id": "user_local", "kind": "human"}, {"id": "agent_mux", "kind": "agent"}]}]}});
    assert!(policy.filter_reply(listed.to_string().as_bytes()).is_some());
    assert!(matches!(policy.evaluate(&line), Verdict::Forward), "{:?}", policy.evaluate(&line));
    // Terminal: the ledger read, process-info and both sends pass the daemon policy.
    let daemon = DaemonPolicy::new("phone-1");
    for line in terminal_lines(7, "y", "/usr/bin/vim").into_iter().chain([
        json!({"id": "a", "cmd": "list-notifications"}),
        json!({"id": "b", "cmd": "process-info", "surface": 7}),
    ]) {
        let bytes = serde_json::to_vec(&line).unwrap();
        assert!(!matches!(daemon.evaluate(&bytes), Verdict::Refuse(_)), "{line}");
    }
}

#[test]
fn a_terminal_reply_needs_its_notification_and_a_program() {
    let ledger = json!({"id": "x", "ok": true, "data": {"notifications": [{"notification": 12, "surface": 7},
                                                                          {"notification": 13, "workspace_id": "ws_1"}]}});
    assert_eq!(ledger_surface(&ledger, 12), Some(7));
    // A workspace notification has no terminal to reply to.
    assert_eq!(ledger_surface(&ledger, 13), None);
    assert!(in_ledger(&ledger, 12, 7));
    assert!(!in_ledger(&ledger, 12, 8));
    assert!(!in_ledger(&ledger, 13, 7));
    assert_eq!(
        foreground_program(&json!({"data": {"foreground_executable": "/usr/bin/vim"}})).as_deref(),
        Some("/usr/bin/vim")
    );
    assert_eq!(foreground_program(&json!({"data": {"foreground_executable": "-zsh"}})), None);
    assert_eq!(foreground_program(&json!({"data": {}})), None);
    let [paste, enter] = terminal_lines(7, "yes", "/usr/bin/vim");
    assert_eq!(paste["paste"], true);
    assert_eq!(paste["expect_foreground"], "/usr/bin/vim");
    assert_eq!(enter["text"], "\r");
}
