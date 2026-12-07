use serde_json::json;

use super::super::super::cloud_cli_helpers::Machine;
use super::cloud_vm;

/// `--on cloud` with AutoCloud on (G2): the person's agent VM though it is paused, where off it
/// makes a new VM; one still being made is refused (retry), never a second.
#[test]
fn on_cloud_with_autocloud_on_resumes_the_paused_agent_vm() {
    let paused = json!({"account": {"signed_in": true, "user": "user_a"}, "loaded": true,
        "machines": [{"machine_id": "vm_agent", "title": "cloud-chats", "status": "paused",
            "created_by": "user_a"}]});
    assert_eq!(cloud_vm(&paused, true), Ok(Machine::Target("vm_agent".into())));
    assert_eq!(cloud_vm(&paused, false), Ok(Machine::New));
    let making = json!({"account": {"signed_in": true}, "loaded": true, "machines": [],
        "creating": [{"status": "creating"}]});
    assert_eq!(cloud_vm(&making, true).unwrap_err()["code"], "chat_target.vm_starting");
    let out = json!({"account": {"signed_in": false}, "machines": []});
    assert_eq!(cloud_vm(&out, true).unwrap_err()["code"], "chat_target.signed_out");
}
