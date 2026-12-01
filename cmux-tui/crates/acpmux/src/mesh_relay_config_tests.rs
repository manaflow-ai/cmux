use super::*;
use crate::mesh::Sender;

fn sender(user: Option<&str>, daemon: Option<&str>) -> Sender {
    Sender {
        user: user.map(str::to_owned),
        daemon_id: daemon.map(str::to_owned),
        ..Sender::default()
    }
}

#[test]
fn move_out_has_the_same_owner_only_grant_as_move() {
    let entry =
        MeshControlFrom { same_user: true, ops: vec![MOVE_OP.to_owned()], ..Default::default() };
    let own = sender(Some("person"), Some("daemon"));
    assert!(entry.allows(&own, Some("person"), MOVE_OP));
    assert!(entry.allows(&own, Some("person"), MOVE_OUT_OP));
    assert!(!entry.allows(&own, Some("other"), MOVE_OUT_OP));
    assert!(!entry.allows(&sender(None, Some("daemon")), Some("person"), MOVE_OUT_OP));
    assert!(!entry.allows(&sender(Some("person"), None), Some("person"), MOVE_OUT_OP));
    assert!(!entry.allows(&own, None, MOVE_OUT_OP));
}

#[test]
fn move_out_cannot_be_granted_by_daemon_id_or_lifecycle_defaults() {
    let by_daemon = MeshControlFrom {
        daemon_id: "daemon".into(),
        ops: vec![MOVE_OP.into()],
        ..Default::default()
    };
    let from = sender(Some("person"), Some("daemon"));
    assert!(!by_daemon.allows(&from, Some("person"), MOVE_OUT_OP));
    let default = MeshControlFrom::same_user();
    assert!(!default.allows(&from, Some("person"), MOVE_OUT_OP));
    let only_move_out = MeshControlFrom { ops: vec![MOVE_OUT_OP.into()], ..default };
    assert!(!only_move_out.allows(&from, Some("person"), MOVE_OUT_OP));
}

#[test]
fn an_older_join_entry_runs_at_the_cap_a_join_writes_now_and_an_owner_choice_stays() {
    // 2026-11-25: lane VMs joined before `maxPolicy` kept `{"sameUser": true}` (cap `ask`),
    // so the coordinator's `acpmux new --machine LANE --policy approve-all` was refused.
    let own = sender(Some("person"), Some("mac"));
    let unmarked: MeshControlFrom =
        serde_json::from_value(serde_json::json!({"sameUser": true})).unwrap();
    let chosen: MeshControlFrom =
        serde_json::from_value(serde_json::json!({"sameUser": true, "maxPolicy": "ask"})).unwrap();
    let mut entries = vec![unmarked.clone()];
    assert_eq!(
        control_cap(&entries, &own, Some("person"), "start"),
        Some(crate::config::PermissionPolicy::Ask)
    );
    assert!(upgrade_join_entries(&mut entries));
    assert_eq!(entries, vec![MeshControlFrom::same_user()]);
    assert_eq!(
        control_cap(&entries, &own, Some("person"), "start"),
        Some(crate::config::PermissionPolicy::ApproveAll)
    );
    let mut kept = vec![chosen.clone()];
    assert!(!upgrade_join_entries(&mut kept));
    assert_eq!(kept, vec![chosen]);
}

fn cloud_sender(user: Option<&str>, daemon: Option<&str>) -> Sender {
    Sender { cloud_machine: true, ..sender(user, daemon) }
}

#[test]
fn a_cloud_machine_sender_gets_no_lifecycle_op_and_no_read_from_any_entry() {
    let own = sender(Some("person"), Some("vm"));
    let cloud = cloud_sender(Some("person"), Some("vm"));
    let by_daemon = MeshControlFrom {
        daemon_id: "vm".into(),
        ops: ["start", "resume", "stop", "read"].map(str::to_owned).to_vec(),
        max_policy: Some(crate::config::PermissionPolicy::ApproveAll),
        ..Default::default()
    };
    let entries = vec![MeshControlFrom::same_user(), by_daemon];
    for op in ["start", "resume", "stop", "read"] {
        for entry in &entries {
            assert!(entry.allows(&own, Some("person"), op), "{op}: the person's own machine");
            assert!(!entry.allows(&cloud, Some("person"), op), "{op}: a Cloud machine");
        }
        assert!(control_cap(&entries, &own, Some("person"), op).is_some(), "{op}");
        assert_eq!(control_cap(&entries, &cloud, Some("person"), op), None, "{op}");
    }
    // An op no entry knows is refused for it too.
    assert!(!entries[0].allows(&cloud, Some("person"), "rename"));
}

#[test]
fn a_cloud_machine_sender_keeps_the_chat_move_its_person_granted() {
    let cloud = cloud_sender(Some("person"), Some("vm"));
    let moves =
        MeshControlFrom { same_user: true, ops: vec![MOVE_OP.to_owned()], ..Default::default() };
    for op in [MOVE_OP, MOVE_OUT_OP, MOVE_FORGET_OP] {
        assert!(moves.allows(&cloud, Some("person"), op), "{op}");
        assert!(!moves.allows(&cloud, Some("other"), op), "{op}: another person");
        assert!(!MeshControlFrom::same_user().allows(&cloud, Some("person"), op), "{op}: no grant");
    }
}

#[test]
fn the_cloud_machine_mark_is_the_hubs_stamp_on_the_wire() {
    let stamped: Sender = serde_json::from_value(serde_json::json!({
        "user": "person", "daemonId": "vm", "cloudMachine": true
    }))
    .unwrap();
    assert!(!MeshControlFrom::same_user().allows(&stamped, Some("person"), "start"));
    let plain: Sender =
        serde_json::from_value(serde_json::json!({"user": "person", "daemonId": "mac"})).unwrap();
    assert!(MeshControlFrom::same_user().allows(&plain, Some("person"), "start"));
}

#[test]
fn the_configured_hub_passes_the_egress_gate_and_nothing_else_does() {
    cmux_egress::set_mode(cmux_egress::Mode::Enforce);
    let config = MeshRelayConfig {
        url: "https://mesh-relay-named-test.org/hub".into(),
        token_command: vec!["cmux-token".into()],
        team_messaging: true,
        credential: None,
        control_from: Vec::new(),
        direct_send: false,
    };
    assert!(config.origin().is_ok());
    assert!(cmux_egress::check("mesh-relay-named-test.org", "test").is_ok());
    assert!(cmux_egress::check("unrelated-mesh-relay-test.org", "test").is_err());
}
