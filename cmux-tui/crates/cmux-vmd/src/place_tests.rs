use super::*;

const GIB: u64 = 1024;

fn host(name: &str, max_gib: u64, committed_gib: u64) -> HostCapacity {
    HostCapacity {
        schema: CAPACITY_SCHEMA.into(),
        host: name.into(),
        at_unix_ms: 0,
        accepting: true,
        mem_total_mib: max_gib * GIB + 2 * GIB,
        reserve_mib: 2 * GIB,
        max_mem_mib: max_gib * GIB,
        committed_mib: committed_gib * GIB,
        vcpus_total: 96,
        vcpus_committed: 0,
        machines_running: 0,
        machines_paused: 0,
        net_slots_free: 16_000,
        starts_in_flight: 0,
        start_limit: None,
    }
}

fn c24() -> Class {
    Class::parse("2x4").unwrap()
}

#[test]
fn a_record_from_the_daemons_books() {
    let view = serde_json::json!({
        "mem_mib": {"budget": 40960, "resident": 12288, "reserved": 4096, "free": 24576},
        "machines": {"running": 2, "paused_in_memory": 1, "paused_on_disk": 3, "starting": 2},
        "slots": {"total": 16384, "used": 12, "warm": 8},
    });
    // One 4 GiB machine paused in memory is evictable, so the contract counts it free.
    let contract =
        serde_json::json!({"vcpus_free": 92, "mem_mib_free": 28672, "vms": 6, "max_vms": 13});
    let f = HostFacts {
        name: "h".into(),
        accepting: true,
        mem_total_mib: Some(43008),
        threads: 96,
        at_unix_ms: 7,
    };
    let h = HostCapacity::from_books(&view, &contract, &f);
    assert_eq!((h.max_mem_mib, h.committed_mib, h.free_mib()), (40960, 12288, 28672));
    assert_eq!((h.mem_total_mib, h.reserve_mib), (43008, 2048));
    assert_eq!((h.vcpus_total, h.vcpus_committed), (96, 4));
    assert_eq!((h.machines_running, h.machines_paused), (2, 4));
    assert_eq!(h.net_slots_free, 16384 - 12 + 8);
    assert_eq!((h.starts_in_flight, h.start_limit), (2, None));
    assert_eq!(h.slots_free(&c24()), 7);
    // No MemTotal: the budget stands in, and the reserve reads 0 rather than wrapping.
    let h = HostCapacity::from_books(&view, &contract, &HostFacts { mem_total_mib: None, ..f });
    assert_eq!(h.reserve_mib, 0);
    let empty = HostCapacity::from_books(
        &serde_json::json!({}),
        &serde_json::json!({}),
        &HostFacts {
            name: "e".into(),
            accepting: true,
            mem_total_mib: None,
            threads: 0,
            at_unix_ms: 0,
        },
    );
    assert_eq!((empty.max_mem_mib, empty.committed_mib, empty.net_slots_free), (0, 0, 0));
}

#[test]
fn class_parse() {
    assert_eq!(c24(), Class { name: "2x4".into(), vcpus: 2, mem_mib: 4096 });
    assert_eq!(Class::parse("0x4"), None);
    assert_eq!(Class::parse("2x"), None);
    assert_eq!(Class::parse("2-4"), None);
    assert_eq!(Class::defaults().len(), 3);
    assert_eq!(Class::parse("2vcpu-4gib"), Some(c24()));
    assert_eq!(Class::parse("2vcpu-gib"), None);
}

#[test]
fn picks_the_host_with_the_most_free_memory() {
    let hosts = [host("a", 100, 60), host("b", 100, 20), host("c", 100, 40)];
    assert_eq!(place(&hosts, &c24(), Policy::default()), Decision::Place { host: "b".into() });
}

#[test]
fn ties_break_by_name() {
    let hosts = [host("b", 100, 0), host("a", 100, 0)];
    assert_eq!(place(&hosts, &c24(), Policy::default()), Decision::Place { host: "a".into() });
}

#[test]
fn a_held_host_takes_nothing_and_counts_for_nothing() {
    let mut held = host("a", 100, 0);
    held.accepting = false;
    let hosts = [held.clone(), host("b", 100, 50)];
    // b alone: single-host floor, so b still places.
    assert_eq!(place(&hosts, &c24(), Policy::default()), Decision::Place { host: "b".into() });
    let f = fill(&hosts, &c24(), Policy::default(), 7);
    assert_eq!((f.hosts_accepting, f.slots_total, f.n_plus_one), (1, 25, false));
    assert!(matches!(
        place(&[held], &c24(), Policy::default()),
        Decision::Overflow { reason: OverflowReason::NoHosts, .. }
    ));
}

