use super::*;

#[test]
fn the_context_names_every_id_and_the_guide() {
    let place = Place {
        session_name: Some("bench".into()),
        session_id: Some("session_1".into()),
        workspace: Some("ws_1".into()),
        workspace_name: Some("api".into()),
        screen: Some("screen_1".into()),
        pane: Some("pane_1".into()),
        tab: Some("tab_1".into()),
        terminal: "term_1".into(),
        ..Place::default()
    };
    let text = text(&place);
    for needle in [
        "cmux-tui",
        "`bench` (session_1)",
        "ws_1 (\"api\")",
        "screen screen_1",
        "pane pane_1",
        "tab tab_1",
        "terminal term_1",
        "`current` names your own pane",
        "skill show",
        "`cmux --json artifact create --file PATH`",
        "returned `link` as a Markdown link",
        "`artifact.id` if absent",
        "--json identify",
        "agent list",
        "`cmux terminal current screen read`",
        "A hook can fail even when the command succeeds",
    ] {
        assert!(text.contains(needle), "{needle}: {text}");
    }
    let output = output(Some(&text));
    assert_eq!(output["hookSpecificOutput"]["hookEventName"], "SessionStart");
    assert_eq!(output["hookSpecificOutput"]["additionalContext"], text.as_str());
    assert_eq!(super::output(None), json!({}));
}

#[test]
fn a_place_the_session_does_not_know_still_names_the_terminal() {
    let text = text(&Place { terminal: "term_9".into(), ..Place::default() });
    assert!(text.contains("terminal term_9"), "{text}");
    assert!(text.contains("pane unknown"), "{text}");
}

/// The terminal startup context uses `"$CMUX_TUI_CLI"` when provided, keeps
/// identity and focus rules, and points to on-demand peer discovery instead of
/// dumping an inline peer roster with UUIDs and repeated harness names.
#[test]
fn compact_terminal_session_context_uses_on_demand_peer_discovery_without_inline_roster() {
    let place = Place {
        session_name: Some("dev".into()),
        session_id: Some("session_1".into()),
        workspace: Some("ws_1".into()),
        workspace_name: Some("main".into()),
        screen: Some("screen_1".into()),
        pane: Some("pane_1".into()),
        tab: Some("tab_1".into()),
        terminal: "term_1".into(),
        cli: Some("/opt/cmux/bin/cmux".into()),
    };
    let text = text(&place);
    for needle in [
        "\"$CMUX_TUI_CLI\"",
        "/opt/cmux/bin/cmux",
        "`\"$CMUX_TUI_CLI\" agent list`",
        "`\"$CMUX_TUI_CLI\" terminal NAME send",
        "`\"$CMUX_TUI_CLI\" --json artifact create --file PATH`",
        "`\"$CMUX_TUI_CLI\" --json identify`",
        "`\"$CMUX_TUI_CLI\" terminal current screen read`",
        "A hook can fail even when the command succeeds",
        "`\"$CMUX_TUI_CLI\" skill show`",
        "`current` names your own pane",
        "SendMessage",
    ] {
        assert!(text.contains(needle), "{needle}: {text}");
    }
    assert!(!text.contains("Other agents in this session:"), "{text}");
    assert!(!text.contains("No other agent runs in this session now."), "{text}");
    assert!(!text.contains("The `cmux` CLI on PATH controls"), "{text}");
}

/// Without an absolute `CMUX_TUI_CLI` (a pane of an older daemon, a build that
/// could not link its own `cmux`) the context says `cmux`: a `"$CMUX_TUI_CLI"`
/// there runs `""` and fails with "command not found".
#[test]
fn w5q_the_context_says_cmux_without_cmux_tui_cli() {
    let alone = text(&Place { terminal: "term_1".into(), ..Place::default() });
    assert!(!alone.contains("CMUX_TUI_CLI"), "{alone}");
    assert!(alone.contains("`cmux skill show`"), "{alone}");
    assert!(alone.contains("`cmux agent list`"), "{alone}");
    assert!(alone.contains("`cmux terminal NAME send"), "{alone}");
}

