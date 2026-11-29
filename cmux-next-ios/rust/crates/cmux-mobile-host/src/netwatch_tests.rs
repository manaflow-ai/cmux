use super::*;

#[test]
fn address_and_interface_messages_are_relevant() {
    // msglen (2), version (1), type (1).
    assert!(relevant(&[0x40, 0, 5, 0xc]));
    assert!(relevant(&[0x40, 0, 5, 0xd]));
    assert!(relevant(&[0x40, 0, 5, 0xe]));
    // RTM_ADD, RTM_MISS: route churn, not a network change.
    assert!(!relevant(&[0x40, 0, 5, 0x1]));
    assert!(!relevant(&[0x40, 0, 5, 0x7]));
    assert!(!relevant(&[0x40, 0]));
}

fn net(interface: &str, address: &str, prefix: u8) -> Network {
    Network { interface: interface.into(), address: address.parse().unwrap(), prefix }
}

/// Leo's wired Mac: Ethernet en0 is primary; Wi-Fi en1 joined too; a
/// Thunderbolt bridge, a VPN utun and AirDrop's awdl0 and llw0 beside.
fn wired_mac() -> Vec<Network> {
    vec![
        net("en0", "192.168.1.20", 24),
        net("en1", "192.168.1.21", 24),
        net("bridge0", "169.254.10.2", 16),
        net("utun3", "100.70.1.2", 32),
        net("awdl0", "fe80::1", 64),
        net("llw0", "fe80::2", 64),
    ]
}

/// One session's direct path to the phone on the LAN, from en0; one on
/// TURN (no plain UDP destination): the relay hop.
fn view(networks: Vec<Network>) -> View {
    View {
        networks,
        primary: Some("192.168.1.20".parse().unwrap()),
        sources: vec!["192.168.1.20".parse().unwrap()],
    }
}

/// One flap of an interface no session uses: it goes away, or comes
/// back with another address, or its link flips.
fn flap(networks: &[Network], step: usize) -> (Vec<Network>, BTreeSet<String>) {
    let names = ["utun3", "awdl0", "llw0", "bridge0", "utun7"];
    let name = names[step % names.len()];
    let mut after: Vec<Network> = networks.iter().filter(|net| net.interface != name).cloned().collect();
    let mut links = BTreeSet::new();
    match step % 3 {
        0 => {}
        1 => after.push(net(name, &format!("100.70.1.{}", 10 + step % 200), 32)),
        _ => {
            after = networks.to_vec();
            links.insert(name.to_owned());
        }
    }
    (after, links)
}

#[test]
fn a_flap_on_an_interface_no_session_uses_resets_nothing() {
    let before = view(wired_mac());
    for step in 0..30 {
        let (networks, links) = flap(&before.networks, step);
        let after = view(networks);
        assert_eq!(resets(&before, &after, &links), None, "step {step}: {links:?}");
    }
}

#[test]
fn a_change_on_an_interface_a_session_uses_resets() {
    let before = view(wired_mac());
    // Ethernet unplugged: the primary moves to Wi-Fi.
    let mut after = view(wired_mac().into_iter().filter(|net| net.interface != "en0").collect());
    after.primary = Some("192.168.1.21".parse().unwrap());
    after.sources = vec!["192.168.1.21".parse().unwrap()];
    assert!(resets(&before, &after, &BTreeSet::new()).is_some());
    // en0 renewed to another address (the primary address moves with it).
    let mut renewed = wired_mac();
    renewed[0] = net("en0", "192.168.1.40", 24);
    let mut after = view(renewed);
    after.primary = Some("192.168.1.40".parse().unwrap());
    assert!(resets(&before, &after, &BTreeSet::new()).is_some());
    // en0 gained a second address, the primary one unchanged.
    let mut more = wired_mac();
    more.push(net("en0", "192.168.1.41", 24));
    assert_eq!(resets(&before, &view(more), &BTreeSet::new()).as_deref(), Some("addresses of en0 changed"));
    // en0's link flapped (same address).
    let links: BTreeSet<String> = ["en0".to_owned()].into();
    assert!(resets(&before, &view(wired_mac()), &links).is_some());
    // A session on the Thunderbolt bridge loses it.
    let mut bridged = view(wired_mac());
    bridged.sources.push("169.254.10.2".parse().unwrap());
    let mut gone = bridged.clone();
    gone.networks.retain(|net| net.interface != "bridge0");
    gone.sources.retain(|ip| ip.to_string() != "169.254.10.2");
    assert_eq!(resets(&bridged, &gone, &BTreeSet::new()).as_deref(), Some("addresses of bridge0 changed"));
    // A session on the VPN's utun sees it change.
    let mut tunneled = view(wired_mac());
    tunneled.sources.push("100.70.1.2".parse().unwrap());
    let mut moved = tunneled.clone();
    moved.networks.retain(|net| net.interface != "utun3");
    moved.networks.push(net("utun3", "100.70.1.9", 32));
    assert!(resets(&tunneled, &moved, &BTreeSet::new()).is_some());
}