#[test]
fn full_hosts_overflow_to_the_vendor_then_cold_standby() {
    let hosts = [host("a", 8, 6), host("b", 8, 6)];
    match place(&hosts, &c24(), Policy::default()) {
        Decision::Overflow { reason, tiers } => {
            assert_eq!(reason, OverflowReason::Full);
            assert_eq!(tiers, vec!["vendor".to_owned(), "cold-standby".to_owned()]);
        }
        d => panic!("{d:?}"),
    }
}

#[test]
fn one_host_keeps_min_spare_slots() {
    // 3 slots free; the floor is 1, so 2 place and the last is reserve.
    let hosts = [host("a", 12, 0)];
    assert_eq!(placeable(&hosts, &c24(), Policy::default()), 2);
    let f = fill(&hosts, &c24(), Policy::default(), 0);
    assert_eq!((f.slots_free, f.placeable_slots, f.reserve_slots), (3, 2, 1));
    let p = Policy { min_spare: 2, ..Policy::default() };
    assert_eq!(placeable(&hosts, &c24(), p), 1);
    let mut one_left = hosts;
    one_left[0].committed_mib = 8 * GIB;
    assert!(matches!(
        place(&one_left, &c24(), Policy::default()),
        Decision::Overflow { reason: OverflowReason::Reserve, .. }
    ));
}

#[test]
fn n_plus_one_survives_losing_any_host() {
    // Three equal hosts of 10 slots: N+1 leaves room to rehome one host, so at most 20 of 30 are used.
    let hosts = [host("a", 40, 0), host("b", 40, 0), host("c", 40, 0)];
    let n = placeable(&hosts, &c24(), Policy::default());
    assert_eq!(n, 20);
    let f = fill(&hosts, &c24(), Policy::default(), 0);
    assert_eq!((f.slots_total, f.slots_free, f.placeable_slots, f.reserve_slots), (30, 30, 20, 10));
    assert!(f.n_plus_one);
    // After those 20, every host X's committed memory still fits on the other two.
    let mut sim = hosts.to_vec();
    for _ in 0..n {
        let Decision::Place { host } = place(&sim, &c24(), Policy::default()) else { panic!() };
        sim.iter_mut().find(|h| h.host == host).unwrap().committed_mib += 4 * GIB;
    }
    for x in 0..3 {
        let rest: u64 = (0..3).filter(|&y| y != x).map(|y| sim[y].free_mib()).sum();
        assert!(rest >= sim[x].committed_mib, "losing {x} strands machines");
    }
    assert!(matches!(
        place(&sim, &c24(), Policy::default()),
        Decision::Overflow { reason: OverflowReason::Reserve, .. }
    ));
}

#[test]
fn a_big_host_is_its_own_reserve_problem() {
    // One big host and one small one: losing the big one must fit on the small one.
    let hosts = [host("big", 100, 0), host("small", 20, 0)];
    let n = placeable(&hosts, &c24(), Policy::default());
    let f = fill(&hosts, &c24(), Policy::default(), 0);
    assert_eq!(f.placeable_slots, n);
    // At most the small host's 5 slots can be committed on big, and big's commits plus small's must
    // leave the other able to absorb it: n is bounded by 2 * 5 = 10.
    assert!(n <= 10, "{n}");
    assert!(n >= 5, "{n}");
}

#[test]
fn net_slots_bind_too() {
    let mut h = host("a", 100, 0);
    h.net_slots_free = 2;
    assert_eq!(h.slots_free(&c24()), 2);
    assert_eq!(placeable(&[h], &c24(), Policy::default()), 1);
}

#[test]
fn fill_record_shape() {
    let hosts = [host("a", 40, 20), host("b", 40, 0)];
    let f = fill(&hosts, &c24(), Policy::default(), 42);
    let v = serde_json::to_value(&f).unwrap();
    assert_eq!(v["schema"], "vmd-fill/v1");
    assert_eq!(v["class"], "2x4");
    assert_eq!(v["slots_total"], 20);
    assert_eq!(v["slots_used"], 5);
    assert_eq!(v["slots_free"], 15);
    assert_eq!(v["fill_pct"], 25.0);
    assert_eq!(v["hosts"][0]["host"], "a");
    assert_eq!(
        f.reserve_slots + f.placeable_slots,
        f.slots_free,
        "reserve plus placeable is what is free"
    );
    let back: ClassFill = serde_json::from_value(v).unwrap();
    assert_eq!(back, f);
}

#[test]
fn capacity_reads_without_accepting_as_accepting() {
    let mut v = serde_json::to_value(host("a", 10, 0)).unwrap();
    v.as_object_mut().unwrap().remove("accepting");
    let h: HostCapacity = serde_json::from_value(v).unwrap();
    assert!(h.accepting);
}
