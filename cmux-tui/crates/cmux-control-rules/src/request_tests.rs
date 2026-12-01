//! `control_rules_caller` and `control_rules_batch_ops`, pinned to Swift `ControlCaller.init?`
//! and `ControlRouter.batchOps` as they answered before the move.

use serde_json::{Value, json};

use crate::ops::call;

fn caller(params: Value) -> Value {
    call("control_rules_caller", json!({ "params": params })).expect("control_rules_caller answers")
}

fn batch(params: Value) -> Value {
    call("control_rules_batch_ops", json!({ "params": params }))
        .expect("control_rules_batch_ops answers")
}

#[test]
fn no_caller_is_null() {
    assert_eq!(caller(json!({})), json!({"caller": null}));
    assert_eq!(caller(json!({"caller": null})), json!({"caller": null}));
    assert_eq!(call("control_rules_caller", Value::Null).unwrap(), json!({"caller": null}));
}

#[test]
fn a_caller_names_its_members() {
    assert_eq!(
        caller(json!({"caller": {"agent_session": "s1", "terminal_id": "t1", "workspace": "w1"}})),
        json!({"caller": {"agent_session": "s1", "terminal_id": "t1", "workspace": "w1", "home_chat": false}})
    );
    assert_eq!(
        caller(json!({"caller": {"home_chat": true, "agent_session": "", "workspace": null}})),
        json!({"caller": {"home_chat": true}})
    );
    assert_eq!(
        caller(json!({"caller": {"terminal_id": "t", "home_chat": null}})),
        json!({"caller": {"terminal_id": "t", "home_chat": false}})
    );
}

#[test]
fn a_malformed_caller_is_refused() {
    assert_eq!(
        caller(json!({"caller": "s1"})),
        json!({"error": {"id": "expected_json_object", "args": [], "data": {"param": "caller"}}})
    );
    assert_eq!(
        caller(json!({"caller": {"agent_session": 3}})),
        json!({"error": {"id": "must_be_string", "args": ["caller.agent_session"]}})
    );
    assert_eq!(
        caller(json!({"caller": {"terminal_id": true}}))["error"]["args"],
        json!(["caller.terminal_id"])
    );
    assert_eq!(
        caller(json!({"caller": {"agent_session": "s", "workspace": []}}))["error"]["args"],
        json!(["caller.workspace"])
    );
    assert_eq!(
        caller(json!({"caller": {"agent_session": "s", "home_chat": "yes"}})),
        json!({"error": {"id": "must_be_boolean", "args": ["caller.home_chat"]}})
    );
    for named_nothing in
        [json!({}), json!({"workspace": "w"}), json!({"home_chat": false, "agent_session": ""})]
    {
        assert_eq!(
            caller(json!({ "caller": named_nothing })),
            json!({"error": {"id": "caller_unnamed", "args": []}})
        );
    }
}

#[test]
fn batch_ops_count_valid_ops() {
    assert_eq!(batch(json!({"ops": [{"action": "a"}, {}]})), json!({"count": 2}));
}

#[test]
fn batch_ops_refusals() {
    let shape = json!({"error": {"id": "batch_ops_shape", "args": []}});
    assert_eq!(batch(json!({})), shape);
    assert_eq!(batch(json!({"ops": []})), shape);
    assert_eq!(batch(json!({"ops": {"action": "a"}})), shape);
    assert_eq!(
        batch(json!({"ops": [{}, "a"]})),
        json!({"error": {"id": "batch_ops_shape", "args": [], "op": 1}})
    );
    for member in ["wait", "idempotency_key", "after", "caller", "atomic"] {
        assert_eq!(
            batch(json!({"ops": [{"action": "a", member: null}]})),
            json!({"error": {"id": "batch_member_per_op", "args": [member], "op": 0}})
        );
    }
}

#[test]
fn unknown_ops_and_kinds() {
    assert!(crate::ops::serves("control_rules_caller"));
    assert!(!crate::ops::serves("browser_rules_caller"));
    assert!(call("control_rules_nope", json!({})).is_err());
    assert_eq!(
        call("control_rules_normalized_kind", json!({"kind": "Workspace_Group-X"})).unwrap(),
        json!({"kind": "workspacegroupx"})
    );
    assert!(call("control_rules_normalized_kind", json!({})).is_err());
}
