use super::*;

fn kept(names: &[&str]) -> HashSet<String> {
    names.iter().map(|name| (*name).to_string()).collect()
}

#[test]
fn an_older_clients_join_is_kept_and_its_retired_capabilities_named() {
    let mut join = ClientJoin::default();
    let advertised = vec!["attach-frames-v1".to_string(), "retired-thing-v0".to_string()];
    join.record(
        Some("0.64.20".into()),
        Some("app".into()),
        Some(11),
        Some(&advertised),
        &kept(&["attach-frames-v1"]),
    );
    assert_eq!(
        join.json(),
        json!({
            "version": "0.64.20",
            "install": "app",
            "api_revision": 11,
            "unknown_capabilities": ["retired-thing-v0"],
            "unknown_capabilities_dropped": 0,
        })
    );
}

#[test]
fn a_later_set_client_info_merges_and_never_clears() {
    let mut join = ClientJoin::default();
    join.record(Some("1.0.0".into()), None, None, None, &HashSet::new());
    join.record(None, Some("npm".into()), None, Some(&["new-v9".to_string()]), &HashSet::new());
    let value = join.json();
    assert_eq!(value["version"], "1.0.0");
    assert_eq!(value["install"], "npm");
    assert_eq!(value["api_revision"], Value::Null);
    assert_eq!(value["unknown_capabilities"], json!(["new-v9"]));
}

#[test]
fn unknown_capabilities_are_bounded_and_counted() {
    let mut join = ClientJoin::default();
    let many: Vec<String> =
        (0..UNKNOWN_CAPABILITY_LIMIT + 5).map(|n| format!("cap-{n:03}")).collect();
    join.record(None, None, None, Some(&many), &HashSet::new());
    join.record(None, None, None, Some(&many[..3]), &HashSet::new());
    assert_eq!(join.unknown_capabilities.len(), UNKNOWN_CAPABILITY_LIMIT);
    assert_eq!(join.unknown_capabilities_dropped, 5);
    let long = "x".repeat(500);
    let mut join = ClientJoin::default();
    join.record(Some(long), None, None, None, &HashSet::new());
    assert_eq!(join.version.unwrap().chars().count(), LABEL_LIMIT);
}
