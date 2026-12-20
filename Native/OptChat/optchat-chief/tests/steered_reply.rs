//! Reply assembly across a human correction, including the trailing
//! token from the old Codex reply observed on a real Home turn.

use cmux_chief::acp::AcpmuxEvent;
use optchat_chief::fold::TurnFold;
use serde_json::{json, value::Value};

fn event(seq: u64, kind: &str, msg: Value) -> AcpmuxEvent {
    let dir = if kind == "agent_message_chunk" {
        "in"
    } else {
        "mux"
    };
    serde_json::from_value(json!({
        "seq":seq, "at":1000 + seq, "dir":dir, "kind":kind, "msg":msg
    }))
    .unwrap()
}

fn token(seq: u64, id: &str, text: &str) -> AcpmuxEvent {
    let mut update = json!({
        "sessionUpdate":"agent_message_chunk","messageId":id,
        "content":{"type":"text","text":text}
    });
    if text.is_empty() {
        update["_meta"] = json!({"codex":{"phase":"final_answer"}});
    }
    event(
        seq,
        "agent_message_chunk",
        json!({"method":"session/update","params":{"sessionId":"s","update":update}}),
    )
}

fn receipt(seq: u64, kind: &str) -> AcpmuxEvent {
    event(
        seq,
        kind,
        json!({"promptId":format!("optchat-steer:turn:x:{seq}"),"turnId":"x"}),
    )
}

fn finish(fold: &mut TurnFold) -> String {
    fold.apply(&event(999, "turn_end", json!({"stopReason":"end_turn"})));
    fold.final_text().unwrap()
}

#[test]
fn a_late_token_after_steer_read_belongs_to_the_old_draft() {
    let mut fold = TurnFold::new();
    for e in [
        token(56, "old", ""),
        token(57, "old", "Flowers peek between"),
        event(
            145,
            "user_message",
            json!({"steer":true,"promptId":"optchat-steer:turn:x:150"}),
        ),
        receipt(150, "steer_read"),
        token(151, "old", " granite"),
        token(158, "new", ""),
        token(159, "new", "PL"),
        token(160, "new", "UM"),
        token(161, "new", "-"),
        token(162, "new", "700"),
        token(164, "new", ""),
    ] {
        fold.apply(&e);
        fold.apply(&e); // replay across adoption
    }
    let (closed, open) = fold.take_segments();
    assert_eq!(open, (1, "PLUM-700"));
    assert_eq!(closed, [(0, "Flowers peek between granite".to_string())]);
    assert_eq!(finish(&mut fold), "PLUM-700");
}

#[test]
fn repeated_steers_separate_replies_only_when_the_message_changes() {
    let mut fold = TurnFold::new();
    fold.apply(&token(1, "a", "first"));
    fold.apply(&receipt(2, "steer_read"));
    fold.apply(&token(3, "b", "second"));
    fold.apply(&receipt(4, "steer_read"));
    fold.apply(&receipt(5, "steer_read"));
    fold.apply(&token(6, "b", " tail"));
    fold.apply(&token(7, "c", "third"));
    assert_eq!(finish(&mut fold), "third");
}

#[test]
fn a_metadata_frame_or_a_child_does_not_split_the_same_answer() {
    let mut fold = TurnFold::new();
    fold.apply(&token(1, "a", "keep"));
    fold.apply(&receipt(2, "steer_read"));
    let mut child = token(3, "child", "ignored");
    child.msg["params"]["sessionId"] = json!("s/subagent");
    fold.apply(&child);
    fold.apply(&token(4, "b", ""));
    fold.apply(&token(5, "a", " going"));
    assert_eq!(finish(&mut fold), "keep going");
}

#[test]
fn unrelated_message_ids_and_an_unread_correction_preserve_all_text() {
    for kind in ["steer_withdrawn", "steer_returned", "user_message"] {
        let mut fold = TurnFold::new();
        fold.apply(&token(1, "a", "part one"));
        fold.apply(&receipt(2, kind));
        fold.apply(&token(3, "b", " and two"));
        assert_eq!(finish(&mut fold), "part one and two");
    }
}

#[test]
fn a_codex_child_thread_cannot_consume_the_parent_steer() {
    let mut fold = TurnFold::new();
    fold.apply(&token(1, "a", "keep"));
    fold.apply(&receipt(2, "steer_read"));
    let mut child = token(3, "child", "ignored");
    child.msg["params"]["sessionId"] = json!("child-id");
    child.msg["params"]["_meta"] = json!({"acpmux":{"subagent":"child-id"}});
    fold.apply(&child);
    fold.apply(&token(4, "a", " going"));
    assert_eq!(finish(&mut fold), "keep going");
}

