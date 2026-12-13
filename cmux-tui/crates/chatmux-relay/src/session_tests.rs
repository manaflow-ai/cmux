use super::*;

#[test]
fn the_paired_backend_passes_the_egress_gate_and_nothing_else_does() {
    cmux_egress::set_mode(cmux_egress::Mode::Enforce);
    let config = Config {
        backend: "https://relay-session-named-test.org".into(),
        device_id: "device".into(),
        ..Default::default()
    };
    let url = socket_url(&config);
    assert_eq!(url, "wss://relay-session-named-test.org/v2/relays/device/socket");
    assert!(cmux_egress::check("relay-session-named-test.org", "test").is_ok());
    assert!(cmux_egress::check("unrelated-relay-session-test.org", "test").is_err());
}
