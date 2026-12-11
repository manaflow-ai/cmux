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
    let lifecycle = MeshControlFrom {
        ops: vec!["start".into(), "resume".into(), "stop".into()],
        ..MeshControlFrom::same_user()
    };
    assert!(!lifecycle.allows(&from, Some("person"), MOVE_OUT_OP));
    let only_move_out = MeshControlFrom { ops: vec![MOVE_OUT_OP.into()], ..lifecycle };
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

/// Leo, 2026-12-09: "it'll assume it's a user-owned mac". The entry a join writes lets the same
/// person's other Macs move chats here (and ask this one to move a chat out, or end a move), never
/// another person, a daemon id alone, or a sender the hub stamped with no daemon id.
#[test]
fn a_join_lets_the_same_persons_macs_move_chats_and_no_one_else() {
    let join = MeshControlFrom::same_user();
    let own_mac = sender(Some("person"), Some("mac-b"));
    for op in [MOVE_OP, MOVE_OUT_OP, MOVE_FORGET_OP] {
        assert!(join.allows(&own_mac, Some("person"), op), "{op}");
        assert!(!join.allows(&sender(Some("other"), Some("mac-b")), Some("person"), op), "{op}");
        assert!(!join.allows(&sender(Some("person"), None), Some("person"), op), "{op}");
        assert!(!join.allows(&own_mac, None, op), "{op}");
    }
    let by_daemon = MeshControlFrom { daemon_id: "mac-b".into(), same_user: false, ..join.clone() };
    assert!(!by_daemon.allows(&own_mac, Some("person"), MOVE_OP));
}

/// A Mac joined before moves were granted (its entry: lifecycle ops at approve-all, as the live
/// fleet's configs read on 2026-12-09) moves chats after its next daemon start; an entry its owner
/// narrowed or widened keeps that choice.
#[test]
fn a_join_entry_without_move_gains_it_and_an_owner_choice_stays() {
    let old: MeshControlFrom = serde_json::from_value(serde_json::json!(
        {"sameUser": true, "ops": ["start", "resume", "stop"], "maxPolicy": "approve-all"}
    ))
    .unwrap();
    let own_mac = sender(Some("person"), Some("mac-b"));
    assert!(!old.allows(&own_mac, Some("person"), MOVE_OP));
    let mut entries = vec![old];
    assert!(upgrade_join_entries(&mut entries));
    assert_eq!(entries, vec![MeshControlFrom::same_user()]);
    assert!(entries[0].allows(&own_mac, Some("person"), MOVE_OP));
    assert!(!upgrade_join_entries(&mut entries), "the current entry is left alone");
    for chosen in [
        serde_json::json!({"sameUser": true, "ops": ["start"], "maxPolicy": "approve-all"}),
        serde_json::json!({"sameUser": true, "ops": ["start", "resume", "stop"], "maxPolicy": "ask"}),
        serde_json::json!({"daemonId": "d1", "ops": ["start", "resume", "stop"], "maxPolicy": "approve-all"}),
    ] {
        let entry: MeshControlFrom = serde_json::from_value(chosen).unwrap();
        let mut kept = vec![entry.clone()];
        assert!(!upgrade_join_entries(&mut kept));
        assert_eq!(kept, vec![entry]);
    }
}
