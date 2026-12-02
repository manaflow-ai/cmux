use super::*;

#[test]
fn the_hub_is_a_braid_carrier_on_the_direct_rung() {
    let rung = LocalHubRung { device_id: "phone" };
    assert_eq!(rung.kind(), CarrierKind::LocalHub);
    assert!(!rung.kind().needs_internet());
    // A link-local address keeps its scope through the endpoint.
    let scoped: SocketAddr = "[fe80::1%3]:50000".parse().unwrap();
    let endpoint = hub_endpoint(&scoped);
    assert_eq!(endpoint.kind, CarrierKind::LocalHub);
    assert_eq!(endpoint.address.parse::<SocketAddr>().unwrap(), scoped);
    assert_eq!(endpoint.port(), Some(50000));
    let policy = hub_race_policy(3);
    assert_eq!((policy.stagger, policy.max_attempts, policy.max_in_flight), (ATTEMPT_DELAY, 3, 3));
    assert_eq!(policy.attempt_timeout, HUB_CONNECT_WAIT);
    assert_eq!(policy.last_attempt_timeout, HUB_CONNECT_WAIT);
}

#[test]
fn a_hub_failure_survives_the_carrier_error() {
    let io = std::io::Error::other(SignalingError::Unauthorized);
    assert!(matches!(signaling_error(io), SignalingError::Unauthorized));
    let timed_out = std::io::Error::new(std::io::ErrorKind::TimedOut, "no answer within 3000 ms");
    assert!(matches!(signaling_error(timed_out), SignalingError::Connect(m) if m.contains("3000")));
}

#[tokio::test]
async fn the_hub_rung_opens_only_hub_endpoints() {
    let rung = LocalHubRung { device_id: "phone" };
    let mut endpoint = hub_endpoint(&"127.0.0.1:9".parse().unwrap());
    endpoint.kind = CarrierKind::WssRelay;
    let error = rung.open(&endpoint).await.err().unwrap();
    assert!(error.to_string().contains("another carrier"), "{error}");
    let garbage =
        Endpoint { kind: CarrierKind::LocalHub, address: "nope".into(), host: "nope".into(), login: None };
    let error = rung.open(&garbage).await.err().unwrap();
    assert!(matches!(signaling_error(error), SignalingError::BadUrl(_)));
}

#[test]
fn txt_round_trips_and_carries_no_secret() {
    let ad = LocalAd { device_id: "mac-1".into(), version: AD_VERSION, tag: Some(key_tag(b"pub")) };
    let txt = ad.txt();
    assert_eq!(txt.iter().map(|(k, _)| k.as_str()).collect::<Vec<_>>(), ["id", "v", "k"]);
    assert_eq!(txt[2].1.len(), 16);
    let back = LocalAd::from_txt(txt.iter().map(|(k, v)| (k.as_str(), v.as_str())));
    assert_eq!(back, Some(ad));
}

#[test]
fn other_versions_and_missing_ids_are_skipped() {
    assert_eq!(LocalAd::from_txt([("id", "m"), ("v", "2")]), None);
    assert_eq!(LocalAd::from_txt([("v", "1")]), None);
    assert!(LocalAd::from_txt([("id", "m")]).is_some());
}

/// Lockstep (P7 13f): a v=2 ad (a newer Mac) against this v=1 browser is
/// skipped, never misread, and never reaches [`LocalPeers`]; a `v` that is
/// not a number is skipped too.
#[test]
fn lockstep_newer_ad_version_is_skipped_by_this_browser() {
    let tag = key_tag(b"pub");
    let newer = [("id", "mac-1"), ("v", "2"), ("k", tag.as_str()), ("h", "2")];
    assert_eq!(LocalAd::from_txt(newer), None);
    assert_eq!(LocalAd::from_txt([("id", "mac-1"), ("v", "two")]), None);
    assert_eq!(LocalAd::from_txt([("id", "mac-1"), ("v", "")]), None);
    assert_eq!(LocalAd::from_txt([("id", "mac-1"), ("v", "0")]), None);
    // What a browse does with what it heard: only the readable ad is a peer.
    let mut peers = LocalPeers::default();
    let now = Instant::now();
    for txt in [vec![("id", "mac-2"), ("v", "2")], vec![("id", "mac-1"), ("v", "1")]] {
        if let Some(ad) = LocalAd::from_txt(txt) {
            peers.observe(ad, vec!["10.0.0.2:9".parse().unwrap()], now);
        }
    }
    assert!(peers.addresses("mac-2", None, now).is_empty());
    assert_eq!(peers.addresses("mac-1", None, now).len(), 1);
}

/// Lockstep (P7 13f): a v=1 ad from a newer Mac with keys this side does
/// not know reads as the ad it knows; an ad with no `v` (the first ads)
/// is version 1; and this side's ad is what a v=1 reader expects.
#[test]
fn lockstep_unknown_keys_and_missing_version_read_as_v1() {
    let tag = key_tag(b"pub");
    let with_more = [("id", "mac-1"), ("future", "x"), ("v", "1"), ("k", tag.as_str()), ("flag", "")];
    let ad = LocalAd::from_txt(with_more).unwrap();
    assert_eq!(ad, LocalAd { device_id: "mac-1".into(), version: 1, tag: Some(tag.clone()) });
    assert_eq!(LocalAd::from_txt([("id", "mac-1")]).unwrap().version, AD_VERSION);
    let ours = LocalAd { device_id: "mac-1".into(), version: AD_VERSION, tag: Some(tag) }.txt();
    assert!(ours.contains(&("v".to_owned(), "1".to_owned())), "{ours:?}");
}

#[test]
fn tag_filters_only_when_both_sides_know_one() {
    let ad = LocalAd { device_id: "m".into(), version: 1, tag: Some(key_tag(b"a")) };
    assert!(ad.matches("m", Some(&key_tag(b"a"))));
    assert!(!ad.matches("m", Some(&key_tag(b"b"))));
    assert!(ad.matches("m", None));
    assert!(!ad.matches("n", None));
}

#[test]
fn lan_addresses_come_first() {
    let order = ordered(vec![
        "[fe80::1%4]:7".parse().unwrap(),
        "8.8.8.8:7".parse().unwrap(),
        "192.168.1.4:7".parse().unwrap(),
        "127.0.0.1:7".parse().unwrap(),
    ]);
    let want = |s: &str| s.parse::<SocketAddr>().unwrap();
    assert_eq!(order[0], want("192.168.1.4:7"));
    assert_eq!(order[1], want("[fe80::1%4]:7"));
    assert_eq!(order[3], want("127.0.0.1:7"));
    assert_eq!(hub_url(&order[1]), "ws://[fe80::1%254]:7");
}

#[test]
fn ads_expire() {
    let mut peers = LocalPeers::default();
    let t0 = Instant::now();
    let ad = LocalAd { device_id: "m".into(), version: 1, tag: None };
    peers.observe(ad, vec!["10.0.0.2:9".parse().unwrap()], t0);
    assert_eq!(peers.addresses("m", None, t0).len(), 1);
    assert!(peers.addresses("m", None, t0 + AD_TTL).is_empty());
    peers.remove("m");
    assert!(peers.live(t0).is_empty());
}
