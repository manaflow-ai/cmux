//! Cases for the squash co-author rewrite.

use super::*;

const SHA: &str = "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa";
const LEO_TRAILER: &str =
    "Co-authored-by: Leo Li <13091533+teamleaderleo@users.noreply.github.com>";

// The struct-literal gate keeps `..Default::default()` so a new field does not break these.
#[allow(clippy::needless_update)]
fn leo() -> Person {
    Person {
        name: "Leo Li".into(),
        login: Some("teamleaderleo".into()),
        email: "13091533+teamleaderleo@users.noreply.github.com".into(),
        also: vec!["cheerleaderleo@outlook.com".into()],
        ..Default::default()
    }
}

fn ana() -> Person {
    Person {
        name: "Ana Dev".into(),
        login: Some("anadev".into()),
        email: "7+anadev@users.noreply.github.com".into(),
        ..Default::default()
    }
}

// The struct-literal gate keeps `..Default::default()` so a new field does not break these.
#[allow(clippy::needless_update)]
fn commit_by(headline: &str, body: &str, name: &str, email: &str, login: Option<&str>) -> Commit {
    Commit {
        headline: headline.into(),
        body: body.into(),
        authors: vec![Author {
            name: name.into(),
            email: email.into(),
            login: login.map(str::to_owned),
            ..Default::default()
        }],
    }
}

fn commit(headline: &str, body: &str) -> Commit {
    commit_by(headline, body, "Leo", "cheerleaderleo@outlook.com", Some("teamleaderleo"))
}

fn pr(commits: Vec<Commit>) -> Pr {
    Pr {
        setting: "COMMIT_MESSAGES".into(),
        head: SHA.into(),
        body: "PR body".into(),
        author: "cmux-agents-lander[bot]".into(),
        commits,
    }
}

fn argv(words: &[&str]) -> Vec<String> {
    words.iter().map(|w| w.to_string()).collect()
}

/// plan + message_for + apply, as `rewrite` runs them, with the read given.
fn rewritten(words: &[&str], people: &[Person], read: Option<Pr>) -> Option<Vec<String>> {
    let a = argv(words);
    let p = plan(&a)?;
    let body = message_for(people, read.as_ref(), p.pin.as_deref())?;
    Some(apply(&a, &p, &body))
}

#[test]
fn credited_by_login_email_alias_and_trailer() {
    assert!(credited(&leo(), "teamleaderleo", &[]));
    let no_login = commit_by("x", "", "Leo", "cheerleaderleo@outlook.com", None);
    assert!(credited(&leo(), "cmux-agents-lander[bot]", &[no_login]));
    let trailer = commit("x", "Co-authored-by: Ana <7+anadev@users.noreply.github.com>");
    assert!(credited(&ana(), "teamleaderleo", &[trailer]));
    assert!(!credited(&ana(), "teamleaderleo", &[commit("x", "")]));
}

#[test]
fn append_trailers_joins_the_trailer_block_once() {
    let m = "title\n\nbody\n\nCo-authored-by: Claude Opus 5.5 <noreply@anthropic.com>\n";
    let out = append_trailers(m, &[leo(), ana()]);
    assert!(out.ends_with(&format!(
        "<noreply@anthropic.com>\n{LEO_TRAILER}\nCo-authored-by: Ana Dev <7+anadev@users.noreply.github.com>\n"
    )));
    assert_eq!(append_trailers(&out, &[leo(), ana()]), out);
    assert_eq!(append_trailers("just a body", &[leo()]), format!("just a body\n\n{LEO_TRAILER}\n"));
}

#[test]
fn everyone_credited_leaves_the_call() {
    let words = ["pr", "merge", "7", "-R", "o/r", "--squash"];
    assert_eq!(rewritten(&words, &[leo()], Some(pr(vec![commit("x", "")]))), None);
}

#[test]
fn two_commits_list_both_and_credit_the_missing() {
    let commits = vec![
        commit("one", "first\n\nAgent-Session: s1"),
        commit_by(
            "two",
            "",
            "Bot",
            "41898282+github-actions[bot]@users.noreply.github.com",
            Some("github-actions[bot]"),
        ),
    ];
    let url = "https://github.com/o/r/pull/7";
    let pin = format!("--match-head-commit={SHA}");
    let out =
        rewritten(&["pr", "merge", url, "--squash", &pin], &[leo(), ana()], Some(pr(commits)))
            .unwrap();
    assert_eq!(out[out.len() - 2], "--body");
    assert_eq!(
        out.last().unwrap(),
        "* one\n\nfirst\n\nAgent-Session: s1\n\n* two\n\n---------\n\nCo-authored-by: Leo <cheerleaderleo@outlook.com>\nCo-authored-by: Bot <41898282+github-actions[bot]@users.noreply.github.com>\nCo-authored-by: Ana Dev <7+anadev@users.noreply.github.com>"
    );
    assert_eq!(plan(&argv(&["pr", "merge", url, "--squash"])).unwrap().repo, "o/r");
}

