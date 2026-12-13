use super::*;
use serde_json::json;

/// 2026-12-11T05:40:00Z is 1_796_967_600.
fn request(built: &str, now: f64, locale: &str, zone: &str) -> Value {
    json!({
        "is_dev": true,
        "bundle_id": "com.cmuxterm.app.debug.warm-a",
        "tag": "warm-a",
        "now": now,
        "locale": locale,
        "time_zone": zone,
        "info": {
            "CMUXCommit": "1a2b3c4d5e6f",
            "CMUXCommitDirty": true,
            "CMUXBranch": "refs/pull/80046/head",
            "CMUXBuildTime": built
        }
    })
}

fn render_of(request: &Value) -> Value {
    call("dev_build_mark.render", request).unwrap().unwrap()
}

const BUILT: &str = "2026-12-11T05:40:00Z";
const BUILT_UNIX: f64 = 1_796_967_600.0;

#[test]
fn gates_and_reads_stamped_metadata() {
    let answer = render_of(&request(BUILT, BUILT_UNIX + 60.0, "en_US", "UTC"));
    assert!(answer["details"].as_str().unwrap().contains("with local edits"));
    assert!(answer["details"].as_str().unwrap().contains("from PR #80046"));
    assert!(answer["details"].as_str().unwrap().contains("slot warm-a"));
    assert_eq!(render_of(&json!({"is_dev": false})), Value::Null);
    let mut other = request(BUILT, BUILT_UNIX, "en_US", "UTC");
    other["bundle_id"] = json!("com.cmuxterm.app");
    assert_eq!(render_of(&other), Value::Null);
}

#[test]
fn line_keeps_the_build_first_and_dirty_marker_with_the_short_time_on_the_same_day() {
    let answer = render_of(&request(BUILT, BUILT_UNIX + 3_600.0, "en_US", "UTC"));
    assert_eq!(answer["line"], "DEV 1a2b3c4* · warm-a · 5:40 AM · PR #80046");
}

#[test]
fn line_uses_the_full_date_on_another_day() {
    let answer = render_of(&request(BUILT, BUILT_UNIX + 86_400.0, "en_US", "UTC"));
    assert_eq!(answer["line"], "DEV 1a2b3c4* · warm-a · Dec 11, 5:40 AM · PR #80046");
}

#[test]
fn the_time_zone_decides_the_day_and_the_hour() {
    // 05:40Z is 21:40 on Dec 10 in Los Angeles; 10 hours later it is Dec 11 there.
    let same = render_of(&request(BUILT, BUILT_UNIX + 3_600.0, "en_US", "America/Los_Angeles"));
    assert!(same["line"].as_str().unwrap().contains("9:40 PM"));
    let next = render_of(&request(BUILT, BUILT_UNIX + 36_000.0, "en_US", "America/Los_Angeles"));
    assert!(next["line"].as_str().unwrap().contains("Dec 10, 9:40 PM"));
}

#[test]
fn locales_pick_the_clock_and_the_date_form() {
    let british = render_of(&request(BUILT, BUILT_UNIX + 86_400.0, "en-GB", "UTC"));
    assert!(british["line"].as_str().unwrap().contains("Dec 11, 05:40"));
    let german = render_of(&request(BUILT, BUILT_UNIX + 86_400.0, "de_DE", "UTC"));
    assert!(german["line"].as_str().unwrap().contains("2026-12-11 05:40"));
    let german_today = render_of(&request(BUILT, BUILT_UNIX + 60.0, "de_DE", "UTC"));
    assert!(german_today["line"].as_str().unwrap().contains(" · 05:40 · "));
}

#[test]
fn a_bad_stamp_or_zone_degrades_without_failing() {
    let no_time = render_of(&request("not a time", BUILT_UNIX, "en_US", "UTC"));
    assert_eq!(no_time["line"], "DEV 1a2b3c4* · warm-a · PR #80046");
    let bad_zone = render_of(&request(BUILT, BUILT_UNIX + 60.0, "en_US", "Mars/Base"));
    assert!(bad_zone["line"].as_str().unwrap().contains("5:40 AM"));
}

#[test]
fn branch_labels_match_build_refs() {
    assert_eq!(branch_label("refs/pull/12/head").as_deref(), Some("PR #12"));
    assert_eq!(branch_label("pull/12/head").as_deref(), Some("PR #12"));
    assert_eq!(branch_label("pr/7").as_deref(), Some("PR #7"));
    assert_eq!(branch_label("refs/heads/lane/x").as_deref(), Some("lane/x"));
    assert_eq!(branch_label("origin/feat-cmux-next").as_deref(), Some("feat-cmux-next"));
    assert_eq!(branch_label("HEAD"), None);
}
