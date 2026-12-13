use super::*;
use serde_json::json;

#[test]
fn parse_gates_and_reads_stamped_metadata() {
    let request = json!({
        "is_dev": true,
        "bundle_id": "com.cmuxterm.app.debug.warm-a",
        "tag": "warm-a",
        "info": {
            "CMUXCommit": "1a2b3c4d5e6f",
            "CMUXCommitDirty": true,
            "CMUXBranch": "refs/pull/80046/head",
            "CMUXBuildTime": "2026-12-11T05:40:00Z"
        }
    });
    let answer = call("dev_build_mark.parse", &request).unwrap().unwrap();
    assert_eq!(answer["commit"], "1a2b3c4d5e6f");
    assert_eq!(answer["dirty"], true);
    assert_eq!(answer["slot"], "warm-a");
    assert_eq!(answer["branch"], "PR #80046");
    assert!(
        answer["details"]
            .as_str()
            .unwrap()
            .contains("with local edits")
    );
    assert_eq!(
        call("dev_build_mark.parse", &json!({"is_dev": false}))
            .unwrap()
            .unwrap(),
        Value::Null
    );
}

#[test]
fn line_keeps_the_build_first_and_dirty_marker() {
    // Built on the same day as now (offset 0): the short time.
    let answer = call(
        "dev_build_mark.line",
        &json!({
            "commit": "1a2b3c4d5e6f",
            "dirty": true,
            "slot": "warm-a",
            "built_unix": 864050.0,
            "now_unix": 864100.0,
            "offset": 0,
            "built_short": "05:40",
            "built_long": "Dec 10, 05:40",
            "branch": "lane/dev-build-rollback"
        }),
    )
    .unwrap()
    .unwrap();
    assert_eq!(
        answer["line"],
        "DEV 1a2b3c4* · warm-a · 05:40 · lane/dev-build-rollback"
    );
}

#[test]
fn line_uses_the_full_date_on_another_day() {
    // Built the day before (offset 0): the full date.
    let answer = call(
        "dev_build_mark.line",
        &json!({
            "commit": "1a2b3c4d5e6f",
            "dirty": false,
            "built_unix": 777650.0,
            "now_unix": 864100.0,
            "offset": 0,
            "built_short": "05:40",
            "built_long": "Dec 9, 05:40"
        }),
    )
    .unwrap()
    .unwrap();
    assert_eq!(answer["line"], "DEV 1a2b3c4 · Dec 9, 05:40");
}

#[test]
fn branch_labels_match_build_refs() {
    assert_eq!(branch_label("refs/pull/12/head").as_deref(), Some("PR #12"));
    assert_eq!(branch_label("pull/12/head").as_deref(), Some("PR #12"));
    assert_eq!(branch_label("pr/7").as_deref(), Some("PR #7"));
    assert_eq!(branch_label("refs/heads/lane/x").as_deref(), Some("lane/x"));
    assert_eq!(
        branch_label("origin/feat-cmux-next").as_deref(),
        Some("feat-cmux-next")
    );
    assert_eq!(branch_label("HEAD"), None);
}
