use serde_json::json;

use super::*;

#[test]
fn a_stored_event_keeps_its_fields_under_the_stores_seq() {
    let stored = json!({ "sessionId": "old", "seq": 3, "at": 7, "dir": "mux", "kind": "turn_started",
                         "msg": { "turnId": "t1" } });
    let record = transcript_record("chat_1", &SeqRecord { seq: 9, record: stored }).expect("a record");
    assert_eq!(
        record,
        json!({ "sessionId": "chat_1", "seq": 9, "at": 7, "dir": "mux", "kind": "turn_started",
                "msg": { "turnId": "t1" } })
    );
}

#[test]
fn an_event_that_is_no_log_record_is_not_drawn() {
    for record in
        [json!({ "n": 1 }), json!("text"), json!({ "dir": "mux" }), json!({ "kind": 3, "dir": "in" })]
    {
        assert_eq!(transcript_record("chat_1", &SeqRecord { seq: 1, record }), None);
    }
}

#[test]
fn a_prompt_is_read_from_the_records_that_show_one() {
    let ran = json!({ "dir": "mux", "kind": "user_message", "msg": { "promptId": "p1", "turnId": "t1", "text": "go" } });
    assert_eq!(prompt_of(&ran), Some(("p1", "go")));
    let unnamed = json!({ "dir": "mux", "kind": "user_message", "msg": { "turnId": "t1", "text": "go" } });
    assert_eq!(prompt_of(&unnamed), Some(("t1", "go")));
    let waits = json!({ "dir": "mux", "kind": "queued", "msg": { "promptId": "p2", "text": "next" } });
    assert_eq!(prompt_of(&waits), Some(("p2", "next")));
    let other = json!({ "dir": "mux", "kind": "turn_result", "msg": { "turnId": "t1" } });
    assert_eq!(prompt_of(&other), None);
    let agent = json!({ "dir": "in", "kind": "user_message", "msg": { "promptId": "p1" } });
    assert_eq!(prompt_of(&agent), None);
}
