use super::*;

fn peer(name: &str, room: u64) -> Value {
    json!({"name": name, "url": format!("ssh://{name}"), "connected": true,
        "state": "connected", "health": {"cpus": 32, "load": [1, 1, 1],
            "ram": {"freeBytes": (room * 4 + 8) * 1_000_000_000},
            "disk": {"freeBytes": 500_000_000_000u64}, "liveSessions": 0,
            "pressure": {"ok": true}}})
}

fn registry(names: &[&str]) -> Value {
    let machines: serde_json::Map<String, Value> = names
        .iter()
        .map(|name| {
            (
                (*name).to_owned(),
                json!({"lanes": {"reserved_gb": 8, "per_lane_gb": 4,
            "free_gb_floor": 20, "disk_per_lane_gb": 5}}),
            )
        })
        .collect();
    json!({"machines": machines})
}

fn target<'a>(reply: &'a Value, id: &str) -> &'a Value {
    reply["targets"].as_array().unwrap().iter().find(|t| t["id"] == id).unwrap()
}

#[test]
fn move_targets_auto_first_room_from_placement_and_source_excluded() {
    let rows = [peer("zeta", 5), peer("source", 10), peer("alpha", 2)];
    let reg = registry(&["zeta", "source", "alpha"]);
    let reply = targets(&rows, Some("SOURCE.local"), None, Some(&reg));
    let ids: Vec<&str> =
        reply["targets"].as_array().unwrap().iter().map(|t| t["id"].as_str().unwrap()).collect();
    assert_eq!(ids, ["auto", "alpha", "zeta"]);
    assert_eq!(reply["pick"], "zeta");
    assert_eq!(target(&reply, "auto")["status"], "zeta · room for 5");
    assert_eq!(target(&reply, "zeta")["status"], "room for 5");
    let candidates: Vec<Candidate> = rows.iter().filter_map(Candidate::peer).collect();
    let placement = super::super::place(&candidates, Some(&reg), Work::Agent);
    let measured =
        placement["hosts"].as_array().unwrap().iter().find(|h| h["name"] == "zeta").unwrap();
    assert_eq!(target(&reply, "zeta")["room"], measured["room"]);
}

#[test]
fn move_targets_only_connected_peers_and_unsupported_transports_are_explained() {
    let mut offline = peer("offline", 8);
    offline["connected"] = json!(false);
    let mut reconnecting = peer("reconnecting", 8);
    reconnecting["state"] = json!("reconnecting");
    let mut remote = peer("relay", 8);
    remote["url"] = json!("wss://relay.example/peer");
    let mut degraded = peer("slow", 3);
    degraded["state"] = json!("degraded");
    let reply = targets(&[offline, reconnecting, remote, degraded], None, None, None);
    let ids: Vec<&str> =
        reply["targets"].as_array().unwrap().iter().map(|t| t["id"].as_str().unwrap()).collect();
    assert_eq!(ids, ["auto", "relay", "slow"]);
    assert_eq!(target(&reply, "relay")["kind"], "remote");
    assert_eq!(
        target(&reply, "relay")["reason"],
        "Moving to this machine requires an SSH connection"
    );
    assert_eq!(reply["pick"], "slow");
}

#[test]
fn move_targets_busy_and_interactive_are_named_choices_but_holds_are_not() {
    let mut reg = registry(&["busy", "desk", "held"]);
    reg["machines"]["desk"]["interactive"] = json!(true);
    reg["machines"]["held"]["hold"] = json!("maintenance");
    let reply =
        targets(&[peer("busy", 0), peer("desk", 8), peer("held", 12)], None, None, Some(&reg));
    assert_eq!(reply["pick"], "busy", "Auto leaves interactive and held hosts out");
    assert_eq!(target(&reply, "busy")["status"], "busy");
    assert!(target(&reply, "busy")["reason"].is_null());
    assert!(target(&reply, "desk")["reason"].is_null());
    assert!(target(&reply, "held")["reason"].as_str().unwrap().contains("maintenance"));
}

#[test]
fn move_targets_unknown_health_stays_unknown_and_empty_auto_explains_the_next_step() {
    let unknown = json!({"name": "unknown", "url": "ssh://unknown", "connected": true});
    let reply = targets(&[unknown.clone(), unknown], None, None, None);
    assert_eq!(reply["targets"].as_array().unwrap().len(), 2, "a peer appears only once");
    assert_eq!(target(&reply, "unknown")["status"], "room unknown");
    assert!(target(&reply, "unknown")["room"].is_null());
    assert_eq!(reply["pick"], "unknown");
    let empty = targets(&[], None, None, None);
    assert_eq!(empty["targets"].as_array().unwrap().len(), 1);
    assert!(empty["pick"].is_null());
    assert_eq!(
        target(&empty, "auto")["reason"],
        "Connect an SSH machine to move this chat automatically"
    );
}

