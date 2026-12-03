use super::*;
use crate::place::{CAPACITY_SCHEMA, DEFAULT_STEER_PCT, Decision, OverflowReason, Policy, place};

fn steer() -> Policy {
    Policy { steer_pct: Some(DEFAULT_STEER_PCT), ..Policy::default() }
}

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
fn the_ledger_counts_starts_a_stale_record_does_not_show() {
    let mut hosts = vec![host("a", 64, 0), host("b", 32, 0)];
    hosts[0].at_unix_ms = 1_000;
    hosts[1].at_unix_ms = 1_000;
    let mut l = Ledger::default();
    // Four starts after the read land on a (most free memory) as the ledger fills it up.
    for i in 0..4 {
        let mut view = hosts.clone();
        l.apply(&mut view);
        let Decision::Place { host } = place(&view, &c24(), Policy::default()) else { panic!() };
        l.placed(&format!("s{i}"), &host, &c24(), 2_000 + i);
    }
    let mut view = hosts.clone();
    l.apply(&mut view);
    assert_eq!((view[0].committed_mib, view[0].starts_in_flight), (16 * GIB, 4));
    // A record read after a start already counts it, so the ledger does not count it twice.
    let mut fresh = hosts.clone();
    fresh[0].at_unix_ms = 2_002;
    fresh[0].committed_mib = 12 * GIB;
    l.apply(&mut fresh);
    assert_eq!(fresh[0].committed_mib, 16 * GIB);
    // Unreported starts age out.
    l.expire(2_000 + PENDING_TTL_MS + 10);
    assert!(l.pending.is_empty());
}

#[test]
fn a_refusal_teaches_a_start_limit_that_grows_back() {
    let hosts = vec![host("a", 128, 0), host("b", 64, 0)];
    let mut l = Ledger::default();
    for i in 0..3 {
        l.placed(&format!("s{i}"), "a", &c24(), 10);
    }
    // The third start is refused with two others in flight: a takes two at once.
    assert_eq!(l.refused("a", Some("s2"), "429 start capacity queue", 20), 2);
    let mut view = hosts.clone();
    l.apply(&mut view);
    assert_eq!((view[0].starts_in_flight, view[0].start_limit), (2, Some(2)));
    // a is at its limit, so b takes the next start though a has more free memory.
    assert_eq!(place(&view, &c24(), Policy::default()), Decision::Place { host: "b".into() });
    // Every host with room at its limit: overflow says so.
    l.placed("t", "b", &c24(), 30);
    l.refused("b", Some("t"), "409 placement memory", 30);
    l.placed("u", "b", &c24(), 31);
    let mut view = hosts;
    l.apply(&mut view);
    assert!(matches!(
        place(&view, &c24(), Policy::default()),
        Decision::Overflow { reason: OverflowReason::StartLimit, .. }
    ));
    // Two starts taken at a limit of 2 grow it to 3; a later refusal never raises a limit.
    l.started("a", Some("s0"));
    l.started("a", Some("s1"));
    assert_eq!(l.learned[0].start_limit, 3);
    assert_eq!(l.refused("a", None, "429", 40), 1);
    // A failure that is not capacity teaches nothing.
    l.placed("v", "a", &c24(), 41);
    l.failed("a", Some("v"));
    assert_eq!((l.learned[0].start_limit, l.learned[0].refusals), (1, 2));
    l.expire(40 + LEARNED_TTL_MS + 1);
    assert!(l.learned.is_empty());
    let back: Ledger = serde_json::from_value(serde_json::to_value(&l).unwrap()).unwrap();
    assert_eq!(back, l);
}

#[test]
fn steering_keeps_hosts_under_eighty_percent_first() {
    // a has the most free memory but its CPUs are 75% committed; one more 2-vCPU start puts it past 80.
    let mut a = host("a", 100, 0);
    a.vcpus_total = 8;
    a.vcpus_committed = 6;
    let b = host("b", 60, 0);
    assert_eq!(
        place(&[a.clone(), b.clone()], &c24(), Policy::default()),
        Decision::Place { host: "a".into() }
    );
    assert_eq!(place(&[a.clone(), b], &c24(), steer()), Decision::Place { host: "b".into() });
    // Nothing under the line: the fullest still places, steering never refuses.
    let mut c = host("c", 60, 0);
    c.vcpus_total = 2;
    c.vcpus_committed = 2;
    assert_eq!(place(&[a, c], &c24(), steer()), Decision::Place { host: "a".into() });
}

