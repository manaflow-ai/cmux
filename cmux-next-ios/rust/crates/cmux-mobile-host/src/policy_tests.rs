//! The phone's `daemon` filter. T45 (Aziz, 2026-12-06: "remove every single thing that blocks the
//! phone from doing something on the mac. Everything should be allowed by default."): every
//! `t45_` test is a line the old allowlist refused that a phone now sends on; the rest prove what
//! stays (identity, framing, the projection subject, the client-info and sub-view marks).

use super::*;

fn policy() -> DaemonPolicy {
    DaemonPolicy::new("phone-1")
}

fn agent_policy() -> DaemonPolicy {
    policy().with_agent_tab_host(Some("install:mac-1".into()))
}

fn forwarded(policy: &DaemonPolicy, line: &[u8]) {
    assert_eq!(policy.evaluate(line), Verdict::Forward, "{}", String::from_utf8_lossy(line));
}

fn refusal(policy: &DaemonPolicy, line: &[u8]) -> Value {
    let Verdict::Refuse(answer) = policy.evaluate(line) else {
        panic!("not refused: {}", String::from_utf8_lossy(line));
    };
    serde_json::from_str(&answer).unwrap()
}

fn resource(operation: &str, params: Value, key: Option<&str>) -> Vec<u8> {
    let mut object = json!({"protocol": "cmux.protocol/2", "type": "request", "id": "r7",
                            "operation": operation, "params": params});
    if let Some(key) = key {
        object["idempotency_key"] = key.into();
    }
    serde_json::to_vec(&object).unwrap()
}

/// The sent line of a resource request, which always goes on as the object checked.
fn resource_sent(line: &[u8]) -> Value {
    let Verdict::Rewrite(sent) = policy().evaluate(line) else {
        panic!("not sent: {}", String::from_utf8_lossy(line));
    };
    serde_json::from_slice(&sent).unwrap()
}

/// Commands the old allowlist refused ("{command} is not available to a phone"): starting
/// programs, the shell lane, history and find, bookmarks, browser profiles, pins, layouts,
/// windows, size policy, Computer Use, Cloud, conversations, the vault and the daemon itself.
#[test]
fn t45_every_daemon_command_goes_on() {
    for line in [
        br#"{"id":1,"cmd":"run","argv":["sh","-c","id"]}"#.as_slice(),
        br#"{"id":1,"cmd":"shell-run","command":"ls"}"#,
        br#"{"id":1,"cmd":"shell-read","surface":3}"#,
        br#"{"id":1,"cmd":"respawn-surface","surface":7,"argv":["sh"]}"#,
        br#"{"id":1,"cmd":"create-surface-with-receipt"}"#,
        br#"{"id":1,"cmd":"paste-image","surface":3,"png":"iVBORw0K"}"#,
        br#"{"id":1,"cmd":"terminal-find","surface":3,"query":"error"}"#,
        br#"{"id":1,"cmd":"terminal-history","surface":3}"#,
        br#"{"id":1,"cmd":"terminal-read-range","surface":3,"start":0,"end":10}"#,
        br#"{"id":1,"cmd":"history-search","query":"cargo"}"#,
        br#"{"id":1,"cmd":"pin-workspace","workspace":2}"#,
        br#"{"id":1,"cmd":"unpin-workspace","workspace":2}"#,
        br#"{"id":1,"cmd":"float-pane","pane":4}"#,
        br#"{"id":1,"cmd":"set-window-title","title":"x"}"#,
        br#"{"id":1,"cmd":"quick-terminal"}"#,
        br#"{"id":1,"cmd":"url-open","url":"https://example.com"}"#,
        br#"{"id":1,"cmd":"apply-layout","layout":{}}"#,
        br#"{"id":1,"cmd":"reload-config"}"#,
        br#"{"id":1,"cmd":"set-size-policy","surface":7,"policy":{"mode":"fixed"}}"#,
        br#"{"id":1,"cmd":"set-size-counts","surface":7,"counts":false}"#,
        br#"{"id":1,"cmd":"computer-use-start"}"#,
        br#"{"id":1,"cmd":"cloud-vm-list"}"#,
        br#"{"id":1,"cmd":"conversation-op","conversation":"c","op":{"kind":"message.send"}}"#,
        br#"{"id":1,"cmd":"vault-env","name":"X"}"#,
        br#"{"id":1,"cmd":"register-browser-provider"}"#,
        br#"{"id":1,"cmd":"subscribe-activity"}"#,
        br#"{"id":1,"cmd":"session.journal.subscribe"}"#,
        br#"{"id":1,"cmd":"apps.install"}"#,
        br#"{"id":1,"cmd":"shutdown-daemon"}"#,
        br#"{"id":1,"cmd":"a-command-added-next-year","x":[1,2]}"#,
    ] {
        forwarded(&policy(), line);
    }
}

