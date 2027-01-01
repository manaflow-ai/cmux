use std::collections::BTreeSet;

use base64::Engine;
use serde_json::{Value, json};

use super::{counts, is_act};

fn act(line: Value) -> bool {
    is_act(line.to_string().as_bytes())
}

/// A keystroke's line as the app sends it.
fn send(bytes: &[u8]) -> Value {
    let bytes = base64::engine::general_purpose::STANDARD.encode(bytes);
    json!({"id": 1, "cmd": "send", "no_reply": true, "surface": 3, "bytes": bytes})
}

#[test]
fn typing_pasting_and_clicking_are_acts() {
    for bytes in [
        &b"l"[..],
        b"\r",
        b"\x03",
        b"\x1b",
        b"\x1b[A",
        b"\x1bOP",
        b"\x1b[200~ls\x1b[201~",
        b"\x1b[13;2u",
    ] {
        assert!(act(send(bytes)), "{bytes:?}");
    }
    assert!(act(send(b"\x1b[Ils")), "a key behind a focus report");
    assert!(act(send(b"\x1b[<0;4;9M")), "a click in a terminal");
    assert!(act(send(b"\x1b[<64;4;9M")), "a wheel in a terminal");
    assert!(act(send(&[b'x'; 9000])), "a long paste");
    for line in [
        json!({"id": 1, "cmd": "send", "surface": 3, "text": "ls\n", "paste": true}),
        json!({"id": 1, "cmd": "send-key", "surface": 3, "key": "enter"}),
        json!({"id": 1, "cmd": "new-tab", "pane": 3}),
        json!({"id": 1, "cmd": "split", "pane": 3, "direction": "right"}),
        json!({"id": 1, "operation": "workspace.run", "params": {"argv": ["true"]}}),
        json!({"id": 1, "cmd": "browser-key", "surface": 3, "key": "a"}),
        json!({"id": 1, "cmd": "browser-insert-text", "surface": 3, "text": "a"}),
        json!({"id": 1, "cmd": "browser-mouse", "surface": 3, "kind": "down"}),
        json!({"id": 1, "cmd": "browser-wheel", "surface": 3, "delta_y_px": 4.0}),
        json!({"id": 1, "operation": "terminal.input.write", "params": {"terminal": "t", "text": "ls"}}),
        json!({"id": 1, "operation": "terminal.input.keys", "params": {"terminal": "t", "keys": ["enter"]}}),
        json!({"id": 1, "operation": "browser.input.text", "params": {"text": "a"}}),
    ] {
        assert!(act(line.clone()), "{line}");
    }
}

#[test]
fn a_terminals_size_and_focus_are_no_act() {
    for line in [
        json!({"id": 1, "cmd": "resize-surface", "surface": 3, "cols": 80, "rows": 24}),
        json!({"id": 1, "cmd": "resize-attached-view", "surface": 3, "cols": 80, "rows": 24}),
        json!({"id": 1, "cmd": "set-client-sizing", "surface": 3}),
        json!({"id": 1, "cmd": "scroll-surface", "surface": 3, "delta": 1}),
        json!({"id": 1, "cmd": "report-focus", "pane": 3}),
        json!({"id": 1, "cmd": "client-focus", "focused": true}),
        json!({"id": 1, "operation": "terminal.viewer.resize", "params": {"cols": 80, "rows": 24}}),
        json!({"id": 1, "operation": "terminal.input.focus", "params": {"focused": true}}),
        send(b"\x1b[I"),
        send(b"\x1b[O"),
        send(b"\x1b[O\x1b[I"),
    ] {
        assert!(!act(line.clone()), "{line}");
    }
}

#[test]
fn what_a_terminal_answers_a_program_and_a_passing_pointer_are_no_act() {
    for bytes in [
        &b"\x1b[?62;22c"[..],
        b"\x1b[>1;10;0c",
        b"\x1b[0n",
        b"\x1b[24;80R",
        b"\x1b[?2026;2$y",
        b"\x1b[?1u",
        b"\x1b]11;rgb:1e1e/1e1e/1e1e\x1b\\",
        b"\x1b]10;rgb:ffff/ffff/ffff\x07",
        b"\x1bP>|ghostty 1.3\x1b\\",
        b"\x1b[<35;4;9M",
        b"\x1b[<39;4;9M",
        b"",
    ] {
        assert!(!act(send(bytes)), "{bytes:?}");
    }
    let pointer = json!({"id": 1, "cmd": "browser-mouse", "surface": 3, "kind": "move"});
    assert!(!act(pointer));
    let reply = json!({"id": 1, "cmd": "terminal-clipboard-reply", "surface": 3, "text": "x"});
    assert!(!act(reply));
}

