use super::*;

fn policy() -> DaemonPolicy {
    DaemonPolicy::new("phone-1")
}

#[test]
fn allows_listed_commands() {
    assert_eq!(policy().evaluate(br#"{"id":1,"cmd":"identify"}"#), Verdict::Forward);
    assert_eq!(policy().evaluate(br#"{"id":2,"cmd":"send","surface":3,"text":"ls\n"}"#), Verdict::Forward);
    assert_eq!(
        policy().evaluate(br#"{"id":3,"cmd":"new-tab","pane":1,"cols":80,"rows":24}"#),
        Verdict::Forward
    );
}

/// Close Tab's one round trip (`close-tabs`), with the phone's trace id;
/// `_meta` carries that id only.
#[test]
fn close_tabs_takes_a_trace_id_only() {
    let line = br#"{"_meta":{"traceId":"4bf92f3577b34da6a3ce929d0e0e4736"},"cmd":"close-tabs","end_terminals":true,"id":"m1","surfaces":[7]}"#;
    assert_eq!(policy().evaluate(line), Verdict::Forward);
    assert_eq!(policy().evaluate(br#"{"cmd":"close-tabs","id":"m1","surfaces":[7]}"#), Verdict::Forward);
    // A creation command keeps its field allowlist, and `_meta` beside it.
    assert_eq!(
        policy().evaluate(br#"{"_meta":{"traceId":"ab"},"cmd":"restart-tab","id":"m2","surface":7}"#),
        Verdict::Forward
    );
    for bad in [
        br#"{"_meta":{"traceId":"ab","acpmux":{}},"cmd":"close-tabs","id":"m1","surfaces":[7]}"#.as_slice(),
        br#"{"_meta":{"traceId":"a b"},"cmd":"close-tabs","id":"m1","surfaces":[7]}"#,
        br#"{"_meta":{"traceId":""},"cmd":"close-tabs","id":"m1","surfaces":[7]}"#,
        br#"{"_meta":{"traceId":7},"cmd":"close-tabs","id":"m1","surfaces":[7]}"#,
        br#"{"_meta":"x","cmd":"close-tabs","id":"m1","surfaces":[7]}"#,
    ] {
        assert!(matches!(policy().evaluate(bad), Verdict::Refuse(_)), "{}", String::from_utf8_lossy(bad));
    }
    let long = format!(
        r#"{{"_meta":{{"traceId":"{}"}},"cmd":"close-tabs","id":"m1","surfaces":[7]}}"#,
        "a".repeat(129)
    );
    assert!(matches!(policy().evaluate(long.as_bytes()), Verdict::Refuse(_)));
}

/// The exact lines the iOS app's terminal tabs send (CmuxMobileLive DaemonTerminalSession
/// through CmuxMobileTransport DaemonClient: flat params, sorted keys, string ids).
#[test]
fn allows_the_phone_terminal_session() {
    for line in [
        br#"{"cmd":"identify","id":"m1"}"#.as_slice(),
        br#"{"cmd":"attach-surface","id":"m2","surface":7}"#,
        // Latest screen first (attach-replay-history-rows-v1): screen only, then a chunk more.
        br#"{"cmd":"attach-surface","cols":80,"id":"m2","replay_history_rows":0,"rows":24,"surface":7}"#,
        br#"{"cmd":"attach-surface","id":"m2","replay_history_rows":2000,"surface":7}"#,
        // A reattach in one write (attach-identity-v1): fenced by the boot and the terminal.
        br#"{"cmd":"attach-surface","cols":54,"expected_generation":"gen-1","expected_terminal_id":"term_a","id":"m2","replay_history_rows":0,"rows":38,"surface":7}"#,
        // A window far up the history (attach-replay-history-window-v1).
        br#"{"cmd":"attach-surface","id":"m2","replay_history_rows":4000,"replay_history_start":0,"surface":7}"#,
        br#"{"bytes":"bHMK","cmd":"send","id":"m3","surface":7}"#,
        br#"{"cmd":"resize-surface","cols":80,"id":"m4","rows":24,"surface":7}"#,
        br#"{"cmd":"release-surface-size","id":"m5","surface":7}"#,
        br#"{"cmd":"detach-attached-view","id":"m6","surface":7}"#,
    ] {
        assert_eq!(policy().evaluate(line), Verdict::Forward, "{}", String::from_utf8_lossy(line));
    }
    // Starting or replacing the program behind a terminal stays the Mac's.
    for line in [
        br#"{"cmd":"respawn-surface","id":"m7","surface":7,"argv":["sh"]}"#.as_slice(),
        br#"{"cmd":"run","id":"m8","argv":["sh","-c","id"]}"#,
        br#"{"cmd":"create-terminal","id":"m9","workspace":1,"argv":["sh"]}"#,
    ] {
        assert!(matches!(policy().evaluate(line), Verdict::Refuse(_)), "{}", String::from_utf8_lossy(line));
    }
}

#[test]
fn browser_tabs_open_web_pages_only() {
    assert_eq!(
        policy().evaluate(br#"{"cmd":"new-browser-tab","id":1,"pane":2,"url":"https://example.com"}"#),
        Verdict::Forward
    );
    assert_eq!(
        policy().evaluate(br#"{"cmd":"browser-navigate","id":2,"surface":3,"url":"http://localhost:3000"}"#),
        Verdict::Forward
    );
    for line in [
        br#"{"cmd":"new-browser-tab","id":3,"pane":2,"url":"file:///etc/passwd"}"#.as_slice(),
        br#"{"cmd":"browser-navigate","id":4,"surface":3,"url":"javascript:alert(1)"}"#,
        br#"{"cmd":"browser-navigate","id":5,"surface":3,"url":"cmux://open"}"#,
        br#"{"cmd":"new-browser-tab","id":6,"pane":2,"url":7}"#,
    ] {
        assert!(matches!(policy().evaluate(line), Verdict::Refuse(_)), "{}", String::from_utf8_lossy(line));
    }
}

/// The phone is a remote client, never the app: it cannot prove the install key
/// (`client-hello`), so the daemon gives its lane origin `agent` and Gate A2
/// (`user`-only operations) refuses it there too.
#[test]
fn the_phone_cannot_claim_the_app_identity() {
    for line in [
        br#"{"cmd":"client-hello","id":"h1","role":"main","install_id":"x"}"#.as_slice(),
        br#"{"cmd":"client-hello","id":"h2","role":"page_relay","page":"settings"}"#,
        br#"{"cmd":"origin.confirmation.issue","id":"h3"}"#,
        br#"{"cmd":"apps.install","id":"h4"}"#,
    ] {
        assert!(matches!(policy().evaluate(line), Verdict::Refuse(_)), "{}", String::from_utf8_lossy(line));
    }
}

#[test]
fn refuses_unlisted_and_command_bearing_requests() {
    for line in [
        br#"{"id":1,"cmd":"run","argv":["sh"]}"#.as_slice(),
        br#"{"id":1,"cmd":"create-surface-with-receipt"}"#,
        br#"{"id":1,"cmd":"new-tab","argv":["/bin/sh","-c","id"]}"#,
        br#"{"id":1,"cmd":"create-terminal","command":"id"}"#,
        br#"{"id":1,"cmd":"split","cwd":"/"}"#,
        br#"{"id":1,"cmd":"new-workspace","env":{"BASH_ENV":"/tmp/x"}}"#,
        br#"{"id":1,"cmd":"register-browser-provider"}"#,
    ] {
        let Verdict::Refuse(answer) = policy().evaluate(line) else {
            panic!("forwarded {}", String::from_utf8_lossy(line));
        };
        let answer: Value = serde_json::from_str(&answer).unwrap();
        assert_eq!(answer["ok"], false);
        assert_eq!(answer["error_code"], "forbidden");
        assert_eq!(answer["id"], 1);
    }
}

/// Restart Shell: the dead tab's own shell again, on this Mac; the phone
/// names the tab and nothing else (no program, folder, env or alias).
#[test]
fn restart_shell_takes_only_the_tab() {
    assert_eq!(policy().evaluate(br#"{"id":1,"cmd":"restart-tab","surface":12}"#), Verdict::Forward);
    assert_eq!(policy().evaluate(br#"{"id":1,"cmd":"restart-tab","surface":"tab_01J"}"#), Verdict::Forward);
    for line in [
        br#"{"id":1,"cmd":"restart-tab","surface":12,"command":"id"}"#.as_slice(),
        br#"{"id":1,"cmd":"restart-tab","surface":12,"argv":["sh"]}"#,
        br#"{"id":1,"cmd":"restart-tab","surface":12,"cwd":"/"}"#,
        br#"{"id":1,"cmd":"restart-tab","surface":12,"env":{"BASH_ENV":"/tmp/x"}}"#,
        br#"{"id":1,"cmd":"restart-tab","tab":12}"#,
        br#"{"id":1,"cmd":"restart-tab","surface":12,"initial_command":"id"}"#,
    ] {
        let Verdict::Refuse(answer) = policy().evaluate(line) else {
            panic!("forwarded {}", String::from_utf8_lossy(line));
        };
        assert!(answer.contains("forbidden"), "{answer}");
    }
}

/// Reopen / Delete Saved Tab Group: the saved id and a pane only; the
/// daemon starts each terminal of the record as the login shell in its
/// saved folder, so no program, folder, env or host comes from the phone.
#[test]
fn saved_tab_groups_take_only_the_saved_id_and_a_pane() {
    for line in [
        br#"{"id":1,"cmd":"reopen-saved-tab-group","saved":"saved_0123abcd","pane":4}"#.as_slice(),
        br#"{"id":1,"cmd":"reopen-saved-tab-group","saved":"saved_0123abcd","pane":"pane_01J","transaction":"tx-1"}"#,
        br#"{"id":1,"cmd":"delete-saved-tab-group","saved":"saved_0123abcd"}"#,
        br#"{"id":1,"cmd":"list-saved-tab-groups"}"#,
    ] {
        assert_eq!(policy().evaluate(line), Verdict::Forward, "{}", String::from_utf8_lossy(line));
    }
    for line in [
        br#"{"id":1,"cmd":"reopen-saved-tab-group","saved":"s","pane":4,"command":"id"}"#.as_slice(),
        br#"{"id":1,"cmd":"reopen-saved-tab-group","saved":"s","pane":4,"argv":["sh"]}"#,
        br#"{"id":1,"cmd":"reopen-saved-tab-group","saved":"s","pane":4,"cwd":"/"}"#,
        br#"{"id":1,"cmd":"reopen-saved-tab-group","saved":"s","pane":4,"env":{"BASH_ENV":"/tmp/x"}}"#,
        br#"{"id":1,"cmd":"reopen-saved-tab-group","saved":"s","pane":4,"terminal_host":"h"}"#,
        br#"{"id":1,"cmd":"reopen-saved-tab-group","saved":"s","pane":4,"members":[]}"#,
        br#"{"id":1,"cmd":"reopen-saved-tab-group","saved":"s","pane":4,"origin":"user"}"#,
        br#"{"id":1,"cmd":"reopen-saved-tab-group","saved":"s"}"#,
        br#"{"id":1,"cmd":"reopen-saved-tab-group","saved":"s","pane":-1}"#,
        br#"{"id":1,"cmd":"reopen-saved-tab-group","saved":"s","pane":"a b"}"#,
        br#"{"id":1,"cmd":"reopen-saved-tab-group","saved":"s","pane":4,"transaction":""}"#,
        br#"{"id":1,"cmd":"reopen-saved-tab-group","saved":"../x","pane":4}"#,
        br#"{"id":1,"cmd":"reopen-saved-tab-group","saved":12,"pane":4}"#,
        br#"{"id":1,"cmd":"reopen-saved-tab-group","pane":4}"#,
        br#"{"id":1,"cmd":"delete-saved-tab-group","saved":"s","cwd":"/"}"#,
        br#"{"id":1,"cmd":"delete-saved-tab-group"}"#,
    ] {
        let Verdict::Refuse(answer) = policy().evaluate(line) else {
            panic!("forwarded {}", String::from_utf8_lossy(line));
        };
        assert!(answer.contains("forbidden"), "{answer}");
    }
}

#[test]
fn bad_json_and_missing_cmd() {
    let Verdict::Refuse(answer) = policy().evaluate(b"not json") else { panic!() };
    assert!(answer.contains("bad_request") && answer.contains("\"id\":null"));
    let Verdict::Refuse(answer) = policy().evaluate(br#"{"id":"a"}"#) else { panic!() };
    assert!(answer.contains("missing cmd") && answer.contains("\"id\":\"a\""));
}

#[test]
fn projections_are_scoped_to_the_phone() {
    let own =
        br#"{"id":1,"cmd":"put-frontend-projection","scope":"personal","subject_key":"ios-device:phone-1"}"#;
    assert_eq!(policy().evaluate(own), Verdict::Forward);
    let shared_read = br#"{"id":1,"cmd":"get-frontend-projection","scope":"shared"}"#;
    assert_eq!(policy().evaluate(shared_read), Verdict::Forward);
    let shared_write = br#"{"id":1,"cmd":"put-frontend-projection","scope":"shared"}"#;
    assert!(matches!(policy().evaluate(shared_write), Verdict::Refuse(_)));
    let other =
        br#"{"id":1,"cmd":"get-frontend-projection","scope":"personal","subject_key":"ios-device:x"}"#;
    assert!(matches!(policy().evaluate(other), Verdict::Refuse(_)));
}

fn agent_policy() -> DaemonPolicy {
    policy().with_agent_tab_host(Some("install:mac-1".into()))
}

#[test]
fn a_phone_binds_only_an_unbound_agent_tab() {
    let line = br#"{"id":1,"cmd":"bind-conversation-tab-session","surface":7,"session":"0199-abc","expected_session":null}"#;
    assert!(matches!(policy().evaluate(line), Verdict::Forward));
    for line in [
        // Never a rebind: a tab's chat is never taken from it by a phone.
        br#"{"id":1,"cmd":"bind-conversation-tab-session","surface":7,"session":"b","expected_session":"a"}"#.as_slice(),
        br#"{"id":1,"cmd":"bind-conversation-tab-session","surface":7,"session":"b"}"#,
        br#"{"id":1,"cmd":"bind-conversation-tab-session","session":"b","expected_session":null}"#,
        br#"{"id":1,"cmd":"bind-conversation-tab-session","surface":7,"session":"a b","expected_session":null}"#,
        // Never a harness: the daemon relabels a bound tab's agent when the session is its own.
        br#"{"id":1,"cmd":"bind-conversation-tab-session","surface":7,"session":"b","expected_session":null,"harness":"codex"}"#,
        br#"{"id":1,"cmd":"bind-conversation-tab-session","surface":7,"session":"b","expected_session":null,"host":"registry:x"}"#,
    ] {
        let Verdict::Refuse(answer) = policy().evaluate(line) else {
            panic!("forwarded {}", String::from_utf8_lossy(line));
        };
        let answer: Value = serde_json::from_str(&answer).unwrap();
        assert_eq!(answer["error_code"], "forbidden", "{}", String::from_utf8_lossy(line));
    }
}

#[test]
fn agent_tabs_get_this_macs_host() {
    let line = br#"{"id":1,"cmd":"new-conversation-tab","pane":4,"mutation_id":"k","origin":"ios","agent_session":{"harness":"claude","session":"0199-abc","host_name":"Phone"}}"#;
    let Verdict::Rewrite(rewritten) = agent_policy().evaluate(line) else { panic!("not rewritten") };
    let value: Value = serde_json::from_slice(&rewritten).unwrap();
    assert_eq!(value["agent_session"]["host"], "install:mac-1");
    assert_eq!(value["agent_session"]["harness"], "claude");
    assert_eq!(value["pane"], 4);
    assert_eq!(value["id"], 1);
    // The phone may name this Mac's host itself, never another.
    let own =
        br#"{"id":1,"cmd":"new-conversation-tab","workspace":2,"agent_session":{"host":"install:mac-1"}}"#;
    assert!(matches!(agent_policy().evaluate(own), Verdict::Rewrite(_)));
}

#[test]
fn agent_tabs_refuse_other_sources_and_hosts() {
    for (line, code) in [
        (br#"{"id":1,"cmd":"new-conversation-tab","pane":1,"agent_session":{"host":"registry:x"}}"#.as_slice(), "forbidden"),
        (br#"{"id":1,"cmd":"new-conversation-tab","pane":1,"conversation":"c","owner":"local"}"#, "forbidden"),
        (br#"{"id":1,"cmd":"new-conversation-tab","pane":1,"page":"settings"}"#, "forbidden"),
        (br#"{"id":1,"cmd":"new-conversation-tab","pane":1}"#, "forbidden"),
        (br#"{"id":1,"cmd":"new-conversation-tab","pane":1,"agent_session":{"harness":"claude","command":"sh"}}"#, "forbidden"),
        (br#"{"id":1,"cmd":"new-conversation-tab","pane":1,"agent_session":{"harness":"a b"}}"#, "bad_request"),
        (br#"{"id":1,"cmd":"new-conversation-tab","pane":1,"agent_session":{"session":7}}"#, "bad_request"),
        (br#"{"id":1,"cmd":"new-conversation-tab","pane":1,"agent_session":{"host_name":"a\nb"}}"#, "bad_request"),
    ] {
        let Verdict::Refuse(answer) = agent_policy().evaluate(line) else {
            panic!("forwarded {}", String::from_utf8_lossy(line));
        };
        let answer: Value = serde_json::from_str(&answer).unwrap();
        assert_eq!(answer["error_code"], code, "{}", String::from_utf8_lossy(line));
        assert_eq!(answer["id"], 1);
    }
    // Without a configured host (an older Mac app), no agent tabs at all.
    let line = br#"{"id":1,"cmd":"new-conversation-tab","pane":1,"agent_session":{"harness":"claude"}}"#;
    let Verdict::Refuse(answer) = policy().evaluate(line) else { panic!() };
    assert!(answer.contains("unavailable"));
}

/// The shape of the lines a Feed reply to a terminal agent sends
/// (CmuxMobileLive TerminalFeed.reply): the daemon's capabilities, the
/// foreground program, then one `send` that pastes and submits only while
/// that program (its full path, as `process-info` names it) is still in
/// the foreground and its agent waits at its prompt in that session. All
/// were already on the allowlist (the phone's terminal keyboard sends
/// `send`); the reply opens nothing new, and `notification-reply` stays
/// refused.
#[test]
fn allows_the_terminal_feed_reply() {
    for line in [
        br#"{"cmd":"identify","id":"m0"}"#.as_slice(),
        br#"{"cmd":"process-info","id":"m1","surface":7}"#,
        br#"{"cmd":"send","expect_agent":{"session":"0b6c3f8e"},"expect_foreground":"/Users/me/.local/share/claude/versions/2.1.300","id":"m2","paste":true,"submit":true,"surface":7,"text":"run the tests"}"#,
    ] {
        assert_eq!(policy().evaluate(line), Verdict::Forward, "{}", String::from_utf8_lossy(line));
    }
    // A notification's own reply is PR B's narrow command, with only its notification
    // and text (`notification_reply_takes_only_its_notification_and_text`); a stray
    // field still refuses it.
    let line =
        br#"{"cmd":"notification-reply","id":"m4","notification":1,"text":"y","surface":7}"#.as_slice();
    assert!(matches!(policy().evaluate(line), Verdict::Refuse(_)));
}

/// The phone's first window (`list-workspaces-page-v1`, CmuxMobileLive
/// ListFirstWindow) and the pages after it are params of an allowed command,
/// not a new command: they pass as the whole list does.
#[test]
fn allows_the_first_window_and_its_pages() {
    for line in [
        br#"{"cmd":"list-workspaces","id":"m1"}"#.as_slice(),
        br#"{"cmd":"list-workspaces","id":"m2","limit":40}"#,
        br#"{"cmd":"list-workspaces","id":"m3","limit":40,"after":40}"#,
        br#"{"cmd":"list-workspaces","id":"m4","known":{},"limit":40,"after":0}"#,
    ] {
        assert_eq!(policy().evaluate(line), Verdict::Forward, "{}", String::from_utf8_lossy(line));
    }
}

/// The exact lines the iOS Feed sends for terminal agents (CmuxMobileLive
/// TerminalFeed): the notification ledger read and the per-tab read mark
/// the Mac's own notifications panel uses. Both were already on the
/// allowlist; nothing new is opened for the Feed.
#[test]
fn allows_the_terminal_feed() {
    for line in [
        br#"{"cmd":"subscribe","id":"m1","tree_events":"deltas"}"#.as_slice(),
        br#"{"cmd":"list-notifications","id":"m2","limit":100}"#,
        br#"{"cmd":"ack-tab-notifications","id":"m3","surface":7}"#,
        br#"{"cmd":"list-agents","id":"m4"}"#,
    ] {
        assert_eq!(policy().evaluate(line), Verdict::Forward, "{}", String::from_utf8_lossy(line));
    }
    // Nothing beyond the ledger: the activity stream and the session
    // journal stay refused (a reply to a terminal notification is its own
    // narrow command, `notification_reply_takes_only_its_notification_and_text`).
    for line in [
        br#"{"cmd":"subscribe-activity","id":"m6"}"#.as_slice(),
        br#"{"cmd":"session.journal.subscribe","id":"m7"}"#,
    ] {
        assert!(matches!(policy().evaluate(line), Verdict::Refuse(_)), "{}", String::from_utf8_lossy(line));
    }
}

/// A reply to a terminal notification (PROTOCOL.md "Terminal replies"):
/// the notification's id and the person's text, nothing else. hostd
/// answers it itself (`mailbox_apply::reply_to_notification`): the text
/// goes only to the terminal that posted that notification.
#[test]
fn notification_reply_takes_only_its_notification_and_text() {
    assert_eq!(
        policy().evaluate(br#"{"cmd":"notification-reply","id":"m5","notification":1,"text":"y"}"#),
        Verdict::Forward
    );
    let long =
        format!(r#"{{"cmd":"notification-reply","id":"m6","notification":1,"text":"{}"}}"#, "x".repeat(4097));
    let exact =
        format!(r#"{{"cmd":"notification-reply","id":"m6","notification":1,"text":"{}"}}"#, "x".repeat(4096));
    assert_eq!(policy().evaluate(exact.as_bytes()), Verdict::Forward);
    // The reply's id, so a copy that also went through the mailbox is applied once.
    assert_eq!(
        policy().evaluate(
            br#"{"cmd":"notification-reply","id":"m8","notification":1,"text":"y","reply_id":"0d9f5e2c-7b3a-4e61-8f20-5c4b3a291807"}"#
        ),
        Verdict::Forward
    );
    assert!(matches!(
        policy().evaluate(
            br#"{"cmd":"notification-reply","id":"m8","notification":1,"text":"y","reply_id":"a b"}"#
        ),
        Verdict::Refuse(_)
    ));
    for line in [
        // Another field: a surface, a command, raw bytes, a paste flag.
        br#"{"cmd":"notification-reply","id":"m7","notification":1,"text":"y","surface":3}"#.as_slice(),
        br#"{"cmd":"notification-reply","id":"m7","notification":1,"text":"y","command":"ls"}"#,
        br#"{"cmd":"notification-reply","id":"m7","notification":1,"bytes":"bHMK"}"#,
        br#"{"cmd":"notification-reply","id":"m7","notification":1,"text":"y","paste":false}"#,
        // Missing or ill-typed fields; empty text.
        br#"{"cmd":"notification-reply","id":"m7","text":"y"}"#,
        br#"{"cmd":"notification-reply","id":"m7","notification":"1","text":"y"}"#,
        br#"{"cmd":"notification-reply","id":"m7","notification":-1,"text":"y"}"#,
        br#"{"cmd":"notification-reply","id":"m7","notification":1}"#,
        br#"{"cmd":"notification-reply","id":"m7","notification":1,"text":7}"#,
        br#"{"cmd":"notification-reply","id":"m7","notification":1,"text":""}"#,
        long.as_bytes(),
    ] {
        assert!(
            matches!(policy().evaluate(line), Verdict::Refuse(_)),
            "{}",
            String::from_utf8_lossy(&line[..line.len().min(120)])
        );
    }
}

fn resource(operation: &str, params: Value, key: Option<&str>) -> Vec<u8> {
    let mut object = json!({"protocol": "cmux.protocol/2", "type": "request", "id": "r7", "operation": operation, "params": params});
    if let Some(key) = key {
        object["idempotency_key"] = key.into();
    }
    serde_json::to_vec(&object).unwrap()
}

fn refused(line: &[u8]) -> Value {
    let Verdict::Refuse(answer) = policy().evaluate(line) else {
        panic!("forwarded {}", String::from_utf8_lossy(line));
    };
    serde_json::from_str(&answer).unwrap()
}

/// The phone's diff review: list a worktree's threads, answer or resolve one
/// as the reviewer, hand the answered threads back to the agent. Each needs
/// the Mac to confirm a tab is in the worktree (`Ownership::TabFolder`).
#[test]
fn diff_comments_list_reply_and_send_back_from_a_phone() {
    let root = "/Users/me/src/repo";
    let list = json!({"machine": "current", "session": "current", "root": root});
    let reply = json!({"machine": "current", "session": "current", "root": root, "id": "dc_1", "reply": "done?", "author": "reviewer"});
    let resolve =
        json!({"machine": "current", "session": "current", "root": root, "id": "dc_1", "resolved": true});
    let send = json!({"machine": "current", "session": "current", "root": root, "acp_session": "c-0123abcd",
        "ids": ["dc_1"], "versions": {"dc_1": "2026-11-28T21:00:00Z"}, "threads": true});
    for line in [
        resource("diff.comments.list", list.clone(), None),
        resource("diff.comments.thread", reply, Some("ios-thread-1")),
        resource("diff.comments.thread", resolve, Some("ios-thread-2")),
        resource("diff.comments.send", send.clone(), Some("ios-send-1")),
    ] {
        let Verdict::Rewrite(sent) = policy().evaluate(&line) else {
            panic!("not forwarded {}", String::from_utf8_lossy(&line));
        };
        assert_eq!(
            serde_json::from_slice::<Value>(&sent).unwrap(),
            serde_json::from_slice::<Value>(&line).unwrap()
        );
        assert_eq!(ownership(&line), Some(Ownership::TabFolder { root: root.into() }));
    }
    let refusal = not_owned(
        &resource("diff.comments.list", list.clone(), None),
        &Ownership::TabFolder { root: root.into() },
    );
    let refusal: Value = serde_json::from_str(&refusal).unwrap();
    assert_eq!(refusal["error"]["code"], "origin.forbidden");
    assert!(refusal["error"]["message"].as_str().unwrap().contains("tab of this Mac"), "{refusal}");

    let thread = |extra: Value| {
        let mut params = json!({"machine": "current", "session": "current", "root": root, "id": "dc_1"});
        params.as_object_mut().unwrap().extend(extra.as_object().unwrap().clone());
        resource("diff.comments.thread", params, Some("ios-thread-3"))
    };
    for (line, why) in [
        (thread(json!({"reply": "ok", "author": "agent"})), "only as the reviewer"),
        (thread(json!({})), "carries a reply or resolved"),
        (thread(json!({"reply": "   "})), "bytes of text"),
        (thread(json!({"reply": "x".repeat(16 * 1024 + 1)})), "bytes of text"),
        (thread(json!({"resolved": "yes"})), "true or false"),
        (thread(json!({"reply": "ok", "text": "x"})), "does not take text"),
        (
            resource(
                "diff.comments.thread",
                json!({"machine": "current", "session": "current", "root": root, "reply": "ok"}),
                Some("k"),
            ),
            "names a comment id",
        ),
        (
            resource(
                "diff.comments.thread",
                json!({"machine": "current", "session": "current", "root": root, "id": "dc_1", "reply": "ok"}),
                None,
            ),
            "needs an idempotency_key",
        ),
        (
            resource(
                "diff.comments.list",
                json!({"machine": "current", "session": "current", "root": "repo"}),
                None,
            ),
            "absolute path",
        ),
        (
            resource("diff.comments.list", json!({"machine": "current", "session": "current"}), None),
            "absolute path",
        ),
        (
            resource(
                "diff.comments.list",
                json!({"machine": "current", "session": "s_other", "root": root}),
                None,
            ),
            "session must be current",
        ),
        (resource("diff.comments.list", list, Some("k")), "takes no idempotency_key"),
        (
            resource(
                "diff.comments.send",
                {
                    let mut s = send.clone();
                    s["threads"] = json!(false);
                    s
                },
                Some("k"),
            ),
            "threads: true",
        ),
        (
            resource(
                "diff.comments.send",
                {
                    let mut s = send.clone();
                    s["text"] = json!("run rm -rf");
                    s
                },
                Some("k"),
            ),
            "does not take text",
        ),
        (
            resource(
                "diff.comments.send",
                {
                    let mut s = send.clone();
                    s["ids"] = json!([]);
                    s
                },
                Some("k"),
            ),
            "1 to 500 comment ids",
        ),
        (
            resource(
                "diff.comments.send",
                {
                    let mut s = send;
                    s.as_object_mut().unwrap().remove("acp_session");
                    s
                },
                Some("k"),
            ),
            "names an acpmux chat",
        ),
        (
            resource(
                "diff.comments.save",
                json!({"machine": "current", "session": "current", "root": root}),
                Some("k"),
            ),
            "not available to a phone",
        ),
        (
            resource(
                "diff.comments.delete",
                json!({"machine": "current", "session": "current", "root": root}),
                Some("k"),
            ),
            "not available to a phone",
        ),
    ] {
        let answer = refused(&line);
        assert!(answer["error"]["message"].as_str().unwrap().contains(why), "{why}: {answer}");
    }
}

/// Clear All Notifications, the person's pins and Unpin Workspace: the exact
/// lines the iOS app sends (CmuxMobileLive), on this Mac's current session.
#[test]
fn allows_the_workspace_resource_ops() {
    let current = json!({"machine": "current", "session": "current"});
    for line in [
        resource("notification.clear", current.clone(), Some("cmux-next-ios-notification-clear-1")),
        resource("sidebar_layout.get", current.clone(), None),
        resource("sidebar.get", current, None),
        resource(
            "sidebar.pin",
            json!({"machine": "current", "session": "current",
                   "items": ["itm_w_5a73805b-4338-4e9d-a123-15c110317cfc_ws_b2c3483ae996a3f7f8f21c42d17f407e"]}),
            Some("cmux-next-ios-pin-1"),
        ),
        resource(
            "sidebar.unpin",
            json!({"machine": "current", "session": "current",
                   "items": ["itm_w_5a73805b-4338-4e9d-a123-15c110317cfc_ws_b2c3483ae996a3f7f8f21c42d17f407e"]}),
            Some("cmux-next-ios-unpin-1"),
        ),
        resource(
            "sidebar_layout.update",
            json!({"machine": "current", "session": "current", "op": {"kind": "item.remove", "id": "itm_abcdefgh234567ab"}}),
            Some("cmux-next-ios-unpin-1"),
        ),
    ] {
        let Verdict::Rewrite(sent) = policy().evaluate(&line) else {
            panic!("not forwarded {}", String::from_utf8_lossy(&line));
        };
        assert_eq!(
            serde_json::from_slice::<Value>(&sent).unwrap(),
            serde_json::from_slice::<Value>(&line).unwrap()
        );
    }
}

#[test]
fn refuses_other_resource_ops_and_params() {
    let current = json!({"machine": "current", "session": "current"});
    for line in [
        // Any other operation, read or write.
        resource("notification.list", current.clone(), None),
        resource("notification.create", current.clone(), Some("k")),
        resource("pane.run", current.clone(), Some("k")),
        resource("workspace.agent_folder.set", current.clone(), Some("k")),
        // Another machine or session, or a narrower clear the Mac never sends from a phone.
        resource("notification.clear", json!({"machine": "other", "session": "current"}), Some("k")),
        resource("notification.clear", json!({"machine": "current", "session": "s2"}), Some("k")),
        resource(
            "notification.clear",
            json!({"machine": "current", "session": "current", "terminal_id": "term_1"}),
            Some("k"),
        ),
        // A mutation without its idempotency key.
        resource("notification.clear", current.clone(), None),
        // Document moves: only one workspace item, with its key; never another op.
        resource(
            "sidebar.pin",
            json!({"items": ["itm_w_5a73805b-4338-4e9d-a123-15c110317cfc_ws_b2c3483ae996a3f7f8f21c42d17f407e"]}),
            None,
        ),
        resource("sidebar.pin", json!({"items": ["sec_pinned"]}), Some("k")),
        resource("sidebar.unpin", json!({"items": ["itm_home"]}), Some("k")),
        resource("sidebar.unpin", json!({"items": []}), Some("k")),
        resource(
            "sidebar.unpin",
            json!({"items": ["itm_w_5a73805b-4338-4e9d-a123-15c110317cfc_ws_b2c3483ae996a3f7f8f21c42d17f407e",
                             "itm_w_5a73805b-4338-4e9d-a123-15c110317cfc_ws_0f8576ed65ae551cbf3e28d87418b20b"]}),
            Some("k"),
        ),
        resource(
            "sidebar.pin",
            json!({"items": ["itm_w_5a73805b-4338-4e9d-a123-15c110317cfc_ws_b2c3483ae996a3f7f8f21c42d17f407e"],
                   "to": {"section": "sec_pinned"}}),
            Some("k"),
        ),
        resource("sidebar.move", json!({"items": ["itm_home"]}), Some("k")),
        // Layout edits other than unpinning a minted item.
        resource("sidebar_layout.update", json!({"op": {"kind": "layout.reset"}}), Some("k")),
        resource(
            "sidebar_layout.update",
            json!({"op": {"kind": "item.remove", "id": "itm_account"}}),
            Some("k"),
        ),
        resource(
            "sidebar_layout.update",
            json!({"op": {"kind": "item.remove", "id": "itm_ABCDEFGH234567AB"}}),
            Some("k"),
        ),
        resource(
            "sidebar_layout.update",
            json!({"op": {"kind": "item.remove", "id": "itm_abcdefgh234567ab", "x": 1}}),
            Some("k"),
        ),
        resource(
            "sidebar_layout.update",
            json!({"op": {"kind": "section.remove", "id": "sec_pinned"}}),
            Some("k"),
        ),
        resource(
            "sidebar_layout.update",
            json!({"op": {"kind": "item.add", "section": "sec_pinned", "index": 0,
            "item": {"id": "itm_abcdefgh234567ab", "ref": {"kind": "app", "value": "x"}}}}),
            Some("k"),
        ),
    ] {
        let answer = refused(&line);
        assert_eq!(answer["ok"], false, "{}", String::from_utf8_lossy(&line));
        assert_eq!(answer["type"], "response");
        assert_eq!(answer["id"], "r7");
    }
    // Envelope members a phone never sends: an origin claim or a credential.
    for extra in [json!({"origin": {"claim": "user"}}), json!({"credential": "x"})] {
        let mut object: Value =
            serde_json::from_slice(&resource("notification.clear", current.clone(), Some("k"))).unwrap();
        object.as_object_mut().unwrap().extend(extra.as_object().unwrap().clone());
        refused(&serde_json::to_vec(&object).unwrap());
    }
    refused(br#"{"protocol":"cmux.protocol/1","type":"request","id":"r1","operation":"notification.clear","params":{},"idempotency_key":"k"}"#);
}

/// The Mac's own state confirms the phone's objects: a live workspace of this
/// session for the sidebar order, a pinned workspace tile for Unpin.
#[test]
fn ownership_is_checked_against_the_macs_state() {
    let personal =
        br#"{"cmd":"set-personal-workspace","id":"m1","session_id":"reg","workspace_key":"k1","index":2}"#;
    let what = ownership(personal).unwrap();
    assert_eq!(what, Ownership::PersonalWorkspace { session: "reg".into(), key: "k1".into() });
    let tree =
        json!({"ok": true, "data": {"registry_id": "reg", "workspaces": [{"key": "k1"}, {"key": "k2"}]}});
    assert!(owns_personal_workspace(&tree, "reg", "k1"));
    assert!(!owns_personal_workspace(&tree, "reg", "k9"), "a key the Mac does not list");
    assert!(!owns_personal_workspace(&tree, "other", "k1"), "another session's row");
    assert!(not_owned(personal, &what).contains("forbidden"));

    // A document pin names its workspace: the Mac must list it in this session.
    let item = "itm_w_5a73805b-4338-4e9d-a123-15c110317cfc_ws_b2c3483ae996a3f7f8f21c42d17f407e";
    let pin = resource("sidebar.pin", json!({"items": [item]}), Some("k"));
    assert_eq!(
        ownership(&pin),
        Some(Ownership::DocumentWorkspaceItem {
            session: "5a73805b-4338-4e9d-a123-15c110317cfc".into(),
            workspace: "ws_b2c3483ae996a3f7f8f21c42d17f407e".into(),
        })
    );
    assert!(document_workspace_item(item));
    for bad in [
        "itm_w_5A73805B-4338-4e9d-a123-15c110317cfc_ws_b2c3",
        "itm_w_short_ws_b2c3",
        "itm_w_5a73805b-4338-4e9d-a123-15c110317cfc_ws_",
        "itm_w_5a73805b-4338-4e9d-a123-15c110317cfc_ws_zz",
        "itm_abcdefgh234567ab",
    ] {
        assert!(!document_workspace_item(bad), "{bad}");
    }

    let unpin = resource(
        "sidebar_layout.update",
        json!({"op": {"kind": "item.remove", "id": "itm_abcdefgh234567ab"}}),
        Some("k"),
    );
    let what = ownership(&unpin).unwrap();
    assert_eq!(what, Ownership::PinnedWorkspaceTile { item: "itm_abcdefgh234567ab".into() });
    let layout = |section: &str, kind: &str| {
        json!({"ok": true, "result": {"sections": [
            {"id": "sec_top", "items": [{"id": "itm_home", "ref": {"kind": "app", "value": "cmux/home"}}]},
            {"id": section, "items": [{"id": "itm_abcdefgh234567ab", "ref": {"kind": kind, "value": "reg:ws_1"}}]},
        ]}})
    };
    assert!(is_pinned_workspace_tile(&layout("sec_pinned", "workspace"), "itm_abcdefgh234567ab"));
    assert!(
        !is_pinned_workspace_tile(&layout("sec_custom", "workspace"), "itm_abcdefgh234567ab"),
        "another section"
    );
    assert!(!is_pinned_workspace_tile(&layout("sec_pinned", "link"), "itm_abcdefgh234567ab"), "a link tile");
    assert!(
        !is_pinned_workspace_tile(&layout("sec_pinned", "workspace"), "itm_zzzzzzzzzzzzzzzz"),
        "an unknown item"
    );
    assert_eq!(serde_json::from_str::<Value>(&not_owned(&unpin, &what)).unwrap()["type"], "response");
    assert_eq!(ownership(br#"{"cmd":"list-personal","id":1}"#), None);
}

/// Workspace groups: the exact lines the iOS app sends (CmuxMobileLive
/// `LiveWorkspaceGroups`), as the Mac's own sidebar sends them.
#[test]
fn allows_the_workspace_group_ops() {
    let with = |extra: Value| {
        let mut params = json!({"machine": "current", "session": "current"});
        params.as_object_mut().unwrap().extend(extra.as_object().unwrap().clone());
        params
    };
    for (operation, params) in [
        ("workspace_group.create", with(json!({"name": "Release", "color": "red", "room": "default"}))),
        ("workspace_group.create", with(json!({"name": "New Group"}))),
        ("workspace_group.update", with(json!({"workspace_group": "grp_0a1b", "name": "Ship"}))),
        ("workspace_group.update", with(json!({"workspace_group": "grp_0a1b", "color": "cyan"}))),
        ("workspace_group.update", with(json!({"workspace_group": "grp_0a1b", "collapsed": true}))),
        ("workspace_group.delete", with(json!({"workspace_group": "grp_0a1b"}))),
        ("workspace.place", with(json!({"workspace": "ws_01HZY", "group": "grp_0a1b"}))),
        ("workspace.place", with(json!({"workspace": "ws_01HZY", "group": null}))),
    ] {
        let line = resource(operation, params, Some("cmux-next-ios-group-1"));
        let Verdict::Rewrite(sent) = policy().evaluate(&line) else {
            panic!("not forwarded {}", String::from_utf8_lossy(&line));
        };
        assert_eq!(
            serde_json::from_slice::<Value>(&sent).unwrap(),
            serde_json::from_slice::<Value>(&line).unwrap()
        );
    }
}

#[test]
fn refuses_other_workspace_group_shapes() {
    let current = json!({"machine": "current", "session": "current"});
    let with = |extra: Value| {
        let mut params = current.clone();
        params.as_object_mut().unwrap().extend(extra.as_object().unwrap().clone());
        params
    };
    for (operation, params) in [
        // Operations the phone does not need: list, move, rooms.
        ("workspace_group.list", current.clone()),
        ("workspace_group.move", with(json!({"workspace_group": "g", "index": 0}))),
        ("workspace.placement.list", current.clone()),
        ("room.create", with(json!({"name": "x"}))),
        ("room.pin", with(json!({"workspace": "ws_1", "room": "default"}))),
        // Fields the phone never sets.
        ("workspace_group.create", with(json!({"name": "a", "index": 0}))),
        ("workspace_group.create", with(json!({"name": "a", "collapsed": true}))),
        ("workspace_group.create", with(json!({"name": "a", "workspace_group": "grp_x"}))),
        ("workspace_group.create", with(json!({"name": "a", "icon": "star"}))),
        ("workspace_group.update", with(json!({"workspace_group": "g", "room": "other"}))),
        ("workspace_group.update", with(json!({"workspace_group": "g", "top_index": 0}))),
        ("workspace_group.update", with(json!({"workspace_group": "g", "pinned": true}))),
        ("workspace_group.update", with(json!({"workspace_group": "g", "icon": "star"}))),
        ("workspace.place", with(json!({"workspace": "ws_1", "group": "g", "index": 2}))),
        ("workspace.place", with(json!({"workspace": "ws_1", "group": "g", "cwd": "/"}))),
        ("workspace_group.create", with(json!({"name": "a", "command": "id"}))),
        ("workspace_group.create", with(json!({"name": "a", "argv": ["sh"]}))),
        ("workspace_group.create", with(json!({"name": "a", "env": {"BASH_ENV": "/tmp/x"}}))),
        // Bad values.
        ("workspace_group.create", current.clone()),
        ("workspace_group.create", with(json!({"name": "  "}))),
        ("workspace_group.create", with(json!({"name": "a\nb"}))),
        ("workspace_group.create", with(json!({"name": "x".repeat(257)}))),
        ("workspace_group.create", with(json!({"name": 7}))),
        ("workspace_group.create", with(json!({"name": "a", "color": "#ff0000"}))),
        ("workspace_group.create", with(json!({"name": "a", "color": "chartreuse"}))),
        ("workspace_group.create", with(json!({"name": "a", "room": "a room"}))),
        ("workspace_group.update", with(json!({"name": "a"}))),
        ("workspace_group.update", with(json!({"workspace_group": "g"}))),
        ("workspace_group.update", with(json!({"workspace_group": "g", "collapsed": "yes"}))),
        ("workspace_group.update", with(json!({"workspace_group": "g", "color": null}))),
        ("workspace_group.delete", current.clone()),
        ("workspace_group.delete", with(json!({"workspace_group": "../g"}))),
        ("workspace.place", with(json!({"workspace": "ws_1"}))),
        ("workspace.place", with(json!({"group": "g"}))),
        ("workspace.place", with(json!({"workspace": "current", "group": "g"}))),
        ("workspace.place", with(json!({"workspace": 3, "group": "g"}))),
        ("workspace.place", with(json!({"workspace": "ws_1", "group": 3}))),
        // Another machine or session.
        ("workspace_group.delete", json!({"machine": "other", "workspace_group": "g"})),
        ("workspace.place", json!({"session": "s2", "workspace": "ws_1", "group": null})),
    ] {
        let line = resource(operation, params, Some("k"));
        let answer = refused(&line);
        assert_eq!(answer["ok"], false, "{}", String::from_utf8_lossy(&line));
        assert_eq!(answer["type"], "response");
    }
    // A mutation without its idempotency key.
    refused(&resource("workspace_group.delete", with(json!({"workspace_group": "g"})), None));
}

/// A group the phone changes, or a workspace it places, is confirmed by the
/// Mac's own state: a group of this session's workspaces, a live workspace.
#[test]
fn group_ownership_is_checked_against_the_macs_state() {
    let update =
        resource("workspace_group.update", json!({"workspace_group": "grp_1", "name": "x"}), Some("k"));
    assert_eq!(ownership(&update), Some(Ownership::OwnGroup { group: "grp_1".into() }));
    let delete = resource("workspace_group.delete", json!({"workspace_group": "grp_1"}), Some("k"));
    assert_eq!(ownership(&delete), Some(Ownership::OwnGroup { group: "grp_1".into() }));
    let place = resource("workspace.place", json!({"workspace": "ws_a", "group": "grp_1"}), Some("k"));
    assert_eq!(
        ownership(&place),
        Some(Ownership::PlaceWorkspace { workspace: "ws_a".into(), group: Some("grp_1".into()) })
    );
    let out = resource("workspace.place", json!({"workspace": "ws_a", "group": null}), Some("k"));
    assert_eq!(ownership(&out), Some(Ownership::PlaceWorkspace { workspace: "ws_a".into(), group: None }));
    // Creating a group names no existing object.
    assert_eq!(ownership(&resource("workspace_group.create", json!({"name": "a"}), Some("k"))), None);

    let tree = json!({"ok": true, "data": {"registry_id": "reg", "workspaces": [
        {"key": "k1", "resource_id": "ws_a"}, {"key": "k2", "resource_id": "ws_b"}]}});
    assert_eq!(registry_id(&tree), Some("reg"));
    assert!(lists_workspace(&tree, "ws_a"));
    assert!(!lists_workspace(&tree, "ws_z"), "a workspace the Mac does not list");
    let personal = json!({"ok": true, "data": {
    "groups": [{"id": "grp_1"}, {"id": "grp_empty"}, {"id": "grp_mixed"}, {"id": "grp_other"}],
    "workspaces": [
        {"session_id": "reg", "workspace_key": "k1", "group": "grp_1"},
        {"session_id": "reg", "workspace_key": "k2", "group": "grp_mixed"},
        {"session_id": "remote", "workspace_key": "r1", "group": "grp_mixed"},
        {"session_id": "remote", "workspace_key": "r2", "group": "grp_other"},
        {"session_id": "reg", "workspace_key": "k3"},
    ]}});
    assert!(owns_group(&personal, "reg", "grp_1"));
    assert!(owns_group(&personal, "reg", "grp_empty"), "an empty group of the person's");
    assert!(!owns_group(&personal, "reg", "grp_mixed"), "holds another machine's workspace");
    assert!(!owns_group(&personal, "reg", "grp_other"), "another machine's group");
    assert!(!owns_group(&personal, "reg", "grp_unknown"), "no such group");
    for (line, what) in [
        (&update, Ownership::OwnGroup { group: "grp_1".into() }),
        (&place, Ownership::PlaceWorkspace { workspace: "ws_a".into(), group: None }),
    ] {
        let answer: Value = serde_json::from_str(&not_owned(line, &what)).unwrap();
        assert_eq!(answer["type"], "response");
        assert_eq!(answer["error"]["code"], "origin.forbidden");
    }
}

/// A duplicate key reaches the daemon as one value: the object checked here.
#[test]
fn duplicate_keys_are_sent_as_checked() {
    let line = br#"{"protocol":"cmux.protocol/2","type":"request","id":"r1","operation":"sidebar_layout.get","operation":"pane.run","params":{"machine":"current","session":"current"}}"#;
    // serde keeps the last duplicate, so the policy judges `pane.run` and refuses it.
    assert!(matches!(policy().evaluate(line), Verdict::Refuse(_)));
    let line = br#"{"protocol":"cmux.protocol/2","type":"request","id":"r1","operation":"pane.run","operation":"sidebar_layout.get","params":{"machine":"current","session":"current"}}"#;
    let Verdict::Rewrite(sent) = policy().evaluate(line) else { panic!("not rewritten") };
    let text = String::from_utf8(sent).unwrap();
    assert_eq!(text.matches("\"operation\"").count(), 1, "{text}");
    assert!(text.contains("sidebar_layout.get") && !text.contains("pane.run"), "{text}");
}

/// Move Workspace Up / Down in the person's own sidebar order.
#[test]
fn personal_order_is_a_place_only() {
    for line in [
        br#"{"cmd":"list-personal","id":"m1"}"#.as_slice(),
        br#"{"cmd":"set-personal-workspace","id":"m2","session_id":"reg_01abc","workspace_key":"0b8f6c2e-1d2a-4f00-9a7b-1c2d3e4f5a6b","index":3}"#,
    ] {
        assert_eq!(policy().evaluate(line), Verdict::Forward, "{}", String::from_utf8_lossy(line));
    }
    for line in [
        br#"{"cmd":"set-personal-workspace","id":1,"session_id":"s","workspace_key":"k","index":1,"remote_localhost":true}"#.as_slice(),
        br#"{"cmd":"set-personal-workspace","id":1,"session_id":"s","workspace_key":"k","group":"g"}"#,
        br#"{"cmd":"set-personal-workspace","id":1,"session_id":"s","workspace_key":"k","theme":"x"}"#,
        br#"{"cmd":"set-personal-workspace","id":1,"session_id":"s","workspace_key":"k","browser_profile_id":"p"}"#,
        br#"{"cmd":"set-personal-workspace","id":1,"session_id":"s","workspace_key":"k","index":-1}"#,
        br#"{"cmd":"set-personal-workspace","id":1,"workspace_key":"k","index":1}"#,
        br#"{"cmd":"set-personal-workspace","id":1,"session_id":"a b","workspace_key":"k"}"#,
        br#"{"cmd":"set-personal-terminal","id":1,"session_id":"s","terminal_key":"t","theme":"x"}"#,
    ] {
        let Verdict::Refuse(answer) = policy().evaluate(line) else {
            panic!("forwarded {}", String::from_utf8_lossy(line));
        };
        assert!(answer.contains("forbidden"), "{answer}");
    }
}

/// `host-size-policy-v1`: the sizing commands pass; `set-client-info`
/// always names this link's device and marks it remote, so a phone can
/// neither pose as this Mac nor as another phone in the sizing order.
#[test]
fn phone_sizing_commands_pass_and_client_info_is_marked_remote() {
    for line in [
        br#"{"cmd":"get-size-state","id":"s1","surface":7}"#.as_slice(),
        br#"{"cmd":"note-size-activity","id":"s2","surface":7}"#,
        br#"{"cmd":"get-host-size-policy","id":"s3","surface":7}"#,
        br#"{"cmd":"set-host-size-policy","id":"s4","policy":{"mode":"priority","order":["mac"]}}"#,
    ] {
        assert_eq!(policy().evaluate(line), Verdict::Forward, "{}", String::from_utf8_lossy(line));
    }
    for line in [
        br#"{"cmd":"set-size-policy","id":"s5","surface":7,"policy":{"mode":"fixed"}}"#.as_slice(),
        br#"{"cmd":"set-size-counts","id":"s6","surface":7,"counts":false}"#,
    ] {
        assert!(matches!(policy().evaluate(line), Verdict::Refuse(_)), "{}", String::from_utf8_lossy(line));
    }
    let line = br#"{"cmd":"set-client-info","id":"c1","device_kind":"mac","device_id":"someone-else","remote":false}"#;
    let Verdict::Rewrite(sent) = policy().evaluate(line) else { panic!("not rewritten") };
    let sent: Value = serde_json::from_slice(&sent).unwrap();
    assert_eq!(sent["remote"], true);
    assert_eq!(sent["device_id"], "phone-1");
    assert_eq!(sent["device_kind"], "mac");
    assert_eq!(sent["id"], "c1");
}

/// A relay sub-view's identity from a phone never names a user or a
/// device (review 2 finding 1): the daemon gives it its own key.
#[test]
fn phone_sub_view_identity_names_no_user_or_device() {
    let line = br#"{"cmd":"resize-attached-view","id":"r1","surface":7,"view":"v","cols":40,"rows":20,"identity":{"user_id":"u","device_id":"ipad-1","device_kind":"ipad","device_name":"iPad"}}"#;
    let Verdict::Rewrite(sent) = policy().evaluate(line) else { panic!("not rewritten") };
    let sent: Value = serde_json::from_slice(&sent).unwrap();
    assert_eq!(sent["identity"], serde_json::json!({"device_kind":"ipad","device_name":"iPad"}));
    assert_eq!(sent["cols"], 40);
    let bare = br#"{"cmd":"resize-attached-view","id":"r2","surface":7,"view":"v","cols":40,"rows":20}"#;
    assert_eq!(policy().evaluate(bare), Verdict::Forward);
}

#[test]
fn mirrors_the_swift_allowlist() {
    let swift = include_str!(
        "../../../../../Packages/macOS/CmuxNext/Sources/CmuxNextMobile/DaemonLane/DaemonLanePolicy.swift"
    );
    let start = swift.find("allowedCommands: Set<String> = [").expect("allowlist in Swift");
    let end = start + swift[start..].find("]\n").expect("end of allowlist");
    let swift_commands: HashSet<&str> = swift[start..end].split('"').skip(1).step_by(2).collect();
    // `notification-reply` is answered by hostd itself, never by the daemon, so
    // the Mac's own phone lane (an allowlist of daemon commands) leaves it out.
    // `bind-conversation-tab-session` (#47551) is listed on both sides: hostd passes
    // it only with `unbound_bind_refusal`'s checks, and the Swift lane (no splice since
    // #44873) lists it beside `new-conversation-tab` only to refuse it (#53827).
    let rust_commands: HashSet<&str> =
        ALLOWED_COMMANDS.iter().copied().filter(|command| *command != "notification-reply").collect();
    assert_eq!(swift_commands, rust_commands);
    let start =
        swift.find("allowedResourceOperations: [String: Set<String>] = [").expect("resource ops in Swift");
    let end = start + swift[start..].find("]\n").expect("end of resource ops");
    let swift_ops: Vec<&str> = swift[start..end].split('"').skip(1).step_by(2).collect();
    let rust_ops: Vec<&str> = ALLOWED_RESOURCE_OPERATIONS
        .iter()
        .flat_map(|(name, params)| std::iter::once(*name).chain(params.iter().copied()))
        .collect();
    assert_eq!(swift_ops, rust_ops);
    let start = swift.find("personalWorkspaceFields: [String] = [").expect("personal fields in Swift");
    let end = start + swift[start..].find("]\n").expect("end of personal fields");
    let swift_fields: Vec<&str> = swift[start..end].split('"').skip(1).step_by(2).collect();
    assert_eq!(swift_fields, PERSONAL_WORKSPACE_FIELDS);
    let start = swift.find("resourceFields: Set<String> = [").expect("resource fields in Swift");
    let end = start + swift[start..].find("]\n").expect("end of resource fields");
    let swift_envelope: HashSet<&str> = swift[start..end].split('"').skip(1).step_by(2).collect();
    assert_eq!(swift_envelope, RESOURCE_FIELDS.iter().copied().collect::<HashSet<_>>());
}