#[test]
fn a_steer_after_item_started_can_precede_its_first_delta() {
    let mut fold = TurnFold::new();
    fold.apply(&token(1, "old", ""));
    fold.apply(&receipt(2, "steer_read"));
    fold.apply(&token(3, "old", "tail"));
    fold.apply(&token(4, "old", ""));
    fold.apply(&token(5, "new", ""));
    fold.apply(&token(6, "new", "answer"));
    assert_eq!(finish(&mut fold), "answer");
}

#[test]
fn a_new_item_can_start_before_a_correction_during_commentary() {
    let mut fold = TurnFold::new();
    for e in [
        token(1, "a", "commentary "),
        token(2, "a", ""),
        token(3, "b", ""),
        receipt(4, "steer_read"),
        token(5, "b", "old tail"),
        token(6, "b", ""),
        token(7, "c", ""),
        token(8, "c", "answer"),
    ] {
        fold.apply(&e);
    }
    assert_eq!(finish(&mut fold), "answer");
    assert_eq!(fold.take_segments().0[0].1, "commentary old tail");
}

#[test]
fn a_gemini_steer_uses_the_unnamed_acp_reply_segment() {
    let chunk = |seq, segment: &str, text| {
        let mut event = token(seq, "", text);
        let params = &mut event.msg["params"];
        params["_meta"] = json!({"acpmux":{"segment":segment}});
        params["update"]
            .as_object_mut()
            .unwrap()
            .remove("messageId");
        event
    };
    let mut fold = TurnFold::new();
    fold.apply(&chunk(1, "a", "unrelated "));
    fold.apply(&chunk(2, "b", "draft"));
    fold.apply(&receipt(3, "steer_read"));
    fold.apply(&chunk(4, "b", " tail"));
    fold.apply(&chunk(5, "c", "answer"));
    assert_eq!(finish(&mut fold), "answer");
    assert_eq!(fold.take_segments().0[0].1, "unrelated draft tail");
}

#[test]
fn a_provider_message_id_takes_precedence_over_a_new_acp_segment() {
    let mut fold = TurnFold::new();
    let mut first = token(1, "old", "kept");
    first.msg["params"]["_meta"] = json!({"acpmux":{"segment":"a"}});
    fold.apply(&first);
    fold.apply(&receipt(2, "steer_read"));
    let mut last = token(3, "old", " together");
    last.msg["params"]["_meta"] = json!({"acpmux":{"segment":"b"}});
    fold.apply(&last);
    assert_eq!(finish(&mut fold), "kept together");
}

#[test]
fn a_second_steer_covers_an_item_announced_after_the_first() {
    let mut fold = TurnFold::new();
    for event in [
        token(1, "a", "draft "),
        receipt(2, "steer_read"),
        token(3, "b", ""),
        receipt(4, "steer_read"),
        token(5, "b", "tail"),
        token(6, "c", ""),
        token(7, "c", "answer"),
    ] {
        fold.apply(&event);
    }
    assert_eq!(finish(&mut fold), "answer");
    assert_eq!(fold.take_segments().0[0].1, "draft tail");
}

#[test]
fn a_silent_opencode_message_before_a_later_answer_is_not_a_prefix() {
    let mut fold = TurnFold::new();
    fold.apply(&receipt(1, "steer_read"));
    fold.apply(&token(2, "a", "NO_REPLY"));
    fold.apply(&token(3, "b", "TORREY-890"));
    assert_eq!(finish(&mut fold), "TORREY-890");
}
#[test]
fn a_silent_marker_in_a_single_message_is_literal_text() {
    let mut fold = TurnFold::new();
    fold.apply(&receipt(1, "steer_read"));
    fold.apply(&token(2, "a", "NO_REPLY"));
    fold.apply(&token(3, "a", " is a literal."));
    assert_eq!(finish(&mut fold), "NO_REPLY is a literal.");
}

#[test]
fn a_silent_opencode_item_ends_even_if_the_next_item_starts_with_space() {
    let mut fold = TurnFold::new();
    fold.apply(&receipt(1, "steer_read"));
    fold.apply(&token(2, "a", "NO_REPLY"));
    fold.apply(&token(3, "b", "\n"));
    fold.apply(&token(4, "b", "TORREY-890"));
    assert_eq!(finish(&mut fold).trim(), "TORREY-890");
}
