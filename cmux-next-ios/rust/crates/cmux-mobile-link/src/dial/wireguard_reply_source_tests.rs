use super::*;

#[test]
fn replies_follow_the_address_the_latest_datagram_arrived_at() {
    let source = ReplySource::default();
    let peer: SocketAddr = "172.20.21.50:40000".parse().unwrap();
    let other: SocketAddr = "172.20.21.51:40000".parse().unwrap();
    let wifi = Ipv4Addr::new(172, 20, 21, 231);
    let wired = Ipv4Addr::new(172, 20, 21, 235);
    let start = Instant::now();
    assert_eq!(source.source_for(peer), None, "an unheard peer has a source");
    source.note(peer, wifi, start);
    source.note(other, wired, start);
    assert_eq!(source.source_for(peer), Some(wifi));
    source.note(peer, wired, start + std::time::Duration::from_millis(500));
    assert_eq!(source.source_for(peer), Some(wired), "a probe to .235 would be answered from .231");
    assert_eq!(source.source_for(other), Some(wired));
    source.note(peer, Ipv4Addr::UNSPECIFIED, start);
    assert_eq!(source.source_for(peer), Some(wired));
    source.forget(peer);
    assert_eq!(source.source_for(peer), None);
}
