use std::sync::Arc;
use std::time::Duration;

use serde_json::{Value, json};

use super::super::tests::{fake, platform};
use super::super::{joined, now_ms};

/// A `GET /v1/machines/credentials` row as the platform sends it (`MachineCredentialListRow`): it has
/// no mesh field, and `wgPublicKey` is the id the hub lists the machine's daemon by.
fn platform_row(platform: &str, revoked: bool) -> Value {
    json!({
        "machineId": "machine_01", "joinTokenId": "join_01", "teamId": "team_01", "label": null,
        "role": null, "createdAt": "2026-10-30T12:00:00.000Z", "lastHeartbeat": null,
        "revoked": revoked, "credentialGeneration": 1, "platform": platform,
        "hostname": "studio.local", "name": "studio", "wgPublicKey": NODE_KEY,
        "mintedBy": "user_abc", "vault": false, "vmHost": false, "parentMachineId": null,
        "slot": null, "online": true,
    })
}

const NODE_KEY: &str = "mVS8z5lKoaFVnHkPXDVWTyIkp0ZB1Cj8DbpsGh+Ib/s=";

#[test]
fn the_platforms_row_names_its_daemon_by_the_node_key() {
    let row = |entry: Value| joined(&entry).unwrap().row(now_ms());
    for platform in ["macos", "linux", "windows"] {
        assert_eq!(row(platform_row(platform, false))["meshPeerId"], NODE_KEY, "{platform}");
    }
    // A browser carries nothing and a revoked machine has left: neither names a daemon.
    assert_eq!(row(platform_row("web", false))["meshPeerId"], Value::Null);
    assert_eq!(row(platform_row("macos", true))["meshPeerId"], Value::Null);
    // A row that names its mesh id keeps it.
    for key in ["meshIdentity", "meshPeerId"] {
        let mut named = platform_row("macos", false);
        named[key] = json!("inst_9");
        assert_eq!(row(named)["meshPeerId"], "inst_9", "{key}");
    }
    // No key: no host name stands in for it.
    let mut bare = platform_row("macos", false);
    bare.as_object_mut().unwrap().remove("wgPublicKey");
    assert_eq!(row(bare)["meshPeerId"], Value::Null);
}

/// A node key has `+`, `/` and `=`: unescaped, the platform reads another id.
#[test]
fn the_mesh_is_asked_for_the_whole_node_key() {
    let (origin, requests) =
        fake(Arc::new(|_: &str| (200, json!({"daemons": [{"daemonId": NODE_KEY}]}).to_string())));
    assert_eq!(platform(&origin).mesh_daemons(NODE_KEY).unwrap(), [NODE_KEY]);
    let request = requests.recv_timeout(Duration::from_secs(5)).unwrap();
    let line = request.lines().next().unwrap();
    assert_eq!(
        line,
        "GET /v1/mesh/sessions?daemonId=mVS8z5lKoaFVnHkPXDVWTyIkp0ZB1Cj8DbpsGh%2BIb%2Fs%3D HTTP/1.1"
    );
}
