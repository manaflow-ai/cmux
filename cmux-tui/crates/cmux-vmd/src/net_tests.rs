/// Every chain in the scripts this module feeds nft has a name a real nft parsed: a keyword
/// (`fwd`, `dup`, `queue`, ...) as a chain name fails the whole script on a real host, which
/// unit tests without nft never see (the real-VM drill did, #67658).
#[test]
fn nft_chain_names_are_ones_nft_parses() {
    const PARSED_ON_A_REAL_HOST: &[&str] =
        &["forward", "input", "output", "postrouting", "post"];
    for script in [host_table(&all_limits()), ns_table("vmdg1", "10.201.0.6", "fd01:cafe:1::2")]
    {
        for name in script.lines().filter_map(|l| l.trim().strip_prefix("chain ")) {
            let name = name.trim_end_matches(" {").trim();
            assert!(PARSED_ON_A_REAL_HOST.contains(&name), "chain {name:?} in:\n{script}");
        }
    }
}

#[test]
fn guest_port_rule_opens_one_port_from_guest_veths_only() {
    let r = guest_port_rule(7071);
    assert_eq!(
        r,
        "insert rule inet cmux_vmd input index 1 iifname \"vmdh*\" tcp dport 7071 ct state new accept\n"
    );
}

use super::*;

/// `nft -c` (parse and check, no change) on `script` in a throwaway user and network
/// namespace, so it needs no root. `None` where this machine has no `unshare` or `nft`.
fn nft_check(script: &str) -> Option<Result<(), String>> {
    let out = Command::new("unshare")
        .args([
            "-rn",
            "sh",
            "-c",
            "command -v nft >/dev/null || exit 99; printf %s \"$1\" | nft -c -f -",
            "sh",
            script,
        ])
        .output()
        .ok()?;
    match out.status.code() {
        Some(0) => Some(Ok(())),
        Some(99) => None,
        // unshare itself refused (no user namespaces here).
        _ if out.stderr.starts_with(b"unshare:") => None,
        _ => Some(Err(String::from_utf8_lossy(&out.stderr).into_owned())),
    }
}

/// Every whole script cmux-vmd hands nft parses: a chain named after an nft keyword
/// (`fwd`) once failed every machine's setup, and only a root test on real nftables saw it.
#[test]
fn nft_scripts_parse() {
    let slot = Slot { n: 5 };
    for (name, script) in [
        ("host table, limits off", host_table(&Limits::default())),
        ("host table, every limit", host_table(&all_limits())),
        ("namespace table", ns_table(&slot.ns_if(), &slot.ns_ip(), &slot.ns_ip6())),
    ] {
        match nft_check(&script) {
            None => return eprintln!("nft_scripts_parse: skipped, no unshare or nft here"),
            Some(Err(e)) => panic!("{name} does not parse:\n{e}\n{script}"),
            Some(Ok(())) => {}
        }
    }
}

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
    let rules = egress_rules(
        &Slot { n: 1 },
        &Egress::Allow { cidrs: vec!["1.2.3.0/24".into(), "2001:db8::/32".into()] },
        &Limits::default(),
    )
    .unwrap();
    assert!(rules.contains("ip daddr { 1.2.3.0/24 } accept"), "{rules}");
    assert!(rules.contains("ip6 daddr { 2001:db8::/32 } accept"), "{rules}");
    assert!(rules.ends_with("drop"));
    assert!(Egress::Allow { cidrs: vec!["1.2.3.4; flush ruleset".into()] }.validate().is_err());
    assert!(Egress::Allow { cidrs: vec!["1.2.3.4/33".into()] }.validate().is_err());
}

