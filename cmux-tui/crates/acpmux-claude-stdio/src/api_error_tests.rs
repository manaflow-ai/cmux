use super::api_error::{failure, soft_errors, text};
use serde_json::json;

const REPEATED_529: &str = "API Error: Repeated 529 Overloaded errors · check status.claude.com";

fn error_line(said: &str) -> serde_json::Value {
    json!({"type": "assistant", "is_api_error_message": true, "error": "overloaded_error",
        "api_error_status": 529, "parent_tool_use_id": null,
        "message": {"model": "<synthetic>", "role": "assistant", "stop_reason": "stop_sequence",
            "content": [{"type": "text", "text": said}]}})
}

#[test]
fn claude_codes_own_error_line_is_read_as_one() {
    assert_eq!(text(&error_line(REPEATED_529)).as_deref(), Some(REPEATED_529));
    // Unflagged, but synthetic and saying it.
    let mut line = error_line(REPEATED_529);
    line.as_object_mut().unwrap().remove("is_api_error_message");
    assert_eq!(text(&line).as_deref(), Some(REPEATED_529));
    // Its text left out (acpmux's log trims bodies): its status and kind still say it.
    let bare = error_line("");
    assert_eq!(text(&bare).as_deref(), Some("API Error: 529 overloaded_error"));
}

#[test]
fn a_reply_a_local_command_or_a_subagent_is_not_an_error_line() {
    let reply = json!({"type": "assistant", "message": {"model": "claude-opus-5-5",
        "content": [{"type": "text", "text": "API Error handling is in turn_errors.rs"}]}});
    assert_eq!(text(&reply), None, "a model's words about API errors are a reply");
    let local = json!({"type": "assistant", "message": {"model": "<synthetic>",
        "content": [{"type": "text", "text": "Renamed the session"}]}});
    assert_eq!(text(&local), None);
    let mut sub = error_line(REPEATED_529);
    sub["parent_tool_use_id"] = json!("toolu_1");
    assert_eq!(text(&sub), None, "a subagent's error is its own turn's");
}

#[test]
fn a_success_result_after_an_error_line_fails_with_the_errors_text() {
    let ok =
        json!({"type": "result", "subtype": "success", "is_error": false, "result": REPEATED_529});
    assert_eq!(failure(&ok, Some(REPEATED_529.into())).as_deref(), Some(REPEATED_529));
    let empty = json!({"type": "result", "subtype": "success", "is_error": false, "result": ""});
    assert_eq!(failure(&empty, Some("API Error: 529".into())).as_deref(), Some("API Error: 529"));
    assert_eq!(failure(&ok, None).as_deref(), Some(REPEATED_529), "the result carries the error");
    let clean =
        json!({"type": "result", "subtype": "success", "is_error": false, "result": "done"});
    assert_eq!(
        failure(&clean, None),
        None,
        "a clean result without an error line is not a failure"
    );
}

/// The whole turn as Claude Code prints it: the prompt's echo, its own error line, then a result
/// that says success. The prompt fails with the error's text, so the capacity resume continues the
/// chat; before, it ended `end_turn` and the chat sat idle. A later reply in the same turn (Claude
/// Code retried and got through) is the answer, as before.
#[tokio::test]
async fn a_turn_ended_as_success_on_claude_codes_api_error_fails() {
    use super::{Outbound, Translator};
    use acpmux_rpc::rpc::{Message, method};
    let t = Translator::new("acp-1".into(), "default", "opus", "default");
    let prompt = |id: i64| {
        Message::request(
            id,
            method::SESSION_PROMPT,
            json!({"sessionId": "acp-1", "prompt": [{"type": "text", "text": "go on"}]}),
        )
    };
    let echo = |lines: &[serde_json::Value]| json!({"type": "user", "isReplay": true, "uuid": lines[0]["uuid"], "message": lines[0]["message"]});
    let ok = json!({"type": "result", "subtype": "success", "is_error": false, "num_turns": 1,
        "duration_api_ms": 4000, "result": REPEATED_529});
    let answer = |msgs: &[Message], want: i64| {
        msgs.iter().find_map(|m| match m {
            Message::Response { id, result, error, .. } if *id == want => {
                Some((result.clone(), error.as_ref().map(|e| e.message.clone())))
            }
            _ => None,
        })
    };

    let Outbound::Lines(first) = t.outbound(&prompt(1)).await else { panic!() };
    t.inbound(&echo(&first)).await;
    t.inbound(&error_line(REPEATED_529)).await;
    let msgs = t.inbound(&ok).await;
    let (_, error) = answer(&msgs, 1).expect("the result ended the prompt");
    assert_eq!(error.as_deref(), Some(REPEATED_529), "{msgs:?}");

    let Outbound::Lines(second) = t.outbound(&prompt(2)).await else { panic!() };
    t.inbound(&echo(&second)).await;
    t.inbound(&error_line(REPEATED_529)).await;
    t.inbound(&json!({"type": "assistant", "message": {"id": "a2", "model": "claude-opus-5-5",
        "role": "assistant", "content": [{"type": "text", "text": "done"}]}}))
        .await;
    let done = json!({"type": "result", "subtype": "success", "is_error": false, "num_turns": 2,
        "duration_api_ms": 9000, "result": "done"});
    let msgs = t.inbound(&done).await;
    let (result, error) = answer(&msgs, 2).expect("the result ended the prompt");
    assert_eq!(error, None, "{msgs:?}");
    assert_eq!(result.unwrap()["stopReason"], "end_turn");
}

