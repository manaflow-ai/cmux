use super::*;
use serde_json::json;

fn row(host: &str, id: &str, status: &str) -> Value {
    json!({"qualifiedSessionId": format!("{host}/{id}"), "status": status})
}

fn rows(host: &str, status: &str, n: usize) -> Vec<Value> {
    (0..n).map(|i| row(host, &format!("s{i}"), status)).collect()
}

fn registry() -> Value {
    json!({"machines": {
        "lane-a": {"lanes": {"max_lanes": 6}},
        "lane-b": {"lanes": {"max_lanes": 4}, "status": "idle-stopped since 2026-11-20"},
        "lane-c": {"aliases": ["lane-c.example"], "lanes": {"max_lanes": 2}},
        "laptop": {"roles": ["interactive"]},
    }})
}

fn host<'a>(r: &'a Value, name: &str) -> &'a Value {
    r["hosts"].as_array().unwrap().iter().find(|h| h["host"] == name).unwrap()
}

#[test]
fn a_host_past_its_cap_counts_only_its_live_sessions() {
    let mut s = rows("lane-a", "running", 7);
    s.extend(rows("lane-a", "ready", 2));
    s.extend(rows("lane-a", "idle", 5));
    s.extend(rows("lane-a", "closed", 3));
    let r = report(Some(&registry()), &s, 0, "lane-z");
    let a = host(&r, "lane-a");
    assert_eq!(a["live"], 9);
    assert_eq!(a["over"], 3);
    assert_eq!(a["disagrees"], false);
    assert_eq!(r["schema"], SCHEMA);
    assert_eq!(r["totals"]["overCapHosts"], 1);
    assert_eq!(r["totals"]["liveOverCap"], 3);
    // Worst first.
    assert_eq!(r["hosts"][0]["host"], "lane-a");
    assert!(lines(&r)[0].starts_with("lane-a: 9 live, cap 6, 3 over"));
}

#[test]
fn a_stopped_host_running_sessions_disagrees_with_the_registry() {
    let r = report(Some(&registry()), &rows("lane-b", "waiting", 2), 0, "lane-z");
    let b = host(&r, "lane-b");
    assert_eq!(b["disagrees"], true);
    assert!(b["over"].is_null());
    assert!(b["registry"].as_str().unwrap().starts_with("idle-stopped"));
    assert_eq!(r["totals"]["disagreeingHosts"], 1);
    assert_eq!(r["totals"]["liveOnStopped"], 2);
    // A stopped host with nothing live agrees.
    let quiet = report(Some(&registry()), &[], 0, "lane-z");
    assert_eq!(host(&quiet, "lane-b")["disagrees"], false);
}

#[test]
fn rows_under_an_alias_or_another_case_count_for_the_host() {
    let mut s = rows("lane-c.example", "running", 2);
    s.push(row("LANE-C", "x", "running"));
    let r = report(Some(&registry()), &s, 0, "lane-z");
    let c = host(&r, "lane-c");
    assert_eq!(c["live"], 3);
    assert_eq!(c["over"], 1);
    assert_eq!(r["totals"]["liveElsewhere"], 0);
}

#[test]
fn only_lane_hosts_are_listed_and_the_rest_count_elsewhere() {
    let r = report(Some(&registry()), &rows("laptop", "running", 4), 0, "lane-z");
    assert_eq!(r["totals"]["laneHosts"], 3);
    assert!(r["hosts"].as_array().unwrap().iter().all(|h| h["host"] != "laptop"));
    assert_eq!(r["totals"]["liveElsewhere"], 4);
}

#[test]
fn with_no_registry_every_live_session_counts_elsewhere() {
    let r = report(None, &rows("lane-a", "running", 3), 0, "lane-z");
    assert_eq!(r["totals"]["laneHosts"], 0);
    assert_eq!(r["totals"]["live"], 3);
    assert_eq!(r["totals"]["liveElsewhere"], 3);
    assert_eq!(lines(&r).len(), 1);
}

#[test]
fn a_row_with_no_host_is_skipped() {
    let r =
        report(Some(&registry()), &[json!({"status": "running", "sessionId": "x"})], 0, "lane-z");
    assert_eq!(r["totals"]["live"], 0);
}

#[test]
fn this_machines_own_rows_count_for_it_not_for_a_host_named_local() {
    // `acpmux ls --live --json` qualifies this machine's rows `local/ID`; on a fleet host they
    // read 0 live while 36 ran there.
    let mut s = rows("local", "running", 5);
    s.extend(rows("local", "ready", 3));
    s.extend(rows("lane-b", "ready", 1));
    let r = report(Some(&registry()), &s, 0, "Lane-A");
    assert_eq!(host(&r, "lane-a")["live"], 8);
    assert_eq!(host(&r, "lane-a")["over"], 2);
    assert_eq!(r["totals"]["liveElsewhere"], 0);
}

#[test]
fn a_relay_row_with_no_qualified_id_counts_for_its_peer() {
    let relay = json!({"peer": "lane-c", "status": "running", "sessionId": "r", "via": "relay"});
    let r = report(Some(&registry()), &[relay], 0, "lane-a");
    assert_eq!(host(&r, "lane-c")["live"], 1);
    assert_eq!(host(&r, "lane-a")["live"], 0);
}

#[test]
fn a_ready_session_holds_its_lane_only_while_recently_active() {
    let now: u64 = 1_795_941_000_000;
    let hour: u64 = 3_600_000;
    let mk = |id: &str, extra: Value| {
        let mut r = row("lane-a", id, "ready");
        r.as_object_mut().unwrap().extend(extra.as_object().unwrap().clone());
        r
    };
    let s = vec![
        mk("fresh", json!({"createdAt": now - 3 * hour, "lastTurn": {"endedAt": now - 600_000}})),
        mk("stale", json!({"createdAt": now - 3 * hour, "lastTurn": {"endedAt": now - 2 * hour}})),
        // updatedAt is a heartbeat, not activity
        mk("never-ran", json!({"createdAt": now - 2 * hour, "updatedAt": now - 5})),
        mk("bg", json!({"createdAt": now - 3 * hour, "bgTasksRunning": 1})),
        mk("failed", json!({"createdAt": now, "lane": {"state": "failed"}})),
        mk("no-stamp", json!({})),
        row("lane-a", "old-turn", "running"),
        row("lane-a", "asleep", "idle"),
    ];
    let r = report(Some(&registry()), &s, now, "lane-z");
    // fresh, bg, no-stamp, old-turn
    assert_eq!(host(&r, "lane-a")["live"], 4);
}
