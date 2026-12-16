//! Hook runs in the transcript (`hook_runs.rs`). Lines as Claude Code 2.1.332 writes them under
//! `--include-hook-events`.

use super::hook_runs::{MAX_TEXT_BYTES, update};
use super::*;

fn response(name: &str, event: &str, stdout: &str, stderr: &str, exit: i64) -> Value {
    json!({"type": "system", "subtype": "hook_response", "hook_id": "h1", "hook_name": name,
        "hook_event": event, "output": stdout, "stdout": stdout, "stderr": stderr,
        "exit_code": exit, "outcome": if exit == 0 { "success" } else { "error" },
        "session_id": "s"})
}

fn context(event: &str, text: &str) -> String {
    json!({"hookSpecificOutput": {"hookEventName": event, "additionalContext": text}}).to_string()
}

#[test]
fn a_silent_successful_run_and_other_lines_record_nothing() {
    assert_eq!(update(&response("PreToolUse:Bash", "PreToolUse", "", "", 0)), None);
    assert_eq!(update(&response("Stop", "Stop", "   \n", "", 0)), None);
    let started = json!({"type": "system", "subtype": "hook_started", "hook_event": "PreToolUse"});
    assert_eq!(update(&started), None);
    assert_eq!(update(&json!({"type": "system", "subtype": "init"})), None);
}

#[test]
fn a_runs_context_is_its_own_field_and_names_the_matcher() {
    let line = response(
        "PreToolUse:Bash",
        "PreToolUse",
        &context("PreToolUse", "  RFD 0002 decides permissions  "),
        "",
        0,
    );
    let run = update(&line).unwrap();
    assert_eq!(run["sessionUpdate"], "hook_run");
    assert_eq!(run["event"], "PreToolUse");
    assert_eq!(run["matcher"], "Bash");
    assert_eq!(run["exitCode"], 0);
    assert_eq!(run["context"]["text"], "RFD 0002 decides permissions");
    // The JSON it came in says nothing more to a reader.
    assert!(run.get("output").is_none());
    assert!(run.get("failed").is_none() && run.get("stderr").is_none());
}

#[test]
fn plain_stdout_is_context_only_for_prompt_and_session_start() {
    let start = update(&response("SessionStart", "SessionStart", "rules\n", "", 0)).unwrap();
    assert_eq!(start["context"]["text"], "rules");
    assert!(start.get("output").is_none() && start.get("matcher").is_none());
    let post =
        update(&response("PostToolUse:Edit", "PostToolUse", "formatted 1 file", "", 0)).unwrap();
    assert!(post.get("context").is_none());
    assert_eq!(post["output"]["text"], "formatted 1 file");
}

#[test]
fn a_failed_or_blocking_run_says_so() {
    let failed = update(&response("Stop", "Stop", "", "lint failed: 3 errors", 2)).unwrap();
    assert_eq!(failed["failed"], true);
    assert_eq!(failed["exitCode"], 2);
    assert_eq!(failed["stderr"]["text"], "lint failed: 3 errors");
    let denied = json!({"hookSpecificOutput": {"hookEventName": "PreToolUse",
        "permissionDecision": "deny", "permissionDecisionReason": "no rm"}})
    .to_string();
    let run = update(&response("PreToolUse:Bash", "PreToolUse", &denied, "", 0)).unwrap();
    assert_eq!(run["decision"], "deny");
    assert_eq!(run["reason"]["text"], "no rm");
    let stop = json!({"continue": false, "systemMessage": "quota spent"}).to_string();
    let run = update(&response("UserPromptSubmit", "UserPromptSubmit", &stop, "", 0)).unwrap();
    assert_eq!(run["decision"], "stop");
    assert_eq!(run["message"]["text"], "quota spent");
}

#[test]
fn a_long_text_is_cut_on_a_character_and_keeps_its_size() {
    let long = "é".repeat(MAX_TEXT_BYTES);
    let run = update(&response("SessionStart", "SessionStart", &long, "", 0)).unwrap();
    let text = run["context"]["text"].as_str().unwrap();
    assert!(text.len() <= MAX_TEXT_BYTES && text.chars().all(|c| c == 'é'));
    assert_eq!(run["context"]["fullBytes"], long.len());
}

fn updates_of(msgs: &[Message]) -> Vec<Value> {
    msgs.iter()
        .filter_map(|m| match m {
            Message::Notification { params: Some(p), .. } => p.get("update").cloned(),
            _ => None,
        })
        .collect()
}

