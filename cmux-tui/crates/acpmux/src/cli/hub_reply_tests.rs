use super::*;

/// The receipt a bare-metal host's prompt came back with from a lane VM (2026-11-30 09:51Z).
fn receipt() -> Value {
    json!({
        "accepted": null, "attempts": 0, "createdAt": 1796030982253u64,
        "deliveryId": "mesh:msg_f2bda9ad89b674402d7a38ffdc6051e5", "error": null,
        "promptId": "msg_f2bda9ad89b674402d7a38ffdc6051e5", "resolution": null,
        "startWork": "information", "status": "queued",
        "target": "metal-1/01a22bc9-ac13-7060-82cd-6841340c4eec"
    })
}

#[test]
fn a_mesh_receipt_names_its_prompt() {
    assert_eq!(mesh_prompt(&receipt()).as_deref(), Some("msg_f2bda9ad89b674402d7a38ffdc6051e5"));
    let mut no_id = receipt();
    no_id.as_object_mut().unwrap().remove("promptId");
    assert_eq!(mesh_prompt(&no_id).as_deref(), Some("msg_f2bda9ad89b674402d7a38ffdc6051e5"));
}

#[test]
fn a_turn_here_or_another_delivery_is_not_a_mesh_prompt() {
    let mut ran = receipt();
    ran["_meta"] = json!({"acpmux": {"turnId": "t1"}});
    assert_eq!(mesh_prompt(&ran), None);
    let mut outbox = receipt();
    outbox["deliveryId"] = json!("out:abc");
    assert_eq!(mesh_prompt(&outbox), None);
    assert_eq!(mesh_prompt(&json!({"stopReason": "end_turn"})), None);
}

/// That host's `acpmux info` one second later, read through the hub.
fn info(prompt: &str) -> Value {
    json!({"status": "ready", "turn": null, "turnCount": 1, "via": "hub", "peer": "metal-1",
        "lastTurn": {"endedAt": 1796030993505u64, "promptId": prompt, "status": "completed",
            "stopReason": "end_turn", "turnId": "01a22bc9-f663-7129-b846-47bd929a53fe"}})
}

#[test]
fn the_far_turn_ended_once_its_last_turn_names_the_prompt() {
    let p = "msg_f2bda9ad89b674402d7a38ffdc6051e5";
    assert_eq!(
        ended_turn(&info(p), p),
        Some(("01a22bc9-f663-7129-b846-47bd929a53fe".to_owned(), "end_turn".to_owned()))
    );
    assert_eq!(ended_turn(&info("msg_other"), p), None);
    assert_eq!(ended_turn(&json!({"status": "running", "lastTurn": null}), p), None);
}

#[test]
fn a_failed_delivery_ends_the_wait_and_a_queued_one_does_not() {
    assert_eq!(delivery_failed(&receipt()), None);
    assert_eq!(delivery_failed(&json!({"status": "delivered"})), None);
    let failed = json!({"status": "failed", "error": "mesh.unknown_recipient"});
    assert_eq!(delivery_failed(&failed).as_deref(), Some("mesh.unknown_recipient"));
}

#[test]
fn reads_back_off_to_five_seconds() {
    assert_eq!(step(0), Duration::from_millis(500));
    assert_eq!(step(3), Duration::from_secs(5));
    assert_eq!(step(40), Duration::from_secs(5));
}
