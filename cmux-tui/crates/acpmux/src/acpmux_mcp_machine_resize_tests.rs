use super::*;

#[test]
fn the_tool_names_sizes_restart_and_apply() {
    let t = tool();
    assert_eq!(t["name"], NAME);
    let d = t["description"].as_str().unwrap();
    assert!(d.contains("confirm_restart"), "{d}");
    assert!(d.contains("spending cap"), "{d}");
    assert_eq!(t["inputSchema"]["properties"]["apply"]["enum"], json!(["now", "pause"]));
    assert_eq!(t["inputSchema"]["required"], json!(["for"]));
}

#[test]
fn a_resized_reply_is_the_new_shape() {
    let reply = json!({
        "ok": true, "outcome": "resized", "machine": "vm_1",
        "message": "Resized to L (8 vCPU, 16 GiB, 64 GiB disk); nothing restarted.",
        "to": {"name": "lg", "vcpu": 8, "mem_gib": 16, "disk_gib": 64},
    });
    let r = result_for(&reply);
    assert_ne!(r["isError"], json!(true));
    assert_eq!(r["structuredContent"]["to"]["name"], "lg");
}
