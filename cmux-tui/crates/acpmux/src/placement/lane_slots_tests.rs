use super::*;

/// 2026-12-15T12:00:00Z, the virtual clock every case reads.
const NOW: u64 = 1_797_336_000_000;
const MIN: u64 = 60_000;

/// A file as `lane_slots.status_doc` writes it.
fn doc(at: &str, repos: Value) -> Vec<u8> {
    json!({"v": 1, "host": "lane-a", "at": at, "repos": repos}).to_string().into_bytes()
}

fn slot(ready: u64, target: u64) -> Value {
    json!({"ready": ready, "target": target, "tip": "abc", "base": "main", "why": "demand"})
}

#[test]
fn the_clock_is_the_one_the_file_names() {
    assert_eq!(crate::clock_text::rfc3339_ms("2026-12-15T12:00:00Z"), Some(NOW));
}

#[test]
fn a_fresh_file_gives_ready_slots_by_repo() {
    let bytes = doc("2026-12-15T11:50:00Z", json!({"cmux": slot(2, 2), "cmux-infra": slot(0, 1)}));
    assert_eq!(parse(&bytes, NOW), Some(json!({"cmux": 2, "cmux-infra": 0})));
}

#[test]
fn a_file_past_fifteen_minutes_is_unknown_and_one_at_it_is_not() {
    let at = |ms: u64| {
        let t = chrono_like(ms);
        doc(&t, json!({"cmux": slot(1, 1)}))
    };
    assert!(parse(&at(NOW - 15 * MIN), NOW).is_some());
    assert!(parse(&at(NOW - 15 * MIN - 1000), NOW).is_none());
    // The same file read as the clock moves on: fresh, then unknown.
    let bytes = at(NOW);
    assert!(parse(&bytes, NOW + 14 * MIN).is_some());
    assert!(parse(&bytes, NOW + 16 * MIN).is_none());
    // Dated well ahead of the clock that reads it: not believed either.
    assert!(parse(&at(NOW + 16 * MIN), NOW).is_none());
}

/// `ms` as the `%Y-%m-%dT%H:%M:%SZ` the fill pass writes (whole seconds on 2026-12-15).
fn chrono_like(ms: u64) -> String {
    let day_start = NOW - 12 * 60 * MIN;
    let s = (ms - day_start) / 1000;
    let day = 15 + s / 86_400;
    let s = s % 86_400;
    format!("2026-12-{day:02}T{:02}:{:02}:{:02}Z", s / 3600, s / 60 % 60, s % 60)
}

#[test]
fn a_file_that_is_not_the_contract_is_unknown() {
    for bad in [
        &b"{not json"[..],
        b"[]",
        br#"{"v": 2, "at": "2026-12-15T11:59:00Z", "repos": {"cmux": {"ready": 1}}}"#,
        br#"{"v": 1, "at": "yesterday", "repos": {"cmux": {"ready": 1}}}"#,
        br#"{"v": 1, "at": "2026-12-15T11:59:00Z", "repos": []}"#,
        br#"{"v": 1, "at": "2026-12-15T11:59:00Z", "repos": {}}"#,
        br#"{"v": 1, "at": "2026-12-15T11:59:00Z", "repos": {"cmux": {"ready": -1}}}"#,
    ] {
        assert_eq!(parse(bad, NOW), None, "{}", String::from_utf8_lossy(bad));
    }
    let huge = vec![b' '; MAX_FILE as usize + 1];
    assert_eq!(parse(&huge, NOW), None);
}

#[test]
fn what_travels_is_bounded_and_names_only_repos() {
    let v = json!({"cmux": 3, "Bad Name": 1, "x/y": 1, "leo-workspace": 5000, "hq": "2"});
    assert_eq!(sanitize(&v), Some(json!({"cmux": 3, "leo-workspace": 1000})));
    let many: Map<String, Value> = (0..20).map(|i| (format!("r{i:02}"), json!(1))).collect();
    let kept = sanitize(&Value::Object(many)).unwrap();
    assert_eq!(kept.as_object().unwrap().len(), MAX_REPOS);
    assert_eq!(sanitize(&json!([1])), None);
    assert_eq!(sanitize(&json!({"Bad": 1})), None);
}

#[test]
fn a_repo_is_named_as_the_fill_pass_names_it() {
    for (given, key) in [
        ("cmux", "cmux"),
        ("manaflow-ai/cmux", "cmux"),
        ("https://github.com/manaflow-ai/cmux-infra.git", "cmux-infra"),
        ("git@github.com:manaflow-ai/cmuxterm-hq.git", "cmuxterm-hq"),
        ("hq", "cmuxterm-hq"),
        ("infra", "cmux-infra"),
        ("teamleaderleo/leo-workspace/", "leo-workspace"),
        (" CMUX ", "cmux"),
    ] {
        assert_eq!(repo_key(given), key, "{given}");
    }
}

#[test]
fn a_reading_without_lane_slots_is_unknown_and_one_with_them_counts_zero_for_others() {
    let h = json!({"laneSlots": {"cmux": 2}});
    assert_eq!(ready(&h, "manaflow-ai/cmux"), Some(2));
    assert_eq!(ready(&h, "cmux-infra"), Some(0));
    assert_eq!(ready(&json!({"cpus": 8}), "cmux"), None);
}
