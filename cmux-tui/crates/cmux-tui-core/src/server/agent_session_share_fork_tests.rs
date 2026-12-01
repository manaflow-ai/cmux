//! The fork bundle (`cmux.share-fork.v1`): its allowlist, the redaction of its records and diff,
//! its size cap, who may fork, and the folder's git state. The room frame's handling is tested
//! against the fake room in `agent_session_share_room_tests.rs`.
use super::*;

/// A GitHub token shaped like a real one (built, so no scanner flags this file).
fn token() -> String {
    format!("gh{}_{}", "p", "aZ3kQ9mX7pL2vB8nR4tW6yC1dF5gH0jS".repeat(2).get(..36).unwrap())
}

fn mask(text: &str) -> String {
    acpmux::secret_scan::mask(text)
}

fn record(seq: u64, kind: &str, text: &str) -> Value {
    json!({"seq": seq, "dir": "in", "kind": kind, "msg": {"text": text}})
}

#[test]
fn a_bundle_holds_only_its_allowlisted_keys_and_the_records_through_its_seq() {
    let source = Source { title: Some("Fix login".into()), harness: Some("claude".into()) };
    let records = vec![
        record(3, "agent_message", "c"),
        record(1, "user_message", "a"),
        record(2, "agent_message", "b"),
        record(4, "user_message", "d"),
        json!({"kind": "no seq"}),
    ];
    let repo = Repo {
        remote_url: Some("https://github.com/o/r.git".into()),
        head: "abc".into(),
        branch: Some("main".into()),
        diff: "diff --git a/x b/x\n".into(),
    };
    let body = bundle(&source, records, Some(3), Some(repo), mask).unwrap();
    let mut keys: Vec<&str> = body.as_object().unwrap().keys().map(String::as_str).collect();
    keys.sort_unstable();
    assert_eq!(keys, ["env", "format", "records", "repo", "source"]);
    assert_eq!(body["format"], FORMAT);
    assert_eq!(
        body["source"],
        json!({"title": "Fix login", "harness": "claude", "turn": 1, "through_seq": 3})
    );
    let seqs: Vec<u64> =
        body["records"].as_array().unwrap().iter().map(|r| r["seq"].as_u64().unwrap()).collect();
    assert_eq!(seqs, [1, 2, 3], "oldest first, through 3, none without a seq");
    assert_eq!(
        body["repo"],
        json!({"remote_url": "https://github.com/o/r.git", "head": "abc", "branch": "main",
            "diff": "diff --git a/x b/x\n"})
    );
    assert_eq!(body["env"], json!({}));
    // No folder: no `repo`; no `through`: every record.
    let all = bundle(&Source::default(), vec![record(7, "user_message", "a")], None, None, mask);
    let all = all.unwrap();
    assert!(all.get("repo").is_none(), "{all}");
    assert_eq!(all["source"], json!({"turn": 1, "through_seq": 7}));
}

#[test]
fn a_bundle_masks_every_string_of_its_records_its_title_and_its_diff() {
    let secret = token();
    let source = Source { title: Some(format!("use {secret}")), harness: None };
    let records = vec![json!({"seq": 1, "kind": "tool_call",
        "msg": {"args": [format!("echo {secret}")], "nested": {"out": secret.clone()}}})];
    let repo = Repo {
        remote_url: None,
        head: "abc".into(),
        branch: None,
        diff: format!("+TOKEN={secret}\n"),
    };
    let body = bundle(&source, records, None, Some(repo), mask).unwrap();
    let text = body.to_string();
    assert!(!text.contains(&secret), "the token survives: {text}");
    assert!(text.contains("[GitHub Personal Access Token]"), "{text}");
    assert_eq!(body["records"][0]["kind"], "tool_call", "only the strings change");
}

#[test]
fn a_bundle_past_sixteen_mib_is_refused_too_large() {
    // Records are cut at 256 KiB, so many big ones pass the cap.
    let records: Vec<Value> =
        (1..=80).map(|seq| record(seq, "agent_message", &"x".repeat(250 << 10))).collect();
    let refused = bundle(&Source::default(), records, None, None, mask);
    assert_eq!(refused, Err("share.too_large"));
    // A big diff counts too.
    let repo =
        Repo { remote_url: None, head: "abc".into(), branch: None, diff: "y".repeat(MAX_BUNDLE) };
    assert_eq!(
        bundle(&Source::default(), Vec::new(), None, Some(repo), mask),
        Err("share.too_large")
    );
    // One record over 256 KiB goes cut, as the guest page gets it.
    let one = bundle(
        &Source::default(),
        vec![record(1, "agent_message", &"z".repeat(300 << 10))],
        None,
        None,
        mask,
    )
    .unwrap();
    assert_eq!(one["records"][0]["truncated"], true);
}