#[test]
fn single_commit_uses_its_body_or_the_pr_body() {
    let one = || vec![commit_by("x", "the body", "Bot", "b@x", Some("github-actions[bot]"))];
    let words = ["pr", "merge", "#7", "--repo", "o/r", "-s"];
    let out = rewritten(&words, &[leo()], Some(pr(one()))).unwrap();
    assert_eq!(
        out.last().unwrap(),
        &format!("the body\n\nCo-authored-by: Bot <b@x>\n{LEO_TRAILER}")
    );
    let mut p = pr(one());
    p.setting = "PR_BODY".into();
    let out = rewritten(&words, &[leo()], Some(p)).unwrap();
    assert!(out.last().unwrap().starts_with("PR body\n\nCo-authored-by: Bot <b@x>\n"));
}

#[test]
fn refusals_leave_the_call() {
    let read = || Some(pr(vec![commit_by("x", "b", "Bot", "b@x", None)]));
    assert_eq!(
        rewritten(
            &["pr", "merge", "7", "-R", "o/r", "--squash", "--match-head-commit", "bbbb"],
            &[leo()],
            read()
        ),
        None
    );
    assert_eq!(rewritten(&["pr", "merge", "7", "--squash"], &[leo()], read()), None);
    assert_eq!(rewritten(&["pr", "merge", "-R", "o/r", "--squash"], &[leo()], read()), None);
    assert_eq!(rewritten(&["pr", "merge", "7", "-R", "o/r", "--merge"], &[leo()], read()), None);
    assert_eq!(
        rewritten(
            &["pr", "merge", "7", "-R", "o/r", "--squash", "--body", "mine"],
            &[leo()],
            read()
        ),
        None
    );
    assert_eq!(
        rewritten(&["pr", "merge", "7", "-R", "o/r", "--squash", "--auto"], &[leo()], read()),
        None
    );
    assert_eq!(rewritten(&["pr", "merge", "7", "-R", "o/r", "--squash"], &[leo()], None), None);
    assert!(rewritten(&["pr", "merge", "7", "-R", "o/r", "--squash"], &[leo()], read()).is_some());
}

#[test]
fn api_merge_gets_a_commit_message_field() {
    let read = || Some(pr(vec![commit_by("x", "b", "Leo", "x@x", None)]));
    let sha = format!("sha={SHA}");
    let words =
        ["api", "-X", "PUT", "repos/o/r/pulls/7/merge", "-f", &sha, "-f", "merge_method=squash"];
    let out = rewritten(&words, &[leo()], read()).unwrap();
    assert_eq!(out[out.len() - 2], "-f");
    assert!(
        out.last()
            .unwrap()
            .starts_with("commit_message=b\n\nCo-authored-by: Leo <x@x>\nCo-authored-by: Leo Li")
    );
    let mut own = words.to_vec();
    own.extend(["-f", "commit_message=mine"]);
    assert_eq!(rewritten(&own, &[leo()], read()), None);
    let merge = ["api", "-X", "PUT", "repos/o/r/pulls/7/merge", "-f", "merge_method=merge"];
    assert_eq!(rewritten(&merge, &[leo()], read()), None);
}

#[test]
fn off_switch_and_config() {
    assert!(
        switched_off(Some("off"))
            && switched_off(Some("No"))
            && !switched_off(None)
            && !switched_off(Some("on"))
    );
    assert!(load(Some(r#"{"enabled": false, "people": []}"#)).is_empty());
    assert!(load(None).is_empty());
    assert!(load(Some("not json")).is_empty());
    assert!(load(Some(r#"{"enabled": true}"#)).is_empty());
    let both = r#"{"people": [{"name": "Leo Li", "login": "teamleaderleo", "email": "13091533+teamleaderleo@users.noreply.github.com", "also": ["cheerleaderleo@outlook.com"]}, {"name": "Ana Dev", "login": "anadev", "email": "7+anadev@users.noreply.github.com"}, {"name": "no email"}]}"#;
    assert_eq!(load(Some(both)), vec![leo(), ana()]);
}

#[test]
fn parse_pr_drops_a_cut_commit_list() {
    let doc = serde_json::json!({"data": {"repository": {"squashMergeCommitMessage": "PR_BODY", "pullRequest": {
        "headRefOid": SHA, "body": "b", "author": {"login": "me"},
        "commits": {"totalCount": 1, "nodes": [{"commit": {"messageHeadline": "h", "messageBody": "", "authors": {"nodes": [{"name": "N", "email": "e@x", "user": null}]}}}]}}}}});
    let p = parse_pr(&doc).unwrap();
    assert_eq!(
        (p.setting.as_str(), p.author.as_str(), p.commits[0].authors[0].login.clone()),
        ("PR_BODY", "me", None)
    );
    let mut cut = doc.clone();
    cut["data"]["repository"]["pullRequest"]["commits"]["totalCount"] = 300.into();
    assert_eq!(parse_pr(&cut), None);
}
