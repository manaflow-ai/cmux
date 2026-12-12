use super::*;
use crate::moves::cli::{Call, Output, Reading, invocation, read};
use serde_json::json;

fn output(line: Value, status: i32) -> Output {
    Output { stdout: format!("{line}\n"), stderr: String::new(), status }
}

fn verdict_of(line: Value, status: i32) -> Verdict {
    let reply = read(Reading::AgentMovePreflight, &output(line, status));
    serde_json::from_value(reply["verdict"].clone()).unwrap()
}

#[test]
fn a_machine_refusal_stops_the_move_with_its_own_words() {
    let refusal =
        "acpmux refused the request: transfer.harness: no harness \"claude-internal router\"";
    let line = json!({"ok": false, "error_code": "agent_transfer.refused", "error": refusal, "side": "target"});
    let verdict = verdict_of(line, 1);
    assert_eq!(
        verdict,
        Verdict::Refused { code: "agent_transfer.refused".into(), reason: refusal.into() }
    );
    assert!(!verdict.goes_on());
    let reply = read(
        Reading::AgentMovePreflight,
        &output(json!({"ok": false, "error_code": "agent_transfer.refused", "error": refusal}), 1),
    );
    assert_eq!(reply["refusal"], json!(refusal), "the app throws these words as is");
    let goes = read(Reading::AgentMovePreflight, &output(json!({"ok": true, "takes": true}), 0));
    assert!(goes.get("refusal").is_none());
}

#[test]
fn a_machine_kind_refusal_stops_the_move_too() {
    let line =
        json!({"ok": false, "error_code": "agent_session.team_vm_blocked", "error": "team VM"});
    assert!(
        matches!(verdict_of(line, 1), Verdict::Refused { code, .. } if code == "agent_session.team_vm_blocked")
    );
}

#[test]
fn no_answer_lets_the_move_go_on_as_before() {
    for code in ["target_unreachable", "agent_transfer.timeout", "agent_transfer.bad_request"] {
        let line = json!({"ok": false, "error_code": code, "error": "x"});
        assert_eq!(verdict_of(line, 1), Verdict::Unasked, "{code}");
    }
    // A crash or a kill: no JSON line.
    let reply = read(Reading::AgentMovePreflight, &Output { status: 9, ..Output::default() });
    assert_eq!(reply["verdict"]["kind"], "unasked");
    assert_eq!(verdict_of(json!({"ok": true, "unasked": true}), 0), Verdict::Unasked);
}

#[test]
fn a_machine_that_takes_the_chat_goes_on_with_what_it_lacks() {
    let line = json!({"ok": true, "takes": true, "env_lacking": ["API_KEY"]});
    assert_eq!(verdict_of(line, 0), Verdict::Go { lacking: vec!["API_KEY".into()] });
}

#[test]
fn the_reading_names_the_chats_agent_for_the_login_pick() {
    let line = json!({"ok": true, "takes": true, "agent": "codex"});
    assert_eq!(read(Reading::AgentMovePreflight, &output(line, 0))["agent"], "codex");
    let unasked = json!({"ok": true, "unasked": true, "agent": "codex"});
    assert_eq!(read(Reading::AgentMovePreflight, &output(unasked, 0))["agent"], "codex");
    let none = read(Reading::AgentMovePreflight, &output(json!({"ok": true, "takes": true}), 0));
    assert!(none.get("agent").is_none());
}

#[test]
fn the_preflight_call_names_the_chat_and_machine_and_is_short() {
    let call: Call = serde_json::from_value(json!({
        "verb": "agent-move-preflight", "from": "/mac.sock", "surface": 7, "to": "/vm.sock", "vmKind": "owner"
    }))
    .unwrap();
    let run = invocation(&call);
    assert_eq!(
        run.args,
        [
            "link",
            "agent",
            "preflight",
            "--from-socket",
            "/mac.sock",
            "--surface",
            "7",
            "--to-socket",
            "/vm.sock",
            "--vm-kind",
            "owner"
        ]
    );
    assert_eq!(run.timeout_seconds, Some(TIMEOUT_SECONDS));
}
