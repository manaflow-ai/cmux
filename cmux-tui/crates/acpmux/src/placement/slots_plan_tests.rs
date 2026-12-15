use super::*;

/// 2026-12-15T12:00:00Z, the virtual clock every case reads.
const NOW: u64 = 1_797_336_000_000;

/// A registry shaped like fleet-registry.json; the names are made up.
fn registry() -> Value {
    json!({"machines": {
        "lane-a": {"lanes": {"max_lanes": 6}},
        "lane-held": {"lanes": {"max_lanes": 6},
            "hold": {"reason": "disk repair", "owner": "ops", "until": "2026-12-15T13:00:00Z"}},
        "lane-drain": {"lanes": {"max_lanes": 6, "accept_new": false, "accept_new_why": "retiring"}},
        "desk": {"roles": ["leo-mac"], "lanes": {"max_lanes": 2}},
        "capture": {"lanes": {"max_lanes": 2, "last_resort": true}},
        "ci-mini": {"roles": ["ci-runner"]}
    }})
}

fn repos() -> Vec<String> {
    vec!["cmux".into(), "cmux-infra".into()]
}

#[test]
fn a_host_the_router_places_on_gets_no_entry_and_keeps_its_own_rule() {
    let reg = registry();
    assert_eq!(refusal_at(Some(&reg), "lane-a", NOW), None);
    assert_eq!(plan("lane-a", &repos(), None), json!({"host": "lane-a", "repos": {}}));
    // Outside the fleet nothing is planned.
    assert_eq!(refusal_at(None, "anything", NOW), None);
}

#[test]
fn a_host_the_router_never_places_on_gets_zero_of_every_repo_it_keeps() {
    let reg = registry();
    let why = refusal_at(Some(&reg), "lane-held", NOW).unwrap();
    assert!(why.contains("disk repair"), "{why}");
    let v = plan("lane-held", &repos(), Some(&why));
    for repo in ["cmux", "cmux-infra"] {
        assert_eq!(v["repos"][repo]["target"], 0, "{v:#}");
        assert!(v["repos"][repo]["why"].as_str().unwrap().contains("disk repair"), "{v:#}");
    }
    for (host, says) in [
        ("lane-drain", "retiring"),
        ("desk", "a person's own machine"),
        ("capture", "last-resort"),
        ("ci-mini", "not a lane host"),
        ("gone", "not in the fleet registry"),
    ] {
        let why = refusal_at(Some(&reg), host, NOW).unwrap_or_default();
        assert!(why.contains(says), "{host}: {why}");
    }
}

#[test]
fn a_hold_ends_on_the_clock_and_the_plan_lifts_with_it() {
    let reg = registry();
    let hour = 3_600_000;
    assert!(refusal_at(Some(&reg), "lane-held", NOW + hour - 1).is_some());
    assert_eq!(refusal_at(Some(&reg), "lane-held", NOW + hour), None);
}

#[test]
fn the_repos_named_are_the_ones_the_file_lists_whatever_its_age() {
    let bytes = br#"{"v": 1, "at": "2020-01-01T00:00:00Z",
        "repos": {"cmux": {"ready": 0}, "manaflow-ai/cmux-infra": {"ready": 1}}}"#;
    assert_eq!(repos_in(bytes), ["cmux", "cmux-infra"]);
    assert!(repos_in(b"{not json").is_empty());
    assert!(repos_in(br#"{"repos": []}"#).is_empty());
}
