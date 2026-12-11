use super::*;

#[test]
fn the_answer_becomes_the_harness_command() {
    let answer = json!({"resume": {"argv": ["claude", "--resume", "a b"], "cwd": "/tmp",
        "env": {"CLAUDE_CONFIG_DIR": "/h/.claude"}}});
    let r = Resume::from_answer(&answer).unwrap();
    assert_eq!(r.argv, ["claude", "--resume", "a b"]);
    assert_eq!(r.cwd.as_deref(), Some("/tmp"));
    assert_eq!(r.line(), "CLAUDE_CONFIG_DIR=/h/.claude claude --resume 'a b'");
    assert!(Resume::from_answer(&json!({"resume": {"argv": []}})).is_err());
}

/// A resume whose harness names no conversation at its start (Antigravity) tells the terminal's
/// cmux itself, with the line the harness's start hook runs and the conversation as its payload.
/// Outside a cmux terminal nothing is sent.
#[cfg(unix)]
#[test]
fn a_resume_that_reports_itself_sends_the_start_hook_of_its_harness() {
    use std::os::unix::fs::PermissionsExt as _;
    let answer = json!({"resume": {"argv": ["agy", "--conversation", "c-1"], "cwd": "/tmp",
        "report": {"agent": "antigravity", "payload": {"conversation_id": "c-1", "cwd": "/tmp"}}}});
    let r = Resume::from_answer(&answer).unwrap();
    let report = r.report.as_ref().unwrap();
    let dir = std::env::temp_dir().join(format!("acpmux-resume-report-{}", std::process::id()));
    std::fs::create_dir_all(&dir).unwrap();
    // A stand-in cmux: it writes its arguments and its payload where the test reads them.
    let (cli, got) = (dir.join("cmux cli"), dir.join("got"));
    let script = format!("#!/bin/sh\n{{ echo \"$@\"; cat; }} > '{}'\n", got.display());
    std::fs::write(&cli, script).unwrap();
    std::fs::set_permissions(&cli, std::fs::Permissions::from_mode(0o755)).unwrap();

    report.send(None, Some("/tmp/s.sock".as_ref()));
    report.send(Some(cli.as_os_str()), None);
    assert!(!got.exists(), "nothing is sent outside a cmux terminal");
    // The stand-in gets the time a loaded machine needs to start it: the test is of what is sent.
    let wait = std::time::Duration::from_secs(60);
    report.send_within(Some(cli.as_os_str()), Some("/tmp/s.sock".as_ref()), wait);
    let sent = std::fs::read_to_string(&got).unwrap();
    let (args, payload) = sent.split_once('\n').unwrap();
    assert_eq!(args, "--socket /tmp/s.sock hooks enqueue antigravity session-start");
    let payload: Value = serde_json::from_str(payload).unwrap();
    assert_eq!(payload, json!({"conversation_id": "c-1", "cwd": "/tmp"}));
    // A cmux that is gone changes nothing.
    report.send(Some(dir.join("missing").as_os_str()), Some("/tmp/s.sock".as_ref()));
    // A resume whose harness reports itself sends nothing.
    let claude = json!({"resume": {"argv": ["claude", "--resume", "s-1"]}});
    assert_eq!(Resume::from_answer(&claude).unwrap().report, None);
    let _ = std::fs::remove_dir_all(dir);
}

/// The terminal's tab is named after the chat while its harness runs, else after the harness's
/// command: never after the line that was typed to start the resume. A title is one short line
/// with no control character.
#[test]
fn the_terminal_tab_is_named_after_the_chat_or_the_harness_command() {
    let resume =
        Resume::from_answer(&json!({"resume": {"argv": ["agy", "--conversation", "c-1"]}}))
            .unwrap();
    assert_eq!(tab_title(&json!({"lane": {"title": "Fix the login"}}), &resume), "Fix the login");
    let named = json!({"displayName": " Login work ", "lane": {"title": "Fix the login"}});
    assert_eq!(tab_title(&named, &resume), "Login work");
    assert_eq!(tab_title(&json!({"lane": {"title": "  "}}), &resume), "agy --conversation c-1");
    assert_eq!(tab_title(&Value::Null, &resume), "agy --conversation c-1");
    let odd = json!({"lane": {"title": format!("a\u{1b}]2;x\u{7}b{}", "c".repeat(200))}});
    let title = tab_title(&odd, &resume);
    assert!(title.starts_with("a]2;xbccc") && title.chars().count() == 80, "{title}");
}

/// The terminal of a hand-off shows the conversation as a person reads it in a terminal agent:
/// a prompt with the prompt mark, a reply as plain text, a tool as one dim line, and none of the
/// hub's own records.
#[test]
fn a_hand_off_prints_the_conversation_and_not_the_hubs_records() {
    use crate::cli::plain_attach::hand_off_text;
    use crate::transcript::Item;
    let user =
        Item::User { text: "fix the tab\nand the strip\n".into(), steer: false, queued: false };
    assert_eq!(
        hand_off_text(&user).as_deref(),
        Some("\n\x1b[1m> fix the tab\n  and the strip\x1b[0m\n")
    );
    let reply = Item::Assistant { text: "Done.\n".into() };
    assert_eq!(hand_off_text(&reply).as_deref(), Some("Done."));
    // Words only: an escape sequence in a reply (a clipboard write, a title change) never runs.
    let escapes = Item::Assistant { text: "a\x1b]52;c;eA==\x07b\tc\nd\u{9b}2J".into() };
    assert_eq!(hand_off_text(&escapes).as_deref(), Some("a]52;c;eA==b\tc\nd2J"));
    let tool = Item::Tool {
        id: "t1".into(),
        title: "Read strip.rs".into(),
        kind: "read".into(),
        status: "completed".into(),
        detail: String::new(),
    };
    assert_eq!(hand_off_text(&tool).as_deref(), Some("\x1b[2m  Read strip.rs\x1b[0m"));
    let cut = Item::TurnEnd { stop: "cancelled".into() };
    assert_eq!(hand_off_text(&cut).as_deref(), Some("\x1b[2m[cancelled]\x1b[0m"));
    for left_out in [
        Item::Status { text: "stopped".into() },
        Item::TurnEnd { stop: "end_turn".into() },
        Item::Stderr { text: "warn".into() },
        Item::Thought { text: "hm".into() },
        Item::Assistant { text: " \n".into() },
    ] {
        assert_eq!(hand_off_text(&left_out), None, "{left_out:?}");
    }
}

/// A resume refused because another process runs the conversation says what a terminal can do
/// about it, with that process, and never the ways on that only a chat has. Any other refusal
/// keeps its own words.
#[test]
fn a_resume_refused_for_a_live_holder_says_what_a_terminal_can_do() {
    use crate::client::DaemonError;
    use crate::rpc::RpcError;
    let said = |e: RpcError| refusal(DaemonError(e).into()).to_string();
    let hub = "claude session s-1 is open in another process (pid 77); close it there, fork it, or open it anyway";
    let live = RpcError::invalid_params(hub).with_data(json!({"reason": "adopt.live",
        "details": {"signal": "registry", "pid": 77, "canFork": true}}));
    assert_eq!(
        said(live),
        "this conversation already runs in another terminal or app (pid 77). Quit it there, then switch again."
    );
    let lock = RpcError::invalid_params(hub)
        .with_data(json!({"reason": "adopt.live", "details": {"signal": "writerLock"}}));
    assert_eq!(
        said(lock),
        "this conversation already runs in another terminal or app. Quit it there, then switch again."
    );
    assert_eq!(said(RpcError::invalid_params("the chat was deleted")), "the chat was deleted");
}
