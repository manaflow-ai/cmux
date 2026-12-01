//! A step acpmux stops on its own for a waiting line (`step_cause.rs`): the line goes in again
//! with what stopped the step, before the stop, so the model never reads Claude Code's "The user
//! doesn't want to proceed ... STOP what you are doing and wait for the user" as the person's
//! order (Leo, 2026-12-01: "im not the one interrupting you dude it's an api error").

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

fn text_of(line: &Value) -> String {
    line["message"]["content"]
        .as_array()
        .unwrap()
        .iter()
        .filter_map(|b| b["text"].as_str())
        .collect::<Vec<_>>()
        .join("\n")
}

fn drop_answer(request: &Value, cancelled: bool) -> Value {
    json!({"type": "control_response", "response": {"subtype": "success", "request_id": request["request_id"], "response": {"cancelled": cancelled}}})
}

const CAUSE: &str = "acpmux stopping your current step so you read a blocker message";

/// A turn running a foreground shell, with steers `texts` waiting unread; their lines.
async fn waiting(t: &Translator, texts: &[&str]) -> Vec<Value> {
    let Outbound::Lines(first) = t.outbound(&prompt(1, "run sleep 600", json!({}))).await else {
        panic!()
    };
    t.inbound(&echo(&first[0])).await;
    let shell = json!({"type": "tool_use", "id": "toolu_sh", "name": "Bash", "input": {"command": "sleep 600"}});
    t.inbound(&json!({"type": "assistant", "message": {"content": [shell]}})).await;
    let mut lines = Vec::new();
    for (i, text) in texts.iter().enumerate() {
        let id = 2 + i as i64;
        let Outbound::Lines(l) = t.outbound(&prompt(id, text, json!({"steer": true}))).await else {
            panic!()
        };
        assert_eq!(l.len(), 1, "{l:?}");
        lines.push(l[0].clone());
    }
    lines
}

fn step_now(cause: Option<&str>) -> Message {
    let mut params = json!({"sessionId": "acp-1"});
    if let Some(cause) = cause {
        params[super::STEP_CAUSE] = json!(cause);
    }
    Message::request(9, method::MUX_STEP_NOW, params)
}

/// The incident: the hub stops the step for an unread blocker. The line is dropped and written
/// again with the cause after its words, and only then is the step stopped.
#[tokio::test]
async fn acpmux_stopping_the_step_writes_the_waiting_line_again_with_its_cause() {
    let t = Translator::new("acp-1".into(), "default", "haiku", "default");
    let lines = waiting(&t, &["[inbox] blocker from lane-2"]).await;
    let Outbound::Lines(asks) = t.outbound(&step_now(Some(CAUSE))).await else { panic!() };
    assert_eq!(asks.len(), 1, "{asks:?}");
    assert_eq!(asks[0]["request"]["subtype"], "cancel_async_message");
    assert_eq!(asks[0]["request"]["message_uuid"], lines[0]["uuid"]);
    assert!(!asks.iter().any(is_interrupt), "no stop before the line is written again: {asks:?}");

    let msgs = t.inbound(&drop_answer(&asks[0], true)).await;
    assert!(answer(&msgs, 9).is_none(), "{msgs:?}");
    let written = t.take_stdin_replies().await;
    assert_eq!(written.len(), 2, "{written:?}");
    let said = text_of(&written[0]);
    assert!(said.starts_with("[inbox] blocker from lane-2"), "{said}");
    assert!(said.ends_with(&super::cut_note(CAUSE)), "{said}");
    assert!(said.contains("not from the person"), "{said}");
    assert!(!said.to_lowercase().contains("user"), "{said}");
    assert_ne!(written[0]["uuid"], lines[0]["uuid"]);
    assert!(is_interrupt(&written[1]), "{written:?}");
    assert_eq!(written[1]["request_id"], "now-9");

    // The stop's ack answers the hub; the new line's echo answers the steer.
    let ack = json!({"type": "control_response", "response": {"subtype": "success", "request_id": "now-9", "response": {}}});
    let msgs = t.inbound(&ack).await;
    assert_eq!(answer(&msgs, 9).unwrap()["interrupted"], true);
    let msgs = t.inbound(&echo(&written[0])).await;
    assert_eq!(answer(&msgs, 2).unwrap()["stopReason"], "steered");
}

