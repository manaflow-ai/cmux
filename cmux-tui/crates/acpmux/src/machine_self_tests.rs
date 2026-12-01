use super::*;

#[test]
fn reads_the_record_in_one_line() {
    let reply = json!({"ok": true, "machine": {
        "id": "vm_1", "name": "dev", "status": "running",
        "size": {"cpu": 8, "memory_mb": 16384, "disk_mb": 65536},
        "idle_policy": {"idle_seconds": 900}, "hourly_rate_usd": 0.4
    }});
    let part = part(&reply);
    assert_eq!(part["name"], "dev");
    assert_eq!(
        line(&part),
        "This Cloud machine: dev (vm_1), 8 vCPU, 16 GiB RAM, 64 GiB disk, running; pauses after 15 min idle; $0.40/h while it runs."
    );
    let kept = json!({"id": "vm_2", "keep": true, "idle_policy": {"idle_seconds": 900}});
    assert_eq!(line(&kept), "This Cloud machine: vm_2; kept awake.");
}

#[test]
fn a_refusal_says_why() {
    let reply = json!({"ok": false, "error": {"code": "vm.unbound", "message": "not bound yet"}});
    let part = part(&reply);
    assert_eq!(part["unavailable"], "vm.unbound: not bound yet");
    assert!(line(&part).contains("could not be read (vm.unbound: not bound yet)"));
    assert_eq!(ask_line(), json!({"machine_self": {}}));
}

#[test]
fn the_line_names_the_hostname() {
    let part =
        serde_json::json!({"id": "vm_1", "name": "dev", "hostname": "cmux-1", "size": {"cpu": 8}});
    assert!(
        super::line(&part).starts_with("This Cloud machine: dev (vm_1), hostname cmux-1, 8 vCPU")
    );
}
