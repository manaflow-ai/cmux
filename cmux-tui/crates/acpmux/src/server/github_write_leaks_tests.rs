//! The cases of leo-workspace's `tools/test_public_body_guard.py` for `leaks()` and `whole()`,
//! with made-up host names: a test in this public repo names no real host.

use super::*;
use serde_json::json;

fn hosts() -> Vec<String> {
    ["lab-box-7", "node14", "rack-lane-1", "edge-canary", "100.64.1.2"]
        .iter()
        .map(|s| s.to_string())
        .collect()
}

fn s(v: &[&str]) -> Vec<String> {
    v.iter().map(|w| w.to_string()).collect()
}

#[test]
fn a_host_alias_or_address_is_a_host() {
    for text in
        ["the edge-canary runner", "ssh 100.64.1.2", "rack-lane-1 said SHIP", "ran on NODE14"]
    {
        assert!(!leaks(text, &hosts()).is_empty(), "{text}");
    }
}

#[test]
fn a_host_inside_a_longer_word_or_path_is_not_one() {
    for text in [
        "node14s-mac-mini",
        "scripts/node140.sh",
        "the 100.64.1.23 thing",
        "id review-1-lab-box-7",
        "tools/lab-box-7.py stays",
        "x.lab-box-7",
    ] {
        assert_eq!(leaks(text, &hosts()), vec![], "{text}");
    }
}

#[test]
fn a_host_before_a_sentence_end_is_one() {
    assert!(whole("lab-box-7", "Ran on lab-box-7."));
    assert!(whole("lab-box-7", "(lab-box-7)"));
    assert!(!whole("lab-box-7", "lab-box-7.local"));
}

#[test]
fn a_readable_agent_link_leaks() {
    let l = leaks("see cmux://agent/claude/abc123 now", &[]);
    assert!(matches!(l.as_slice(), [Leak::AgentLink(_)]));
    assert!(!leaks("x deeplink/agent?foo=1&session=abc", &[]).is_empty());
    assert_eq!(leaks("nothing here", &hosts()), vec![]);
}

#[test]
fn each_leak_is_named_once_and_never_in_full() {
    let l = leaks("node14 and node14 again", &hosts());
    assert_eq!(l, vec![Leak::Host("node14".into())]);
    let said = l[0].said();
    assert!(!said.contains("node14"), "{said}");
    assert!(said.contains("'nod…'"), "{said}");
}

#[test]
fn names_keep_numbered_aliases_and_addresses() {
    let doc = json!({"machines": {
        "lab-box-7": {"aliases": ["ios", "box7"], "address": {"tail": "100.64.1.2"}},
        "ab": {}
    }});
    let n = names_of(&doc);
    assert!(n.contains(&"lab-box-7".to_string()));
    assert!(n.contains(&"box7".to_string()));
    assert!(n.contains(&"100.64.1.2".to_string()));
    assert!(!n.contains(&"ios".to_string()), "an alias with no digit is an ordinary word");
    assert!(!n.contains(&"ab".to_string()), "shorter than 3");
    assert!(n.windows(2).all(|w| w[0].len() >= w[1].len()), "longest first");
}

#[test]
fn the_repo_comes_from_repo_flags_or_an_api_path() {
    assert_eq!(repo_of(&s(&["pr", "comment", "1", "-R", "Org/Pub"])), Some("org/pub".into()));
    assert_eq!(repo_of(&s(&["pr", "edit", "--repo=org/pub"])), Some("org/pub".into()));
    assert_eq!(repo_of(&s(&["pr", "edit", "-Rorg/pub"])), Some("org/pub".into()));
    assert_eq!(
        repo_of(&s(&["api", "-X", "POST", "repos/org/pub/issues/1/comments", "-f", "body=x"])),
        Some("org/pub".into())
    );
    assert_eq!(repo_of(&s(&["pr", "comment", "1", "-b", "x"])), None);
}

#[test]
fn a_private_repo_or_an_unnamed_one_is_not_judged() {
    let private = vec!["org/priv".to_string()];
    let call = s(&["pr", "comment", "1", "-R", "org/priv", "-b", "ran on node14"]);
    assert_eq!(check_call(&call, None, &hosts(), &private), vec![]);
    let call = s(&["pr", "comment", "1", "-b", "ran on node14"]);
    assert_eq!(check_call(&call, None, &hosts(), &private), vec![]);
    let call = s(&["pr", "comment", "1", "-R", "org/pub", "-b", "ran on node14"]);
    assert_eq!(check_call(&call, None, &hosts(), &private), vec![Leak::Host("node14".into())]);
}

#[test]
fn body_file_title_and_attached_forms_are_read() {
    let dir = tempfile::tempdir().unwrap();
    let path = dir.path().join("body.md");
    std::fs::write(&path, "Ran on lab-box-7.").unwrap();
    let p = path.to_str().unwrap();
    let rel = dir.path().to_str().unwrap();
    let cases: Vec<(Vec<String>, Option<&str>)> = vec![
        (s(&["pr", "create", "-R", "org/pub", "--body-file", p]), None),
        (s(&["pr", "create", "-R", "org/pub", "-F", p]), None),
        (s(&["pr", "create", "-R", "org/pub", &format!("--body-file={p}")]), None),
        (s(&["pr", "create", "-R", "org/pub", &format!("-F{p}")]), None),
        (s(&["pr", "create", "-R", "org/pub", "--body-file", "body.md"]), Some(rel)),
        (s(&["pr", "create", "-R", "org/pub", "--title=lab-box-7 fix"]), None),
        (s(&["pr", "create", "-R", "org/pub", "-tlab-box-7"]), None),
        (s(&["api", "repos/org/pub/issues/1/comments", "-F", &format!("body=@{p}")]), None),
    ];
    for (args, cwd) in cases {
        assert_eq!(
            check_call(&args, cwd, &hosts(), &[]),
            vec![Leak::Host("lab-box-7".into())],
            "{args:?}"
        );
    }
}

#[test]
fn an_api_field_is_text_not_a_file() {
    let args = s(&["api", "repos/org/pub/issues/1/comments", "-F", "body=plain words"]);
    assert_eq!(body_files(&args), Vec::<String>::new());
}
