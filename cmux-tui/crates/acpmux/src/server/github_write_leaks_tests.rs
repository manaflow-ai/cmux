use super::*;

fn words(w: &[&str]) -> Vec<String> {
    w.iter().map(|s| (*s).to_owned()).collect()
}

fn argv(w: &[&str]) -> Vec<String> {
    words(w)
}

#[test]
fn a_private_name_is_found_only_as_a_whole_name() {
    let hosts = words(&["fs-agent-lane-13", "lane-13", "10.0.4.17"]);
    assert_eq!(leaks("ran on FS-AGENT-LANE-13 today", &hosts, &[]).len(), 1);
    // Not inside a longer name, a path or an address.
    assert!(leaks("fs-agent-lane-130 and /srv/fs-agent-lane-13.d/x", &hosts[..1], &[]).is_empty());
    assert!(leaks("10.0.4.171", &hosts[2..], &[]).is_empty());
    // A sentence's full stop still ends the name.
    assert_eq!(leaks("it ran on fs-agent-lane-13.", &hosts[..1], &[]).len(), 1);
    // Short words are ordinary words, never checked.
    assert!(leaks("the ios app", &words(&["ios"]), &[]).is_empty());
}

#[test]
fn a_readable_agent_link_and_the_session_id_are_found() {
    let found = leaks(
        "see cmux://agent/claude/abc and deeplink/agent?host=x&session=y; id 01a227b4-2d65",
        &[],
        &words(&["01a227b4-2d65"]),
    );
    assert_eq!(found.len(), 3, "{found:?}");
    assert!(found[2].contains("session"));
    // An opaque link is fine.
    assert!(leaks("deeplink/agent?id=aid-12345678", &[], &[]).is_empty());
}

#[test]
fn texts_reads_titles_bodies_and_body_files() {
    let t = texts(&argv(&[
        "pr",
        "create",
        "--title",
        "T",
        "-b",
        "B",
        "--body-file=f.md",
        "-R",
        "o/r",
        "--",
        "--body",
        "no",
    ]));
    assert_eq!(
        t,
        vec![Text::Inline("T".into()), Text::Inline("B".into()), Text::File("f.md".into())]
    );
    let t = texts(&argv(&[
        "api",
        "repos/o/r/issues/1/comments",
        "-f",
        "body=hi",
        "-F",
        "title=@t.md",
        "-f",
        "ref=x",
        "--input",
        "in.json",
    ]));
    assert_eq!(
        t,
        vec![Text::Inline("hi".into()), Text::File("t.md".into()), Text::File("in.json".into())]
    );
    // A merge, a label or a view posts no text.
    assert!(texts(&argv(&["pr", "merge", "1", "--squash", "-t", "x"])).is_empty());
    assert!(texts(&argv(&["label", "create", "fs-agent-lane-13"])).is_empty());
}

#[test]
fn check_refuses_a_public_leak_and_lets_a_private_repo_through() {
    let dir = tempfile::tempdir().unwrap();
    std::fs::write(dir.path().join("b.md"), "built on gcp-agent-lane-15\n").unwrap();
    let cwd = dir.path().to_str();
    let guard = Guard { private: false, words: words(&["gcp-agent-lane-15"]) };
    let args = argv(&["pr", "comment", "1", "--body-file", "b.md"]);
    let e = check(&args, cwd, &guard, &[]).unwrap_err();
    let data = e.data.unwrap();
    assert_eq!(data["reason"], json!("github.write.leak"));
    assert_eq!(data["found"], json!(["the private name \"gcp-agent-lane-15\""]));
    assert!(check(&args, cwd, &Guard { private: true, ..guard }, &[]).is_ok());
    // A clean body posts; a body that can't be read, or stdin, is refused.
    let guard = Guard { private: false, words: words(&["gcp-agent-lane-15"]) };
    assert!(check(&argv(&["pr", "comment", "1", "-b", "fine"]), cwd, &guard, &[]).is_ok());
    assert!(check(&argv(&["pr", "comment", "1", "-F", "gone.md"]), cwd, &guard, &[]).is_err());
    assert!(check(&argv(&["pr", "comment", "1", "-F", "-"]), cwd, &guard, &[]).is_err());
    // The calling session's id, which the daemon adds itself.
    let sid = words(&["2cdc0869-cf4e-4cf8"]);
    assert!(
        check(&argv(&["issue", "create", "-t", "x 2cdc0869-cf4e-4cf8"]), cwd, &guard, &sid)
            .is_err()
    );
}

#[test]
fn guard_of_reads_private_and_words() {
    assert_eq!(guard_of(&json!({})).unwrap(), Guard::default());
    let g = guard_of(&json!({"private": true, "leakWords": ["abcdef"]})).unwrap();
    assert!(g.private && g.words == ["abcdef"]);
    assert!(guard_of(&json!({"private": "yes"})).is_err());
    assert!(guard_of(&json!({"leakWords": [1]})).is_err());
}

#[test]
fn the_daemons_private_list_decides_when_it_has_one() {
    let dir = tempfile::tempdir().unwrap();
    let f = dir.path().join("private-repos.json");
    std::fs::write(&f, r#"{"about":"x","private":["Owner/Secret"],"ids":{}}"#).unwrap();
    let list = read_list(&f);
    assert_eq!(list, ["owner/secret"]);
    assert!(is_private(false, Some("owner/secret"), Some(&list)));
    // A caller's private: true for a repo not in the list is ignored.
    assert!(!is_private(true, Some("manaflow-ai/cmux"), Some(&list)));
    assert!(!is_private(true, None, Some(&list)));
    // No list: the caller's word.
    assert!(is_private(true, Some("x/y"), None));
    // An unreadable or unparsable list makes every repo public.
    assert!(read_list(&dir.path().join("gone.json")).is_empty());
    std::fs::write(&f, "not json").unwrap();
    assert!(read_list(&f).is_empty());
}

#[test]
fn named_repo_reads_the_flag_and_the_api_path() {
    assert_eq!(
        named_repo(&argv(&["pr", "comment", "1", "-R", "github.com/o/r"])).as_deref(),
        Some("o/r")
    );
    assert_eq!(named_repo(&argv(&["pr", "comment", "1", "--repo=o/r"])).as_deref(), Some("o/r"));
    assert_eq!(named_repo(&argv(&["api", "/repos/o/r/issues/1/comments"])).as_deref(), Some("o/r"));
    assert_eq!(named_repo(&argv(&["api", "repos/{owner}/{repo}/pulls"])), None);
    assert_eq!(named_repo(&argv(&["pr", "comment", "1"])), None);
}
