use super::*;
use crate::placement::{Candidate, Work};
use serde_json::json;

const GB: f64 = 1e9;

/// Two lane hosts; `roomy` has far more room, so the pick takes it unless something holds it.
fn registry() -> Value {
    json!({"machines": {
        "roomy": {"aliases": ["roomy-mini"], "lanes": {"rank": 1, "build": true,
            "free_gb_floor": 20, "reserved_gb": 4, "per_lane_gb": 3, "disk_per_lane_gb": 5,
            "max_lanes": 12}},
        "tight": {"lanes": {"rank": 1, "build": true, "free_gb_floor": 20, "reserved_gb": 4,
            "per_lane_gb": 3, "disk_per_lane_gb": 5, "max_lanes": 12}}
    }})
}

fn c(name: &str, ram_gb: f64, load: f64) -> Candidate {
    let cores = 8;
    Candidate {
        name: name.into(),
        local: false,
        health: json!({
            "cpus": cores, "load": [load, load, load],
            "ram": {"freeBytes": (ram_gb * GB) as u64, "totalBytes": (ram_gb * 4.0 * GB) as u64},
            "swap": {"usedBytes": 0, "totalBytes": (8.0 * GB) as u64},
            "disk": {"freeBytes": (400.0 * GB) as u64}, "liveSessions": 0,
            "pressure": {"ok": true, "over": [], "cores": cores}
        }),
        health_at: None,
        via_hub: false,
        unreachable: None,
    }
}

/// `fleet_reservations.py --json`'s answer, shaped as it printed mac-a on 2026-12-13 (a host's
/// own reservation marker, read through the build controller), with the name made up.
fn answer(host: &str, until: &str) -> Value {
    json!([{
        "host": host, "machine": host, "reserved": true,
        "reservation": {
            "id": format!("host-marker:{host}"), "kind": "host-marker",
            "held": "reserved: fleet lease lease-x: iOS proof pairs",
            "owner": "holder@example.com", "hosts": [host], "worker": host,
            "from": "2026-12-11T11:47:36Z", "until": until, "open_ended": false,
            "why": "host reservation marker (reserved): fleet lease lease-x: iOS proof pairs",
            "source": "build controller (cmux-ci workers, worker-reported reservation.json)"
        }
    }])
}

fn ledger(host: &str) -> Ledger {
    Ledger::parse(&answer(host, "2999-01-01T00:00:00Z")).unwrap()
}

fn host<'a>(v: &'a Value, name: &str) -> &'a Value {
    v["hosts"].as_array().unwrap().iter().find(|h| h["name"] == name).unwrap()
}

/// The 2026-12-13 mac-a case: the least-loaded host is one the reserved-host guard's ledger
/// reserves (a host marker the registry's `reservations` never lists). The pick passes it over
/// for the next host and says who holds it; before, it returned the reserved host.
#[test]
fn pick_skips_a_host_the_guards_ledger_reserves() {
    let reg = registry();
    let both = [c("roomy", 60.0, 0.5), c("tight", 12.0, 4.0)];

    set_for_test(None);
    assert_eq!(crate::placement::place(&both, Some(&reg), Work::Agent)["pick"], "roomy");

    set_for_test(Some(ledger("roomy")));
    let v = crate::placement::place(&both, Some(&reg), Work::Agent);
    assert_eq!(v["pick"], "tight", "{v:#}");
    let refused = host(&v, "roomy")["refused"].as_str().unwrap_or_default();
    assert!(
        refused.starts_with("reserved for holder@example.com until 2999-01-01T00:00:00Z"),
        "{v:#}"
    );
    assert!(refused.contains("host-marker:roomy"), "{refused}");
    // `dispatch --machine auto` and `new --machine auto` weigh with the same engine.
    let v = crate::placement::place_demoting(&both, &[], Some(&reg), Work::Agent);
    assert_eq!(v["pick"], "tight", "{v:#}");
}

/// `held` and `reserved` (a named `--machine`, a move, the rebalancer) read the ledger too, by
/// name or alias, and for a machine the registry does not list.
#[test]
fn held_and_reserved_read_the_ledger_by_name_or_alias() {
    let reg = registry();
    set_for_test(Some(ledger("roomy")));
    let wait = Duration::ZERO;
    for name in ["roomy", "ROOMY-MINI.local"] {
        let held = crate::placement::held(Some(&reg), name).unwrap_or_default();
        assert!(held.starts_with("reserved for holder@example.com"), "{name}: {held}");
        assert!(crate::placement::reserved(Some(&reg), name, wait).is_some(), "{name}");
    }
    assert!(crate::placement::held(Some(&reg), "tight").is_none());
    assert!(crate::placement::reserved(Some(&reg), "tight", wait).is_none());

    set_for_test(Some(ledger("elsewhere")));
    assert!(crate::placement::reserved(Some(&reg), "elsewhere", wait).is_some());
    assert!(crate::placement::reserved(None, "elsewhere", wait).is_some());
    assert!(crate::placement::held(None, "elsewhere").is_some());
}

