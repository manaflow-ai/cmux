use super::{call_bytes, scope_call_bytes};
use crate::ops::{self, OpError};
use crate::scope::Scope;
use serde_json::{Value, json};

fn assert_call_parity(op: &str, body: &str) {
    let val_res = serde_json::from_str::<Value>(body)
        .map_err(|e| OpError::Invalid(e.to_string()))
        .and_then(|v| ops::call(op, &v));
    let bytes_res = call_bytes(op, body.as_bytes());
    match (val_res, bytes_res) {
        (Ok(expected), Ok(actual_bytes)) => {
            let actual: Value = serde_json::from_slice(&actual_bytes).unwrap();
            assert_eq!(actual, expected, "parity mismatch for op={op} body={body}");
        }
        (Err(OpError::Unknown), Err(OpError::Unknown))
        | (Err(OpError::Invalid(_)), Err(OpError::Invalid(_))) => {}
        (l, r) => panic!("error mismatch for op={op} body={body}: value={l:?} bytes={r:?}"),
    }
}

#[test]
fn call_bytes_matches_value_ops_across_variants_and_edges() {
    let cases = [
        ("retry_policies", "{}"),
        ("retry_policies", "[]"),
        ("retry_policies", "not json"),
        ("error_classes", "{}"),
        ("startup_policy", "null"),
        ("owner_idle_policy", "{}"),
        ("latency_bounds", "{}"),
        (
            "retry_wait",
            r#"{"timed_retries":5,"socket_retries":3,"failures":2,"socket_failures":1,"keeps_trying":true,"busy_refusal":"nope"}"#,
        ),
        ("retry_wait", r#"{"timed_retries":"bad"}"#),
        ("version_label", r#"{"version":"0.2.0","build_commit":"abcdef1234567890"}"#),
        ("version_label", r#"{"version":"","build_commit":"éééééééééééééé"}"#),
        ("version_label", "123"),
        (
            "owner_idle_clients",
            r#"{"clients":[{"self":true,"transport":"ws"},{"transport":"unix","connected_seconds":"15"},{"transport":"unix","client_kind":"cli"}],"call_seconds":60.0}"#,
        ),
        ("owner_idle_clients", r#"{"clients":[{"transport":"unix","client_kind":"frontend"}]}"#),
        ("owner_idle_clients", r#"{"clients":[null]}"#),
        ("owner_idle_clients", r#"{"clients":"not-an-array"}"#),
        ("owner_idle_conversations", r#"{"conversations":[{"id":"c1","title":"a"},{"id":"c2"}]}"#),
        ("owner_idle_conversations", r#"{"conversations":[{"id":"c1"},{"id":123}]}"#),
        ("owner_idle_typing", r#"{"snapshot":{"id":"c1","messages":[1,2,3],"typing":[]}}"#),
        ("owner_idle_typing", r#"{"snapshot":{"typing":["chief"]}}"#),
        ("owner_idle_typing", r#"{"snapshot":"bad"}"#),
        ("may_end_busy", r#"{"kind":"client","name":"client-detached"}"#),
        ("latency_bucket", r#"{"us":4200}"#),
        ("latency_percentile", r#"{"counts":[0,1,2,3,4],"max_us":1000,"percent":50}"#),
        ("derived_uuid", r#"{"key":"k1","kind":"tab","ordinal":7}"#),
        ("offline_intent_disposition", r#"{"kind":"timeout","answering":false}"#),
        ("offline_intent_text", r#"{"action":"close","name":"Tab 1"}"#),
        ("offline_intent_text", r#"{"action":"color","name":"Tab 1"}"#),
        ("offline_intent_text", r#"{"action":"Archive","name":"Tab 1"}"#),
        (
            "session_ending_keeps_layout",
            r#"{"keeping_layout":true,"deleting_workspaces":false,"capabilities":["end-terminals-keep-layout-v1","tab-restart-kept-layout-v1"]}"#,
        ),
        ("session_ending_keeps_layout", r#"{"keeping_layout":true,"capabilities":null}"#),
        ("session_ending_keeps_layout", r#"{"keeping_layout":true,"capabilities":[1]}"#),
        ("unknown_op", "{}"),
        ("unknown_op", "not json"),
    ];
    for (op, body) in cases {
        assert_call_parity(op, body);
    }
}

#[test]
fn scope_call_bytes_matches_scope_call_value() {
    let mut s_val = Scope::new(Some("idem-1"));
    let mut s_bytes = Scope::new(Some("idem-1"));
    let seq = [
        ("note", json!({"stage": "start", "at_ms": 10})),
        ("begin", json!({"label": "rpc", "at_ms": 20})),
        ("note_barrier", json!({"sequence": 9, "machine": "m1"})),
        ("note_created", json!({"objects": [{"kind": "tab", "id": "t1"}]})),
        ("state", json!({})),
        ("next_mutation_id", json!({})),
        ("next_derived", json!({"kind": "pane"})),
        ("end", json!({"ticket": 1, "at_ms": 50})),
        ("stage_log", json!({})),
        ("close", json!({})),
        ("state", json!({})),
    ];
    for (op, req) in seq {
        let bytes = serde_json::to_vec(&req).unwrap();
        let expected = ops::scope_call(&mut s_val, op, &req).unwrap();
        let actual: Value =
            serde_json::from_slice(&scope_call_bytes(&mut s_bytes, op, &bytes).unwrap()).unwrap();
        assert_eq!(actual, expected, "scope parity mismatch for op={op}");
    }
}
