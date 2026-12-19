//! The remote backup of the text export (decision 2026-10-06): pushed to a
//! bare repository after each turn's commit, a possible secret kept out,
//! retried with bounded jittered backoff when the remote is unreachable, never
//! forced over another writer's history.

use std::path::{Path, PathBuf};
use std::process::Command;

use optchat_chief::backup::{Backup, BackupConfig, Outcome, find_secret};
use optchat_chief::paths::Paths;
use optchat_chief::persist::snapshot;

#[test]
fn isolated_app_chats_stay_local_without_a_backup_choice() {
    let root = tempfile::tempdir().unwrap();
    let chief = root.path().join(".cmux/chief");
    for (name, local_only) in [
        ("isolated/sample-app", true),
        ("isolated/sample-app/c/abcd1234", true),
        ("isolated/untagged", true),
        ("tags/dev", true),
        ("tags/dev/c/abcd1234", true),
        ("com.cmuxterm.app.debug.dev", true),
        ("com.cmuxterm.app.debug.dev/c/abcd1234", true),
        ("com.cmuxterm.app.nightly", false),
        ("com.cmuxterm.app.nightly/c/abcd1234", false),
        ("account", false),
        ("account/c/abcd1234", false),
    ] {
        let paths = Paths::new(&chief.join(name));
        let config = BackupConfig::for_home(&paths, "example");
        assert_eq!(config.tagged, local_only, "{name}");
        assert_eq!(config.status, paths.root.join("backup.json"));
        if local_only {
            let mut backup = Backup::new(BackupConfig {
                remote: None,
                url: None,
                ..config
            });
            assert_eq!(backup.run(&paths.chat), Outcome::Off, "{name}");
        }
    }
}

fn git(dir: &Path, args: &[&str]) -> String {
    let out = Command::new("git")
        .arg("-C")
        .arg(dir)
        .args(args)
        .output()
        .unwrap();
    assert!(
        out.status.success(),
        "git {args:?}: {}",
        String::from_utf8_lossy(&out.stderr)
    );
    String::from_utf8_lossy(&out.stdout).trim().to_owned()
}

/// A chat directory whose export holds `texts` as messages 0.., committed.
fn turn(dir: &Path, texts: &[&str], key: &str) {
    std::fs::create_dir_all(dir.join("main")).unwrap();
    let mut lines = String::new();
    for (i, text) in texts.iter().enumerate() {
        let line = serde_json::json!({"i": i, "kind": "user", "text": text,
            "size": 6 + text.len(), "date": "2026-10-06T10:00:00.000+00:00"});
        lines.push_str(&format!("{line}\n"));
    }
    std::fs::write(dir.join("main/2026-10-06.jsonl"), lines).unwrap();
    snapshot(dir, key).unwrap();
}

struct Setup {
    _root: tempfile::TempDir,
    chat: PathBuf,
    bare: PathBuf,
    config: BackupConfig,
}

fn setup() -> Setup {
    let root = tempfile::tempdir().unwrap();
    let chat = root.path().join("chat");
    let bare = root.path().join("remote.git");
    let config = BackupConfig {
        remote: Some(true),
        tagged: false,
        url: Some(bare.display().to_string()),
        repo: "manaflow-ai/chief-memory-test".into(),
        status: root.path().join("backup.json"),
        traces: root.path().join("traces"),
        allow: root.path().join("backup-allow.txt"),
    };
    Setup {
        _root: root,
        chat,
        bare,
        config,
    }
}

fn init_bare(bare: &Path) {
    // The backup pushes `main`, and GitHub makes that first pushed branch the
    // repository's default, so a clone checks it out. Name it here too: with
    // stock git (the CI runners) a bare repository's HEAD is `master`, and a
    // clone of it checks out nothing. The `-c` keeps every machine on stock git.
    let out = Command::new("git")
        .args(["-c", "init.defaultBranch=master", "init", "-q", "--bare"])
        .arg("--initial-branch=main")
        .arg(bare)
        .output()
        .unwrap();
    assert!(out.status.success());
}

