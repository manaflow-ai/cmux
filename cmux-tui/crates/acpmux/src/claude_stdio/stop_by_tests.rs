//! A stop acpmux makes itself is not the person's (steer-cancel-not-rejection, 2026-12-01). Claude
//! Code answers a tool call any interrupt cuts off with "The user doesn't want to proceed with this
//! tool use ... STOP what you are doing and wait for the user", and fs-agent-lane-61 parked on it:
//! a stalled-turn cancel, then the automatic steer it found unread was stopped too, cutting off
//! the Bash call that steer's turn made. A cancel marked `_meta.acpmux.stopBy` (`hub/cancel.rs`
//! `auto_cancel`) lets a line read after it run, and a rejection after it is followed by a note.

use super::*;

fn prompt(id: i64, text: &str, meta: Value) -> Message {
    Message::request(
        id,
        method::SESSION_PROMPT,
        json!({"sessionId": "acp-1", "prompt": [{"type": "text", "text": text}], "_meta": meta}),
    )
}

fn echo(line: &Value) -> Value {
    json!({"type": "user", "isReplay": true, "uuid": line["uuid"], "message": line["message"]})
}

fn is_interrupt(line: &Value) -> bool {
    line["type"] == "control_request" && line["request"]["subtype"] == "interrupt"
}

fn answer(msgs: &[Message], want: i64) -> Option<Value> {
    msgs.iter().find_map(|m| match m {
        Message::Response { id, result, .. } if *id == want => result.clone(),
        _ => None,
    })
}

fn person_stop() -> Message {
    Message::notification(method::SESSION_CANCEL, json!({"sessionId": "acp-1"}))
}

fn auto_stop() -> Message {
    let meta = json!({"acpmux": {"stopBy": "acpmux ended a turn that showed no sign of work"}});
    Message::notification(method::SESSION_CANCEL, json!({"sessionId": "acp-1", "_meta": meta}))
}

/// Claude Code's answer to the call an interrupt cut off, word for word.
fn rejected(tool: &str) -> Value {
    json!({"type": "user", "message": {"role": "user", "content": [{"type": "tool_result", "tool_use_id": tool, "is_error": true, "content": "The user doesn't want to proceed with this tool use. The tool use was rejected (eg. if it was a file edit, the new_string was NOT written to the file). STOP what you are doing and wait for the user to tell you how to proceed."}]}})
}

const INTERRUPTED: &str = r#"{"type": "result", "subtype": "error_during_execution", "is_error": true, "result": null, "num_turns": 1}"#;
const DONE: &str = r#"{"type": "result", "subtype": "success", "is_error": false, "num_turns": 2, "result": "PINEAPPLE"}"#;

fn new() -> Translator {
    Translator::new("acp-1".into(), "default", "haiku", "default")
}

/// A turn running a Bash call (`toolu_1`).
async fn running(t: &Translator) {
    let Outbound::Lines(first) = t.outbound(&prompt(1, "run sleep 25", json!({}))).await else {
        panic!()
    };
    t.inbound(&echo(&first[0])).await;
    let call = json!({"type": "tool_use", "id": "toolu_1", "name": "Bash", "input": {"command": "sleep 25"}});
    t.inbound(&json!({"type": "assistant", "message": {"content": [call]}})).await;
}

/// The text of the next prompt's line.
async fn next_line(t: &Translator) -> Vec<String> {
    let Outbound::Lines(lines) = t.outbound(&prompt(5, "next", json!({}))).await else { panic!() };
    let line = lines.last().unwrap();
    line["message"]["content"]
        .as_array()
        .unwrap()
        .iter()
        .map(|b| b["text"].as_str().unwrap_or("").to_owned())
        .collect()
}

/// The incident: acpmux stopped the turn while a steer waited unread; Claude Code read it later and
/// ran it as one more turn. That turn runs: one interrupt (the stop's), not a second one for it.
#[tokio::test]
async fn a_steer_read_after_acpmux_stopped_the_turn_runs() {
    let t = new();
    let Outbound::Lines(first) = t.outbound(&prompt(1, "run sleep 25", json!({}))).await else {
        panic!()
    };
    t.inbound(&echo(&first[0])).await;
    let Outbound::Lines(mut written) =
        t.outbound(&prompt(2, "silent lanes: check in", json!({"steer": true}))).await
    else {
        panic!()
    };
    let steer = written[0].clone();
    let Outbound::Lines(more) = t.outbound(&auto_stop()).await else { panic!() };
    written.extend(more);
    let mut msgs = t.inbound(&serde_json::from_str(INTERRUPTED).unwrap()).await;
    msgs.extend(t.inbound(&echo(&steer)).await);
    assert_eq!(answer(&msgs, 2).unwrap()["stopReason"], "steered");
    written.extend(t.take_stdin_replies().await);
    assert_eq!(written.iter().filter(|l| is_interrupt(l)).count(), 1, "{written:?}");
}

