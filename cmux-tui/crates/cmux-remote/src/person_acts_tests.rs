use base64::Engine;
use serde_json::{Value, json};

use super::is_act;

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
        json!({"id": 1, "cmd": "paste-image", "op": "commit", "surface": 3}),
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
        "new-pane",
        "a-command-added-later",
    ] {
        let line = json!({"id": 1, "cmd": cmd, "surface": 3, "text": "x", "bytes": "bHM="});
        assert!(!act(line), "{cmd}");
    }
    let chunk = json!({"id": 1, "cmd": "paste-image", "op": "chunk", "bytes": "bHM="});
    assert!(!act(chunk));
}

#[test]
fn a_line_that_does_not_read_is_no_act() {
    for line in
        [&b""[..], b"\n", b"not json", b"[1]", br#"{"cmd":7,"text":"x"}"#, br#"{"cmd":"send"}"#]
    {
        assert!(!is_act(line), "{line:?}");
    }
}