fn status(s: &Setup) -> serde_json::Value {
    serde_json::from_slice(&std::fs::read(&s.config.status).unwrap()).unwrap()
}

#[test]
fn each_turn_is_pushed_to_the_backup_repository() {
    let s = setup();
    init_bare(&s.bare);
    let mut backup = Backup::new(s.config.clone());
    turn(&s.chat, &["hello"], "turn:optchat:0:1");
    let head = git(&s.chat, &["rev-parse", "HEAD"]);
    assert_eq!(backup.run(&s.chat), Outcome::Pushed { head: head.clone() });
    assert_eq!(git(&s.bare, &["rev-parse", "main"]), head);
    assert_eq!(backup.run(&s.chat), Outcome::UpToDate);
    turn(&s.chat, &["hello", "second"], "turn:optchat:1:2");
    let head = git(&s.chat, &["rev-parse", "HEAD"]);
    assert_eq!(backup.run(&s.chat), Outcome::Pushed { head: head.clone() });
    assert_eq!(git(&s.bare, &["rev-parse", "main"]), head);
    assert_eq!(status(&s)["state"], "ok");
}

/// Every byte the backup repository holds: each commit's files, all history.
fn everything(bare: &Path) -> String {
    git(bare, &["log", "-p", "--all", "--format=%H %s"])
}