/// A registry reservation still names itself first, and `reserved` is narrower than `held`: a
/// drain or a registry `hold` is not someone's reservation.
#[test]
fn reserved_is_the_registry_reservation_or_the_ledger_only() {
    set_for_test(None);
    let mut reg = registry();
    reg["reservations"] = json!([{"id": "lucas-2026-12-05", "owner": "lucasr1b",
        "hosts": ["tight"], "from": "2026-12-05T00:00:00Z", "until": "2999-01-01T00:00:00Z"}]);
    let r = crate::placement::reserved(Some(&reg), "tight", Duration::ZERO).unwrap();
    assert_eq!(r, "reserved for lucasr1b until 2999-01-01T00:00:00Z (lucas-2026-12-05)");
    reg["machines"]["roomy"]["hold"] = json!("disk work");
    assert!(crate::placement::held(Some(&reg), "roomy").is_some());
    assert!(crate::placement::reserved(Some(&reg), "roomy", Duration::ZERO).is_none());
}

/// An entry past its `until` holds nothing, and a question about another time (a fixed clock)
/// is the registry's alone: the ledger says what is reserved now.
#[test]
fn a_lapsed_entry_or_another_time_holds_nothing() {
    let reg = registry();
    let lapsed = Ledger::parse(&answer("roomy", "2001-01-01T00:00:00Z")).unwrap();
    assert!(lapsed.held(&["roomy".into()], crate::store::now_ms()).is_none());
    set_for_test(Some(lapsed));
    let both = [c("roomy", 60.0, 0.5), c("tight", 12.0, 4.0)];
    assert_eq!(crate::placement::place(&both, Some(&reg), Work::Agent)["pick"], "roomy");

    set_for_test(Some(ledger("roomy")));
    assert!(for_now(0, Duration::ZERO).is_none());
    let hosts = crate::placement::lane_hosts_at(Some(&reg), 0).unwrap();
    assert!(crate::placement::registry_lanes(&hosts, "roomy").unwrap().get("_held").is_none());
    let hosts = crate::placement::lane_hosts_at(Some(&reg), crate::store::now_ms()).unwrap();
    assert!(crate::placement::registry_lanes(&hosts, "roomy").unwrap().get("_held").is_some());
}

/// A reader's answer that is not the ledger's shape is no ledger, never "nothing is reserved";
/// a row the reader marks not reserved is left out.
#[test]
fn parse_takes_only_the_readers_shape() {
    assert!(Ledger::parse(&json!({"error": "x"})).is_none());
    assert!(Ledger::parse(&json!([1])).is_none());
    assert!(Ledger::parse(&json!([{"reserved": true, "reservation": {"owner": "x"}}])).is_none());
    assert_eq!(Ledger::parse(&json!([])), Some(Ledger::default()));
    let free = json!([{"host": "a", "machine": "a", "reserved": false, "reservation": null}]);
    assert_eq!(Ledger::parse(&free), Some(Ledger::default()));
    let l = ledger("Roomy.local");
    assert_eq!(l.entry(&["roomy".into()], 0).unwrap().owner, "holder@example.com");
}

/// What `new --machine HOST` on a reserved host fails with names the holder and the next host.
#[test]
fn the_named_host_refusal_names_the_holder_and_the_next_host() {
    let why = ledger("mac-a").held(&["mac-a".into()], 0).unwrap();
    let line = crate::cli::place::reserved_refusal("mac-a", &why, Some("mac-b"));
    assert!(line.starts_with("not started: mac-a is reserved for holder@example.com"), "{line}");
    assert!(line.contains("the next host is mac-b (`acpmux new --machine mac-b`)"), "{line}");
    assert!(line.contains("--reserved-ok"), "{line}");
    let line = crate::cli::place::reserved_refusal("mac-a", &why, None);
    assert!(line.contains("`acpmux machine pick` says why"), "{line}");
}

/// The reader is the guard's own (`fleet_reservations.py`), or a file holding its answer.
#[test]
fn a_file_source_is_read_as_the_readers_answer() {
    let dir = std::env::temp_dir().join(format!("acpmux-ledger-{}", std::process::id()));
    std::fs::create_dir_all(&dir).unwrap();
    let path = dir.join("ledger.json");
    std::fs::write(&path, answer("roomy", "2999-01-01T00:00:00Z").to_string()).unwrap();
    assert_eq!(read(&Source::File(path.clone())), Some(ledger("roomy")));
    std::fs::write(&path, "not json").unwrap();
    assert_eq!(read(&Source::File(path)), None);
    let _ = std::fs::remove_dir_all(dir);
}
