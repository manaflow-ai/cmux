use super::*;

#[test]
fn checks_and_fills_the_machine() {
    let ask = check_ask(&json!({"hours": 4, "for": "  overnight soak  "})).unwrap();
    let op = request(&ask, "vm_1");
    assert_eq!(op.op, OP);
    assert_eq!(op.params, json!({"hours": 4.0, "for": "overnight soak", "machine": "vm_1"}));
    // A caller naming a machine does not choose it.
    let ask = check_ask(&json!({"hours": 0, "for": "done", "machine": "vm_other"})).unwrap();
    assert_eq!(request(&ask, "vm_1").params["machine"], "vm_1");
    assert!(check_ask(&json!({"hours": 0.5, "for": "x"})).is_ok());
}

#[test]
fn refuses_bad_asks() {
    assert!(check_ask(&json!({"for": "x"})).is_err());
    assert!(check_ask(&json!({"hours": 25, "for": "x"})).is_err());
    assert!(check_ask(&json!({"hours": -1, "for": "x"})).is_err());
    assert!(check_ask(&json!({"hours": 2})).is_err());
    assert!(check_ask(&json!({"hours": 2, "for": " "})).is_err());
    assert!(check_ask(&json!("2h")).is_err());
}

#[test]
fn replies() {
    let body = json!({"ok": true, "value": {"outcome": "kept", "message": "awake", "machine": "vm_1", "until": 5, "usd_per_hour": 0.4}});
    let reply = reply_for(&Answer::Http { status: 200, body });
    assert_eq!(reply["ok"], true);
    assert_eq!(reply["outcome"], "kept");
    assert_eq!(reply["usd_per_hour"], 0.4);
    let body = json!({"ok": false, "error": {"code": "cloud.op.unknown", "message": "no"}});
    let reply = reply_for(&Answer::Http { status: 400, body });
    assert_eq!(reply["error"]["code"], "machine.unavailable");
    assert!(reply["error"]["message"].as_str().unwrap().contains("keep-warm requests"));
    assert_eq!(reply_for(&Answer::Transport)["error"]["code"], "machine.unreachable");
}
