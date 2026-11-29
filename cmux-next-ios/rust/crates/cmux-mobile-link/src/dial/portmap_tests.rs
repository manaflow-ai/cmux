use super::*;

#[test]
fn protocol_words_are_fixed() {
    assert_eq!(protocol_word("pcp"), Some("pcp"));
    assert_eq!(protocol_word("nat-pmp"), Some("nat-pmp"));
    assert_eq!(protocol_word("upnp"), Some("upnp"));
    assert_eq!(protocol_word("<script>"), None);
}

#[test]
fn use_names_the_protocol_and_whether_the_route_is_mapped() {
    let mapped: SocketAddr = "203.0.113.9:41000".parse().unwrap();
    let other: SocketAddr = "203.0.113.9:5000".parse().unwrap();
    assert_eq!(PeerMapped::default().use_by(Some(mapped)), None);
    let peer = PeerMapped { addresses: vec![mapped], protocol: Some("pcp") };
    assert_eq!(peer.use_by(Some(mapped)), Some(PortmapUse { protocol: "pcp", used: true }));
    assert_eq!(peer.use_by(Some(other)), Some(PortmapUse { protocol: "pcp", used: false }));
    assert_eq!(peer.use_by(None), Some(PortmapUse { protocol: "pcp", used: false }));
    let unnamed = PeerMapped { addresses: vec![mapped], protocol: None };
    assert_eq!(unnamed.use_by(Some(mapped)).unwrap().protocol, "unknown");
}