#[test]
fn a_possible_secret_is_kept_out_and_the_rest_is_pushed() {
    let s = setup();
    init_bare(&s.bare);
    let mut backup = Backup::new(s.config.clone());
    turn(&s.chat, &["hello"], "turn:optchat:0:1");
    assert!(matches!(backup.run(&s.chat), Outcome::Pushed { .. }));
    let token = format!("my token is ghp_{}", "a1B2".repeat(9));
    turn(&s.chat, &["hello", &token, "after"], "turn:optchat:1:2");
    let Outcome::Pushed { head } = backup.run(&s.chat) else {
        panic!("a hit must not stop the backup");
    };
    assert_ne!(
        head,
        git(&s.chat, &["rev-parse", "HEAD"]),
        "a kept-out copy, not the local commit"
    );
    assert_eq!(git(&s.bare, &["rev-parse", "main"]), head);
    let pushed = git(&s.bare, &["show", "main:main/2026-10-06.jsonl"]);
    assert!(
        pushed.contains("hello") && pushed.contains("after"),
        "{pushed}"
    );
    assert!(
        !everything(&s.bare).contains("ghp_"),
        "the secret reached the remote"
    );
    let kept =
        std::fs::read_to_string(s.config.allow.with_file_name("backup-kept-out.txt")).unwrap();
    assert_eq!(kept, "main/2026-10-06.jsonl\tmessage 1\n");
    assert_eq!(status(&s)["kept_out"], 1);
    let trace = std::fs::read_dir(&s.config.traces)
        .unwrap()
        .next()
        .unwrap()
        .unwrap()
        .path();
    let trace = std::fs::read_to_string(trace).unwrap();
    assert!(trace.contains(r#""ev":"backup_kept_out""#) && trace.contains("message 1"));
    assert!(
        !trace.contains("ghp_"),
        "the trace names the message, never the secret"
    );
    // Later turns stay pushed without it; once allowed, the line goes too.
    turn(
        &s.chat,
        &["hello", &token, "after", "third"],
        "turn:optchat:2:3",
    );
    assert!(matches!(backup.run(&s.chat), Outcome::Pushed { .. }));
    assert!(git(&s.bare, &["show", "main:main/2026-10-06.jsonl"]).contains("third"));
    assert!(!everything(&s.bare).contains("ghp_"));
    assert_eq!(backup.run(&s.chat), Outcome::UpToDate);
    // An entry whose day file is gone carries nothing and stops nothing.
    let kept_path = s.config.allow.with_file_name("backup-kept-out.txt");
    let kept = std::fs::read_to_string(&kept_path).unwrap() + "main/gone.jsonl\tmessage 5\n";
    std::fs::write(&kept_path, kept).unwrap();
    turn(
        &s.chat,
        &["hello", &token, "after", "third", "x"],
        "turn:optchat:3:3",
    );
    assert!(matches!(backup.run(&s.chat), Outcome::Pushed { .. }));
    std::fs::write(&s.config.allow, "# a test token\n1\n").unwrap();
    turn(
        &s.chat,
        &["hello", &token, "after", "third", "fourth"],
        "turn:optchat:3:4",
    );
    assert!(matches!(backup.run(&s.chat), Outcome::Pushed { .. }));
    assert!(git(&s.bare, &["show", "main:main/2026-10-06.jsonl"]).contains("ghp_"));
}

#[test]
fn a_second_scan_reads_only_the_commits_after_the_last_scanned_one() {
    let s = setup();
    init_bare(&s.bare);
    let mut backup = Backup::new(s.config.clone());
    let token = format!("my token is ghp_{}", "a1B2".repeat(9));
    turn(&s.chat, &["hello", &token], "turn:optchat:0:1");
    assert!(matches!(backup.run(&s.chat), Outcome::Pushed { .. }));
    let scanned = git(&s.chat, &["rev-parse", "HEAD"]);
    // The base is the last scanned local commit, not the (kept-out) pushed one.
    assert_eq!(Backup::scan_base(&s.chat), scanned);
    turn(&s.chat, &["hello", &token, "next"], "turn:optchat:1:2");
    assert_eq!(
        Backup::scan_base(&s.chat),
        scanned,
        "only the new commit is read"
    );
    assert!(matches!(backup.run(&s.chat), Outcome::Pushed { .. }));
    assert_eq!(
        Backup::scan_base(&s.chat),
        git(&s.chat, &["rev-parse", "HEAD"])
    );
    let kept =
        std::fs::read_to_string(s.config.allow.with_file_name("backup-kept-out.txt")).unwrap();
    assert_eq!(
        kept.lines().count(),
        1,
        "the old hit is not found again: {kept}"
    );
}

#[test]
fn a_lost_kept_out_list_stops_the_push_instead_of_sending_local_history() {
    let s = setup();
    init_bare(&s.bare);
    let mut backup = Backup::new(s.config.clone());
    let token = format!("my token is ghp_{}", "a1B2".repeat(9));
    turn(&s.chat, &["hello", &token], "turn:optchat:0:1");
    assert!(matches!(backup.run(&s.chat), Outcome::Pushed { .. }));
    std::fs::remove_file(s.config.allow.with_file_name("backup-kept-out.txt")).unwrap();
    turn(&s.chat, &["hello", &token, "next"], "turn:optchat:1:2");
    assert!(matches!(backup.run(&s.chat), Outcome::Failed { .. }));
    assert!(!everything(&s.bare).contains("ghp_"));
}

#[test]
fn a_second_writer_on_top_of_a_kept_out_push_is_merged_without_the_secret() {
    let s = setup();
    init_bare(&s.bare);
    let mut first = Backup::new(s.config.clone());
    let token = format!("my token is ghp_{}", "a1B2".repeat(9));
    turn(&s.chat, &["base", &token, "a"], "turn:optchat:0:1");
    assert!(matches!(first.run(&s.chat), Outcome::Pushed { .. }));
    // A second Chief home clones the kept-out backup and appends a line.
    let second = s.chat.with_file_name("second");
    let root = s.chat.parent().unwrap();
    git(
        root,
        &[
            "clone",
            "-q",
            s.bare.to_str().unwrap(),
            second.to_str().unwrap(),
        ],
    );
    let day = second.join("main/2026-10-06.jsonl");
    let line = serde_json::json!({"i": 9, "kind": "user", "text": "second writer"});
    let text = std::fs::read_to_string(&day).unwrap() + &format!("{line}\n");
    std::fs::write(&day, text).unwrap();
    snapshot(&second, "turn:optchat:9:9").unwrap();
    let mut config = s.config.clone();
    config.allow = root.join("second-allow.txt");
    config.status = root.join("second-backup.json");
    assert!(matches!(
        Backup::new(config).run(&second),
        Outcome::Pushed { .. }
    ));
    // The first writer's next push merges it and still keeps the secret out;
    // the backup only grows by appends, so no writer's lines are reordered.
    let before = git(&s.bare, &["show", "main:main/2026-10-06.jsonl"]);
    turn(&s.chat, &["base", &token, "a", "b"], "turn:optchat:1:2");
    assert!(matches!(first.run(&s.chat), Outcome::Pushed { .. }));
    let pushed = git(&s.bare, &["show", "main:main/2026-10-06.jsonl"]);
    assert!(pushed.starts_with(&before), "{before}\n---\n{pushed}");
    let local = std::fs::read_to_string(s.chat.join("main/2026-10-06.jsonl")).unwrap();
    assert!(
        local.contains("second writer"),
        "the local export learns the other writer's lines"
    );
    assert!(
        pushed.contains("second writer") && pushed.contains(r#""text":"b""#),
        "{pushed}"
    );
    assert!(!everything(&s.bare).contains("ghp_"));
}

#[test]
fn an_unreachable_remote_is_retried_with_backoff() {
    let s = setup();
    let mut backup = Backup::new(s.config.clone());
    turn(&s.chat, &["hello"], "turn:optchat:0:1");
    let Outcome::Failed { retry: first, .. } = backup.run(&s.chat) else {
        panic!("the push must fail while the remote is missing")
    };
    assert!(backup.due().is_some());
    let Outcome::Waiting { retry: second, .. } = backup.run(&s.chat) else {
        panic!("a turn before due must not retry the push")
    };
    assert!(second <= first, "the pending retry should count down");
    assert_eq!(status(&s)["state"], "retrying");
    // A remote becoming available does not bypass the backoff. A fresh
    // persister retries it after a restart, and clears the retry state.
    init_bare(&s.bare);
    assert!(matches!(backup.run(&s.chat), Outcome::Waiting { .. }));
    let mut recovered = Backup::new(s.config.clone());
    assert!(matches!(recovered.run(&s.chat), Outcome::Pushed { .. }));
    assert!(recovered.due().is_none());
}

#[test]
fn a_remote_with_other_history_is_merged_without_force() {
    let s = setup();
    init_bare(&s.bare);
    // Someone else's history in the backup repository.
    let other = s.chat.with_file_name("other");
    turn(&other, &["not this chief"], "other:1");
    git(
        &other,
        &[
            "push",
            "-q",
            s.bare.to_str().unwrap(),
            "HEAD:refs/heads/main",
        ],
    );
    let theirs = git(&s.bare, &["rev-parse", "main"]);
    let mut backup = Backup::new(s.config.clone());
    turn(&s.chat, &["hello"], "turn:optchat:0:1");
    assert!(matches!(backup.run(&s.chat), Outcome::Pushed { .. }));
    assert_ne!(git(&s.bare, &["rev-parse", "main"]), theirs);
    let merged = git(&s.bare, &["show", "main:main/2026-10-06.jsonl"]);
    assert!(merged.contains("not this chief"));
    assert!(merged.contains("hello"));
}

#[test]
fn two_checkouts_reconcile_a_moved_branch_without_losing_memory_lines() {
    let s = setup();
    init_bare(&s.bare);
    let mut first = Backup::new(s.config.clone());
    turn(&s.chat, &["base"], "turn:optchat:0:1");
    assert!(matches!(first.run(&s.chat), Outcome::Pushed { .. }));

    let second = s.chat.with_file_name("second");
    std::fs::create_dir_all(&second).unwrap();
    git(
        s.chat.parent().unwrap(),
        &[
            "clone",
            "-q",
            s.bare.to_str().unwrap(),
            second.to_str().unwrap(),
        ],
    );
    turn(&s.chat, &["base", "first writer"], "turn:optchat:1:2");
    assert!(matches!(first.run(&s.chat), Outcome::Pushed { .. }));

    let mut second_backup = Backup::new(s.config.clone());
    turn(&second, &["base", "second writer"], "turn:optchat:1:2");
    assert!(matches!(second_backup.run(&second), Outcome::Pushed { .. }));
    let merged = git(&s.bare, &["show", "main:main/2026-10-06.jsonl"]);
    assert!(merged.contains("first writer"));
    assert!(merged.contains("second writer"));
}

#[test]
fn a_permanent_push_failure_becomes_visible_and_stops_retrying() {
    let s = setup();
    let mut backup = Backup::new(s.config.clone());
    turn(&s.chat, &["hello"], "turn:optchat:0:1");
    let mut now = std::time::Instant::now();
    for _ in 0..7 {
        assert!(matches!(
            backup.run_at(&s.chat, now),
            Outcome::Failed { .. }
        ));
        now = backup.due().unwrap() + std::time::Duration::from_secs(1);
    }
    let Outcome::Blocked { attempts, .. } = backup.run_at(&s.chat, now) else {
        panic!("the retry budget must end in a visible blocked state")
    };
    assert_eq!(attempts, 8);
    assert!(backup.due().is_none());
    assert_eq!(status(&s)["state"], "blocked");
    init_bare(&s.bare);
    assert!(matches!(
        backup.run_at(&s.chat, now),
        Outcome::Blocked { .. }
    ));
    let remote_head = Command::new("git")
        .args([
            "-C",
            s.bare.to_str().unwrap(),
            "show-ref",
            "--verify",
            "refs/heads/main",
        ])
        .output()
        .unwrap();
    assert!(
        !remote_head.status.success(),
        "blocked backup must not retry"
    );
}

#[test]
fn backup_off_pushes_nothing() {
    let s = setup();
    init_bare(&s.bare);
    let mut backup = Backup::new(BackupConfig {
        remote: Some(false),
        ..s.config.clone()
    });
    turn(&s.chat, &["hello"], "turn:optchat:0:1");
    assert_eq!(backup.run(&s.chat), Outcome::Off);
    assert_eq!(status(&s)["state"], "off");
    // A tagged dev home stays off when nothing says otherwise.
    let mut tagged = Backup::new(BackupConfig {
        remote: None,
        tagged: true,
        url: None,
        ..s.config.clone()
    });
    assert_eq!(tagged.run(&s.chat), Outcome::Off);
}

#[test]
fn the_built_in_scan_knows_the_common_shapes_and_spares_prose() {
    for (text, rule) in [
        (format!("ghp_{}", "x".repeat(36)), "github-token"),
        (
            format!("key sk-ant-api03-{}", "Ab9_".repeat(10)),
            "anthropic-key",
        ),
        ("AKIAIOSFODNN7EXAMPLE".to_owned(), "aws-access-key"),
        (format!("xoxb-{}", "1234-".repeat(6)), "slack-token"),
        (
            "-----BEGIN OPENSSH PRIVATE KEY-----".to_owned(),
            "private-key",
        ),
        (format!("AIza{}", "B".repeat(35)), "google-api-key"),
    ] {
        assert_eq!(find_secret(&text), Some(rule), "{text}");
    }
    for prose in [
        "ask the team about the sk- prefix",
        "ghp_ is a GitHub token prefix",
        "AKIA means nothing alone",
        "the task-ant-colony test",
    ] {
        assert_eq!(find_secret(prose), None, "{prose}");
    }
}
