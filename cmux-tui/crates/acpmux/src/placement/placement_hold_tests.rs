use super::*;
use serde_json::json;

const NOW: u64 = 1_796_300_000_000; // 2026-12-03

fn pause(hosts: Value) -> Value {
    json!({
        "hold": true,
        "why": "quality break",
        "until": "2026-12-05T04:54:50+00:00",
        "allow": hosts,
    })
}

#[test]
fn a_host_the_pause_does_not_list_is_paused() {
    let doc = pause(json!(["mini-1", "mini-3", "mini-2"]));
    let why = host_held(&doc, "cloud-9", NOW).expect("cloud-9 is paused");
    assert!(why.contains("allows only mini-1, mini-3, mini-2"), "{why}");
    assert!(host_held(&doc, "vm-lane-2", NOW).is_some());
}

#[test]
fn a_listed_host_runs_by_first_label_any_case_and_glob() {
    let doc = pause(json!(["mini-1", "MINI-2", "lane-vm-*"]));
    assert_eq!(host_held(&doc, "mini-2", NOW), None);
    assert_eq!(host_held(&doc, "Mini-1.local", NOW), None);
    assert_eq!(host_held(&doc, "lane-vm-28", NOW), None);
    assert!(host_held(&doc, "other-1", NOW).is_some());
}

#[test]
fn a_pause_not_in_force_or_without_hosts_pauses_nothing() {
    let hosts = json!(["mini-2"]);
    assert_eq!(host_held(&pause(json!([])), "cloud-9", NOW), None);
    let mut no_hosts = pause(hosts.clone());
    no_hosts.as_object_mut().unwrap().remove("allow");
    assert_eq!(host_held(&no_hosts, "cloud-9", NOW), None);
    let mut off = pause(hosts.clone());
    off["hold"] = json!(false);
    assert_eq!(host_held(&off, "cloud-9", NOW), None);
    let mut expired = pause(hosts.clone());
    expired["until"] = json!("2026-12-01T00:00:00+00:00");
    assert_eq!(host_held(&expired, "cloud-9", NOW), None);
    let mut no_lease = pause(hosts.clone());
    no_lease["why"] = json!("  ");
    assert_eq!(host_held(&no_lease, "cloud-9", NOW), None);
    let mut bad_deadline = pause(hosts);
    bad_deadline["until"] = json!("soon");
    assert_eq!(host_held(&bad_deadline, "cloud-9", NOW), None);
}

#[test]
fn a_missing_or_unreadable_file_pauses_nothing() {
    let dir = tempfile::tempdir().unwrap();
    assert_eq!(read(&dir.path().join("hold.json")), None);
    std::fs::write(dir.path().join("bad.json"), b"{not json").unwrap();
    assert_eq!(read(&dir.path().join("bad.json")), None);
    std::fs::write(dir.path().join("list.json"), b"[]").unwrap();
    assert_eq!(read(&dir.path().join("list.json")), None);
}

#[test]
fn placement_holds_a_paused_host_and_keeps_a_listed_one() {
    // `_acpmux/place` (and so `session move --machine auto`, the wake placer and the rebalancer's
    // targets) reads the hosts through `lane_hosts`: a paused one carries `_held`, which refuses it.
    let reg = json!({"machines": {
        "cloud-9": {"lanes": {"max_lanes": 4}},
        "mini-2": {"aliases": ["mini-two"], "lanes": {"max_lanes": 4}}}});
    let doc = pause(json!(["mini-1", "mini-3", "mini-2"]));
    let hosts = crate::placement::lane_hosts_held(Some(&reg), NOW, &[], Some(&doc)).unwrap();
    let held = |name: &str| {
        hosts
            .iter()
            .find(|(names, _)| names.iter().any(|n| n == name))
            .and_then(|(_, lanes)| lanes.get("_held").and_then(Value::as_str).map(str::to_owned))
    };
    assert!(held("cloud-9").is_some_and(|w| w.starts_with("held: quality break")), "{hosts:?}");
    assert_eq!(held("mini-2"), None);
    // With no pause (lifted, or none on this host), neither is held.
    let free = crate::placement::lane_hosts_held(Some(&reg), NOW, &[], None).unwrap();
    assert!(free.iter().all(|(_, lanes)| lanes.get("_held").is_none()));
}