const UNCHECKED: &str = "Auto mode could not check some actions Claude tried, so they did not run: \
Bash. To run them, try again or use another permission mode. [auto_mode_unchecked]";

/// Claude Code 2.1.337's result for a turn that answered after auto mode refused a call it could
/// not check: `is_error`, yet a `success` that stopped at `end_turn`, its `result` the reply.
fn unchecked_result(reply: &str) -> serde_json::Value {
    json!({"type": "result", "subtype": "success", "is_error": true, "stop_reason": "end_turn",
        "terminal_reason": "completed", "num_turns": 8, "duration_api_ms": 9000,
        "errors": [UNCHECKED], "result": reply})
}

#[test]
fn only_a_finished_turns_soft_errors_are_soft() {
    assert_eq!(soft_errors(&unchecked_result("done")), Some(vec![UNCHECKED.to_owned()]));
    let mut other = unchecked_result("done");
    other["errors"] = json!([UNCHECKED, "Usage limit reached"]);
    assert_eq!(soft_errors(&other), None, "any other error still fails the turn");
    let mut cut = unchecked_result("done");
    cut["stop_reason"] = json!("tool_use");
    assert_eq!(soft_errors(&cut), None, "a turn that did not end as an answer");
    let mut no_errors = unchecked_result("API Error: 500");
    no_errors.as_object_mut().unwrap().remove("errors");
    assert_eq!(soft_errors(&no_errors), None, "is_error with no errors is a failure");
    let mut clean = unchecked_result("done");
    clean["is_error"] = json!(false);
    assert_eq!(soft_errors(&clean), None, "nothing to carry on a clean result");
}

/// The turn ends with its reply, not an error whose message is the reply (2026-12-06: the pane
/// drew "ran into a problem and stopped" over a finished answer). The errors ride in `_meta`.
#[tokio::test]
async fn a_turn_that_answered_after_auto_mode_refused_a_call_ends_as_its_reply() {
    use super::{Outbound, Translator};
    use acpmux_rpc::rpc::{Message, method};
    let t = Translator::new("acp-1".into(), "default", "opus", "default");
    let prompt = Message::request(
        1,
        method::SESSION_PROMPT,
        json!({"sessionId": "acp-1", "prompt": [{"type": "text", "text": "go on"}]}),
    );
    let Outbound::Lines(first) = t.outbound(&prompt).await else { panic!() };
    t.inbound(&json!({"type": "user", "isReplay": true, "uuid": first[0]["uuid"],
        "message": first[0]["message"]}))
        .await;
    t.inbound(&json!({"type": "assistant", "message": {"id": "a1", "model": "claude-opus-5-5",
        "role": "assistant", "content": [{"type": "text", "text": "va27 is still building."}]}}))
        .await;
    let msgs = t.inbound(&unchecked_result("va27 is still building.")).await;
    let (result, error) = msgs
        .iter()
        .find_map(|m| match m {
            Message::Response { id, result, error, .. } if *id == json!(1) => {
                Some((result.clone(), error.as_ref().map(|e| e.message.clone())))
            }
            _ => None,
        })
        .expect("the result ended the prompt");
    assert_eq!(error, None, "{msgs:?}");
    let result = result.unwrap();
    assert_eq!(result["stopReason"], "end_turn");
    assert_eq!(result["_meta"]["claude"]["errors"], json!([UNCHECKED]));
}