#[tokio::test]
async fn successful_command_and_failing_hook_report_distinct_outcomes() {
    let t = Translator::new("s-1".into(), "default", "claude-sonnet-4-5", "medium");
    let use_msgs = t
        .inbound(&json!({
            "type": "assistant",
            "message": {
                "content": [{
                    "type": "tool_use",
                    "id": "toolu_1",
                    "name": "Bash",
                    "input": {"command": "echo ok"}
                }]
            }
        }))
        .await;
    assert!(!use_msgs.is_empty(), "tool_use should emit tool_call");

    let res_msgs = t
        .inbound(&json!({
            "type": "user",
            "message": {
                "content": [{
                    "type": "tool_result",
                    "tool_use_id": "toolu_1",
                    "is_error": false,
                    "content": "ok"
                }]
            }
        }))
        .await;
    let tool_updates = updates_of(&res_msgs);
    let tool_update = tool_updates
        .iter()
        .find(|u| u["sessionUpdate"] == "tool_call_update")
        .expect("tool_result should emit tool_call_update");
    assert_eq!(tool_update["status"], "completed");

    let hook_msgs = t
        .inbound(&response(
            "PostToolUse:Bash",
            "PostToolUse",
            "",
            "sh: missing-hook: command not found",
            127,
        ))
        .await;
    let hook_updates = updates_of(&hook_msgs);
    assert_eq!(hook_updates.len(), 1, "first hook failure must surface separately");
    let hook_update = &hook_updates[0];
    assert_eq!(hook_update["sessionUpdate"], "hook_run");
    assert_eq!(hook_update["failed"], true);
    assert_eq!(hook_update["hookName"], "PostToolUse:Bash");
    assert_eq!(hook_update["phase"], "PostToolUse");
    assert_eq!(hook_update["diagnostic"]["hookName"], "PostToolUse:Bash");
    assert_eq!(hook_update["diagnostic"]["phase"], "PostToolUse");
    assert_eq!(hook_update["diagnostic"]["exitCode"], 127);
    assert_eq!(hook_update["stderr"]["text"], "sh: missing-hook: command not found");
}

#[tokio::test]
async fn repeated_identical_hook_failures_deduplicate_cleanly() {
    let t = Translator::new("s-1".into(), "default", "claude-sonnet-4-5", "medium");
    let line =
        response("PostToolUse:Bash", "PostToolUse", "", "sh: missing-hook: command not found", 127);
    let first = updates_of(&t.inbound(&line).await);
    let second = updates_of(&t.inbound(&line).await);
    let third = updates_of(&t.inbound(&line).await);
    assert_eq!(first.len(), 1, "first occurrence must surface");
    assert!(second.is_empty(), "second identical hook failure must be deduplicated: {second:?}");
    assert!(third.is_empty(), "third identical hook failure must be deduplicated: {third:?}");
    assert_eq!(t.hook_bytes.failures.suppressed_count(), 2);

    // Distinct exit code surfaces cleanly.
    let different_exit =
        response("PostToolUse:Bash", "PostToolUse", "", "sh: missing-hook: permission denied", 126);
    let fourth = updates_of(&t.inbound(&different_exit).await);
    assert_eq!(fourth.len(), 1, "distinct exit code must surface");
    assert_eq!(fourth[0]["diagnostic"]["exitCode"], 126);

    // Distinct phase surfaces cleanly.
    let different_phase =
        response("PreToolUse:Bash", "PreToolUse", "", "sh: missing-hook: command not found", 127);
    let fifth = updates_of(&t.inbound(&different_phase).await);
    assert_eq!(fifth.len(), 1, "distinct phase must surface");
    assert_eq!(fifth[0]["diagnostic"]["phase"], "PreToolUse");

    // Custom hook name without `event:` prefix preserves hookName and phase distinctly.
    let custom_hook = response("my-lint-hook", "PostToolUse", "", "lint failed", 1);
    let sixth = updates_of(&t.inbound(&custom_hook).await);
    assert_eq!(sixth.len(), 1);
    let diag = &sixth[0]["diagnostic"];
    assert_eq!(diag["hookName"], "my-lint-hook");
    assert_eq!(diag["phase"], "PostToolUse");
    assert_eq!(diag["exitCode"], 1);

    // Non-failing context-adding hook runs are never suppressed by failure deduplication.
    let ok_context =
        response("PreToolUse:Bash", "PreToolUse", &context("PreToolUse", "note"), "", 0);
    assert_eq!(updates_of(&t.inbound(&ok_context).await).len(), 1);
    assert_eq!(updates_of(&t.inbound(&ok_context).await).len(), 1);
}
