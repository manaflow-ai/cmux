use serde_json::json;

use super::running_since_of;

/// The provider's time is the named machine's row's, and a row without one (not running yet, or an app that
/// does not send it) has none: `running` is then left out, never guessed from `created`.
#[test]
fn the_provider_running_time_is_the_named_machines_rows() {
    let listed = json!({"machines": [
        {"machine_id": "vm_a", "status": "running", "running_since_ms": 1_790_000_097_700_u64},
        {"machine_id": "vm_b", "status": "provisioning"},
    ]});
    assert_eq!(running_since_of(&listed, "vm_a"), Some(1_790_000_097_700));
    assert_eq!(running_since_of(&listed, "vm_b"), None);
    assert_eq!(running_since_of(&listed, "vm_c"), None);
    assert_eq!(running_since_of(&json!({"loaded": false}), "vm_a"), None);
}
