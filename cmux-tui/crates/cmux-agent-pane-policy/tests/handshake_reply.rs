//! Pins the `handshake_reply` op to what the Swift host's failed handshake reply said
//! (AgentPaneHandshakeReply.swift's catch block and AgentPaneHostError+Transient.swift before the
//! port), case by case (tests/cases/handshake_reply.json).

use cmux_agent_pane_policy::ffi::{ERR_INVALID, call};
use serde_json::{Value, json};

fn corpus() -> Value {
    serde_json::from_str(include_str!("cases/handshake_reply.json")).expect("corpus parses")
}

#[test]
fn host_errors_classify_as_the_swift_switch_did() {
    for case in corpus()["host_error"].as_array().expect("host_error cases") {
        let reply = call("handshake_reply", &json!({"step": "host_error", "error": case["error"]}))
            .unwrap_or_else(|code| panic!("{}: {code}", case["note"]));
        assert_eq!(
            reply,
            json!({"transient": case["transient"], "planned_restart": case["planned_restart"]}),
            "{}",
            case["note"]
        );
    }
}

#[test]
fn failure_details_match_the_swift_reply() {
    for case in corpus()["failure"].as_array().expect("failure cases") {
        let mut request = case.clone();
        let object = request.as_object_mut().expect("case object");
        for key in ["note", "details", "restart_acpmux"] {
            object.remove(key);
        }
        object.insert("step".into(), json!("failure"));
        let reply = call("handshake_reply", &request)
            .unwrap_or_else(|code| panic!("{}: {code}", case["note"]));
        assert_eq!(
            reply,
            json!({"details": case["details"], "restart_acpmux": case["restart_acpmux"]}),
            "{}",
            case["note"]
        );
    }
}

#[test]
fn unreadable_requests_are_refused() {
    for request in [
        json!({}),
        json!({"step": "nope"}),
        json!({"step": "host_error"}),
        json!({"step": "host_error", "error": {"case": "daemonFailed"}}),
        json!({"step": "host_error", "error": {"case": "daemonFailed", "cause": "nope"}}),
        json!({"step": "host_error", "error": {"case": "daemonRefused"}}),
        json!({"step": "host_error", "error": {"case": "nope"}}),
        json!({"step": "failure", "error": 3}),
        json!({"step": "failure", "refusal": "yes"}),
        json!({"step": "failure", "machine_name": 3}),
    ] {
        assert_eq!(call("handshake_reply", &request), Err(ERR_INVALID), "{request}");
    }
}
