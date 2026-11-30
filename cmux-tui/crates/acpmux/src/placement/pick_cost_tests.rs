//! What one automatic pick costs as the fleet grows (RFD 0220 B7's measure: "pick cost flat
//! 46 → 500 hosts"). A made-up fleet shaped like fleet-registry.json's lane hosts: Freestyle
//! lane VMs with 8 slots, GCP lane VMs with 6, Codex hosts with 4, a `placement_preference`
//! and an hourly price table, each host with a reading and some lanes live.
//!
//! Timing: `cargo test --profile gate -p acpmux --lib pick_cost_by_fleet_size -- --ignored
//! --nocapture` prints the median microseconds of one pick at 46, 100, 250 and 500 hosts and
//! the 500/46 ratio, one build for both sides.

use super::*;

/// `n` lane hosts in three classes, and a reading for each with `live` lanes a function of
/// its index, so some are empty, some packing and some full.
pub(crate) fn fleet(n: usize) -> (Value, Vec<Candidate>) {
    let mut machines = serde_json::Map::new();
    let mut candidates = Vec::with_capacity(n);
    for i in 0..n {
        let (name, m, cap) = match i % 3 {
            0 => (
                format!("fs-agent-lane-{i}"),
                json!({"agent_vm": true, "cloud": {"provider": "freestyle"},
                    "lanes": {"max_lanes": 8, "build": true, "reserved_gb": 4, "per_lane_gb": 3,
                        "free_gb_floor": 20, "disk_per_lane_gb": 5}}),
                8,
            ),
            1 => (
                format!("gcp-agent-lane-{i}"),
                json!({"gcp": {"machine_type": "n2-standard-16"},
                    "lanes": {"max_lanes": 6, "build": true, "reserved_gb": 4, "per_lane_gb": 3,
                        "free_gb_floor": 20, "disk_per_lane_gb": 5}}),
                6,
            ),
            _ => (
                format!("gcp-codex-lane-{i}"),
                json!({"gcp": {"machine_type": "n2-standard-8"}, "roles": ["codex"],
                    "lanes": {"max_lanes": 4, "build": false, "reserved_gb": 4,
                        "per_lane_gb": 3, "free_gb_floor": 20, "disk_per_lane_gb": 5}}),
                4,
            ),
        };
        let live = (i * 7 + 3) % (cap + 1);
        let health = json!({
            "cpus": 16, "load": [live as f64, live as f64, live as f64],
            "ram": {"freeBytes": 40_000_000_000u64, "totalBytes": 64_000_000_000u64},
            "swap": {"usedBytes": 0, "totalBytes": 8_000_000_000u64},
            "disk": {"freeBytes": 200_000_000_000u64}, "liveSessions": live,
            "pressure": {"ok": true, "over": [], "cores": 16}
        });
        candidates.push(Candidate {
            name: name.clone(),
            local: i == 0,
            health,
            health_at: None,
            via_hub: false,
            unreachable: None,
        });
        machines.insert(name, m);
    }
    let registry = json!({
        "machines": machines,
        "lane_place": {"placement_preference": ["freestyle", "gcp"],
            "hourly_usd": {"n2-standard-16": 0.78, "n2-standard-8": 0.39}},
    });
    (registry, candidates)
}

/// The median microseconds of `pick` over `runs` runs.
fn median_us(runs: usize, mut pick: impl FnMut() -> Value) -> f64 {
    let mut times: Vec<f64> = (0..runs)
        .map(|_| {
            let t = std::time::Instant::now();
            std::hint::black_box(pick());
            t.elapsed().as_secs_f64() * 1e6
        })
        .collect();
    times.sort_by(f64::total_cmp);
    times[times.len() / 2]
}

#[test]
#[ignore = "timing; run with --profile gate --ignored --nocapture"]
fn pick_cost_by_fleet_size() {
    let mut at = Vec::new();
    for n in [46, 100, 250, 500] {
        let (registry, candidates) = fleet(n);
        let us = median_us(201, || place(&candidates, Some(&registry), Work::Agent));
        println!("pick cost: {n} hosts: {us:.1} us (median of 201)");
        at.push(us);
    }
    println!("pick cost: 500/46 = {:.2}x", at[3] / at[0]);
}

/// The router's decision alone (RFD 0220 B7): sampling and scoring over a built cell, and the
/// cell's one pass over the candidates, which a fleet pays once per reading, not per host.
#[test]
#[ignore = "timing; run with --profile gate --ignored --nocapture"]
fn router_decision_cost_by_fleet_size() {
    use super::router_score::{Cell, route};
    let (mut decide, mut build) = (Vec::new(), Vec::new());
    for n in [46, 100, 250, 500] {
        let (registry, candidates) = fleet(n);
        let cell = Cell::build(&candidates, Some(&registry));
        let mut seed = 0;
        let mut weighed = 0;
        let us = median_us(2001, || {
            seed += 1;
            let r = route(&cell, &candidates, &[], Work::Agent, Some("fs-agent-lane-3"), seed);
            weighed = r.weighed;
            json!(r.pick)
        });
        let cell_us =
            median_us(201, || json!(Cell::build(&candidates, Some(&registry)).classes.len()));
        println!(
            "router decision: {n} hosts, {} classes: {us:.2} us, {weighed} hosts weighed; cell build {cell_us:.1} us",
            cell.classes.len()
        );
        decide.push(us);
        build.push(cell_us);
    }
    println!(
        "router decision: 500/46 = {:.2}x; cell build 500/46 = {:.2}x",
        decide[3] / decide[0],
        build[3] / build[0]
    );
}
