use super::*;

#[test]
fn strips_then_names_the_rule_broken() {
    let reply = call(
        "frame_rules",
        &json!({
            "frame": {"jsonrpc": "2.0", "id": 1, "method": "session/prompt",
                      "params": {"sessionId": "s", "prompt": [], "futureTopLevel": 1}},
            "steps": ["initialize_opt_ins", "unknown_params", "params", "answers"],
        }),
    )
    .unwrap();
    assert_eq!(reply["dropped"], json!(["futureTopLevel"]));
    assert!(reply["frame"]["params"].get("futureTopLevel").is_none());
    assert_eq!(reply["params"], Value::Null);
    assert_eq!(reply["answers"], Value::Null);
}

#[test]
fn answers_without_a_question_are_refused() {
    let reply = call(
        "frame_rules",
        &json!({
            "frame": {"jsonrpc": "2.0", "id": 1, "method": "_acpmux/permission_respond",
                      "params": {"sessionId": "s", "permissionId": "p", "optionId": "o",
                                 "answers": {"q": "a"}}},
            "steps": ["answers"],
        }),
    )
    .unwrap();
    assert_eq!(reply["answers"], json!("answers for no pending question"));
    assert_eq!(reply["frame"], Value::Null);
}

#[test]
fn a_bad_shape_or_step_is_invalid() {
    assert_eq!(call("frame_rules", &json!({"frame": 1, "steps": []})), Err(ERR_INVALID));
    assert_eq!(call("frame_rules", &json!({"frame": {}, "steps": ["nope"]})), Err(ERR_INVALID));
    assert_eq!(
        call("frame_rules", &json!({"frame": {}, "steps": [], "mode_fields": 3})),
        Err(ERR_INVALID)
    );
}
