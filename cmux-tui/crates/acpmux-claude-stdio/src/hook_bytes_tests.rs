//! Hook bytes per turn (RFD 0179 build 10, `hook_bytes.rs`). Lines as Claude Code 2.1.332
//! writes them under `--include-hook-events`.

use super::hook_bytes::{reply_bytes, response_bytes, unlogged};
use super::*;

fn response(event: &str, stdout: &str, exit: i64) -> Value {
    json!({"type": "system", "subtype": "hook_response", "hook_id": "h1", "hook_name": event,
        "hook_event": event, "output": stdout, "stdout": stdout, "stderr": "", "exit_code": exit,
        "outcome": "success", "session_id": "s"})
}

fn context(event: &str, text: &str) -> String {
    json!({"hookSpecificOutput": {"hookEventName": event, "additionalContext": text}}).to_string()
}

#[test]
fn a_hooks_context_counts_and_a_failed_or_silent_one_does_not() {
    let line =
        response("UserPromptSubmit", &context("UserPromptSubmit", "HELLO-HOOK-CONTEXT-1234"), 0);
    assert_eq!(response_bytes(&line), Some(("UserPromptSubmit".into(), 23)));
    assert_eq!(
        response_bytes(&response("PreToolUse", &context("PreToolUse", "abc"), 0)),
        Some(("PreToolUse".into(), 3))
    );
    assert_eq!(response_bytes(&response("PreToolUse", &context("PreToolUse", "abc"), 2)), None);
    assert_eq!(response_bytes(&response("UserPromptSubmit", "", 0)), None);
    // Plain stdout is context for UserPromptSubmit and SessionStart only.
    assert_eq!(
        response_bytes(&response("SessionStart", "  plain rules\n", 0)),
        Some(("SessionStart".into(), 11))
    );
    assert_eq!(response_bytes(&response("PostToolUse", "plain log", 0)), None);
    // JSON without additionalContext (a permission decision) adds none.
    assert_eq!(response_bytes(&response("PreToolUse", r#"{"decision":"approve"}"#, 0)), None);
    let started = json!({"type": "system", "subtype": "hook_started", "hook_event": "PreToolUse"});
    assert!(unlogged(&started) && unlogged(&line));
    assert!(!unlogged(&json!({"type": "system", "subtype": "init"})));
}

#[test]
fn an_acpmux_callback_answer_counts_under_its_event() {
    let output: Value = serde_json::from_str(&context("PreToolUse", "rules for pkg/")).unwrap();
    let reply = policy_gate::hook_reply("r1", output);
    assert_eq!(reply_bytes(&reply), Some(("acpmux:PreToolUse".into(), 14)));
    let empty = policy_gate::hook_reply("r2", json!({"continue": true}));
    assert_eq!(reply_bytes(&empty), None);
}

#[tokio::test]
async fn the_turns_result_carries_its_hook_bytes_and_the_next_starts_at_zero() {
    let t = Translator::new("acp-1".into(), "default", "haiku", "default");
    let prompt = |id| {
        Message::request(
            id,
            method::SESSION_PROMPT,
            json!({"sessionId": "acp-1", "prompt": [{"type": "text", "text": "hi"}]}),
        )
    };
    let hook_meta = |msgs: &[Message]| {
        msgs.iter().find_map(|m| match m {
            Message::Response { result: Some(r), .. } => {
                Some(r.pointer("/_meta/claude/hookBytes").cloned())
            }
            _ => None,
        })
    };
    let Outbound::Lines(_) = t.outbound(&prompt(1)).await else { panic!() };
    let shown = t
        .inbound(&response("UserPromptSubmit", &context("UserPromptSubmit", "0123456789"), 0))
        .await;
    // The raw line is never shown; a run that added context is one bounded `hook_run` row
    // (hook_runs.rs), for the Verbose view.
    let updates: Vec<_> = shown
        .iter()
        .filter_map(|m| match m {
            Message::Notification { params: Some(p), .. } => p.get("update").cloned(),
            _ => None,
        })
        .collect();
    assert_eq!(updates.len(), 1, "{shown:?}");
    assert_eq!(updates[0]["sessionUpdate"], "hook_run");
    assert_eq!(updates[0]["context"]["text"], "0123456789");
    t.inbound(&response("PreToolUse", &context("PreToolUse", "abcde"), 0)).await;
    t.inbound(
        &json!({"type": "assistant", "message": {"content": [{"type": "text", "text": "yo"}]}}),
    )
    .await;
    let out = t
        .inbound(&json!({"type": "result", "subtype": "success", "result": "yo", "num_turns": 1}))
        .await;
    assert_eq!(
        hook_meta(&out),
        Some(Some(json!({"total": 15, "byEvent": {"PreToolUse": 5, "UserPromptSubmit": 10}})))
    );
    t.take_stdin_replies().await;
    let Outbound::Lines(_) = t.outbound(&prompt(2)).await else { panic!() };
    t.inbound(
        &json!({"type": "assistant", "message": {"content": [{"type": "text", "text": "yo"}]}}),
    )
    .await;
    let out = t
        .inbound(&json!({"type": "result", "subtype": "success", "result": "yo", "num_turns": 1}))
        .await;
    assert_eq!(hook_meta(&out), Some(None), "a turn no hook added to records nothing");
}

/// Claude Code streams hook runs only under `--include-hook-events`; a profile that passes it
/// itself is not given a second copy.
#[test]
fn claude_is_spawned_with_hook_events_once() {
    for argv in [json!(["claude"]), json!(["claude", HOOK_EVENTS_FLAG])] {
        let argv: Vec<String> = serde_json::from_value(argv).unwrap();
        let env = std::collections::BTreeMap::new();
        let profile = crate::runtime::LaunchProfile { argv: &argv, env: &env };
        for resume in [None, Some("sid")] {
            let plan = spawn_plan(profile, resume, resume.is_some(), None, None, "default", None);
            let n = plan.args.iter().filter(|a| *a == HOOK_EVENTS_FLAG).count();
            assert_eq!(n, 1, "{:?}", plan.args);
        }
    }
}
