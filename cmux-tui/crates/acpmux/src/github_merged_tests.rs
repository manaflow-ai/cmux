//! `github_merged.rs` against the Python original: `github_merged_cases.json` holds what the
//! Python's `merged_note` answered for each call with a stub read, generated from the Python itself.

use super::{Plan, line_from_pull, merge_pin, patterns_compile, plan, repo_of_origin};
use serde_json::{Value, json};

fn words(v: Option<&Value>) -> Vec<String> {
    v.and_then(Value::as_array)
        .map(|a| a.iter().filter_map(Value::as_str).map(str::to_owned).collect())
        .unwrap_or_default()
}

#[test]
fn every_pattern_compiles() {
    assert!(patterns_compile());
}

#[test]
fn every_plan_is_the_pythons() {
    let doc: Value = serde_json::from_str(include_str!("github_merged_cases.json"))
        .unwrap_or_else(|e| panic!("cases: {e}"));
    let all = doc.get("cases").and_then(Value::as_array).cloned().unwrap_or_default();
    assert!(all.len() > 25, "{} cases", all.len());
    // The stub read the cases were generated with: merged at a*40, head b*40.
    let pull = json!({"merged": true, "merge_commit_sha": "a".repeat(40), "head": {"sha": "b".repeat(40)}});
    for case in all {
        let args = words(case.get(0));
        let out = case.get(1).and_then(Value::as_str).unwrap_or("");
        let cwd = case.get(2).and_then(Value::as_str).map(str::to_owned);
        let want = case.get(3).cloned().unwrap_or(Value::Null);
        let want_line = want.get("line").and_then(Value::as_str);
        let got = plan(&args, out, || cwd);
        match want.get("read").and_then(Value::as_array) {
            Some(read) => {
                let repo = read.first().and_then(Value::as_str).unwrap_or("").to_owned();
                let number = read.get(1).and_then(Value::as_u64).unwrap_or(0);
                assert_eq!(got, Plan::Read { repo: repo.clone(), number }, "{args:?}");
                assert_eq!(line_from_pull(&repo, number, &pull).as_deref(), want_line, "{args:?}");
            }
            None => match want_line {
                Some(line) => assert_eq!(got, Plan::Line(line.to_owned()), "{args:?}"),
                None => assert_eq!(got, Plan::Nothing, "{args:?}"),
            },
        }
    }
}

#[test]
fn a_pull_that_is_not_merged_has_no_line() {
    let queued = json!({"merged": false, "merge_commit_sha": "a".repeat(40)});
    assert_eq!(line_from_pull("o/r", 7, &queued), None);
    let no_oid = json!({"merged": true, "merge_commit_sha": null});
    assert_eq!(line_from_pull("o/r", 7, &no_oid), None);
    let no_head = json!({"merged": true, "merge_commit_sha": "a".repeat(40)});
    assert_eq!(
        line_from_pull("o/r", 7, &no_head),
        Some(format!("merged o/r#7 at {}", "a".repeat(40)))
    );
}

#[test]
fn origin_urls_name_their_repo() {
    assert_eq!(repo_of_origin("git@github.com:o/r.git\n").as_deref(), Some("o/r"));
    assert_eq!(repo_of_origin("https://github.com/o/r\n").as_deref(), Some("o/r"));
    assert_eq!(repo_of_origin("https://example.com/o/r\n"), None);
}

#[test]
fn a_pin_is_a_full_sha_only() {
    let p = "C".repeat(40);
    let args: Vec<String> =
        ["pr", "merge", "1", "--match-head-commit", p.as_str()].map(String::from).into();
    assert_eq!(merge_pin(&args), Some("c".repeat(40)));
    let short: Vec<String> =
        ["pr", "merge", "1", "--match-head-commit", "abc"].map(String::from).into();
    assert_eq!(merge_pin(&short), None);
}
