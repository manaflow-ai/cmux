use super::*;

const NOW: u64 = 1_800_000_000_000;

fn offer(device: &str, user: &str, at_ms: u64) -> PeerRelayOffer {
    PeerRelayOffer {
        device_id: device.into(),
        user_id: user.into(),
        url: format!("https://{device}.example/v1/relay"),
        at_ms,
        ..Default::default()
    }
}

#[test]
fn off_by_default_keeps_the_pop() {
    set_enabled(None);
    if std::env::var(SWITCH_ENV).is_ok_and(|v| v.trim() == "1") {
        return;
    }
    let vm = offer("vm", "u1", NOW);
    let c = [PeerCandidate { offer: &vm, a_ms: 5, b_ms: 5 }];
    assert_eq!(choose("u1", "phone", "mac", 120, 120, &c, NOW), RelayChoice::Pop);
}

#[test]
fn a_clearly_nearer_same_user_peer_wins() {
    let vm = offer("vm", "u1", NOW);
    let c = [PeerCandidate { offer: &vm, a_ms: 12, b_ms: 8 }];
    assert_eq!(
        choose_on("u1", "phone", "mac", 60, 60, &c, NOW),
        RelayChoice::Peer { device_id: "vm".into(), url: vm.url.clone() }
    );
}

#[test]
fn another_users_peer_is_never_used() {
    let vm = offer("vm", "u2", NOW);
    let c = [PeerCandidate { offer: &vm, a_ms: 1, b_ms: 1 }];
    assert_eq!(choose_on("u1", "phone", "mac", 60, 60, &c, NOW), RelayChoice::Pop);
}

#[test]
fn an_end_is_not_its_own_relay() {
    let mac = offer("mac", "u1", NOW);
    let c = [PeerCandidate { offer: &mac, a_ms: 10, b_ms: 0 }];
    assert_eq!(choose_on("u1", "phone", "mac", 60, 60, &c, NOW), RelayChoice::Pop);
}

#[test]
fn a_stale_offer_is_not_used() {
    let vm = offer("vm", "u1", NOW - OFFER_TTL_MS - 1);
    let c = [PeerCandidate { offer: &vm, a_ms: 5, b_ms: 5 }];
    assert_eq!(choose_on("u1", "phone", "mac", 60, 60, &c, NOW), RelayChoice::Pop);
}

#[test]
fn a_peer_inside_the_margin_keeps_the_pop() {
    // PoP path 100 ms: a peer must be at most 80 ms (20 %); 85 ms is not enough.
    let vm = offer("vm", "u1", NOW);
    let c = [PeerCandidate { offer: &vm, a_ms: 45, b_ms: 40 }];
    assert_eq!(choose_on("u1", "phone", "mac", 50, 50, &c, NOW), RelayChoice::Pop);
    // A near PoP (8 ms path): the 10 ms floor keeps it even against a 1 ms peer.
    let c = [PeerCandidate { offer: &vm, a_ms: 1, b_ms: 0 }];
    assert_eq!(choose_on("u1", "phone", "mac", 4, 4, &c, NOW), RelayChoice::Pop);
}

#[test]
fn the_nearest_of_several_peers_wins() {
    let vm = offer("vm", "u1", NOW);
    let mini = offer("mini", "u1", NOW);
    let c =
        [PeerCandidate { offer: &vm, a_ms: 30, b_ms: 30 }, PeerCandidate { offer: &mini, a_ms: 10, b_ms: 6 }];
    assert!(matches!(
        choose_on("u1", "phone", "mac", 80, 80, &c, NOW),
        RelayChoice::Peer { device_id, .. } if device_id == "mini"
    ));
}

#[test]
fn the_offer_round_trips_as_camel_case_json() {
    let vm = offer("vm", "u1", NOW);
    let json = serde_json::to_string(&vm).unwrap();
    assert!(json.contains("\"deviceId\":\"vm\"") && json.contains("\"atMs\":"));
    assert_eq!(serde_json::from_str::<PeerRelayOffer>(&json).unwrap(), vm);
}