#[test]
fn polls_attaches_forwards_and_syncs_are_no_act() {
    for cmd in [
        "ping",
        "identify",
        "subscribe",
        "list-workspaces",
        "list-agents",
        "process-info",
        "terminal-ports",
        "terminal-resources",
        "attach-surface",
        "read-screen",
        "vt-state",
        "set-client-info",
        "loopback-open",
        "loopback-data",
        "agent-session-attach",
        "agent-transfer-page",
        "shell-run",
        "a-command-added-later",
    ] {
        let line = json!({"id": 1, "cmd": cmd, "surface": 3, "text": "x", "bytes": "bHM="});
        assert!(!act(line), "{cmd}");
    }
}

/// What the app sends with nobody there as it restores its windows or its link comes back.
#[test]
fn restoring_a_window_is_no_act() {
    for line in [
        json!({"id": 1, "cmd": "list-workspaces"}),
        json!({"id": 1, "cmd": "attach-surface", "surface": 3}),
        json!({"id": 1, "cmd": "resize-attached-view", "surface": 3, "cols": 80, "rows": 24}),
        json!({"id": 1, "cmd": "create-terminal", "workspace": 3}),
        json!({"id": 1, "cmd": "restart-tab", "surface": 3}),
    ] {
        assert!(!act(line.clone()), "{line}");
    }
}

#[test]
fn a_line_that_does_not_read_is_no_act() {
    for line in
        [&b""[..], b"\n", b"not json", b"[1]", br#"{"cmd":7,"text":"x"}"#, br#"{"cmd":"send"}"#]
    {
        assert!(!is_act(line), "{line:?}");
    }
}

/// What macOS dictates into a terminal arrives as committed text (`insertText` with no key), so as
/// the same line as typing; a text box above the terminal sends it whole.
#[test]
fn dictated_text_is_an_act() {
    assert!(act(send("schreib mir die Tests, bitte".as_bytes())));
    let whole = "list the files in here";
    assert!(act(json!({"id": 1, "cmd": "send", "surface": 3, "text": whole, "paste": false})));
}

/// A file dropped into a terminal of another machine is uploaded (`cmux-tui __terminal-paste`):
/// begin, chunks, commit. On this machine, and for text, a drop is its path as a paste.
#[test]
fn a_file_dropped_into_a_terminal_is_an_act_and_its_chunks_are_not() {
    let upload = |op: &str| json!({"id": 1, "cmd": "paste-image", "op": op, "bytes": "bHM="});
    assert!(act(upload("begin")));
    assert!(!act(upload("chunk")), "a long upload keeps nothing awake by itself");
    assert!(act(upload("commit")));
    assert!(act(send(b"\x1b[200~'/tmp/a file.png'\x1b[201~")));
}

/// Every kind of line the daemon takes is sorted: a person's act, or not. One nobody has sorted
/// would count as "by itself" with no word, and a person's new command would leave a paused machine
/// asleep.
#[test]
fn every_kind_of_line_is_sorted() {
    let sorted: BTreeSet<&str> = include_str!("person_acts_by_itself.txt")
        .lines()
        .filter(|line| !line.is_empty() && !line.starts_with('#'))
        .collect();
    let known = daemon_kinds();
    let unsorted: Vec<_> =
        known.iter().filter(|name| counts(name).is_none() && !sorted.contains(&***name)).collect();
    assert!(
        unsorted.is_empty(),
        "sort these into `counts` (a person's act) or person_acts_by_itself.txt: {unsorted:?}"
    );
    let twice: Vec<_> = sorted.iter().filter(|name| counts(name).is_some()).collect();
    assert!(twice.is_empty(), "both an act and not: {twice:?}");
    let gone: Vec<_> = sorted.iter().filter(|name| !known.contains(**name)).collect();
    assert!(gone.is_empty(), "the daemon knows no such line: {gone:?}");
}

/// The names of every command and resource operation, from the places that define them.
fn daemon_kinds() -> BTreeSet<String> {
    let commands = include_str!("../../cmux-tui-core/src/server/connection_frame/command_names.rs");
    let table = commands.split("fn wire_name").nth(1).expect("the table of command names");
    let mut names: BTreeSet<String> =
        table.split('"').skip(1).step_by(2).map(str::to_owned).collect();
    assert!(names.len() > 300, "only {} commands read", names.len());
    let spec: Value =
        serde_json::from_str(include_str!("../../../spec/resource-operations-v2.json")).unwrap();
    let operations: Vec<String> = spec["operations"].as_object().unwrap().keys().cloned().collect();
    assert!(operations.len() > 300, "only {} operations read", operations.len());
    names.extend(operations);
    names
}
