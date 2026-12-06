use serde_json::{Value, json};

use cmux_tui::cli::command::{CommandPlan, parse};
use cmux_tui::cli::Surface;

const WS: &str = "ws_00000000000000000000000000000004";
const TERM: &str = "term_00000000000000000000000000000008";
const SCREEN: &str = "screen_00000000000000000000000000000005";

/// Operation name and params without the routing defaults.
fn sent(args: &[&str]) -> (String, Value) {
    let args = args.iter().map(|value| (*value).to_string()).collect::<Vec<_>>();
    let plan = match parse(&args, Surface::Cmux) {
        Ok(CommandPlan::Protocol(plan)) => *plan,
        Ok(_) => panic!("{args:?} is not a protocol plan"),
        Err(error) => panic!("{args:?}: {error}"),
    };
    let mut params = plan.params.as_object().unwrap().clone();
    assert_eq!(params.remove("machine"), Some(json!("current")), "{args:?}");
    assert_eq!(params.remove("session"), Some(json!("current")), "{args:?}");
    (plan.operation.name().unwrap(), Value::Object(params))
}

fn rejects(args: &[&str]) -> String {
    let args = args.iter().map(|value| (*value).to_string()).collect::<Vec<_>>();
    match parse(&args, Surface::Cmux) {
        Err(error) => error.0,
        Ok(_) => panic!("accepted {args:?}"),
    }
}

#[test]
fn git_reads_the_current_directory_unless_given_a_target() {
    let here = std::env::current_dir().unwrap().to_string_lossy().into_owned();
    assert_eq!(sent(&["git", "status"]), ("git.status".into(), json!({"path": here})));
    assert_eq!(
        sent(&["git", "diff"]),
        ("git.diff".into(), json!({"path": here, "scope": "uncommitted"}))
    );
    let nested = std::env::current_dir().unwrap().join("src").to_string_lossy().into_owned();
    assert_eq!(
        sent(&["git", "status", "--path", "src"]),
        ("git.status".into(), json!({"path": nested}))
    );
    assert_eq!(
        sent(&["git", "status", "--terminal", TERM]),
        ("git.status".into(), json!({"terminal": TERM}))
    );
    assert_eq!(
        sent(&["git", "status", "--screen", SCREEN]),
        ("git.status".into(), json!({"screen": SCREEN}))
    );
    assert_eq!(
        sent(&["git", "diff", "--workspace", WS, "--scope", "branch"]),
        ("git.diff".into(), json!({"workspace": WS, "scope": "branch"}))
    );
}

#[test]
fn git_diff_takes_bounds_a_patch_and_paths() {
    assert_eq!(
        sent(&[
            "git",
            "diff",
            "--path",
            "/repo",
            "--patch",
            "--max-patch-bytes",
            "4096",
            "--max-files",
            "20",
            "src",
            "README.md",
        ]),
        (
            "git.diff".into(),
            json!({
                "path": "/repo",
                "scope": "uncommitted",
                "include_patch": true,
                "max_patch_bytes": 4096,
                "max_files": 20,
                "paths": ["src", "README.md"],
            })
        )
    );
}

#[test]
fn git_diff_and_checkpoint_diff_read_the_next_page_of_files_and_of_a_patch() {
    let revision = "0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef";
    let pages =
        ["--after-path", "src/a.rs", "--patch-offset", "65536", "--patch-revision", revision];
    let mut diff = vec!["git", "diff", "--path", "/repo", "--patch"];
    diff.extend(pages);
    diff.push("src/big.rs");
    assert_eq!(
        sent(&diff),
        (
            "git.diff".into(),
            json!({
                "path": "/repo",
                "scope": "uncommitted",
                "include_patch": true,
                "after_path": "src/a.rs",
                "patch_offset": "65536",
                "patch_revision": revision,
                "paths": ["src/big.rs"],
            })
        )
    );
    let id = "ckpt_00000000000000000000000000000001";
    let mut checkpoint = vec!["git", "checkpoint", "diff", id, "--path", "/repo", "--patch"];
    checkpoint.extend(pages);
    checkpoint.extend(["--only", "src/big.rs"]);
    assert_eq!(
        sent(&checkpoint),
        (
            "git.checkpoint.diff".into(),
            json!({
                "path": "/repo",
                "from": id,
                "include_patch": true,
                "after_path": "src/a.rs",
                "patch_offset": "65536",
                "patch_revision": revision,
                "paths": ["src/big.rs"],
            })
        )
    );
    // The first page starts at 0 and has no revision yet.
    let (_, first) =
        sent(&["git", "diff", "--path", "/repo", "--patch", "--patch-offset", "0", "f"]);
    assert_eq!(first["patch_offset"], json!("0"));
    let not_hex = "g".repeat(64);
    for (flag, bad) in [
        ("--patch-offset", "-1"),
        ("--patch-offset", "007"),
        ("--patch-revision", "abc"),
        ("--patch-revision", not_hex.as_str()),
        ("--after-path", ""),
    ] {
        assert!(rejects(&["git", "diff", flag, bad]).contains(flag), "git diff {flag} {bad:?}");
        assert!(
            rejects(&["git", "checkpoint", "diff", id, flag, bad]).contains(flag),
            "git checkpoint diff {flag} {bad:?}"
        );
    }
}