#[test]
fn internet_blocks_v6_ranges_that_reach_private_v4() {
    let rules = egress_rules(&Slot { n: 1 }, &Egress::Internet, &Limits::default()).unwrap();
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
fn edge_path_is_the_slots_own() {
    let s = Slot { n: 64 };
    assert_eq!(
        edge_input_rule(&s),
        format!(
            "ip saddr 10.201.1.2 ip daddr 10.201.1.1 tcp dport {} accept",
            crate::edge::EDGE_PORT
        )
    );
    let ns = edge_ns_table(&s);
    assert!(ns.contains("iifname \"tap0\" ip saddr 172.16.0.2 ip daddr 172.16.0.1 tcp dport 443 dnat ip to 10.201.1.1:15443"), "{ns}");
    // The host table admits slot traffic to the host only through the edge map, then drops.
    let host = host_table(&Limits::default());
    let edge = host.find("vmap @edge_in").unwrap();
    let drop = host[edge..].find("iifname \"vmdh*\" drop").unwrap();
    assert!(drop > 0);
}

#[test]
fn allow_lists_never_reach_blocked_ranges() {
    let rules = egress_rules(
        &Slot { n: 1 },
        &Egress::Allow { cidrs: vec!["169.254.169.254/32".into(), "fd00::/8".into()] },
        &Limits::default(),
    )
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
    for egress in
        [Egress::None, Egress::Internet, Egress::Allow { cidrs: vec!["1.2.3.4".into()] }]
    {
        let rules = slot_rules(&slot, &egress, &all_limits()).unwrap();
        let mut lines = rules.lines().map(str::trim);
        assert_eq!(lines.next(), Some("ip saddr != 10.201.0.22 drop"), "{rules}");
        assert_eq!(lines.next(), Some("ip6 saddr != fd01:cafe:5::2 drop"), "{rules}");
    }
}

#[test]
fn default_egress_is_none() {
    assert_eq!(Egress::default(), Egress::None);
    assert_eq!(
        egress_rules(&Slot { n: 1 }, &Egress::None, &Limits::default()).unwrap(),
        "drop"
    );
    assert!(!Limits::default().any());
}

fn all_limits() -> Limits {
    Limits {
        block_smtp: true,
        new_conns_per_sec: 50,
        egress_mbit: 100,
        egress_pool: vec!["198.51.100.7".parse().unwrap(), "198.51.100.8".parse().unwrap()],
    }
}

#[test]
fn limits_come_before_the_allow_rules_and_count_per_slot() {
    let slot = Slot { n: 7 };
    let rules = egress_rules(&slot, &Egress::Internet, &all_limits()).unwrap();
    let lines: Vec<&str> = rules.lines().map(str::trim).collect();
    assert_eq!(lines[0], "tcp dport 25 counter name abuse_smtp_m7 drop");
    assert_eq!(
        lines[1],
        "ct state new limit rate over 50/second burst 100 packets counter name abuse_rate_m7 drop"
    );
    assert!(lines[2].starts_with("ip daddr"), "{rules}");
    // A slot that reaches nothing gets no limit rules (it drops everything anyway).
    assert_eq!(egress_rules(&slot, &Egress::None, &all_limits()).unwrap(), "drop");
    assert_eq!(
        shape_rule(&slot, &all_limits()).unwrap(),
        "limit rate over 12500 kbytes/second burst 12500 kbytes counter name abuse_bw_m7 drop"
    );
    assert!(shape_rule(&slot, &Limits::default()).is_none());
}

#[test]
fn pool_addresses_spread_by_slot() {
    let l = all_limits();
    assert_eq!(l.egress_ip(&Slot { n: 0 }).unwrap().to_string(), "198.51.100.7");
    assert_eq!(l.egress_ip(&Slot { n: 3 }).unwrap().to_string(), "198.51.100.8");
    assert!(Limits::default().egress_ip(&Slot { n: 3 }).is_none());
    assert!(host_table(&l).contains("snat ip to ip saddr map @pool4"));
    assert!(!host_table(&Limits::default()).contains("snat"));
}

#[test]
fn quarantine_drops_before_established_flows_pass() {
    let t = host_table(&Limits::default());
    let at = |needle: &str| t.find(needle).unwrap_or_else(|| panic!("{needle} missing:\n{t}"));
    assert!(at("iifname @quarantined drop") < at("ct state established,related accept"));
    assert!(at("iifname vmap @shape") < at("ct state established,related accept"));
    // The host's own connections into a quarantined machine (the front door) too.
    let output = &t[at("chain output")..];
    assert!(output.contains("oifname @quarantined drop"), "{t}");
}

#[test]
fn counters_parse_by_slot_and_kind() {
    let json = br#"{"nftables":[{"metainfo":{"version":"1.0.9"}},
            {"counter":{"family":"inet","name":"abuse_smtp_m3","table":"cmux_vmd","packets":4,"bytes":240}},
            {"counter":{"family":"inet","name":"abuse_bw_m3","table":"cmux_vmd","packets":9,"bytes":9000}},
            {"counter":{"family":"inet","name":"abuse_rate_m12","table":"cmux_vmd","packets":2,"bytes":120}},
            {"counter":{"family":"inet","name":"other","table":"cmux_vmd","packets":1,"bytes":1}}]}"#;
    let c = parse_counters(json).unwrap();
    assert_eq!(
        c[&3],
        AbuseCounts { smtp_packets: 4, rate_packets: 0, bw_packets: 9, bw_bytes: 9000 }
    );
    assert_eq!(c[&12].rate_packets, 2);
    assert_eq!(c.len(), 2);
}
