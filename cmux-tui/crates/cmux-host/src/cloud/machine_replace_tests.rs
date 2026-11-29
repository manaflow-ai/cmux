use super::*;

#[test]
fn checks_and_fills_the_machine() {
    let ask = check_ask(&json!({"for": "  docker is wedged  "})).unwrap();
    let op = request(&ask, "vm_1");
    assert_eq!(op.op, OP);
    assert_eq!(op.params, json!({"for": "docker is wedged", "machine": "vm_1"}));
    // A caller naming a machine does not choose it.
    let ask = check_ask(&json!({"for": "x", "machine": "vm_other"})).unwrap();
    assert_eq!(request(&ask, "vm_1").params["machine"], "vm_1");
}

#[test]
fn refuses_bad_asks() {
    assert!(check_ask(&json!({})).is_err());
    assert!(check_ask(&json!({"for": " "})).is_err());
    assert!(check_ask(&json!({"for": 3})).is_err());
    assert!(check_ask(&json!({"for": "x".repeat(501)})).is_err());
    assert!(check_ask(&json!("x")).is_err());
}

#[test]
fn replies() {
    let body = json!({"ok": true, "value": {"outcome": "replaced", "message": "Replaced", "old_machine": "vm_1", "machine": "vm_2"}});
    let reply = reply_for(&Answer::Http { status: 200, body });
    assert_eq!(reply["ok"], true);
    assert_eq!(reply["machine"], "vm_2");
    let body = json!({"ok": false, "error": {"code": "cloud.op.unknown", "message": "no"}});
    let reply = reply_for(&Answer::Http { status: 400, body });
    assert_eq!(reply["error"]["code"], "machine.unavailable");
    assert_eq!(reply_for(&Answer::Transport)["error"]["code"], "machine.unreachable");
}
