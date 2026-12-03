use super::*;

fn s(v: &[&str]) -> Vec<String> {
    v.iter().map(|x| (*x).to_owned()).collect()
}

#[test]
fn parses_hosts_tokens_and_classes() {
    let a = parse(s(&[
        "place",
        "2x4",
        "--host",
        "h1=https://h1.example:7070/",
        "--host",
        "h2=http://10.0.0.2:7070@/etc/t",
        "--token-file",
        "/t",
        "--class",
        "4x8",
        "--min-spare",
        "2",
    ]))
    .unwrap();
    assert_eq!(a.place_class.unwrap().name, "2x4");
    assert_eq!(a.hosts[0], ("h1".into(), "https://h1.example:7070".into(), None));
    assert_eq!(a.hosts[1], ("h2".into(), "http://10.0.0.2:7070".into(), Some("/etc/t".into())));
    assert_eq!(a.classes.len(), 1);
    assert_eq!(a.min_spare, 2);
    let f = parse(s(&["fill", "--capacity-file", "x.json"])).unwrap();
    assert_eq!(f.classes, Class::defaults());
    assert!(parse(s(&["fill"])).is_err());
    assert!(parse(s(&["place", "big", "--capacity-file", "x"])).is_err());
    assert!(parse(s(&["grow"])).is_err());
    // `scale` needs its state file; --apply is a switch.
    assert!(parse(s(&["scale", "2x4", "--capacity-file", "x"])).is_err());
    let sc = parse(s(&[
        "scale",
        "2x4",
        "--capacity-file",
        "x",
        "--apply",
        "--state",
        "/s",
        "--want",
        "12",
        "--max-hosts",
        "4",
        "--idle-grace-s",
        "60",
    ]))
    .unwrap();
    assert!(sc.apply);
    assert_eq!((sc.want, sc.scale.max_hosts, sc.scale.idle_grace_ms), (12, 4, 60_000));
    // Reports need a ledger and a host, and nothing else.
    let r = parse(s(&["refused", "h1", "--ledger", "/l", "--reason", "429", "--start-id", "x"]))
        .unwrap();
    assert_eq!((r.report_host.as_deref(), r.reason.as_deref()), (Some("h1"), Some("429")));
    assert!(parse(s(&["started", "h1"])).is_err());
    assert!(parse(s(&["started"])).is_err());
    // A ledger turns steering on at the default line; --steer-pct sets it, 0 turns it off.
    assert_eq!(steer_pct(&f), None);
    let l = parse(s(&["fill", "--capacity-file", "x", "--ledger", "/l"])).unwrap();
    assert_eq!(steer_pct(&l), Some(place::DEFAULT_STEER_PCT));
    let off =
        parse(s(&["fill", "--capacity-file", "x", "--ledger", "/l", "--steer-pct", "0"])).unwrap();
    assert_eq!(steer_pct(&off), None);
}

#[tokio::test]
async fn parallel_places_through_one_ledger_spread_and_learn() {
    let dir = std::env::temp_dir().join(format!("vmd-ledger-test-{}", std::process::id()));
    std::fs::create_dir_all(&dir).unwrap();
    let caps = dir.join("caps.json");
    let ledger = dir.join("ledger.json");
    let hosts = vec![live("a", 64, 0), live("b", 56, 0)];
    std::fs::write(&caps, serde_json::to_string(&hosts).unwrap()).unwrap();
    let place_args = |extra: &[&str]| {
        let mut v = s(&["place", "2x4", "--capacity-file"]);
        v.push(caps.display().to_string());
        v.extend(s(&["--max-age-s", "100000000000", "--ledger"]));
        v.push(ledger.display().to_string());
        v.extend(s(extra));
        v
    };
    for _ in 0..4 {
        run(place_args(&[])).await.unwrap();
    }
    let read = || -> crate::ledger::Ledger {
        serde_json::from_str(&std::fs::read_to_string(&ledger).unwrap()).unwrap()
    };
    let l = read();
    assert_eq!(l.pending.len(), 4);
    // a has 8 GiB more free; the ledger counts its in-flight starts: a, a (tie at 56 GiB, by name), a, then b.
    let order: Vec<&str> = l.pending.iter().map(|p| p.host.as_str()).collect();
    assert_eq!(order, ["a", "a", "a", "b"]);
    let on_a: Vec<String> =
        l.pending.iter().filter(|p| p.host == "a").map(|p| p.id.clone()).collect();
    let mut rep = s(&["refused", "a", "--reason", "429", "--ledger"]);
    rep.push(ledger.display().to_string());
    rep.extend(s(&["--start-id", on_a.last().unwrap()]));
    run(rep).await.unwrap();
    let l = read();
    assert_eq!(l.learned[0].host, "a");
    assert_eq!(l.learned[0].start_limit, u32::try_from(on_a.len() - 1).unwrap().max(1));
    std::fs::remove_dir_all(&dir).unwrap();
}

