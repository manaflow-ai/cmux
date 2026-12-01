//! A tool row's start and end times (decision 231).
#![allow(
    clippy::unwrap_used,
    clippy::expect_used,
    clippy::indexing_slicing,
    clippy::arithmetic_side_effects,
    reason = "deterministic inputs and assertions"
)]
use super::super::*;

fn line(seq: u64, at: u64, dir: &str, kind: &str, msg: &str) -> String {
    format!(r#"{{"seq":{seq},"at":{at},"dir":"{dir}","kind":"{kind}","msg":{msg}}}"#)
}
fn update(seq: u64, at: u64, payload: &str) -> String {
    let msg = format!(r#"{{"method":"session/update","params":{{"update":{payload}}}}}"#);
    line(seq, at, "in", "session/update", &msg)
}
/// Each tool row or patch written, in order: whether it is open, and its `startedAt` and `endedAt`.
fn times(lines: &[String]) -> Vec<(bool, Option<String>, Option<String>)> {
    let mut state = State::default();
    let mut out = Vec::new();
    for line in lines {
        for op in translate(&mut state, Harness::V1, 0, 1, line.as_bytes()).unwrap() {
            if let Change::Row(row) | Change::Patch(row) = &op.change
                && row.kind == RowKind::Tool
            {
                let field = |key: &str| row.fields.get(key).cloned();
                out.push((row.open, field("startedAt"), field("endedAt")));
            }
        }
    }
    out
}

#[test]
fn a_call_starts_at_its_first_line_and_ends_at_the_line_that_ended_it() {
    let written = times(&[
        line(1, 5000, "mux", "user_message", r#"{"text":"q","turnId":"t"}"#),
        update(2, 6000, r#"{"sessionUpdate":"tool_call","toolCallId":"c","status":"running"}"#),
        update(3, 6500, r#"{"sessionUpdate":"tool_call_update","toolCallId":"c","title":"Read"}"#),
        update(
            4,
            7000,
            r#"{"sessionUpdate":"tool_call_update","toolCallId":"c","status":"completed"}"#,
        ),
    ]);
    assert_eq!(written.first().unwrap(), &(true, Some("6000".into()), None));
    // A later line does not move the start: the open row's patch says nothing of it.
    assert!(written.iter().skip(1).all(|(_, started, _)| started.is_none()));
    assert!(written.iter().filter(|(open, ..)| *open).all(|(_, _, ended)| ended.is_none()));
    assert_eq!(written.last().unwrap(), &(false, None, Some("7000".into())));
}

#[test]
fn a_call_that_arrives_ended_starts_and_ends_on_one_line() {
    let written = times(&[
        line(1, 5000, "mux", "user_message", r#"{"text":"q","turnId":"t"}"#),
        update(2, 6000, r#"{"sessionUpdate":"tool_call","toolCallId":"c","status":"failed"}"#),
    ]);
    assert_eq!(written.last().unwrap(), &(false, Some("6000".into()), Some("6000".into())));
}