/// The person's Stop (unmarked) still stops a steer read after it, and an acpmux cancel after
/// the person's (the hub's escalation) does not turn it into acpmux's.
#[tokio::test]
async fn a_steer_read_after_the_persons_stop_is_stopped_too() {
    for later in [None, Some(auto_stop())] {
        let t = new();
        let Outbound::Lines(first) = t.outbound(&prompt(1, "run sleep 25", json!({}))).await else {
            panic!()
        };
        t.inbound(&echo(&first[0])).await;
        let Outbound::Lines(written) =
            t.outbound(&prompt(2, "reply PINEAPPLE", json!({"steer": true}))).await
        else {
            panic!()
        };
        let steer = written[0].clone();
        t.outbound(&person_stop()).await;
        if let Some(later) = &later {
            t.outbound(later).await;
        }
        t.inbound(&serde_json::from_str(INTERRUPTED).unwrap()).await;
        t.inbound(&echo(&steer)).await;
        let replies = t.take_stdin_replies().await;
        assert_eq!(replies.iter().filter(|l| is_interrupt(l)).count(), 1, "{later:?}: {replies:?}");
        t.inbound(&serde_json::from_str(DONE).unwrap()).await;
    }
}

/// A call acpmux's cancel cut off reads as the person's rejection; the next line says it was not.
#[tokio::test]
async fn a_call_acpmux_stopped_is_followed_by_a_note() {
    let t = new();
    running(&t).await;
    t.outbound(&auto_stop()).await;
    t.inbound(&rejected("toolu_1")).await;
    t.inbound(&serde_json::from_str(INTERRUPTED).unwrap()).await;
    let text = next_line(&t).await;
    assert!(text[0].starts_with("[acpmux] The tool call just before this message was cancelled by acpmux (acpmux ended a turn that showed no sign of work), not rejected by the person"), "{text:?}");
    assert_eq!(text[1], "next");
    // Said once.
    t.inbound(&serde_json::from_str(DONE).unwrap()).await;
    assert_eq!(next_line(&t).await, ["next"]);
}

/// The same after a step stopped for a steer already written (`MUX_STEP_NOW`): the steer carries no
/// note, so the next line does.
#[tokio::test]
async fn a_call_a_step_now_stopped_is_followed_by_a_note() {
    let t = new();
    running(&t).await;
    t.outbound(&prompt(2, "blocker: look at this", json!({"steer": true}))).await;
    let now = Message::request(9, method::MUX_STEP_NOW, json!({"sessionId": "acp-1"}));
    let Outbound::Lines(lines) = t.outbound(&now).await else { panic!() };
    assert!(lines.iter().any(is_interrupt), "{lines:?}");
    t.inbound(&rejected("toolu_1")).await;
    t.inbound(&serde_json::from_str(INTERRUPTED).unwrap()).await;
    let text = next_line(&t).await;
    assert!(text[0].contains("(a message for you was delivered at once), not rejected"), "{text:?}");
}

/// The person's Stop is the person's: no note.
#[tokio::test]
async fn a_call_the_person_stopped_gets_no_note() {
    let t = new();
    running(&t).await;
    t.outbound(&person_stop()).await;
    t.inbound(&rejected("toolu_1")).await;
    t.inbound(&serde_json::from_str(INTERRUPTED).unwrap()).await;
    assert_eq!(next_line(&t).await, ["next"]);
}

/// A permission denial says "The user rejected" only for the person's Reject.
#[test]
fn only_a_reject_is_the_users() {
    use super::outbound::deny_message;
    let picked = |o: &str| json!({"outcome": "selected", "optionId": o});
    assert_eq!(deny_message(false, &picked("reject_once"), "reject_once"), "The user rejected this action.");
    for (error, outcome, selected) in [
        (false, json!({"outcome": "cancelled"}), ""),
        (true, Value::Null, ""),
        (false, picked("bogus"), "bogus"),
    ] {
        let said = deny_message(error, &outcome, selected);
        assert!(!said.contains("user rejected") && said.contains("no person rejected"), "{said}");
    }
}
