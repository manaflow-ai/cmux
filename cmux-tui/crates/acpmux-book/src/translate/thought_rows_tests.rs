#![allow(
    clippy::unwrap_used,
    clippy::indexing_slicing,
    clippy::arithmetic_side_effects,
    reason = "deterministic generated inputs and assertions"
)]
use super::*;
/// Summarized thoughts reach the book with no message id and no segment (claude_stdio inbound.rs:
/// `agent_thought_chunk` from `thinking_delta`), so every thought of a turn had the key "" and the
/// thought slot never closed: one open thinking row at the turn's top took every thought, the
/// chat's live line drew all of them above the replies, and the turn's end kept them beside the
/// final answer (cmux#86064). Each stretch of thought is its own row, ended by the next row.
#[test]
fn each_thought_stretch_is_its_own_row_ended_by_the_next_row() {
    let thought = |seq: u64, t: &str| {
        update(
            seq,
            &format!(
                r#"{{"sessionUpdate":"agent_thought_chunk","content":{{"type":"text","text":{}}}}}"#,
                quote(t)
            ),
        )
    };
    let said = |seq: u64, t: &str, m: &str, s: &str| {
        update(
            seq,
            &format!(
                r#"{{"sessionUpdate":"agent_message_chunk","messageId":{},"_meta":{{"acpmux":{{"segment":{}}}}},"content":{{"type":"text","text":{}}}}}"#,
                quote(m),
                quote(s),
                quote(t)
            ),
        )
    };
    let mut lines = vec![mux(1, "user_message", r#"{"text":"port?","turnId":"t"}"#)];
    let mut seq = 1;
    let mut next = || {
        seq += 1;
        seq
    };
    for i in 0..3 {
        // Two chunks of one thought, then its step's words and call.
        lines.push(thought(next(), &format!("Thinking {i}")));
        lines.push(thought(next(), " further."));
        lines.push(said(next(), &format!("Said {i}."), &format!("msg{i}"), &format!("t.1.{i}")));
        lines.push(update(
            next(),
            &format!(
                r#"{{"sessionUpdate":"tool_call","toolCallId":"c{i}","status":"in_progress"}}"#
            ),
        ));
        // A thought between a call and its result is a stretch of its own too.
        if i == 2 {
            lines.push(thought(next(), "Waiting on the call."));
        }
        lines.push(update(
            next(),
            &format!(
                r#"{{"sessionUpdate":"tool_call_update","toolCallId":"c{i}","status":"completed","content":"out"}}"#
            ),
        ));
    }
    lines.push(said(next(), "Final answer.", "msgF", "t.1.9"));
    lines.push(mux(next(), "turn_result", r#"{"turnId":"t"}"#));
    let mut s = State::default();
    let mut m = Mirror::default();
    let mut place = 0;
    for (index, line) in lines.iter().enumerate() {
        m.line_at(&mut s, Harness::V1, place, line.len() as u64, line);
        place = place.saturating_add(line.len() as u64);
        // Once a step's words start, no thought row above them is still open.
        if line.contains("agent_message_chunk") {
            let words = m.rows.keys().max().copied().unwrap();
            let open: Vec<_> = m
                .rows
                .values()
                .filter(|r| r.kind == RowKind::Thinking && r.open && r.id < words)
                .map(|r| r.id)
                .collect();
            assert!(open.is_empty(), "line {index}: thoughts {open:?} still open above the words");
        }
    }
    let thoughts: Vec<_> = m
        .rows
        .values()
        .filter(|r| r.kind == RowKind::Thinking)
        .map(|r| m.text.get(&r.id).cloned().unwrap_or_default())
        .collect();
    assert_eq!(
        thoughts,
        [
            "Thinking 0 further.",
            "Thinking 1 further.",
            "Thinking 2 further.",
            "Waiting on the call."
        ]
    );
    // Each thought sits above the words it led to, never above an earlier step's.
    let order: Vec<_> = m
        .rows
        .values()
        .filter(|r| matches!(r.kind, RowKind::Thinking | RowKind::Text))
        .map(|r| m.text.get(&r.id).cloned().unwrap_or_default())
        .collect();
    assert_eq!(
        order,
        [
            "Thinking 0 further.",
            "Said 0.",
            "Thinking 1 further.",
            "Said 1.",
            "Thinking 2 further.",
            "Said 2.",
            "Waiting on the call.",
            "Final answer."
        ]
    );
    assert_eq!(s.open_rows().filter(|r| r.open).count(), 0);
}