/// The person's own Send now (no cause) stops the step at once, with nothing added: they did
/// ask for it.
#[tokio::test]
async fn the_persons_send_now_stops_the_step_as_before() {
    let t = Translator::new("acp-1".into(), "default", "haiku", "default");
    waiting(&t, &["reply PINEAPPLE"]).await;
    let Outbound::Lines(out) = t.outbound(&step_now(None)).await else { panic!() };
    assert_eq!(out.len(), 1, "{out:?}");
    assert!(is_interrupt(&out[0]), "{out:?}");
    assert!(t.take_stdin_replies().await.is_empty());
}

/// Several waiting lines go in again in their order; only the first carries the cause.
#[tokio::test]
async fn every_waiting_line_goes_in_again_in_order_the_first_with_the_cause() {
    let t = Translator::new("acp-1".into(), "default", "haiku", "default");
    let lines = waiting(&t, &["first", "second"]).await;
    let Outbound::Lines(asks) = t.outbound(&step_now(Some(CAUSE))).await else { panic!() };
    assert_eq!(asks.len(), 2, "{asks:?}");
    assert_eq!(asks[0]["request"]["message_uuid"], lines[0]["uuid"]);
    // Answers in any order: nothing goes until both came.
    t.inbound(&drop_answer(&asks[1], true)).await;
    assert!(t.take_stdin_replies().await.is_empty());
    t.inbound(&drop_answer(&asks[0], true)).await;
    let written = t.take_stdin_replies().await;
    assert_eq!(written.len(), 3, "{written:?}");
    assert!(text_of(&written[0]).starts_with("first"));
    assert!(text_of(&written[0]).ends_with(&super::cut_note(CAUSE)));
    assert_eq!(text_of(&written[1]), "second");
    assert!(is_interrupt(&written[2]));
}

/// A line Claude Code read first: its step ended by itself, so nothing is stopped.
#[tokio::test]
async fn a_line_read_first_stops_nothing() {
    let t = Translator::new("acp-1".into(), "default", "haiku", "default");
    waiting(&t, &["blocker"]).await;
    let Outbound::Lines(asks) = t.outbound(&step_now(Some(CAUSE))).await else { panic!() };
    let msgs = t.inbound(&drop_answer(&asks[0], false)).await;
    assert_eq!(answer(&msgs, 9).unwrap()["interrupted"], false);
    assert!(!t.take_stdin_replies().await.iter().any(is_interrupt));
}

/// A Claude Code that cannot drop a line gets the plain stop, as before, and is not asked to
/// drop again.
#[tokio::test]
async fn a_refused_drop_stops_the_step_plainly() {
    let t = Translator::new("acp-1".into(), "default", "haiku", "default");
    waiting(&t, &["blocker"]).await;
    let Outbound::Lines(asks) = t.outbound(&step_now(Some(CAUSE))).await else { panic!() };
    let refused = json!({"type": "control_response", "response": {"subtype": "error", "request_id": asks[0]["request_id"], "error": "Unsupported control request subtype: cancel_async_message"}});
    t.inbound(&refused).await;
    let written = t.take_stdin_replies().await;
    assert_eq!(written.len(), 1, "{written:?}");
    assert!(is_interrupt(&written[0]));
    let Outbound::Lines(again) = t.outbound(&step_now(Some(CAUSE))).await else { panic!() };
    assert!(again.iter().all(is_interrupt), "{again:?}");
}

/// The turn ends while the drops are on their way: the hub hears nothing was stopped.
#[tokio::test]
async fn a_turn_that_ends_first_answers_nothing_stopped() {
    let t = Translator::new("acp-1".into(), "default", "haiku", "default");
    waiting(&t, &["blocker"]).await;
    let Outbound::Lines(_) = t.outbound(&step_now(Some(CAUSE))).await else { panic!() };
    let done = json!({"type": "result", "subtype": "success", "is_error": false, "num_turns": 1, "result": "ok"});
    let msgs = t.inbound(&done).await;
    assert_eq!(answer(&msgs, 9).unwrap()["interrupted"], false, "{msgs:?}");
}
