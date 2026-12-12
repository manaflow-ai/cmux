use super::*;

/// Unpin moves a pinned tree, closed members and all, back into its machine
/// section; the close that follows removes them and the groups they empty,
/// as closing the last workspace does there (a283, pinning-DESIGN.md).
#[test]
fn unpin_and_reset_close_what_is_not_open() {
    assert!(returns_closed_items(&[Op::Reset]));
    assert!(returns_closed_items(&[Op::Unpin { items: vec!["g".into()] }]));
    assert!(!returns_closed_items(&[Op::Pin { items: vec!["g".into()] }]));
}

/// `machine.forget` is the daemon's own (`forget-session`, issue 74711): a
/// client sending it, alone or in a batch, is refused, so no client can drop
/// this Mac's or a live machine's section and placements.
#[test]
fn a_client_cannot_send_machine_forget() {
    let forget = serde_json::json!({"op": "machine.forget", "session_id": "home"});
    let batch = serde_json::json!({"ops": [{"op": "reset"}, forget]});
    let batch: Map<String, Value> = serde_json::from_value(batch).expect("fields");
    let error = ops_of("sidebar.apply", &batch).expect_err("refused in a batch");
    assert!(error.to_string().contains("machine.forget"), "{error}");
    let alone: Map<String, Value> =
        serde_json::from_value(serde_json::json!({"session_id": "home"})).expect("fields");
    assert!(ops_of("sidebar.machine.forget", &alone).is_err());
    let reset: Map<String, Value> =
        serde_json::from_value(serde_json::json!({"ops": [{"op": "reset"}]})).expect("fields");
    assert!(ops_of("sidebar.apply", &reset).is_ok());
}
