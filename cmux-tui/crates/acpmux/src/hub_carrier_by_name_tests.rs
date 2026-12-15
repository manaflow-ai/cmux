#![cfg(acpmux_tests_rest)]

use super::*;

/// `hubByName` is off unless set: a saved `ssh://` peer keeps the paths it had. `config --set
/// hub_by_name=true` turns it on, it round-trips as `hubByName`, and the daemon's slot carries it.
#[test]
fn hub_by_name_stays_off_unless_set() {
    let mut config = crate::config::Config::default();
    assert!(!HubCarrierSlot::for_daemon(&config, None).by_name(), "the default stays off");
    assert!(!serde_json::to_string(&config).unwrap().contains("hubByName"));

    config.set("hub_by_name", "true").unwrap();
    assert!(config.hub_by_name);
    assert!(HubCarrierSlot::for_daemon(&config, None).by_name());
    let json = serde_json::to_string(&config).unwrap();
    assert!(json.contains("\"hubByName\":true"), "{json}");
    let back: crate::config::Config = serde_json::from_str(&json).unwrap();
    assert!(back.hub_by_name);

    config.set("hub-by-name", "off").unwrap();
    assert!(!config.hub_by_name);
    assert!(config.set("hub_by_name", "maybe").is_err());
}

/// With `hubByName` and no carrier yet, a joined daemon's slot is expected and by name, so a
/// saved peer offers the hub path, resolved at the dial; unjoined, nothing changes.
#[test]
fn by_name_needs_the_join() {
    let mut config = crate::config::Config { hub_by_name: true, ..Default::default() };
    let unjoined = HubCarrierSlot::for_daemon(&config, None);
    assert!(unjoined.by_name() && !unjoined.expected(), "no join: no hub path at all");
    config.mesh_relay = Some(crate::mesh_relay_config::MeshRelayConfig {
        credential: Some("join".to_owned()),
        ..serde_json::from_str(r#"{"url":"wss://hub.invalid"}"#).unwrap()
    });
    let joined = HubCarrierSlot::for_daemon(&config, None);
    assert!(joined.by_name() && joined.expected());
}
