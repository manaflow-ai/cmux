//! `admission_cost.rs`: measured cost against measured room, never a count.
use super::*;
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

/// Modern host-budget readings carry `pressure.cpu_busy_pct` (and `cpu_limit_pct`) rather than
/// `pressure.load1`. A Mac at 26% busy on 15 cores with 45% RAM available has plenty of room
/// regardless of session count; one at 95% busy against a 90% limit has no CPU room left.
#[test]
fn cpu_room_reads_cpu_busy_pct_and_falls_back_to_os_load() {
    let calm_mac = Room::of(&json!({
        "cpus": 16,
        "ram": {"totalBytes": 48 * GIB},
        "pressure": {
            "available_ram_fraction": 0.45,
            "cores": 15,
            "cpu_busy_pct": 26.1,
            "cpu_limit_pct": 90.0
        }
    }));
    let cpu_free = calm_mac.cpu_cores.unwrap();
    assert!((cpu_free - 9.585).abs() < 1e-6, "cpu_free={cpu_free}");
    assert!(fits(&NEW_SESSION_PRIOR, &calm_mac));

    let hot_mac = Room::of(&json!({
        "ram": {"totalBytes": 48 * GIB},
        "pressure": {
            "available_ram_fraction": 0.45,
            "cores": 15,
            "cpu_busy_pct": 95.0,
            "cpu_limit_pct": 90.0
        }
    }));
    assert!(hot_mac.cpu_cores.unwrap() < 0.0);
    assert!(!fits(&NEW_SESSION_PRIOR, &hot_mac));
    assert!(fits(&CODEX_PRIOR, &hot_mac));

    // Older readings without `cpu_busy_pct` fall back to OS `/load/0`.
    let os_load = Room::of(&json!({
        "cpus": 8,
        "load": [2.0, 1.5, 1.0],
        "ram": {"totalBytes": 32 * GIB},
        "pressure": {"available_ram_fraction": 0.5}
    }));
    assert!((os_load.cpu_cores.unwrap() - 8.0).abs() < 1e-6);
    assert!(fits(&NEW_SESSION_PRIOR, &os_load));
}