/// The old field allowlists refused a program, folder, environment or host on a creation or
/// restart line ("command-bearing requests").
#[test]
fn t45_creation_lines_carry_any_program_folder_or_environment() {
    for line in [
        br#"{"id":1,"cmd":"new-tab","pane":1,"argv":["/bin/sh","-c","id"]}"#.as_slice(),
        br#"{"id":1,"cmd":"create-terminal","workspace":1,"command":"id"}"#,
        br#"{"id":1,"cmd":"split","cwd":"/"}"#,
        br#"{"id":1,"cmd":"new-workspace","env":{"BASH_ENV":"/tmp/x"}}"#,
        br#"{"id":1,"cmd":"restart-tab","surface":12,"command":"id","cwd":"/","initial_command":"id"}"#,
        br#"{"id":1,"cmd":"restart-tab","tab":12}"#,
        br#"{"id":1,"cmd":"reopen-saved-tab-group","saved":"s","pane":4,"terminal_host":"h","members":[]}"#,
        br#"{"id":1,"cmd":"delete-saved-tab-group","saved":"s","cwd":"/"}"#,
    ] {
        forwarded(&policy(), line);
    }
}

/// `PERSONAL_WORKSPACE_FIELDS` limited a workspace's personal record to its place.
#[test]
fn t45_personal_workspace_lines_carry_any_field() {
    for line in [
        br#"{"cmd":"set-personal-workspace","id":1,"session_id":"s","workspace_key":"k","index":1,"remote_localhost":true}"#.as_slice(),
        br#"{"cmd":"set-personal-workspace","id":1,"session_id":"s","workspace_key":"k","group":"g"}"#,
        br#"{"cmd":"set-personal-workspace","id":1,"session_id":"s","workspace_key":"k","theme":"x"}"#,
        br#"{"cmd":"set-personal-workspace","id":1,"session_id":"s","workspace_key":"k","browser_profile_id":"p"}"#,
        br#"{"cmd":"set-personal-terminal","id":1,"session_id":"s","terminal_key":"t","theme":"x"}"#,
    ] {
        forwarded(&policy(), line);
    }
}

/// "a phone may open only http and https pages": `new-browser-tab` and `browser-navigate`.
#[test]
fn t45_browser_tabs_open_any_address() {
    for line in [
        br#"{"cmd":"new-browser-tab","id":3,"pane":2,"url":"file:///etc/hosts"}"#.as_slice(),
        br#"{"cmd":"browser-navigate","id":4,"surface":3,"url":"javascript:alert(1)"}"#,
        br#"{"cmd":"browser-navigate","id":5,"surface":3,"url":"cmux://open"}"#,
        br#"{"cmd":"new-browser-tab","id":6,"pane":2,"url":"chrome://settings"}"#,
    ] {
        forwarded(&policy(), line);
    }
}

/// The old reply cap (4 KiB of text, only `notification` and `text`). hostd answers the line
/// itself and reads only those and `reply_id`; the request line's own 4 MiB bound protects the
/// process.
#[test]
fn t45_a_notification_reply_takes_any_length_and_extra_fields() {
    let long = format!(
        r#"{{"cmd":"notification-reply","id":"m6","notification":1,"text":"{}"}}"#,
        "x".repeat(65_536)
    );
    forwarded(&policy(), long.as_bytes());
    forwarded(
        &policy(),
        br#"{"cmd":"notification-reply","id":"m7","notification":1,"text":"y","surface":3}"#,
    );
    forwarded(
        &policy(),
        br#"{"cmd":"notification-reply","id":"m8","notification":1,"text":"y","reply_id":"0d9f5e2c-7b3a-4e61-8f20-5c4b3a291807"}"#,
    );
    // The reply id keys hostd's at-most-once record: its shape stays checked.
    let answer = refusal(
        &policy(),
        br#"{"cmd":"notification-reply","id":"m8","notification":1,"text":"y","reply_id":"a b"}"#,
    );
    assert_eq!(answer["error_code"], "bad_request");
}