#[test]
fn no_network_at_all_resets_on_any_change() {
    let before = View { networks: vec![net("lo0", "127.0.0.1", 8)], ..View::default() };
    let after = View { networks: wired_mac(), ..View::default() };
    assert!(resets(&before, &after, &BTreeSet::new()).is_some());
    assert!(resets(&before, &before, &BTreeSet::new()).is_none());
}

/// Resets per 10 minutes under duress: an unrelated interface flaps every
/// 60-120 s (seeded), with one session direct on the LAN and one on a
/// relay hop (TURN). Before: every settled burst reset every session.
#[test]
fn resets_per_10_min_under_unrelated_flaps() {
    let mut seed: u64 = 0x9e37_79b9_7f4a_7c15;
    let mut next = move || {
        seed ^= seed << 13;
        seed ^= seed >> 7;
        seed ^= seed << 17;
        seed
    };
    let mut at = 0u64;
    let (mut before_resets, mut after_resets) = (0, 0);
    let mut seen = view(wired_mac());
    let mut step = 0;
    loop {
        at += 60 + next() % 61;
        if at > 600 {
            break;
        }
        let (networks, links) = flap(&wired_mac(), step);
        let now = view(networks);
        // Before: `relevant` alone decided, and every burst was relevant.
        before_resets += 1;
        if resets(&seen, &now, &links).is_some() {
            after_resets += 1;
        }
        seen = now;
        step += 1;
    }
    eprintln!(
        "resets per 10 min (unrelated flap every 60-120 s, relay hop): before {before_resets}, after {after_resets}"
    );
    assert!(before_resets >= 5);
    assert_eq!(after_resets, 0);
}

/// Leo's Mac (`scutil --nwi`, 2026-11-22 19:2xZ): Ethernet en7
/// 172.20.21.235 and Wi-Fi en0 172.20.21.236 on one subnet, en7 primary
/// and the one the phone's direct path leaves from, plus utun16.
fn dual_homed() -> View {
    View {
        networks: vec![
            net("en7", "172.20.21.235", 24),
            net("en0", "172.20.21.236", 24),
            net("utun16", "fe80::16", 64),
        ],
        primary: Some("172.20.21.235".parse().unwrap()),
        sources: vec!["172.20.21.235".parse().unwrap()],
    }
}

/// The second interface on the same subnet (Wi-Fi beside Ethernet) and
/// the utun come and go: 0 resets, and the log names what changed.
#[test]
fn dual_homed_mac_resets_nothing_on_its_second_interface_or_utun() {
    let before = dual_homed();
    let without = |name: &str| {
        let mut view = dual_homed();
        view.networks.retain(|net| net.interface != name);
        view
    };
    let renewed = {
        let mut view = without("en0");
        view.networks.push(net("en0", "172.20.21.237", 24));
        view
    };
    let none = BTreeSet::new();
    let en0: BTreeSet<String> = ["en0".to_owned()].into();
    let utun: BTreeSet<String> = ["utun16".to_owned()].into();
    let cases = [
        (without("en0"), &none, "en0 172.20.21.236 -> none"),
        (renewed, &none, "en0 172.20.21.236 -> 172.20.21.237"),
        (dual_homed(), &en0, "en0 link flipped"),
        (without("utun16"), &none, "utun16 fe80::16 -> none"),
        (dual_homed(), &utun, "utun16 link flipped"),
    ];
    for (after, links, logged) in cases {
        assert_eq!(resets(&before, &after, links), None, "{logged}");
        assert_eq!(resets(&after, &before, links), None, "back: {logged}");
        assert_eq!(what_changed(&before, &after, links), vec![logged.to_owned()]);
    }
    // The interface the link uses changing still resets, and says so.
    let unplugged = View {
        primary: Some("172.20.21.236".parse().unwrap()),
        sources: vec!["172.20.21.236".parse().unwrap()],
        ..without("en7")
    };
    assert!(resets(&before, &unplugged, &none).is_some());
    assert_eq!(
        what_changed(&before, &unplugged, &none),
        vec!["primary 172.20.21.235 -> 172.20.21.236".to_owned(), "en7 172.20.21.235 -> none".to_owned()]
    );
    let en7: BTreeSet<String> = ["en7".to_owned()].into();
    assert_eq!(resets(&before, &dual_homed(), &en7).as_deref(), Some("link of en7 changed"));
}