#[test]
fn move_targets_auto_uses_session_moves_ranking_instead_of_new_chat_tiers() {
    let mut reg = registry(&["preferred", "roomy"]);
    reg["lane_place"] = json!({"placement_preference": ["preferred", "roomy"]});
    let rows = [peer("preferred", 2), peer("roomy", 6)];
    let reply = targets(&rows, None, None, Some(&reg));
    let candidates: Vec<Candidate> = rows.iter().filter_map(Candidate::peer).collect();
    let placement = super::super::place(&candidates, Some(&reg), Work::Agent);
    assert_eq!(placement["pick"], "preferred", "new-chat placement follows tiers");
    let hosts = placement["hosts"].as_array().unwrap();
    let (order, _) = ranked(hosts, &HashMap::new(), |_| None);
    assert_eq!(reply["pick"], order.first().unwrap().as_str());
    assert_eq!(reply["pick"], "roomy");
}

#[test]
fn move_targets_source_and_duplicates_resolve_registry_aliases() {
    let mut reg = registry(&["source", "target"]);
    reg["machines"]["source"]["aliases"] = json!(["source-ssh"]);
    reg["machines"]["target"]["aliases"] = json!(["target-ssh"]);
    let rows = [peer("source-ssh", 10), peer("target", 5), peer("target-ssh", 5)];
    let reply = targets(&rows, Some("SOURCE.local"), None, Some(&reg));
    assert_eq!(reply["targets"].as_array().unwrap().len(), 2);
    assert_eq!(reply["pick"], "target");
    let reply = targets(&rows, Some("SOURCE-SSH.local"), None, Some(&reg));
    assert_eq!(reply["targets"].as_array().unwrap().len(), 2);
    assert_eq!(reply["pick"], "target");
}

#[test]
fn move_targets_cloud_source_explains_why_added_machines_require_a_local_move_first() {
    let rows = [peer("target", 5)];
    let reg = registry(&["target"]);
    let legacy = targets(&rows, Some("cloud-machine"), None, Some(&reg));
    assert_eq!(legacy["pick"], "target", "omitting sourceKind remains compatible");
    for kind in ["local", "ssh"] {
        assert_eq!(targets(&rows, Some("cloud-machine"), Some(kind), Some(&reg)), legacy);
    }
    let reply = targets(&rows, Some("cloud-machine"), Some("cloud"), Some(&reg));
    assert_eq!(reply["targets"].as_array().unwrap().len(), 2, "Auto and peers remain visible");
    assert!(reply["pick"].is_null());
    assert!(target(&reply, "auto")["machine"].is_null());
    for row in reply["targets"].as_array().unwrap() {
        assert_eq!(row["reason"], "Move this chat to This Mac first");
    }
    assert_eq!(target(&reply, "auto")["status"], "Move this chat to This Mac first");
    assert_eq!(target(&reply, "target")["status"], target(&legacy, "target")["status"]);
    assert_eq!(target(&reply, "target")["room"], target(&legacy, "target")["room"]);
}