/// The operations of one whole read, in the order of [`read`].
#[cfg(unix)]
const OPERATIONS: [&str; 6] =
    ["session.get", "terminal.get", "tab.get", "pane.get", "screen.get", "workspace.get"];

/// What a fake session saw: the operations of each connection, in order.
#[cfg(unix)]
type Seen = std::sync::Arc<std::sync::Mutex<Vec<Vec<String>>>>;

/// How a fake session answers.
#[cfg(unix)]
#[derive(Clone, Copy, PartialEq, Eq)]
enum Fake {
    /// Each request gets the reply of `answer` (`None`: an error reply).
    Answers,
    /// Each connection gets the busy line of a daemon at its connection
    /// limit; the session then only records what the client still sends.
    Busy,
    /// Each request gets the reply of `answer` with the id of another
    /// request.
    OtherId,
}

/// A session on `socket` that serves one connection after the other, as
/// `fake` says. It keeps each connection open to its end, so that each
/// request that the client still sends is seen. The receiver gets a
/// message at the end of each connection.
#[cfg(unix)]
fn fake_session(
    socket: &Path,
    fake: Fake,
    answer: fn(&str, &Value) -> Option<Value>,
) -> (Seen, std::sync::mpsc::Receiver<()>) {
    let busy = fake == Fake::Busy;
    let listener = std::os::unix::net::UnixListener::bind(socket).unwrap();
    let seen = Seen::default();
    let record = seen.clone();
    let (ended, at_end) = std::sync::mpsc::channel();
    std::thread::spawn(move || {
        for stream in listener.incoming() {
            let mut stream = stream.unwrap();
            let connection = {
                let mut seen = record.lock().unwrap();
                seen.push(Vec::new());
                seen.len() - 1
            };
            if busy {
                let refused = json!({
                    "protocol": "cmux.protocol/2",
                    "type": "refused",
                    "code": "server.busy",
                    "message": "the session is at its connection limit; retry",
                });
                writeln!(stream, "{refused}").unwrap();
            }
            let mut reader = BufReader::new(stream.try_clone().unwrap());
            let mut line = String::new();
            while reader.read_line(&mut line).is_ok_and(|read| read > 0) {
                let request: Value = serde_json::from_str(&line).unwrap();
                line.clear();
                let operation = request["operation"].as_str().unwrap().to_owned();
                record.lock().unwrap()[connection].push(operation.clone());
                if busy {
                    continue;
                }
                let id = if fake == Fake::OtherId { json!("other") } else { request["id"].clone() };
                let mut reply = json!({
                    "protocol": "cmux.protocol/2",
                    "type": "response",
                    "id": id,
                });
                match answer(&operation, &request["params"]) {
                    Some(result) => {
                        reply["ok"] = json!(true);
                        reply["result"] = result;
                    }
                    None => {
                        reply["ok"] = json!(false);
                        reply["error"] = json!({"message": "unknown operation"});
                    }
                }
                writeln!(stream, "{reply}").unwrap();
            }
            let _ = ended.send(());
        }
    });
    (seen, at_end)
}

/// A session with the caller in `term_1` and peers with long UUID ids that
/// startup context must NOT dump inline.
#[cfg(unix)]
fn answer(operation: &str, params: &Value) -> Option<Value> {
    Some(match operation {
        "agent.list" => json!([
            {"terminal_id": "term_1", "state": "working", "extra": {"agent": "claude"}},
            {"terminal_id": "term_01a23456-7890-4abc-9def-0123456789ab", "state": "idle", "extra": {"agent": "codex"}},
        ]),
        "tab.list" => json!([{"id": "tab_2", "name": "alpha", "content_id": "term_2"}]),
        "session.get" => json!({"id": "session_1", "name": "bench"}),
        "terminal.get" => json!({"id": params["terminal"], "tab_id": "tab_1"}),
        "tab.get" => json!({"id": params["tab"], "pane_id": "pane_1"}),
        "pane.get" => json!({"id": params["pane"], "screen_id": "screen_1"}),
        "screen.get" => json!({"id": params["screen"], "workspace_id": "ws_1"}),
        "workspace.get" => json!({"id": params["workspace"], "name": "api"}),
        _ => return None,
    })
}