/// Before/after harness: bursts of parallel starts on hosts with a start limit the records do not
/// show (the vendor's start queue, a small host's CPUs). Before: no ledger, no steer, so each start reads
/// the same stale records. After: the ledger, steer at 80%, and limits learned from refusals.
/// Each start gets 3 tries; a refused try is reported before the next.
fn burst(seed: u64, with_ledger: bool) -> (u32, u32, u32) {
    let mut r = seed.wrapping_mul(6364136223846793005).wrapping_add(1442695040888963407);
    let mut next = |n: u64| {
        r = r.wrapping_mul(6364136223846793005).wrapping_add(1442695040888963407);
        (r >> 33) % n
    };
    let n_hosts = 2 + next(4) as usize;
    let mut hosts = Vec::new();
    let mut caps = Vec::new();
    for i in 0..n_hosts {
        let gib = [32, 48, 64, 96, 128][next(5) as usize];
        let mut h = host(&format!("h{i}"), gib, gib * next(30) / 100);
        h.vcpus_total = u32::try_from(gib / 4).unwrap();
        h.at_unix_ms = 1;
        hosts.push(h);
        caps.push([2u32, 3, 4, 6, 8][next(5) as usize]);
    }
    let policy = if with_ledger { steer() } else { Policy::default() };
    let mut ledger = Ledger::default();
    let mut actual = vec![0u32; n_hosts];
    let (mut refusals, mut failed, mut overflow) = (0, 0, 0);
    for s in 0..18u64 {
        let mut done = false;
        for t in 0..3u64 {
            let mut view = hosts.clone();
            if with_ledger {
                ledger.apply(&mut view);
            }
            let Decision::Place { host } = place(&view, &c24(), policy) else {
                overflow += 1;
                done = true;
                break;
            };
            let i = hosts.iter().position(|h| h.host == host).unwrap();
            let id = format!("s{s}t{t}");
            ledger.placed(&id, &host, &c24(), 10 + s * 3 + t);
            if actual[i] < caps[i] {
                actual[i] += 1;
                done = true;
                break;
            }
            refusals += 1;
            ledger.refused(&host, Some(&id), "429", 10 + s * 3 + t);
        }
        if !done {
            failed += 1;
        }
    }
    (refusals, failed, overflow)
}

fn pctl(v: &mut [u32], p: usize) -> u32 {
    v.sort_unstable();
    v[(v.len() - 1) * p / 100]
}

#[test]
fn harness_parallel_starts_before_and_after() {
    let trials = 32u64;
    let mut table = Vec::new();
    for with in [false, true] {
        let runs: Vec<_> = (0..trials).map(|seed| burst(seed, with)).collect();
        let mut refused: Vec<u32> = runs.iter().map(|r| r.0).collect();
        let mut failed: Vec<u32> = runs.iter().map(|r| r.1).collect();
        let starts = 18 * trials as u32;
        let failed_all: u32 = failed.iter().sum();
        let refused_all: u32 = refused.iter().sum();
        let overflow_all: u32 = runs.iter().map(|r| r.2).sum();
        let owned_all = starts - failed_all - overflow_all;
        table.push((
            with,
            pctl(&mut refused, 50),
            pctl(&mut refused, 95),
            pctl(&mut failed, 50),
            pctl(&mut failed, 95),
            failed_all * 1000 / starts,
            refused_all * 1000 / starts,
            overflow_all * 1000 / starts,
            owned_all * 1000 / starts,
        ));
    }
    println!(
        "ledger | refusals/burst p50 p95 | failed/burst p50 p95 | failed | refusals per start | to overflow tier | placed on owned"
    );
    for t in &table {
        println!(
            "{:5} | {} {} | {} {} | {}.{}% | {}.{}% | {}.{}% | {}.{}%",
            t.0,
            t.1,
            t.2,
            t.3,
            t.4,
            t.5 / 10,
            t.5 % 10,
            t.6 / 10,
            t.6 % 10,
            t.7 / 10,
            t.7 % 10,
            t.8 / 10,
            t.8 % 10
        );
    }
    let (before, after) = (&table[0], &table[1]);
    assert!(after.5 < before.5, "failed share must drop: {before:?} -> {after:?}");
    assert!(after.6 < before.6, "refusals must drop: {before:?} -> {after:?}");
    assert!(after.8 > before.8, "more starts must land on owned hosts: {before:?} -> {after:?}");
}

#[test]
fn nine_parallel_lanes_spread_across_hosts() {
    // 2026-11-29 10:2xZ: nine starts at once from one read all went to gcp-codex-lane-5 (8 cores).
    let mut hosts: Vec<HostCapacity> =
        ["lane-5", "lane-6", "lane-7"].iter().map(|n| host(n, 28, 0)).collect();
    hosts[0].max_mem_mib = 32 * GIB;
    for h in &mut hosts {
        h.vcpus_total = 8;
    }
    let place_nine = |with_ledger: bool| {
        let mut l = Ledger::default();
        let mut per = std::collections::BTreeMap::<String, u32>::new();
        for i in 0..9 {
            let mut view = hosts.clone();
            let policy = if with_ledger {
                l.apply(&mut view);
                steer()
            } else {
                Policy::default()
            };
            let Decision::Place { host } = place(&view, &c24(), policy) else { continue };
            l.placed(&format!("{i}"), &host, &c24(), 10 + i);
            *per.entry(host).or_default() += 1;
        }
        per.values().copied().max().unwrap_or(0)
    };
    assert_eq!(place_nine(false), 9);
    assert_eq!(place_nine(true), 3);
}