#[test]
fn move_targets_surfaces_paused_cloud_v3_peers_without_auto_picking_them() {
    let paused_link = json!({
        "name": "cloud-dev",
        "url": "ssh://cloud-dev",
        "connected": false,
        "state": "offline",
        "link": "paused",
        "leased": true,
        "cloudRegistryId": "vm_dev123",
    });
    let paused_state = json!({
        "name": "cloud-stage",
        "url": "ws://127.0.0.1:41001",
        "connected": false,
        "state": "paused",
        "leased": true,
    });
    let offline_non_cloud = json!({
        "name": "offline-mac",
        "url": "ssh://offline-mac",
        "connected": false,
        "state": "offline",
        "link": "offline",
    });
    let auth_failed_cloud = json!({
        "name": "cloud-auth-bad",
        "url": "ssh://cloud-auth-bad",
        "connected": false,
        "state": "offline",
        "link": "authFailed",
        "leased": true,
    });
    let non_cloud_state_paused = json!({
        "name": "plain-paused",
        "url": "ssh://plain-paused",
        "connected": false,
        "state": "paused",
    });
    let outdated_paused = json!({
        "name": "cloud-old",
        "connected": false,
        "state": "offline",
        "link": "paused",
        "outdated": true,
    });
    let hub_paused = json!({
        "name": "cloud-hub",
        "connected": false,
        "state": "offline",
        "link": "paused",
        "via": "hub",
    });

    let rows = [
        peer("connected-box", 4),
        paused_link.clone(),
        paused_state.clone(),
        offline_non_cloud,
        auth_failed_cloud,
        non_cloud_state_paused,
        outdated_paused,
        hub_paused,
    ];
    let reply = targets(&rows, None, None, None);
    let ids: Vec<&str> =
        reply["targets"].as_array().unwrap().iter().map(|t| t["id"].as_str().unwrap()).collect();
    assert_eq!(ids, ["auto", "cloud-dev", "cloud-stage", "connected-box"]);
    assert_eq!(
        reply["pick"], "connected-box",
        "Auto picks connected machine, never paused Cloud VM"
    );

    let dev = target(&reply, "cloud-dev");
    assert_eq!(dev["kind"], "cloud");
    assert_eq!(dev["status"], PAUSED_CLOUD_STATUS);
    assert_eq!(dev["paused"], true);
    assert_eq!(dev["cloudRegistryId"], "vm_dev123");
    assert!(dev["room"].is_null());
    assert!(dev["reason"].is_null());

    let stage = target(&reply, "cloud-stage");
    assert_eq!(stage["kind"], "cloud");
    assert_eq!(stage["status"], PAUSED_CLOUD_STATUS);
    assert_eq!(stage["paused"], true);
    assert!(stage.get("cloudRegistryId").is_none());
    assert_eq!(
        stage["reason"], "Moving to this machine requires an SSH connection",
        "ws-only paused Cloud peer stays visible without offering an unwakeable SSH move"
    );

    // Connected rows keep their exact shape without a spurious `paused` flag.
    assert!(target(&reply, "connected-box").get("paused").is_none());

    // When only paused Cloud V3 targets exist, Auto still stays null (strictly user-initiated wake).
    let paused_only = targets(std::slice::from_ref(&paused_link), None, None, None);
    assert!(paused_only["pick"].is_null());
    assert_eq!(
        target(&paused_only, "auto")["reason"],
        "Connect an SSH machine to move this chat automatically"
    );
    assert!(target(&paused_only, "cloud-dev")["reason"].is_null());

    // Paused Cloud V3 source machine is excluded as a destination.
    let self_excluded = targets(&[paused_link], Some("cloud-dev"), None, None);
    let self_ids: Vec<&str> = self_excluded["targets"]
        .as_array()
        .unwrap()
        .iter()
        .map(|t| t["id"].as_str().unwrap())
        .collect();
    assert_eq!(self_ids, ["auto"]);
}

#[test]
fn move_targets_paused_cloud_v3_respects_holds_and_cloud_source_rule() {
    let paused = json!({
        "name": "cloud-held",
        "connected": false,
        "state": "offline",
        "link": "paused",
        "leased": true,
        "cloudRegistryId": "vm_held",
    });
    let mut reg = registry(&["cloud-held"]);
    reg["machines"]["cloud-held"]["hold"] = json!("maintenance");
    let reply = targets(std::slice::from_ref(&paused), None, None, Some(&reg));
    let entry = target(&reply, "cloud-held");
    assert_eq!(entry["kind"], "cloud");
    assert_eq!(entry["status"], PAUSED_CLOUD_STATUS);
    assert!(entry["reason"].as_str().unwrap().contains("maintenance"));

    let from_cloud = targets(&[paused], Some("other-cloud"), Some("cloud"), None);
    assert_eq!(target(&from_cloud, "cloud-held")["reason"], "Move this chat to This Mac first");
}