/// The same session from a daemon that fails `session.get`.
#[cfg(unix)]
fn answer_with_no_session_get(operation: &str, params: &Value) -> Option<Value> {
    if operation == "session.get" { None } else { answer(operation, params) }
}

/// The place of `term_1` in the session of [`answer`].
#[cfg(unix)]
fn whole_place() -> Place {
    Place {
        session_name: Some("bench".into()),
        session_id: Some("session_1".into()),
        workspace: Some("ws_1".into()),
        workspace_name: Some("api".into()),
        screen: Some("screen_1".into()),
        pane: Some("pane_1".into()),
        tab: Some("tab_1".into()),
        terminal: "term_1".into(),
        cli: None,
    }
}

/// The daemon has a limit of connections, and it serves many requests on
/// one: the whole read is one connection, and does not query `agent.list` or
/// dump inline peer UUIDs at startup.
#[cfg(unix)]
#[test]
fn agent_start_context_read_sends_its_six_requests_on_one_connection_without_peer_spam() {
    let root = tempfile::tempdir().unwrap();
    let socket = root.path().join("s.sock");
    let (seen, _at_end) = fake_session(&socket, Fake::Answers, answer);
    let place = read(&socket, "term_1");
    assert_eq!(place, whole_place());
    assert_eq!(*seen.lock().unwrap(), [OPERATIONS]);
    let rendered = text(&place);
    assert!(!rendered.contains("term_01a23456-7890-4abc-9def-0123456789ab"), "{rendered}");
    assert!(!rendered.contains("Other agents in this session:"), "{rendered}");
    assert!(rendered.contains("`cmux agent list`"), "{rendered}");
}

/// An error reply to one request does not end the connection: the next
/// requests use it.
#[cfg(unix)]
#[test]
fn agent_start_context_read_goes_on_after_an_error_reply() {
    let root = tempfile::tempdir().unwrap();
    let socket = root.path().join("s.sock");
    let (seen, _at_end) = fake_session(&socket, Fake::Answers, answer_with_no_session_get);
    let place = read(&socket, "term_1");
    assert_eq!(place, Place { session_name: None, session_id: None, ..whole_place() });
    assert_eq!(*seen.lock().unwrap(), [OPERATIONS]);
}

/// A daemon at its connection limit answers the connection with the busy
/// line (the real daemon then closes; the fake session does not). The
/// read then sends no other request, on this connection or on a new one,
/// and knows only the terminal.
#[cfg(unix)]
#[test]
fn agent_start_context_read_sends_nothing_after_the_busy_line() {
    let root = tempfile::tempdir().unwrap();
    let socket = root.path().join("s.sock");
    let (seen, at_end) = fake_session(&socket, Fake::Busy, answer);
    let place = read(&socket, "term_1");
    assert_eq!(place, Place { terminal: "term_1".into(), ..Place::default() });
    at_end.recv_timeout(Duration::from_secs(10)).expect("the read left its connection open");
    assert_eq!(*seen.lock().unwrap(), [["session.get"]]);
}

/// A reply with the id of another request is not the answer: a stale
/// line must never be read as the answer to a later request, so the
/// connection carries no other request and no new connection is opened.
#[cfg(unix)]
#[test]
fn agent_start_context_read_sends_nothing_after_a_reply_with_another_id() {
    let root = tempfile::tempdir().unwrap();
    let socket = root.path().join("s.sock");
    let (seen, at_end) = fake_session(&socket, Fake::OtherId, answer);
    let place = read(&socket, "term_1");
    assert_eq!(place, Place { terminal: "term_1".into(), ..Place::default() });
    at_end.recv_timeout(Duration::from_secs(10)).expect("the read left its connection open");
    assert_eq!(*seen.lock().unwrap(), [["session.get"]]);
}

#[test]
fn only_the_codex_launch_session_start_carries_it() {
    let launch = |name: &str| (name == HOOK_ROUTE_ENV).then(|| "launch".into());
    let inherited = |_: &str| None;
    assert!(applies("codex", "SessionStart", launch));
    assert!(!applies("codex", "SessionStart", inherited));
    assert!(!applies("codex", "Stop", launch));
    assert!(!applies("claude", "SessionStart", launch));
}
