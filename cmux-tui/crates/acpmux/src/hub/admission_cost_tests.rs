//! `admission_cost.rs`: measured cost against measured room, never a count.
use super::admission_cost::*;
use cmux_host_budget::{NEW_SESSION_PRIOR, SessionCost};
use serde_json::json;

const GIB: u64 = 1 << 30;

/// A busy Mac's reading when it refused a Codex start on 2026-12-10 03:4xZ: 34% available of
/// 48 GiB, load1 133 on 15 performance cores.
fn busy_mac() -> Room {
    Room::of(&json!({
        "cpus": 15,
        "ram": {"totalBytes": 51_539_607_552u64},
        "pressure": {"available_ram_fraction": 0.34, "load1": 133.02, "cores": 15}
    }))
}

/// The same load the old rule refused (25 live, cap 16, saturated): a Codex session fits.
#[test]
fn a_codex_session_fits_the_load_that_refused_it() {
    let room = busy_mac();
    assert!(room.mem_bytes.unwrap() > 12.0 * GIB as f64);
    assert!(room.cpu_cores.unwrap() < 0.0);
    // 17 Codex harnesses measured at 1.5% of a core and 93 MB each.
    let measured: Vec<_> = (0..17).map(|_| ("codex".to_owned(), 0.015, 93u64 << 20)).collect();
    let cost = cost("codex", &measured);
    assert!(cost.cpu_cores < NEGLIGIBLE_CPU);
    assert!(fits(&cost, &room), "{}", describe("codex", &cost, &room));
    // No Codex running yet: the prior fits too.
    assert!(fits(&cost_of_none("codex"), &room));
}

fn cost_of_none(family: &str) -> SessionCost {
    cost(family, &[])
}

/// A session that measures heavy does not fit a host with no CPU room, and none fits a host with
/// no memory above the floor.
#[test]
fn a_heavy_session_does_not_fit_a_saturated_host() {
    let room = busy_mac();
    let heavy = vec![("claude".to_owned(), 2.0, GIB)];
    assert!(!fits(&cost("claude", &heavy), &room));
    assert_eq!(cost_of_none("claude"), NEW_SESSION_PRIOR);
    let no_mem = Room::of(&json!({
        "ram": {"totalBytes": 16 * GIB},
        "pressure": {"available_ram_fraction": 0.09, "load1": 1.0, "cores": 8}
    }));
    assert!(!fits(&SessionCost { cpu_cores: 0.0, rss_bytes: GIB }, &no_mem));
}

/// The cost is the mean of the same family's sessions; an unread host fits.
#[test]
fn the_cost_is_the_family_mean_and_an_unread_host_fits() {
    let measured = vec![
        ("codex".to_owned(), 0.2, 100 << 20),
        ("codex".to_owned(), 0.4, 300 << 20),
        ("claude".to_owned(), 3.0, 4 * GIB),
    ];
    let c = cost("codex", &measured);
    assert!((c.cpu_cores - 0.3).abs() < 1e-9);
    assert_eq!(c.rss_bytes, 200 << 20);
    assert!(fits(&NEW_SESSION_PRIOR, &Room::of(&json!({}))));
}