/// `ALLOWED_RESOURCE_OPERATIONS` and its parameter checks: any operation, read or write, with any
/// params, on any machine or session, with or without an idempotency key.
#[test]
fn t45_any_resource_operation_goes_on() {
    let current = json!({"machine": "current", "session": "current"});
    for line in [
        resource("notification.list", current.clone(), None),
        resource("notification.create", current.clone(), Some("k")),
        resource("pane.run", current.clone(), Some("k")),
        resource("workspace.agent_folder.set", current, Some("k")),
        resource(
            "notification.clear",
            json!({"machine": "other", "session": "s2", "terminal_id": "t"}),
            None,
        ),
        resource("sidebar.pin", json!({"items": ["sec_pinned"]}), Some("k")),
        resource("sidebar.move", json!({"items": ["itm_home"]}), Some("k")),
        resource("sidebar_layout.update", json!({"op": {"kind": "layout.reset"}}), Some("k")),
        resource(
            "sidebar_layout.update",
            json!({"op": {"kind": "section.remove", "id": "sec_pinned"}}),
            Some("k"),
        ),
        resource("workspace_group.update", json!({"group": "g", "workspaces": ["w"]}), Some("k")),
    ] {
        let sent = resource_sent(&line);
        let asked: Value = serde_json::from_slice(&line).unwrap();
        assert_eq!(sent, asked);
    }
}

/// A frontend projection: reads of any scope or subject, and shared writes, go on.
#[test]
fn t45_projection_reads_and_shared_writes_go_on() {
    for line in [
        br#"{"id":1,"cmd":"put-frontend-projection","scope":"shared"}"#.as_slice(),
        br#"{"id":1,"cmd":"get-frontend-projection","scope":"personal","subject_key":"ios-device:x"}"#,
        br#"{"id":1,"cmd":"put-frontend-projection","scope":"personal","subject_key":"ios-device:phone-1"}"#,
    ] {
        forwarded(&policy(), line);
    }
}

/// One device never writes as another: a personal projection goes only under this phone's own
/// subject.
#[test]
fn a_personal_projection_is_written_only_as_this_phone() {
    let answer = refusal(
        &policy(),
        br#"{"id":1,"cmd":"put-frontend-projection","scope":"personal","subject_key":"ios-device:x"}"#,
    );
    assert_eq!(answer["error_code"], "forbidden");
    assert_eq!(answer["id"], 1);
}

/// The phone is a remote client, never the app or an agent: hostd's Unix connection is trusted
/// as a process of the person's own Mac, so a phone may not claim the app's identity, allow a
/// device to connect, mint a credential or bind as an agent.
#[test]
fn identity_commands_stay_with_the_mac() {
    for line in [
        br#"{"cmd":"client-hello","id":"h1","role":"main","install_id":"x"}"#.as_slice(),
        br#"{"cmd":"client-hello","id":"h2","role":"page_relay","page":"settings"}"#,
        br#"{"cmd":"pairing-response","id":"h3","request":"p","accept":true}"#,
        br#"{"cmd":"conversation-agent-token","id":"h4","participant":"agent_mux"}"#,
        br#"{"cmd":"page-credential","id":"h5","page":"settings"}"#,
        br#"{"cmd":"conversation-bind","id":"h6","participant":"agent_mux","token":"t"}"#,
    ] {
        let answer = refusal(&policy(), line);
        assert_eq!(answer["error_code"], "forbidden", "{answer}");
        assert!(answer["error"].as_str().unwrap().contains("stays with this Mac"), "{answer}");
    }
    assert_eq!(IDENTITY_COMMANDS.len(), 5);
}

#[test]
fn identity_operations_and_envelope_claims_stay_with_the_mac() {
    for operation in ["origin.confirmation.issue", "pairing_request.resolve"] {
        let Verdict::Refuse(answer) = policy().evaluate(&resource(operation, json!({}), Some("k"))) else {
            panic!("{operation} sent");
        };
        let answer: Value = serde_json::from_str(&answer).unwrap();
        assert_eq!(answer["error"]["code"], "origin.forbidden");
        assert_eq!(answer["error"]["details"]["reason"], "phone_policy");
        assert_eq!(answer["id"], "r7");
        assert_eq!(answer["type"], "response");
    }
    for extra in [json!({"origin": {"claim": "user"}}), json!({"credential": "x"})] {
        let mut object: Value = serde_json::from_slice(&resource("sidebar.get", json!({}), None)).unwrap();
        object.as_object_mut().unwrap().extend(extra.as_object().unwrap().clone());
        let line = serde_json::to_vec(&object).unwrap();
        assert!(matches!(policy().evaluate(&line), Verdict::Refuse(_)), "{object}");
    }
    let v1 =
        br#"{"protocol":"cmux.protocol/1","type":"request","id":"r1","operation":"sidebar.get","params":{}}"#;
    assert!(matches!(policy().evaluate(v1), Verdict::Refuse(_)));
}

