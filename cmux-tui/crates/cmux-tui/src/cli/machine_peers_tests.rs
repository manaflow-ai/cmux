use serde_json::{Value, json};

use super::merge_peer_rows;

/// hq#11835 row 2: `cmux machine list` showed this machine and the Cloud VMs but not the
/// machines added with `acpmux machine add`, which `cmux chat --on NAME` now takes. They are
/// rows now (`kind: "peer"`). A joined machine with that hostname, or a daemon row of that
/// name, may be another machine: only the hub id makes them one.
#[test]
fn acpmuxs_own_machines_join_the_machine_list() {
    let peers = vec![
        json!({"name": "gcp-agent-lane-3", "carrier": "ssh", "connected": true}),
        json!({"name": "cosmic-gray", "carrier": "ssh", "connected": false}),
        // Joined too, and it said so: the joined row lists it.
        json!({"name": "gcp-agent-lane-6", "hubId": "key-6", "carrier": "ssh", "connected": true}),
        json!({"name": "Box", "carrier": "ssh", "connected": true}),
        json!({"name": "\u{1b}[31m", "connected": true}),
        json!({"connected": true}),
    ];
    let listed = json!([
        {"id": "machine_mac", "name": "local", "origin": "local"},
        {"id": "machine_box", "name": "box", "origin": "ssh"},
        {"kind": "joined", "id": "m_6", "name": "lane six", "meshPeerId": "key-6"},
    ]);
    let merged = merge_peer_rows(listed, &peers);
    let added: Vec<&Value> = merged.as_array().unwrap()[3..].iter().collect();
    let names: Vec<&str> = added.iter().map(|row| row["name"].as_str().unwrap()).collect();
    assert_eq!(names, ["gcp-agent-lane-3", "cosmic-gray", "Box", "[31m"]);
    assert_eq!(
        *added[0],
        json!({"kind": "peer", "id": "gcp-agent-lane-3", "name": "gcp-agent-lane-3",
               "hostname": "gcp-agent-lane-3", "origin": "acpmux", "status": "connected",
               "state": "online", "connectable": true, "carrier": "ssh",
               "target": "gcp-agent-lane-3"})
    );
    assert_eq!(
        (added[1]["status"].as_str(), added[1]["connectable"].as_bool()),
        (Some("offline"), Some(false))
    );
    // `{"items": [...]}` too; anything else is left as it was.
    let merged = merge_peer_rows(json!({"items": []}), &peers[..1]);
    assert_eq!(merged["items"][0]["id"], "gcp-agent-lane-3");
    assert_eq!(merge_peer_rows(json!("x"), &peers), json!("x"));
}

/// A Mac that is up through the hub was in no `cmux machine list` without a cmux credential, and
/// its old ssh entry was there as an offline machine. Each real machine is one row now, live
/// when the hub lists it, joined by its hub id and never by its name.
#[test]
fn a_mac_the_hub_reaches_is_one_live_row() {
    let old = |id: Value| {
        crate::hub_rows::one_row_each(&json!({
            "peers": [
                {"name": "old-studio", "url": "ssh://old-studio", "hubId": id,
                 "connected": false},
                {"name": "studio", "via": "hub", "where": "device", "connected": true},
                {"name": "vm-1", "via": "hub", "where": "cloud", "connected": true},
            ],
            "hubMachines": [{"daemonId": "key-studio", "host": "studio", "where": "device"},
                            {"daemonId": "key-vm", "host": "vm-1", "where": "cloud"}],
        }))
    };
    let local = json!([{"id": "machine_mac", "name": "local", "origin": "local"}]);
    let merged = merge_peer_rows(local.clone(), &old(json!("key-studio")));
    assert_eq!(
        merged.as_array().unwrap()[1..],
        [json!({"kind": "hub", "id": "key-studio", "name": "studio", "hostname": "studio",
                "origin": "acpmux", "status": "connected", "state": "online",
                "connectable": true, "carrier": "hub", "target": "studio",
                "savedAs": ["old-studio"]})],
        "one row; a Cloud machine is the app's row"
    );
    // Nothing proves the old entry is that Mac: both rows stay, each with its own state.
    let merged = merge_peer_rows(local, &old(Value::Null));
    let states: Vec<(&str, &str)> = merged.as_array().unwrap()[1..]
        .iter()
        .map(|row| (row["name"].as_str().unwrap(), row["state"].as_str().unwrap()))
        .collect();
    assert_eq!(states, [("old-studio", "offline"), ("studio", "online")]);
    assert_eq!(
        merged[1]["note"],
        "saved SSH entry; to remove it: cmux device remove peer:old-studio"
    );
    assert!(merged[2].get("note").is_none());
}

/// With the account's list read too, the joined row is that Mac: its hub id is `meshPeerId`. A
/// platform that has not heard from it yet does not make a Mac the hub reaches offline.
#[test]
fn the_accounts_row_of_a_hub_mac_takes_its_live_state() {
    let peers = crate::hub_rows::one_row_each(&json!({
        "peers": [{"name": "studio", "via": "hub", "where": "device", "connected": true},
                  {"name": "gone", "hubId": "key-gone", "connected": false},
                  {"name": "off", "hubId": "key-off", "connected": false}],
        "hubMachines": [{"daemonId": "key-studio", "host": "studio", "where": "device"},
                        {"daemonId": "key-gone", "host": "gone-host", "where": "device"}],
    }));
    let joined = |id: &str, name: &str, key: &str, state: &str| json!({"kind": "joined", "id": id, "name": name, "hostname": name, "meshPeerId": key, "state": state});
    let listed = json!([
        joined("m_1", "studio", "key-studio", "offline"),
        joined("m_2", "gone", "key-gone", "revoked"),
        joined("m_3", "off", "key-off", "offline"),
        joined("m_4", "studio", "key-other", "offline"),
    ]);
    let merged = merge_peer_rows(listed, &peers);
    let rows: Vec<(&str, &str)> = merged
        .as_array()
        .unwrap()
        .iter()
        .map(|row| (row["id"].as_str().unwrap(), row["state"].as_str().unwrap()))
        .collect();
    assert_eq!(
        rows,
        [("m_1", "online"), ("m_2", "revoked"), ("m_3", "offline"), ("m_4", "offline")]
    );
    assert_eq!(merged[1]["savedAs"], json!(["gone"]));
    assert_eq!(merged[2]["savedAs"], json!(["off"]));
}