#[test]
fn git_refuses_two_targets_an_unknown_scope_and_bad_bounds() {
    assert!(
        rejects(&["git", "status", "--path", "/repo", "--terminal", TERM]).contains("at most one")
    );
    assert!(rejects(&["git", "diff", "--scope", "lastTurn"]).contains("--scope"));
    assert!(rejects(&["git", "diff", "--max-files", "0"]).contains("--max-files"));
    assert!(
        rejects(&["git", "diff", "--max-patch-bytes", "9999999"]).contains("--max-patch-bytes")
    );
    assert!(rejects(&["git", "log"]).contains("git action"));
    // Status takes no paths.
    assert!(rejects(&["git", "status", "src"]).contains("git action"));
}

#[test]
fn git_checkpoint_create_sends_selections_exclusions_and_bounds() {
    let here = std::env::current_dir().unwrap().to_string_lossy().into_owned();
    assert_eq!(
        sent(&["git", "checkpoint", "create"]),
        ("git.checkpoint.create".into(), json!({"path": here}))
    );
    assert_eq!(
        sent(&[
            "git",
            "checkpoint",
            "create",
            "--terminal",
            TERM,
            "--exclude",
            "target,.env.local",
            "--reason",
            "handoff",
            "--max-files",
            "10",
            "notes.md",
            "dir with space/a.txt",
        ]),
        (
            "git.checkpoint.create".into(),
            json!({
                "terminal": TERM,
                "include_untracked": ["notes.md", "dir with space/a.txt"],
                "exclude_paths": ["target", ".env.local"],
                "reason": "handoff",
                "limits": {"max_files": 10},
            })
        )
    );
    assert_eq!(
        sent(&["git", "checkpoint", "create", "--path", "/repo", "--untracked", "eligible"]),
        ("git.checkpoint.create".into(), json!({"path": "/repo", "include_untracked": "eligible"}))
    );
    assert!(
        rejects(&["git", "checkpoint", "create", "--untracked", "all"]).contains("--untracked")
    );
    assert!(
        rejects(&["git", "checkpoint", "create", "--untracked", "eligible", "a.txt"])
            .contains("not both")
    );
    assert!(rejects(&["git", "checkpoint", "create", "--reason", "later"]).contains("--reason"));
    assert!(rejects(&["git", "checkpoint", "create", "--max-bytes", "0"]).contains("--max-bytes"));
}

#[test]
fn git_checkpoint_reads_and_pins_name_one_checkpoint() {
    let id = "ckpt_00000000000000000000000000000001";
    assert_eq!(
        sent(&["git", "checkpoint", "get", id, "--path", "/repo"]),
        ("git.checkpoint.get".into(), json!({"path": "/repo", "checkpoint_id": id}))
    );
    assert_eq!(
        sent(&["git", "checkpoint", "get", "--path", "/repo", "--key", "k1"]),
        ("git.checkpoint.get".into(), json!({"path": "/repo", "idempotency_key": "k1"}))
    );
    assert!(rejects(&["git", "checkpoint", "get", id, "--key", "k1"]).contains("not both"));
    assert!(rejects(&["git", "checkpoint", "get"]).contains("--key"));
    assert_eq!(
        sent(&["git", "checkpoint", "list", "--path", "/repo", "--limit", "5", "--candidates"]),
        (
            "git.checkpoint.list".into(),
            json!({"path": "/repo", "limit": 5, "include_candidates": true})
        )
    );
    assert_eq!(
        sent(&[
            "git",
            "checkpoint",
            "pin",
            id,
            "--path",
            "/repo",
            "--pin",
            "user:a",
            "--reason",
            "r"
        ]),
        (
            "git.checkpoint.pin".into(),
            json!({"path": "/repo", "checkpoint_id": id, "pin_id": "user:a", "reason": "r"})
        )
    );
    assert!(rejects(&["git", "checkpoint", "pin", id, "--pin", "user:a"]).contains("--reason"));
    assert_eq!(
        sent(&["git", "checkpoint", "unpin", id, "--path", "/repo", "--pin", "user:a"]),
        (
            "git.checkpoint.unpin".into(),
            json!({"path": "/repo", "checkpoint_id": id, "pin_id": "user:a"})
        )
    );
    assert!(rejects(&["git", "checkpoint", "rewind", id]).contains("git checkpoint action"));
}