#[test]
fn only_an_active_talk_or_drive_guest_may_fork() {
    for (state, role, may) in [
        (GuestState::Active, Role::View, false),
        (GuestState::Active, Role::Talk, true),
        (GuestState::Active, Role::Drive, true),
        (GuestState::Kicked, Role::Drive, false),
        (GuestState::Left, Role::Talk, false),
    ] {
        assert_eq!(may_fork(state, role), may, "{state:?} {role:?}");
    }
}

#[test]
fn a_remote_loses_its_credentials() {
    let secret = token();
    assert_eq!(
        clean_remote(&format!("https://x-access-token:{secret}@github.com/o/r.git?a=b#c"))
            .as_deref(),
        Some("https://github.com/o/r.git")
    );
    assert_eq!(clean_remote("git@github.com:o/r.git").as_deref(), Some("git@github.com:o/r.git"));
    assert_eq!(clean_remote("file:///home/me/r.git"), None, "a local path names the home");
    assert_eq!(clean_remote("/home/me/r.git"), None);
    assert_eq!(clean_remote("../r.git"), None);
    assert_eq!(
        clean_remote(&format!("me:{secret}@github.com:o/r.git")),
        None,
        "a password in an scp-like remote"
    );
    assert_eq!(clean_remote("me@github.com:o/r.git").as_deref(), Some("github.com:o/r.git"));
    assert!(!valid_id("../x") && !valid_id("") && valid_id("f_1-a"));
}

/// A folder this test makes, removed with it.
struct Scratch(std::path::PathBuf);

impl Scratch {
    fn new() -> Self {
        let name =
            format!("cmux-share-fork-{}-{:?}", std::process::id(), std::thread::current().id());
        let dir = std::env::temp_dir()
            .join(name.replace(|c: char| !c.is_ascii_alphanumeric() && c != '-', ""));
        std::fs::create_dir_all(&dir).unwrap();
        Self(dir)
    }
}

impl Drop for Scratch {
    fn drop(&mut self) {
        let _ = std::fs::remove_dir_all(&self.0);
    }
}

fn sh(dir: &Path, args: &[&str]) {
    let ok = Command::new("git")
        .arg("-C")
        .arg(dir)
        .args(["-c", "user.name=t", "-c", "user.email=t@example.com", "-c", "commit.gpgsign=false"])
        .args(args)
        .stdout(Stdio::null())
        .stderr(Stdio::null())
        .status()
        .unwrap()
        .success();
    assert!(ok, "git {args:?}");
}

#[test]
fn a_folders_state_is_its_pushed_commit_and_the_diff_from_it() {
    let root = Scratch::new();
    let (upstream, work) = (root.0.join("up.git"), root.0.join("work"));
    assert!(repo_of(&root.0).unwrap().is_none(), "no git folder: no repo");
    std::fs::create_dir(&work).unwrap();
    sh(&work, &["init", "-q", "-b", "main"]);
    std::fs::write(work.join("a.txt"), "one\n").unwrap();
    sh(&work, &["add", "."]);
    sh(&work, &["commit", "-q", "-m", "one"]);
    // Not pushed anywhere: no remote, head is HEAD, the diff is the working tree's.
    std::fs::write(work.join("a.txt"), "two\n").unwrap();
    let local = repo_of(&work).unwrap().unwrap();
    let head = line(&work, &["rev-parse", "HEAD"]).unwrap();
    assert_eq!(
        (local.remote_url, local.head.clone(), local.branch.as_deref()),
        (None, head.clone(), Some("main"))
    );
    assert!(local.diff.contains("-one") && local.diff.contains("+two"), "{}", local.diff);
    // Pushed, then a local commit: head is the pushed commit, the diff carries the rest.
    sh(&work, &["remote", "add", "origin", "https://example.com/o/r.git"]);
    sh(&work, &["update-ref", "refs/remotes/origin/main", "HEAD"]);
    sh(&work, &["config", "branch.main.remote", "origin"]);
    sh(&work, &["config", "branch.main.merge", "refs/heads/main"]);
    sh(&work, &["commit", "-q", "-am", "two"]);
    std::fs::write(work.join("b.bin"), [0u8, 159, 146, 150]).unwrap();
    sh(&work, &["add", "b.bin"]);
    let pushed = repo_of(&work).unwrap().unwrap();
    assert_eq!(pushed.head, head, "the commit the remote has");
    assert_eq!(pushed.remote_url.as_deref(), Some("https://example.com/o/r.git"));
    assert!(
        pushed.diff.contains("+two") && pushed.diff.contains("GIT binary patch"),
        "{}",
        pushed.diff
    );
    // A path remote names a folder of this machine, not one a forker can fetch: left out, and
    // the diff is from HEAD.
    sh(&work, &["remote", "set-url", "origin", upstream.to_str().unwrap()]);
    let path = repo_of(&work).unwrap().unwrap();
    assert_eq!(path.remote_url, None);
    assert_ne!(path.head, head);
}
