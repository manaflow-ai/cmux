use super::*;

#[test]
fn the_carrier_setting_reads_like_the_mac_daemon() {
    assert_eq!(carrier(None), Carrier::Off, "absent is off");
    assert_eq!(carrier(Some("off")), Carrier::Off);
    assert_eq!(carrier(Some("bogus")), Carrier::Off, "unknown is off");
    assert_eq!(carrier(Some("on")), Carrier::On);
    assert_eq!(carrier(Some(" direct-only ")), Carrier::DirectOnly);
    assert_eq!(carrier(Some("direct_only")), Carrier::DirectOnly);
    assert!(Carrier::On.hints() && Carrier::DirectOnly.hints() && !Carrier::Off.hints());
    assert_eq!(carrier_in_config("{}"), Carrier::Off);
    assert_eq!(carrier_in_config("not json"), Carrier::Off);
    assert_eq!(carrier_in_config(r#"{"transport": {"tailnetCarrier": "off"}}"#), Carrier::Off);
    assert_eq!(
        carrier_in_config("{\n  // chosen in Settings\n  \"transport\": {\"tailnetCarrier\": \"on\",},\n}"),
        Carrier::On
    );
    assert_eq!(carrier_in_config(r#"{"transport": {"tailnetCarrier": "direct-only"}}"#), Carrier::DirectOnly);
}

/// tailscaled's status as the fixture shows it: `desk` (100.64.0.2) has a `CurAddr`
/// (direct), `cafe-box` (100.64.0.3) is active with none (DERP), `office-router`
/// (100.64.0.6) rides a peer relay.
fn fixture_path(ip: std::net::IpAddr) -> Option<cmux_tailnet_local::PeerPath> {
    let json =
        include_bytes!("../../../../../cmux-tui/crates/cmux-tailnet-local/tests/fixtures/status_mixed.json");
    cmux_tailnet_local::parse_status(json, cmux_tailnet_local::Source::Supplied).ok()?.path_hint(ip)
}

#[test]
fn direct_only_keeps_a_direct_tailnet_link_and_drops_a_relayed_one() {
    let at = |ip: &str| Some(std::net::SocketAddr::new(ip.parse().unwrap(), 51820));
    assert!(matches!(fixture_path("100.64.0.2".parse().unwrap()), Some(p) if p.is_direct()));
    assert!(matches!(
        fixture_path("100.64.0.3".parse().unwrap()),
        Some(cmux_tailnet_local::PeerPath::Derp { .. })
    ));
    assert!(keep_accepted(Carrier::DirectOnly, at("100.64.0.2"), fixture_path), "direct is kept");
    assert!(!keep_accepted(Carrier::DirectOnly, at("100.64.0.3"), fixture_path), "DERP is dropped");
    assert!(!keep_accepted(Carrier::DirectOnly, at("100.64.0.6"), fixture_path), "a peer relay is dropped");
    assert!(keep_accepted(Carrier::DirectOnly, at("100.64.0.99"), fixture_path), "an unknown peer is kept");
    assert!(keep_accepted(Carrier::DirectOnly, None, fixture_path), "no path yet is kept");
}

#[test]
fn on_keeps_a_relayed_link_and_off_never_asks_tailscaled() {
    let at = |ip: &str| Some(std::net::SocketAddr::new(ip.parse().unwrap(), 51820));
    assert!(keep_accepted(Carrier::On, at("100.64.0.3"), fixture_path), "on keeps DERP");
    let never = |_: std::net::IpAddr| -> Option<cmux_tailnet_local::PeerPath> {
        panic!("off and on make no LocalAPI call")
    };
    assert!(keep_accepted(Carrier::Off, at("100.64.0.3"), never));
    assert!(keep_accepted(Carrier::On, at("100.64.0.3"), never));
    assert!(keep_accepted(Carrier::DirectOnly, at("192.168.1.5"), never), "a LAN source is not asked about");
}

#[test]
fn the_settings_file_is_where_the_mac_app_keeps_it() {
    use std::ffi::OsString;
    let env = |pairs: &'static [(&'static str, &'static str)]| {
        move |name: &str| pairs.iter().find(|(key, _)| *key == name).map(|(_, value)| OsString::from(value))
    };
    assert_eq!(
        next_config_path(env(&[("CMUX_NEXT_CONFIG_FILE", "~/x.json"), ("HOME", "/h")])),
        std::path::PathBuf::from("/h/x.json")
    );
    let dir = if cfg!(target_os = "macos") { "cmux-next" } else { "cmux" };
    assert_eq!(
        next_config_path(env(&[("HOME", "/h")])),
        std::path::PathBuf::from(format!("/h/.config/{dir}/cmux-next.json"))
    );
}