#[test]
fn git_files_joins_the_query_and_takes_a_limit() {
    let here = std::env::current_dir().unwrap().to_string_lossy().into_owned();
    assert_eq!(
        sent(&["git", "files", "app", "tsx"]),
        ("git.files.search".into(), json!({"path": here, "query": "app tsx"}))
    );
    assert_eq!(
        sent(&["git", "files", "--terminal", TERM, "--limit", "200", "main"]),
        ("git.files.search".into(), json!({"terminal": TERM, "query": "main", "limit": 200}))
    );
    assert!(rejects(&["git", "files"]).contains("git action"), "a query is required");
    assert!(rejects(&["git", "files", "--limit", "201", "x"]).contains("--limit"));
    assert_eq!(
        sent(&["git", "ls", "--path", "/repo/src", "--limit", "5000"]),
        ("git.files.list".into(), json!({"path": "/repo/src", "limit": 5000}))
    );
}

#[test]
fn git_fingerprint_takes_a_scope_of_a_work_tree_only() {
    assert_eq!(
        sent(&["git", "fingerprint", "--path", "/repo"]),
        ("git.fingerprint".into(), json!({"path": "/repo", "scope": "uncommitted"}))
    );
    assert_eq!(
        sent(&["git", "fingerprint", "--path", "/repo", "--scope", "branch"]),
        ("git.fingerprint".into(), json!({"path": "/repo", "scope": "branch"}))
    );
    assert!(rejects(&["git", "fingerprint", "--scope", "commits"]).contains("--scope"));
    assert!(rejects(&["git", "fingerprint", "--scope", "committed"]).contains("--scope"));
}

