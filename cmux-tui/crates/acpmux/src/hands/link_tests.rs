use super::*;

#[test]
fn a_bash_call_runs_inside_its_bound() {
    let bound = Duration::from_secs(60);
    let p = bounded_params("hands.bash", json!({"command": "ls"}), bound);
    assert_eq!(p["timeout_ms"], 55_000);
    let p = bounded_params("hands.bash", json!({"command": "ls", "timeout_ms": 1000}), bound);
    assert_eq!(p["timeout_ms"], 1000);
    let p = bounded_params("hands.bash", json!({"command": "ls", "timeout_ms": 600_000}), bound);
    assert_eq!(p["timeout_ms"], 55_000);
    let p = bounded_params("hands.bash", json!({"command": "ls"}), Duration::from_millis(10));
    assert_eq!(p["timeout_ms"], 1000);
    let p = bounded_params("hands.read", json!({"path": "/tmp/x"}), bound);
    assert_eq!(p, json!({"path": "/tmp/x"}));
}

#[test]
fn the_socket_request_names_machine_action_params_and_bound() {
    let r = socket_request("cmux16", "hands.bash", json!({"command": "hostname"}), MAX_BOUND);
    assert_eq!(
        r,
        json!({"machine": "cmux16", "action": "hands.bash",
               "params": {"command": "hostname"}, "bound_ms": 630_000})
    );
}

#[tokio::test]
async fn an_unknown_action_is_refused_before_anything_is_sent() {
    let e = call("cmux16", "exec", json!({}), Duration::from_secs(1)).await.unwrap_err();
    assert!(e.to_string().contains("unknown hands action"), "{e}");
}
