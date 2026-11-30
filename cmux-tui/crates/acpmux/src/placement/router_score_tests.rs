use super::*;
use crate::placement::pick_cost_tests::fleet;
use serde_json::json;

fn host(name: &str, live: u64, load: f64, local: bool) -> Candidate {
    Candidate {
        name: name.into(),
        local,
        health: json!({
            "cpus": 16, "load": [load, load, load],
            "ram": {"freeBytes": 40_000_000_000u64, "totalBytes": 64_000_000_000u64},
            "swap": {"usedBytes": 0, "totalBytes": 8_000_000_000u64},
            "disk": {"freeBytes": 200_000_000_000u64}, "liveSessions": live,
            "pressure": {"ok": true, "over": [], "cores": 16}
        }),
        health_at: None,
        via_hub: false,
        unreachable: None,
    }
}

fn lane(cap: u64) -> Value {
    json!({"agent_vm": true, "cloud": {"provider": "freestyle"},
        "lanes": {"max_lanes": cap, "build": true, "reserved_gb": 4, "per_lane_gb": 3,
            "free_gb_floor": 20, "disk_per_lane_gb": 5}})
}

fn registry(names: &[&str], cap: u64) -> Value {
    let machines: serde_json::Map<String, Value> =
        names.iter().map(|n| ((*n).to_owned(), lane(cap))).collect();
    json!({"machines": machines})
}

fn pick(cs: &[Candidate], reg: &Value, work: Work, seed: u64) -> Routed {
    let cell = Cell::build(cs, Some(reg));
    route(&cell, cs, &[], work, None, seed)
}

#[test]
fn hosts_of_one_shape_are_one_class() {
    let (reg, cs) = fleet(500);
    let cell = Cell::build(&cs, Some(&reg));
    assert_eq!(cell.members.len(), 500);
    assert_eq!(
        cell.classes.len(),
        3,
        "{:?}",
        cell.classes.iter().map(|c| &c.0).collect::<Vec<_>>()
    );
}

#[test]
fn a_decision_weighs_a_constant_number_of_hosts() {
    for n in [46, 100, 250, 500] {
        let (reg, cs) = fleet(n);
        for seed in 0..50 {
            let r = pick(&cs, &reg, Work::Agent, seed);
            assert!(r.pick.is_some(), "{n} hosts, seed {seed}: {}", r.why);
            assert!(!r.scanned, "{n} hosts, seed {seed}");
            assert!(r.weighed <= D * 3 * (RESAMPLES + 1) + 1, "{n}: weighed {}", r.weighed);
        }
    }
}

#[test]
fn agent_lanes_pack_to_the_target() {
    // Cap 8: 85% is 6.8, so a host at 5 (6 after this lane) packs before an empty one, and a host
    // at 6 (7 after, past the target) goes after the empty one.
    let names = ["a", "b", "c"];
    let reg = registry(&names, 8);
    let cs = [host("a", 0, 0.0, false), host("b", 5, 5.0, false), host("c", 6, 6.0, false)];
    let r = pick(&cs, &reg, Work::Agent, 1);
    assert_eq!(r.pick, Some(1), "{}", r.why);
    let cs = [host("a", 0, 0.0, false), host("c", 6, 6.0, false)];
    let r = pick(&cs, &reg, Work::Agent, 1);
    assert_eq!(r.pick, Some(0), "past the target, least full first: {}", r.why);
}

#[test]
fn builds_spread_least_loaded_first() {
    let names = ["a", "b"];
    let reg = registry(&names, 8);
    let cs = [host("a", 5, 12.0, false), host("b", 1, 2.0, false)];
    assert_eq!(pick(&cs, &reg, Work::Build, 1).pick, Some(1));
}

#[test]
fn locality_breaks_a_tie() {
    let names = ["a", "b"];
    let reg = registry(&names, 8);
    let cs = [host("a", 2, 2.0, false), host("b", 2, 2.0, true)];
    assert_eq!(pick(&cs, &reg, Work::Agent, 1).pick, Some(1));
}

#[test]
fn a_full_host_is_never_the_pick() {
    let names = ["a", "b"];
    let reg = registry(&names, 6);
    let cs = [host("a", 6, 1.0, true), host("b", 28, 1.0, false)];
    let r = pick(&cs, &reg, Work::Agent, 1);
    assert_eq!(r.pick, None, "{}", r.why);
    assert!(r.scanned);
}

#[test]
fn the_one_host_left_that_fits_is_found() {
    // 300 hosts of one class, all full but one: sampling misses it, the scan finds it.
    let names: Vec<String> = (0..300).map(|i| format!("h{i}")).collect();
    let refs: Vec<&str> = names.iter().map(String::as_str).collect();
    let reg = registry(&refs, 6);
    let cs: Vec<Candidate> = names
        .iter()
        .enumerate()
        .map(|(i, n)| host(n, if i == 217 { 2 } else { 6 }, 1.0, false))
        .collect();
    for seed in 0..20 {
        assert_eq!(pick(&cs, &reg, Work::Agent, seed).pick, Some(217));
    }
}

#[test]
fn the_last_host_is_always_weighed() {
    let names: Vec<String> = (0..200).map(|i| format!("h{i}")).collect();
    let refs: Vec<&str> = names.iter().map(String::as_str).collect();
    let reg = registry(&refs, 8);
    // Every host has 0 live except h150 at 5, the best pack: only `last` brings it in reliably.
    let cs: Vec<Candidate> = names
        .iter()
        .enumerate()
        .map(|(i, n)| host(n, if i == 150 { 5 } else { 0 }, 0.0, false))
        .collect();
    let cell = Cell::build(&cs, Some(&reg));
    for seed in 0..20 {
        let r = route(&cell, &cs, &[], Work::Agent, Some("H150.local"), seed);
        assert_eq!(r.pick, Some(150), "{}", r.why);
    }
}

#[test]
fn a_demoted_host_goes_after_the_rest() {
    let names = ["a", "b"];
    let reg = registry(&names, 8);
    let cs = [host("a", 5, 5.0, false), host("b", 0, 0.0, false)];
    let cell = Cell::build(&cs, Some(&reg));
    let demoted = [("a".to_owned(), "refused".to_owned())];
    assert_eq!(route(&cell, &cs, &demoted, Work::Agent, None, 1).pick, Some(1));
}

#[test]
fn place_reports_the_router_block() {
    let (reg, cs) = fleet(100);
    let v = crate::placement::place(&cs, Some(&reg), Work::Agent);
    let r = &v["router"];
    assert_eq!(r["d"], 2);
    assert_eq!(r["classes"], 3);
    assert_eq!(v["pick"], r["pick"], "{v:#}");
    assert_eq!(v["hosts"].as_array().unwrap().len(), 100);
}
