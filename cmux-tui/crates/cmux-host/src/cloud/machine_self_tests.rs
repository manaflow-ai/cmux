use super::*;

#[test]
fn the_machine_is_always_this_one() {
    assert!(check_ask(&json!({})).is_ok());
    // A caller naming a machine does not choose it: the op names the bound one.
    assert!(check_ask(&json!({"machine": "vm_other"})).is_ok());
    let op = request("vm_1");
    assert_eq!(op.op, OP);
    assert_eq!(op.params, json!({"machine": "vm_1"}));
    assert!(check_ask(&json!("vm_other")).is_err());
}

#[test]
fn keeps_what_an_agent_acts_on() {
    let body = json!({"ok": true, "value": {"machine": {
        "id": "vm_1", "team": "team_1", "creator": "user_1", "name": "dev",
        "size": {"cpu": 8, "memory_mb": 16384, "disk_mb": 65536}, "status": "running",
        "image": {"id": "img"}, "classic": false, "created_at": 1,
        "idle_policy": {"idle_seconds": 900}, "hourly_rate_usd": 0.4
    }}});
    let reply = reply_for(&Answer::Http { status: 200, body });
    assert_eq!(reply["ok"], true);
    assert_eq!(reply["machine"]["name"], "dev");
    assert_eq!(reply["machine"]["size"]["cpu"], 8);
    assert_eq!(reply["machine"]["idle_policy"]["idle_seconds"], 900);
    assert!(reply["machine"].get("creator").is_none());
    assert!(reply["machine"].get("image").is_none());
}

#[test]
fn refusals() {
    let body = json!({"ok": true, "value": {}});
    assert_eq!(
        reply_for(&Answer::Http { status: 200, body })["error"]["code"],
        "machine.bad_answer"
    );
    let body = json!({"ok": false, "error": {"code": "auth.forbidden", "message": "not yours"}});
    let reply = reply_for(&Answer::Http { status: 403, body });
    assert_eq!(reply["error"]["code"], "auth.forbidden");
    let body = json!({"ok": false, "error": {"code": "op.unknown", "message": "no"}});
    assert_eq!(
        reply_for(&Answer::Http { status: 400, body })["error"]["code"],
        "machine.unavailable"
    );
    assert_eq!(reply_for(&Answer::Transport)["error"]["code"], "machine.unreachable");
}
