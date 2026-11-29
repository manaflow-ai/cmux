#[test]
fn guest_port_rule_opens_one_port_from_guest_veths_only() {
    let r = guest_port_rule(7071);
    assert_eq!(
        r,
        "insert rule inet cmux_vmd input iifname \"vmdh*\" tcp dport 7071 ct state new accept\n"
    );
}

use super::*;

#[test]
fn slot_addresses_are_unique_per_slot() {
    let s = Slot { n: 0 };
    assert_eq!((s.host_ip(), s.ns_ip()), ("10.201.0.1".into(), "10.201.0.2".into()));
    let s = Slot { n: 64 };
    assert_eq!((s.host_ip(), s.ns_ip()), ("10.201.1.1".into(), "10.201.1.2".into()));
    let s = Slot { n: MAX_SLOT };
    assert_eq!(s.ns_ip(), "10.201.255.254");
    assert_eq!(s.host_ip6(), "fd01:cafe:3fff::1");
    assert!(s.host_if().len() <= 15);
}

#[test]
fn allow_rules_split_families_and_refuse_injection() {
    let rules =
        egress_rules(&Egress::Allow { cidrs: vec!["1.2.3.0/24".into(), "2001:db8::/32".into()] })
            .unwrap();
    assert!(rules.contains("ip daddr { 1.2.3.0/24 } accept"), "{rules}");
    assert!(rules.contains("ip6 daddr { 2001:db8::/32 } accept"), "{rules}");
    assert!(rules.ends_with("drop"));
    assert!(Egress::Allow { cidrs: vec!["1.2.3.4; flush ruleset".into()] }.validate().is_err());
    assert!(Egress::Allow { cidrs: vec!["1.2.3.4/33".into()] }.validate().is_err());
}

#[test]
fn internet_blocks_v6_ranges_that_reach_private_v4() {
    let rules = egress_rules(&Egress::Internet).unwrap();
    let v6 = rules.lines().find(|l| l.contains("ip6 daddr")).unwrap_or_default();
    // Loopback and unspecified (in ::/96), mapped, NAT64, Teredo, 6to4, ULA, link-local, multicast.
    for prefix in [
        "::/96",
        "::ffff:0:0/96",
        "64:ff9b::/96",
        "64:ff9b:1::/48",
        "2001::/32",
        "2002::/16",
        "fc00::/7",
        "fe80::/10",
        "ff00::/8",
    ] {
        assert!(v6.contains(prefix), "{prefix} missing from {v6}");
    }
    assert!(v6.trim_end().ends_with("drop"), "{v6}");
    assert!(rules.ends_with("accept"), "{rules}");
}

#[test]
fn allow_lists_never_reach_blocked_ranges() {
    let rules = egress_rules(&Egress::Allow {
        cidrs: vec!["169.254.169.254/32".into(), "fd00::/8".into()],
    })
    .unwrap();
    let block4 = rules.find("ip daddr { 0.0.0.0/8").expect("v4 block first");
    let block6 = rules.find("ip6 daddr { ::/96").expect("v6 block first");
    let allow4 = rules.find("ip daddr { 169.254.169.254/32 } accept").unwrap();
    let allow6 = rules.find("ip6 daddr { fd00::/8 } accept").unwrap();
    assert!(block4 < allow4 && block6 < allow6, "{rules}");
    assert!(rules.contains("169.254.0.0/16") && rules.contains("fc00::/7"), "{rules}");
}

#[test]
fn a_slot_chain_drops_every_source_but_its_namespace() {
    let slot = Slot { n: 5 };
    for egress in [Egress::None, Egress::Internet, Egress::Allow { cidrs: vec!["1.2.3.4".into()] }]
    {
        let rules = slot_rules(&slot, &egress).unwrap();
        let mut lines = rules.lines().map(str::trim);
        assert_eq!(lines.next(), Some("ip saddr != 10.201.0.22 drop"), "{rules}");
        assert_eq!(lines.next(), Some("ip6 saddr != fd01:cafe:5::2 drop"), "{rules}");
    }
}

#[test]
fn default_egress_is_none() {
    assert_eq!(Egress::default(), Egress::None);
    assert_eq!(egress_rules(&Egress::None).unwrap(), "drop");
}