#[test]
fn git_comments_are_keyed_by_the_root_and_never_by_a_repository_target() {
    let here = std::env::current_dir().unwrap().to_string_lossy().into_owned();
    assert_eq!(
        sent(&["git", "comments", "list"]),
        ("diff.comments.list".into(), json!({"root": here}))
    );
    let nested = std::env::current_dir().unwrap().join("app").to_string_lossy().into_owned();
    assert_eq!(
        sent(&["git", "comments", "list", "--root", "app"]),
        ("diff.comments.list".into(), json!({"root": nested}))
    );
    for spelled in ["app/", "./app", "app/./", "app/x/..", "/repo/../repo"] {
        let want = if spelled.starts_with('/') { "/repo".to_owned() } else { nested.clone() };
        assert_eq!(
            sent(&["git", "comments", "list", "--root", spelled]).1["root"],
            json!(want),
            "{spelled}"
        );
    }
    assert_eq!(sent(&["git", "comments", "list", "--root", "/.."]).1["root"], json!("/"));
    let (operation, params) = sent(&[
        "git",
        "comments",
        "save",
        "--root",
        "/repo",
        "--comment",
        r#"{"id":"dc_1","filePath":"a.rs","message":"Rename"}"#,
    ]);
    assert_eq!(operation, "diff.comments.save");
    assert_eq!(params["root"], "/repo");
    assert_eq!(params["comment"], json!({"id": "dc_1", "filePath": "a.rs", "message": "Rename"}));
    let (operation, params) = sent(&[
        "git",
        "comments",
        "delete",
        "--root",
        "/repo",
        "dc_1",
        "dc_2",
        "--versions-json",
        r#"{"dc_1":"2026-11-08T00:00:00Z"}"#,
    ]);
    assert_eq!(operation, "diff.comments.delete");
    assert_eq!(params["ids"], json!(["dc_1", "dc_2"]));
    assert_eq!(params["versions"], json!({"dc_1": "2026-11-08T00:00:00Z"}));
    let (operation, params) = sent(&[
        "git",
        "comments",
        "send",
        "--root",
        "/repo",
        "dc_1",
        "dc_2",
        "--acp-session",
        "ses_1",
        "--text",
        "Address these",
        "--versions-json",
        "{}",
    ]);
    assert_eq!(operation, "diff.comments.send");
    assert_eq!(params["ids"], json!(["dc_1", "dc_2"]));
    assert_eq!(params["acp_session"], "ses_1");
    assert_eq!(params["text"], "Address these");
    assert_eq!(params["versions"], json!({}));
    // The session host refuses a send without versions; so does the CLI.
    assert!(
        rejects(&["git", "comments", "send", "dc_1", "--acp-session", "s", "--text", "t"])
            .contains("versions-json")
    );
    // A threaded send needs no versions; its text is an optional note.
    let (operation, params) = sent(&[
        "git",
        "comments",
        "send",
        "--root",
        "/repo",
        "dc_1",
        "--threads",
        "--acp-session",
        "s",
    ]);
    assert_eq!(operation, "diff.comments.send");
    assert_eq!(params["threads"], true);
    assert!(params.get("versions").is_none() && params.get("text").is_none());
    // An agent answers in a thread, and resolves or reopens it.
    let (operation, params) =
        sent(&["git", "comments", "reply", "dc_1", "--root", "/repo", "--text", "Fixed in a1b2"]);
    assert_eq!(operation, "diff.comments.thread");
    assert_eq!(params["id"], "dc_1");
    assert_eq!(params["reply"], "Fixed in a1b2");
    assert_eq!(params["author"], "agent");
    let (_, params) = sent(&["git", "comments", "resolve", "dc_1", "--root", "/repo"]);
    assert_eq!(params["resolved"], true);
    let (_, params) = sent(&["git", "comments", "resolve", "dc_1", "--reopen", "--root", "/repo"]);
    assert_eq!(params["resolved"], false);
    assert!(rejects(&["git", "comments", "reply", "dc_1"]).contains("--text"));
    assert!(
        rejects(&["git", "comments", "reply", "dc_1", "--text", "t", "--author", "bot"])
            .contains("--author")
    );
    // A repository target belongs to the git operations, not to comments.
    assert!(rejects(&["git", "comments", "list", "--path", "/repo"]).contains("--path"));
}

#[test]
fn git_comments_refuse_what_the_session_host_would() {
    assert!(rejects(&["git", "comments", "save"]).contains("--comment"));
    assert!(rejects(&["git", "comments", "save", "--comment", "[1]"]).contains("JSON object"));
    assert!(rejects(&["git", "comments", "delete"]).contains("git comments action"));
    let long = "x".repeat(129);
    assert!(rejects(&["git", "comments", "delete", &long]).contains("comment id"));
    let versions = ["git", "comments", "delete", "dc_1", "--versions-json", r#"{"dc_1":7}"#];
    assert!(rejects(&versions).contains("--versions-json"));
    assert!(rejects(&["git", "comments", "list", "--root", ""]).contains("--root"));
}

#[test]
fn git_diff_commits_takes_both_full_commit_ids_and_only_with_that_scope() {
    let base = "0123456789abcdef0123456789abcdef01234567";
    let head = "89abcdef0123456789abcdef0123456789abcdef";
    let (operation, params) = sent(&[
        "git", "diff", "--path", "/repo", "--scope", "commits", "--base", base, "--head", head,
    ]);
    assert_eq!(operation, "git.diff");
    assert_eq!(
        (&params["scope"], &params["base"], &params["head"]),
        (&json!("commits"), &json!(base), &json!(head))
    );
    assert!(rejects(&["git", "diff", "--scope", "commits", "--base", base]).contains("--head"));
    assert!(
        rejects(&["git", "diff", "--scope", "commits", "--base", "abc", "--head", head])
            .contains("--base")
    );
    assert!(rejects(&["git", "diff", "--base", base]).contains("--scope commits"));
    let long = format!("{base}0");
    assert!(
        rejects(&["git", "diff", "--scope", "commits", "--base", &long, "--head", head])
            .contains("40 or 64")
    );
    let upper = base.to_ascii_uppercase();
    let (_, params) = sent(&[
        "git", "diff", "--path", "/repo", "--scope", "commits", "--base", &upper, "--head", head,
    ]);
    assert_eq!(params["base"], json!(base), "sent lowercase, as the session host reads it");
}