/// Resets per 10 minutes on Leo's dual-homed Mac under duress: en0 or
/// utun16 changes every 60-120 s (seeded), the phone's session direct
/// from en7 and one relay hop. Before: every burst reset.
#[test]
fn dual_homed_resets_per_10_min_under_second_interface_flaps() {
    let mut seed: u64 = 0x2545_f491_4f6c_dd1d;
    let mut next = move || {
        seed ^= seed << 13;
        seed ^= seed >> 7;
        seed ^= seed << 17;
        seed
    };
    let (mut at, mut step) = (0u64, 0usize);
    let (mut before_resets, mut after_resets) = (0, 0);
    let mut seen = dual_homed();
    loop {
        at += 60 + next() % 61;
        if at > 600 {
            break;
        }
        let name = ["en0", "utun16"][step % 2];
        let mut now = dual_homed();
        let mut links = BTreeSet::new();
        match step % 3 {
            0 => now.networks.retain(|net| net.interface != name),
            1 => {}
            _ => {
                links.insert(name.to_owned());
            }
        }
        before_resets += 1;
        if resets(&seen, &now, &links).is_some() {
            after_resets += 1;
        }
        seen = now;
        step += 1;
    }
    eprintln!(
        "dual-homed resets per 10 min (en0/utun16 change every 60-120 s, relay hop): before {before_resets}, after {after_resets}"
    );
    assert!(before_resets >= 5);
    assert_eq!(after_resets, 0);
}

#[test]
fn link_flips_come_from_ifinfo_flags() {
    let message = |flags: i32, index: u16| {
        let mut m = vec![0u8; 112];
        m[3] = 0xe;
        m[8..12].copy_from_slice(&flags.to_ne_bytes());
        m[12..14].copy_from_slice(&index.to_ne_bytes());
        m
    };
    let mut links = Links::default();
    assert_eq!(links.record(&message(0x1 | 0x40 | 0x8000, 4)), None, "first sight");
    assert_eq!(links.record(&message(0x1 | 0x40, 4)), None, "other bits only");
    assert_eq!(links.record(&message(0x1, 4)), Some(4), "not running");
    assert_eq!(links.record(&message(0x1 | 0x40, 4)), Some(4), "running again");
    assert_eq!(links.record(&message(0x1, 5)), None);
    let mut addr = message(0, 4);
    addr[3] = 0xc;
    assert_eq!(links.record(&addr), None, "address messages carry no link state");
}

/// A nightly host log, 2026-11-22: a VM bridge's IPv6 address came and
/// went on bridge0 every 84 s (43 refreshes an hour), and each refresh
/// roamed every live phone link, which then died of its keepalive about
/// 30 s later. With no session on bridge0, neither direction resets; a
/// session that does leave from bridge0 still resets.
#[test]
fn a_vm_bridge_address_coming_and_going_resets_nothing() {
    let before = view(wired_mac());
    let mut after = view(wired_mac());
    after.networks.push(net("bridge0", "fd3b:55e7:c578:637e:86d:660c:a307:f086", 64));
    after.networks.push(net("bridge100", "192.168.64.1", 24));
    assert_eq!(resets(&before, &after, &BTreeSet::new()), None, "address came");
    assert_eq!(resets(&after, &before, &BTreeSet::new()), None, "address went");
    let mut bridged = after.clone();
    bridged.sources.push("192.168.64.1".parse().unwrap());
    let mut gone = before;
    gone.sources = bridged.sources.clone();
    assert!(resets(&bridged, &gone, &BTreeSet::new()).is_some(), "a session on the bridge");
}
