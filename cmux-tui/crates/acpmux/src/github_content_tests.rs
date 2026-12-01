//! `github_content.rs` against the Python original: `github_content_cases.json` holds what the Python's
//! `content_kind` and `empty_write` answered for each call, generated from the Python itself.

use super::{content_kind, empty_write, parse};
use serde_json::Value;

fn cases(key: &str) -> Vec<Value> {
    let doc: Value = serde_json::from_str(include_str!("github_content_cases.json"))
        .unwrap_or_else(|e| panic!("cases: {e}"));
    doc.get(key).and_then(Value::as_array).cloned().unwrap_or_default()
}

fn words(v: Option<&Value>) -> Vec<String> {
    v.and_then(Value::as_array)
        .map(|a| a.iter().filter_map(Value::as_str).map(str::to_owned).collect())
        .unwrap_or_default()
}

#[test]
fn every_kind_is_the_pythons() {
    let all = cases("kind");
    assert!(all.len() > 60, "{} cases", all.len());
    for case in all {
        let args = words(case.get(0));
        let want = case.get(1).and_then(Value::as_str);
        assert_eq!(content_kind(&args, None), want, "{args:?}");
    }
}

#[test]
fn every_empty_answer_is_the_pythons() {
    let all = cases("empty");
    assert!(all.len() > 25, "{} cases", all.len());
    for case in all {
        let args = words(case.get(0));
        let out = case.get(1).and_then(Value::as_str).unwrap_or("");
        let want = case.get(2).and_then(Value::as_str);
        assert_eq!(empty_write(&args, out, None).as_deref(), want, "{args:?} {out:?}");
    }
}

#[test]
fn an_input_file_mutation_is_judged_from_the_file() {
    let dir = tempfile::tempdir().unwrap_or_else(|e| panic!("tempdir: {e}"));
    let doc = dir.path().join("m.json");
    let write = |q: &str| {
        std::fs::write(&doc, serde_json::json!({"query": q, "variables": {"r": "R"}}).to_string())
            .unwrap_or_else(|e| panic!("write: {e}"));
    };
    write("mutation($r:ID!){createIssue(input:{repositoryId:$r,title:\"t\"}){issue{url}}}");
    let args: Vec<String> =
        ["api", "graphql", "--input", "m.json"].into_iter().map(str::to_owned).collect();
    // Relative to the caller's directory, as gh reads it.
    assert_eq!(content_kind(&args, Some(dir.path())), Some("comment"));
    assert!(
        empty_write(&args, r#"{"data":{"createIssue":{"issue":null}}}"#, Some(dir.path()))
            .is_some()
    );
    write("query { viewer { login } }");
    assert_eq!(content_kind(&args, Some(dir.path())), None);
    let stdin: Vec<String> =
        ["api", "graphql", "--input", "-"].into_iter().map(str::to_owned).collect();
    assert_eq!(content_kind(&stdin, None), None);
}

#[test]
fn flags_parse_as_gh_reads_them() {
    let args: Vec<String> = ["api", "-iXpost", "repos//o/r/issues/?a=1", "-H", "x: y"]
        .into_iter()
        .map(str::to_owned)
        .collect();
    let call = parse(&args, None);
    assert_eq!(call.method, "POST");
    assert_eq!(call.path, "repos/o/r/issues");
    // A merge's -s is a switch, so 5 is the PR's number, not its value.
    let merge: Vec<String> = ["pr", "merge", "-s", "5"].into_iter().map(str::to_owned).collect();
    assert_eq!(parse(&merge, None).words, ["pr", "merge", "5"]);
    // A dangling value flag at the end does not panic.
    let dangling: Vec<String> = ["api", "-X"].into_iter().map(str::to_owned).collect();
    assert_eq!(parse(&dangling, None).method, "GET");
}

#[test]
fn every_pattern_compiles() {
    for pattern in super::patterns() {
        assert!(pattern.compiled());
    }
}
