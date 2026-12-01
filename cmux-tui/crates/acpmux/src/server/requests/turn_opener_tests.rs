use super::*;

fn rec(seq: u64, kind: &str, msg: Value) -> crate::store::EventRecord {
    crate::store::EventRecord {
        seq,
        at: 0,
        dir: "mux".into(),
        kind: kind.into(),
        msg,
        host_seq: None,
    }
}

#[test]
fn a_steer_does_not_start_a_turn() {
    assert!(starts_turn(&rec(3, "user_message", json!({"text": "go"}))));
    assert!(!starts_turn(&rec(4, "user_message", json!({"text": "also", "steer": true}))));
    assert!(!starts_turn(&rec(5, "turn_result", json!({}))));
    let mut agent = rec(6, "user_message", json!({}));
    agent.dir = "in".into();
    assert!(!starts_turn(&agent));
}

#[test]
fn a_turn_end_closes_a_turn_and_a_prompt_does_not() {
    for kind in ["turn_end", "turn_result", "turn_error"] {
        assert!(ends_turn(&rec(7, kind, json!({}))));
    }
    assert!(!ends_turn(&rec(8, "user_message", json!({"text": "go"}))));
    let mut agent = rec(9, "turn_end", json!({}));
    agent.dir = "in".into();
    assert!(!ends_turn(&agent));
}