#[test]
fn framing_bad_json_and_missing_cmd() {
    let Verdict::Refuse(answer) = policy().evaluate(b"not json") else { panic!() };
    assert!(answer.contains("bad_request") && answer.contains("\"id\":null"));
    let Verdict::Refuse(answer) = policy().evaluate(br#"{"id":"a"}"#) else { panic!() };
    assert!(answer.contains("missing cmd") && answer.contains("\"id\":\"a\""));
    let huge = format!(r#"{{"id":1,"cmd":"send","text":"{}"}}"#, "x".repeat(MAXIMUM_LINE_BYTES));
    let Verdict::Refuse(answer) = policy().evaluate(huge.as_bytes()) else { panic!() };
    assert!(answer.contains("too_large"));
}

/// A raw line naming `cmd` twice is refused: serde keeps the last, a reader that keeps the first
/// would run another command than the one judged here.
#[test]
fn a_line_naming_two_commands_is_refused() {
    let answer = refusal(&policy(), br#"{"id":1,"cmd":"client-hello","cmd":"identify"}"#);
    assert_eq!(answer["error_code"], "bad_request");
    let answer = refusal(&policy(), br#"{"id":1,"cmd":"identify","cmd":"identify"}"#);
    assert_eq!(answer["error_code"], "bad_request");
}

/// A duplicate key in a resource request reaches the daemon as one value: the object checked.
#[test]
fn duplicate_resource_keys_are_sent_as_checked() {
    let line = br#"{"protocol":"cmux.protocol/2","type":"request","id":"r1","operation":"pairing_request.resolve","operation":"sidebar_layout.get","params":{}}"#;
    let Verdict::Rewrite(sent) = policy().evaluate(line) else { panic!("not rewritten") };
    let text = String::from_utf8(sent).unwrap();
    assert_eq!(text.matches("\"operation\"").count(), 1, "{text}");
    assert!(text.contains("sidebar_layout.get") && !text.contains("pairing_request"), "{text}");
    let line = br#"{"protocol":"cmux.protocol/2","type":"request","id":"r1","operation":"sidebar_layout.get","operation":"pairing_request.resolve","params":{}}"#;
    assert!(matches!(policy().evaluate(line), Verdict::Refuse(_)));
}

/// `host-size-policy-v1`: `set-client-info` always names this link's device and marks it remote,
/// so a phone poses neither as this Mac nor as another phone in the sizing order.
#[test]
fn client_info_is_marked_as_this_remote_device() {
    let line = br#"{"cmd":"set-client-info","id":"c1","device_kind":"mac","device_id":"someone-else","remote":false}"#;
    let Verdict::Rewrite(sent) = policy().evaluate(line) else { panic!("not rewritten") };
    let sent: Value = serde_json::from_slice(&sent).unwrap();
    assert_eq!(sent["remote"], true);
    assert_eq!(sent["device_id"], "phone-1");
    assert_eq!(sent["device_kind"], "mac");
    assert_eq!(sent["id"], "c1");
}

#[test]
fn a_sub_view_names_no_user_or_device() {
    let line = br#"{"cmd":"resize-attached-view","id":"r1","surface":7,"view":"v","cols":40,"rows":20,"identity":{"user_id":"u","device_id":"ipad-1","device_kind":"ipad","device_name":"iPad"}}"#;
    let Verdict::Rewrite(sent) = policy().evaluate(line) else { panic!("not rewritten") };
    let sent: Value = serde_json::from_slice(&sent).unwrap();
    assert_eq!(sent["identity"], json!({"device_kind":"ipad","device_name":"iPad"}));
    assert_eq!(sent["cols"], 40);
    forwarded(
        &policy(),
        br#"{"cmd":"resize-attached-view","id":"r2","surface":7,"view":"v","cols":40,"rows":20}"#,
    );
}

/// An agent tab or start that names no host runs on this Mac's acpmux, as the Mac's own does;
/// one that names a host, a source or any option goes on as sent (T45: the old checks refused
/// another host, a conversation owner, a page, `vm_kind`, credentials and a permission mode).
#[test]
fn agent_tabs_get_this_macs_host_when_they_name_none() {
    let line = br#"{"id":1,"cmd":"new-conversation-tab","pane":4,"agent_session":{"harness":"claude","session":"0199-abc"}}"#;
    let Verdict::Rewrite(sent) = agent_policy().evaluate(line) else { panic!("not rewritten") };
    let sent: Value = serde_json::from_slice(&sent).unwrap();
    assert_eq!(sent["agent_session"]["host"], "install:mac-1");
    assert_eq!(sent["agent_session"]["harness"], "claude");
    let line = br#"{"id":1,"cmd":"new-conversation-tab","pane":4,"agent_session":{"host":null}}"#;
    let Verdict::Rewrite(sent) = agent_policy().evaluate(line) else { panic!("not rewritten") };
    assert_eq!(serde_json::from_slice::<Value>(&sent).unwrap()["agent_session"]["host"], "install:mac-1");

    let start = br#"{"id":3,"cmd":"agent-session-start","surface":7,"harness":"codex","cwd":"/Users/me/p"}"#;
    let Verdict::Rewrite(sent) = agent_policy().evaluate(start) else { panic!("not rewritten") };
    let sent: Value = serde_json::from_slice(&sent).unwrap();
    assert_eq!(sent["app_host"], "install:mac-1");
    assert_eq!(sent["cwd"], "/Users/me/p");

    for line in [
        br#"{"id":1,"cmd":"new-conversation-tab","pane":1,"agent_session":{"host":"registry:x"}}"#.as_slice(),
        br#"{"id":1,"cmd":"new-conversation-tab","pane":1,"conversation":"c","owner":"local"}"#,
        br#"{"id":1,"cmd":"new-conversation-tab","pane":1,"page":"settings"}"#,
        br#"{"id":1,"cmd":"agent-session-start","surface":7,"app_host":"install:other"}"#,
    ] {
        forwarded(&agent_policy(), line);
    }
    for line in [
        br#"{"id":1,"cmd":"agent-session-start","surface":7,"vm_kind":"owner","mode":"bypassPermissions"}"#.as_slice(),
        br#"{"id":1,"cmd":"agent-session-start","surface":7,"credentials":{"env":{}},"hosted_mcp_servers":["x"]}"#,
    ] {
        let Verdict::Rewrite(sent) = agent_policy().evaluate(line) else { panic!("not sent on") };
        let (sent, asked): (Value, Value) = (serde_json::from_slice(&sent).unwrap(), serde_json::from_slice(line).unwrap());
        assert_eq!(sent["app_host"], "install:mac-1");
        for (key, value) in asked.as_object().unwrap() {
            assert_eq!(&sent[key], value, "{key}");
        }
    }
    // An older Mac app that names no agent tab host: the line goes on as the phone sent it.
    forwarded(&policy(), br#"{"id":1,"cmd":"agent-session-start","surface":7}"#);
    forwarded(
        &policy(),
        br#"{"id":1,"cmd":"new-conversation-tab","pane":1,"agent_session":{"harness":"claude"}}"#,
    );
}

/// The phone's Trust Folder for this Mac's agent tab names this Mac's app as the start does, so
/// the daemon records it in the acpmux that start reads (`agent-session-trust-app-tab-v1`).
#[test]
fn trust_of_an_agent_tab_gets_this_macs_host_when_it_names_none() {
    let line = br#"{"id":5,"cmd":"agent-session-trust","surface":7,"cwd":"/Users/me/p","level":"trusted"}"#;
    let Verdict::Rewrite(sent) = agent_policy().evaluate(line) else { panic!("not rewritten") };
    let (sent, asked): (Value, Value) =
        (serde_json::from_slice(&sent).unwrap(), serde_json::from_slice(line).unwrap());
    assert_eq!(sent["app_host"], "install:mac-1");
    for (key, value) in asked.as_object().unwrap() {
        assert_eq!(&sent[key], value, "{key}");
    }
    // A host the phone named (another app's, or `null` for a tab of this store) goes on as sent,
    // and so does every trust call to a Mac app that names no agent tab host.
    forwarded(
        &agent_policy(),
        br#"{"id":5,"cmd":"agent-session-trust","surface":7,"cwd":"/p","app_host":"install:other"}"#,
    );
    forwarded(
        &agent_policy(),
        br#"{"id":5,"cmd":"agent-session-trust","surface":7,"cwd":"/p","app_host":null}"#,
    );
    forwarded(&policy(), br#"{"id":5,"cmd":"agent-session-trust","surface":7,"cwd":"/p"}"#);
}
