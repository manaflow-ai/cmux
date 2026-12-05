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
