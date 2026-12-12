use super::*;

fn hold(host: &str, since_ms: u64) -> Hold {
    Hold { host: host.into(), since_ms, to: "auto".into(), ..Hold::default() }
}

#[test]
fn a_hold_is_set_once_and_a_second_drain_resumes_it() {
    let dir = tempfile::tempdir().unwrap();
    let path = dir.path().join(FILE);
    assert!(read(&path).is_empty());
    assert_eq!(set(&path, hold("mini-3", 100)).unwrap().since_ms, 100);
    // Run again later, to another machine and with a deadline: the same drain, its start kept.
    let again = Hold { to: "mini-4".into(), deadline_ms: Some(900), ..hold("MINI-3.local", 500) };
    let stands = set(&path, again).unwrap();
    assert_eq!(
        (stands.since_ms, stands.to.as_str(), stands.deadline_ms),
        (100, "mini-4", Some(900))
    );
    // A deadline already set is the drain's: a later run does not move it.
    let later = Hold { deadline_ms: Some(5000), ..hold("mini-3", 600) };
    assert_eq!(set(&path, later).unwrap().deadline_ms, Some(900));
    assert_eq!(read(&path).len(), 1);
}

#[test]
fn a_hold_is_found_by_any_name_of_its_machine_and_ends_at_undrain() {
    let dir = tempfile::tempdir().unwrap();
    let path = dir.path().join(FILE);
    set(&path, hold("mini-3", 1)).unwrap();
    set(&path, hold("mini-5", 2)).unwrap();
    let holds = read(&path);
    let names = ["box".to_owned(), "mini-3".to_owned()];
    assert_eq!(of(&holds, &names).map(|h| h.since_ms), Some(1));
    assert!(of(&holds, &["mini-4".to_owned()]).is_none());
    assert!(why(&holds[0]).contains("acpmux machine undrain mini-3"));
    assert_eq!(clear(&path, "mini-3").unwrap().map(|h| h.since_ms), Some(1));
    assert_eq!(clear(&path, "mini-3").unwrap(), None);
    assert_eq!(read(&path), [hold("mini-5", 2)]);
}

#[test]
fn a_file_of_a_later_shape_or_no_shape_holds_nothing() {
    let dir = tempfile::tempdir().unwrap();
    let path = dir.path().join(FILE);
    std::fs::write(&path, br#"{"version": 2, "holds": [{"host": "mini-3", "sinceMs": 1}]}"#)
        .unwrap();
    assert!(read(&path).is_empty());
    std::fs::write(&path, b"not json").unwrap();
    assert!(read(&path).is_empty());
}

#[test]
fn a_machine_a_drain_holds_takes_no_new_work() {
    use serde_json::{Value, json};
    let reg = json!({"machines": {
        "mini-3": {"aliases": ["box-3"], "lanes": {"max_lanes": 4}},
        "mini-4": {"lanes": {"max_lanes": 4}}}});
    let drains = [Hold { host: "Box-3.local".into(), ..Default::default() }];
    let hosts = crate::placement::lane_hosts_with(Some(&reg), 0, &drains).unwrap();
    let held = |name: &str| {
        hosts
            .iter()
            .find(|(names, _)| names.iter().any(|n| n == name))
            .and_then(|(_, lanes)| lanes.get("_held").and_then(Value::as_str).map(str::to_owned))
    };
    assert!(held("mini-3").unwrap().starts_with("draining: being emptied"));
    assert_eq!(held("mini-4"), None);
    // With no drain, neither is held.
    let free = crate::placement::lane_hosts_with(Some(&reg), 0, &[]).unwrap();
    assert!(free.iter().all(|(_, lanes)| lanes.get("_held").is_none()));
}