#[tokio::test]
async fn move_targets_surfaces_paused_cloud_peer_from_live_hub_rows() {
    use crate::write_journal::paused::MachineResume;
    use std::future::Future;
    use std::pin::Pin;
    use std::sync::Arc;

    struct NoopResume;
    impl MachineResume for NoopResume {
        fn resume<'a>(
            &'a self,
            _: &'a str,
        ) -> Pin<Box<dyn Future<Output = std::io::Result<()>> + Send + 'a>> {
            Box::pin(async { Ok(()) })
        }
    }

    let mut cfg = crate::config::Config::default();
    cfg.store.mode = crate::config::StoreMode::Memory;
    cfg.write_journal.enabled = true;
    for name in ["cloud-ssh-paused", "cloud-fs-paused", "offline-ssh"] {
        cfg.peers.insert(
            name.to_owned(),
            crate::config::PeerConfig {
                url: format!("ssh://{name}"),
                token: None,
                peer_token: None,
                link_host: None,
                wireguard: None,
                vm_boundary: false,
                github_broker: false,
                group: None,
            },
        );
    }
    let store = crate::store::open(&cfg.store, std::path::Path::new("/nonexistent")).unwrap();
    let hub = crate::hub::Hub::new(cfg.clone(), store);
    hub.start_saved_peers().await;

    // 1. Saved SSH Cloud VM whose dial error reports host_paused -> Peer::summary emits link=paused.
    let ssh_paused = hub.peer_by_name("cloud-ssh-paused").unwrap();
    ssh_paused.seed_outage(Some(1));
    *ssh_paused.last_error.lock().unwrap() = Some("cloud link refused: host_paused".into());

    // 2. Saved SSH Cloud VM marked paused in Hub::paused_fs -> Hub::peers emits link=paused.
    let fs_paused = hub.peer_by_name("cloud-fs-paused").unwrap();
    fs_paused.seed_outage(Some(1));
    let root = tempfile::tempdir().unwrap();
    hub.pause_machine("cloud-fs-paused", root.path(), Arc::new(NoopResume)).await.unwrap();

    // 3. Leased ws:// Cloud peer whose dial error reports machine is paused -> visible with SSH reason.
    let (lease, _) = crate::peer::lazily(|| {
        hub.lease_peer(
            "cloud-ws-paused",
            "ws://127.0.0.1:1",
            "t".into(),
            None,
            false,
            Some("vm_ws_live".into()),
            &cfg,
        )
    })
    .unwrap();
    let ws_paused = hub.peer_by_name("cloud-ws-paused").unwrap();
    ws_paused.seed_outage(Some(1));
    *ws_paused.last_error.lock().unwrap() = Some("ticket refused: the machine is paused".into());

    // 4. Ordinary offline SSH peer -> stays link=offline and excluded from move_targets.
    let offline = hub.peer_by_name("offline-ssh").unwrap();
    offline.seed_outage(Some(1));
    *offline.last_error.lock().unwrap() = Some("connect timed out after 5s".into());

    let peer_rows = hub.peers();
    let peer_link = |name: &str| {
        peer_rows
            .iter()
            .find(|r| r["name"] == name)
            .and_then(|r| r["link"].as_str())
            .unwrap_or_default()
            .to_owned()
    };
    assert_eq!(peer_link("cloud-ssh-paused"), "paused");
    assert_eq!(peer_link("cloud-fs-paused"), "paused");
    assert_eq!(peer_link("cloud-ws-paused"), "paused");
    assert_eq!(peer_link("offline-ssh"), "offline");

    let reg = json!({
        "machines": {
            "cloud-ssh-paused": {"cloudRegistryId": "vm_ssh_live"},
        }
    });
    let reply = targets(&peer_rows, None, None, Some(&reg));
    let ids: Vec<&str> =
        reply["targets"].as_array().unwrap().iter().map(|t| t["id"].as_str().unwrap()).collect();
    assert!(ids.contains(&"cloud-ssh-paused"), "{reply}");
    assert!(ids.contains(&"cloud-fs-paused"), "{reply}");
    assert!(ids.contains(&"cloud-ws-paused"), "{reply}");
    assert!(!ids.contains(&"offline-ssh"), "{reply}");
    assert!(reply["pick"].is_null());

    // Saved SSH paused peer with authoritative registry cloudRegistryId is selectable and carries the id.
    let ssh_entry = target(&reply, "cloud-ssh-paused");
    assert_eq!(ssh_entry["kind"], "cloud");
    assert_eq!(ssh_entry["paused"], true);
    assert_eq!(ssh_entry["cloudRegistryId"], "vm_ssh_live");
    assert_eq!(ssh_entry["status"], PAUSED_CLOUD_STATUS);
    assert!(ssh_entry["reason"].is_null(), "{ssh_entry}");

    // Saved SSH paused peer without an authoritative cloudRegistryId fails closed (not selectable).
    let fs_entry = target(&reply, "cloud-fs-paused");
    assert_eq!(fs_entry["kind"], "cloud");
    assert_eq!(fs_entry["paused"], true);
    assert!(fs_entry.get("cloudRegistryId").is_none());
    assert_eq!(fs_entry["reason"], "Resume this Cloud machine before moving chats to it");
    let ws_entry = target(&reply, "cloud-ws-paused");
    assert_eq!(ws_entry["kind"], "cloud");
    assert_eq!(ws_entry["paused"], true);
    assert_eq!(ws_entry["cloudRegistryId"], "vm_ws_live");
    assert_eq!(ws_entry["reason"], "Moving to this machine requires an SSH connection");

    hub.end_peer_lease(&lease);
}
