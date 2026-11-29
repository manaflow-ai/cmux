use super::*;

fn txt(pairs: &[(&str, &str)]) -> Vec<LocalTxt> {
    pairs.iter().map(|(k, v)| LocalTxt { key: (*k).into(), value: (*v).into() }).collect()
}

/// The ads and pins are one process-wide table: the tests that read or change it take turns.
static TABLE: Mutex<()> = Mutex::new(());
fn table() -> std::sync::MutexGuard<'static, ()> {
    TABLE.lock().unwrap_or_else(PoisonError::into_inner)
}

#[test]
fn endpoints_parse_with_and_without_scope() {
    assert_eq!(parse_endpoint("192.168.1.5", 7).unwrap().to_string(), "192.168.1.5:7");
    assert_eq!(parse_endpoint("fe80::1%4", 7).unwrap().to_string(), "[fe80::1%4]:7");
    assert_eq!(parse_endpoint("[fd00::2]", 7).unwrap().to_string(), "[fd00::2]:7");
    assert!(parse_endpoint("fe80::1", 7).is_none(), "link-local needs its scope");
    assert!(parse_endpoint("fe80::1%nosuchif0", 7).is_none());
    assert!(parse_endpoint("mac.local", 7).is_none());
}

#[test]
fn a_found_ad_is_nearby_only_for_its_mac_and_key() {
    let _table = table();
    let tag = local::key_tag(b"mac-key");
    let ad = txt(&[("id", "mac-A"), ("v", "1"), ("k", &tag)]);
    let here = vec![LocalEndpoint { host: "10.0.0.9".into(), port: 4000 }];
    assert!(!local_link_observe("junk".into(), txt(&[("x", "y")]), here.clone()));
    assert!(!local_link_observe("noaddr".into(), ad.clone(), vec![]));
    assert!(local_link_observe("Mac A".into(), ad.clone(), here));
    // Not paired yet: an ad naming the Mac with nothing to check it against is not dialed.
    assert!(!local_link_nearby("mac-A".into()));
    local_link_pair("mac-A".into(), Some(b"mac-key".to_vec()));
    assert!(local_link_nearby("mac-A".into()));
    assert!(!local_link_nearby("mac-B".into()));
    // Paired with another key: the ad is somebody else's.
    local_link_pair("mac-A".into(), Some(b"other-key".to_vec()));
    assert!(!local_link_nearby("mac-A".into()));
    // The phone hands over its pin as it stored it (MacPins: lowercase id, lowercase hex);
    // case on either side still names the same Mac and key.
    local_link_pair("MAC-a".into(), Some(b"MAC-KEY".to_vec()));
    assert!(local_link_nearby("mac-A".into()));
    local_link_pair("mac-A".into(), Some(b"mac-key".to_vec()));
    assert!(local_link_nearby("mac-A".into()));
    assert!(local_link_matches(ad.clone(), "mac-A".into(), Some(b"mac-key".to_vec())));
    assert!(!local_link_matches(ad, "mac-A".into(), Some(b"other-key".to_vec())));
    local_link_remove("Mac A".into());
    assert!(!local_link_nearby("mac-A".into()));
    local_link_pair("mac-A".into(), None);
}

#[test]
fn only_a_paired_macs_ad_is_resolved_and_only_once_while_live() {
    let _table = table();
    let tag = local::key_tag(b"mac-key");
    let ad = txt(&[("id", "mac-R"), ("v", "1"), ("k", &tag)]);
    let here = vec![LocalEndpoint { host: "10.0.0.7".into(), port: 4000 }];
    // Not paired: somebody else's Mac, never connected to.
    assert!(!local_link_wants_resolve("Mac R".into(), ad.clone()));
    assert!(!local_link_wants_resolve("junk".into(), txt(&[("x", "y")])));
    local_link_pair("mac-R".into(), Some(b"other-key".to_vec()));
    assert!(!local_link_wants_resolve("Mac R".into(), ad.clone()), "an ad with another key's tag");
    local_link_pair("MAC-R".into(), Some(b"mac-key".to_vec()));
    assert!(local_link_wants_resolve("Mac R".into(), ad.clone()));
    assert!(local_link_observe("Mac R".into(), ad.clone(), here));
    // A TXT refresh of the same live ad: nothing to resolve.
    assert!(!local_link_wants_resolve("Mac R".into(), ad.clone()));
    local_link_remove("Mac R".into());
    assert!(local_link_wants_resolve("Mac R".into(), ad));
    local_link_pair("mac-R".into(), None);
}

#[test]
fn a_network_change_forgets_every_ad() {
    let _table = table();
    let tag = local::key_tag(b"roam-key");
    let ad = txt(&[("id", "mac-roam"), ("v", "1"), ("k", &tag)]);
    let here = vec![LocalEndpoint { host: "10.0.0.9".into(), port: 4000 }];
    local_link_pair("mac-roam".into(), Some(b"roam-key".to_vec()));
    assert!(local_link_observe("Mac Roam".into(), ad.clone(), here.clone()));
    assert!(local_link_nearby("mac-roam".into()));
    local_link_forget_all();
    assert!(!local_link_nearby("mac-roam".into()), "a dial must not wait on the old LAN's hub");
    // The browser re-reports a live one.
    assert!(local_link_observe("Mac Roam".into(), ad, here));
    assert!(local_link_nearby("mac-roam".into()));
    local_link_remove("Mac Roam".into());
    local_link_pair("mac-roam".into(), None);
}