#[test]
fn capacities_read_one_or_many_and_check_the_schema() {
    let one = serde_json::to_string(&unread("a")).unwrap();
    assert_eq!(parse_capacities(&one).unwrap().len(), 1);
    assert_eq!(parse_capacities(&format!("[{one},{one}]")).unwrap().len(), 2);
    let wrong = one.replace("vmd-capacity/v1", "vmd-capacity/v9");
    assert!(parse_capacities(&wrong).is_err());
}

fn live(name: &str, max_gib: u64, committed_gib: u64) -> HostCapacity {
    HostCapacity {
        accepting: true,
        at_unix_ms: 1,
        mem_total_mib: (max_gib + 2) * 1024,
        reserve_mib: 2048,
        max_mem_mib: max_gib * 1024,
        committed_mib: committed_gib * 1024,
        net_slots_free: 16_000,
        ..unread(name)
    }
}

#[test]
fn the_registry_caps_names_and_holds_hosts() {
    let dir = std::env::temp_dir().join(format!("vmd-fleet-test-{}", std::process::id()));
    std::fs::create_dir_all(&dir).unwrap();
    let block = |enabled: bool| {
        json!({"vmd": {"enabled": enabled, "class": "2vcpu-4gib", "vm_gib": 4, "mem_gib": 126,
            "ci_mem_max_gib": 67, "reserve_gib": 10, "vm_ram_gib": 48, "max_vms": 12}})
    };
    std::fs::write(dir.join("host-a.json"), block(true).to_string()).unwrap();
    std::fs::write(dir.join("host-b.json"), block(false).to_string()).unwrap();
    std::fs::write(dir.join("host-c.json"), block(true).to_string()).unwrap();
    std::fs::write(dir.join("no-vmd.json"), r#"{"name":"no-vmd"}"#).unwrap();
    std::fs::write(dir.join("_order.json"), "[1,2]").unwrap();
    let reg = read_registry(&dir).unwrap();
    std::fs::remove_dir_all(&dir).unwrap();
    assert_eq!(
        reg.iter().map(|(n, _)| n.as_str()).collect::<Vec<_>>(),
        ["host-a", "host-b", "host-c"]
    );
    assert_eq!(Class::parse(reg[0].1.class.as_deref().unwrap()), Class::parse("2x4"));

    // host-a: the daemon thinks it has 124 GiB, the registry leaves 48 for VMs. host-b: disabled.
    // host-c: no live record. stray: live but not in the registry.
    let mut hosts = vec![live("host-a", 124, 8), live("host-b", 124, 0), live("stray", 124, 0)];
    apply_registry(&mut hosts, &reg);
    let a = &hosts[0];
    assert!(a.accepting);
    assert_eq!(a.max_mem_mib, 48 * 1024);
    assert_eq!(a.committed_mib, 8 * 1024);
    assert_eq!(a.slots_free(&Class::parse("2x4").unwrap()), 10);
    assert!(!hosts[1].accepting);
    assert!(!hosts[2].accepting);
    assert_eq!(hosts[3].host, "host-c");
    assert!(!hosts[3].accepting);
    // One accepting host of 12 slots, 2 used: the placer keeps min_spare and places on it.
    let c = Class::parse("2x4").unwrap();
    assert_eq!(
        place::place(&hosts, &c, Policy::default()),
        place::Decision::Place { host: "host-a".into() }
    );
    let f = place::fill(&hosts, &c, Policy::default(), 0);
    assert_eq!((f.slots_total, f.slots_used, f.slots_free, f.hosts_accepting), (12, 2, 10, 1));
}

#[test]
fn registry_files_read_as_one_object_a_map_or_a_list() {
    let b = json!({"enabled": true, "vm_ram_gib": 8});
    let map = json!({"h1": {"vmd": b}, "h2": {"other": 1}});
    assert_eq!(registry_entries(&map, "x").unwrap().len(), 1);
    let list = json!([{"name": "h1", "vmd": b}, {"vmd": b}]);
    assert_eq!(registry_entries(&list, "x").unwrap().len(), 1);
    let one = json!({"vmd": b});
    assert_eq!(registry_entries(&one, "h9").unwrap()[0].0, "h9");
}

#[test]
fn old_records_stop_accepting() {
    let mut h = unread("a");
    h.accepting = true;
    h.at_unix_ms = 1_000;
    let mut fresh = h.clone();
    fresh.host = "b".into();
    fresh.at_unix_ms = 100_000;
    let mut v = vec![h, fresh];
    age_out(&mut v, 130_000, 120);
    assert!(!v[0].accepting);
    assert!(v[1].accepting);
}
