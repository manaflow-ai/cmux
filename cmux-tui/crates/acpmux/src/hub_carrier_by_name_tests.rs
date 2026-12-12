#![cfg(acpmux_tests_rest)]

use super::*;

/// `hubByName` is on unless set `false`: a saved `ssh://` peer of a joined daemon takes the hub
/// path by name. `config --set hub_by_name=false` turns it off, it round-trips as `hubByName`,
/// the daemon's slot carries it, and `none` returns to the default.
#[test]
fn hub_by_name_on_unless_false() {
    let mut config = crate::config::Config::default();
    assert!(HubCarrierSlot::for_daemon(&config, None).by_name(), "the default is on");
    assert!(!serde_json::to_string(&config).unwrap().contains("hubByName"));

    config.set("hub_by_name", "false").unwrap();
    assert_eq!(config.hub_by_name, Some(false));
    assert!(!HubCarrierSlot::for_daemon(&config, None).by_name());
    let json = serde_json::to_string(&config).unwrap();
    assert!(json.contains("\"hubByName\":false"), "{json}");
    let back: crate::config::Config = serde_json::from_str(&json).unwrap();
    assert!(!back.hub_by_name_on());

    config.set("hub-by-name", "on").unwrap();
    assert!(config.hub_by_name_on());
    config.set("hub_by_name", "none").unwrap();
    assert_eq!(config.hub_by_name, None);
    assert!(config.hub_by_name_on());
    assert!(config.set("hub_by_name", "maybe").is_err());
}

/// A config written before the default flipped has no `hubByName` key (off was never
/// serialized), so it reads as on.
#[test]
fn old_config_without_the_key_reads_on() {
    let config: crate::config::Config = serde_json::from_str("{}").unwrap();
    assert!(config.hub_by_name.is_none() && config.hub_by_name_on());
}

/// With `hubByName` (the default) and no carrier yet, a joined daemon's slot is expected and by name, so a
/// saved peer offers the hub path, resolved at the dial; unjoined, nothing changes.
#[test]
fn by_name_needs_the_join() {
    let mut config = crate::config::Config::default();
    let unjoined = HubCarrierSlot::for_daemon(&config, None);
    assert!(unjoined.by_name() && !unjoined.expected(), "no join: no hub path at all");
    config.mesh_relay = Some(crate::mesh_relay_config::MeshRelayConfig {
        credential: Some("join".to_owned()),
        ..serde_json::from_str(r#"{"url":"wss://hub.invalid"}"#).unwrap()
    });
    let joined = HubCarrierSlot::for_daemon(&config, None);
    assert!(joined.by_name() && joined.expected());
}
