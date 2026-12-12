//! The backup with gitleaks on PATH (its own test binary: it sets PATH). A
//! finding whose StartLine is off still keeps out every line that holds its
//! secret, here the same secret in two messages; a gitleaks crash stops the
//! push instead of counting as clean.

use std::path::Path;
use std::process::Command;

use optchat_chief::backup::{Backup, BackupConfig, Outcome};
use optchat_chief::persist::snapshot;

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

fn turn(dir: &Path, texts: &[&str], key: &str) {
    std::fs::create_dir_all(dir.join("main")).unwrap();
    let lines: String = texts
        .iter()
        .enumerate()
        .map(|(i, t)| {
            format!(
                "{}\n",
                serde_json::json!({"i": i, "kind": "user", "text": t})
            )
        })
        .collect();
    std::fs::write(dir.join("main/2026-10-06.jsonl"), lines).unwrap();
    snapshot(dir, key).unwrap();
}

#[test]
fn every_line_holding_a_gitleaks_secret_is_kept_out_and_a_crash_stops_the_push() {
    let root = tempfile::tempdir().unwrap();
    let (chat, bare, bin) = (
        root.path().join("chat"),
        root.path().join("remote.git"),
        root.path().join("bin"),
    );
    std::fs::create_dir_all(&bin).unwrap();
    // A secret no built-in shape knows, reported on a wrong line (99).
    let secret = "zq-generic-key-7Hk2Lm9Pq4";
    let fake = format!(
        "#!/bin/sh\n[ -e \"{mode}\" ] && exit 1\nwhile [ $# -gt 0 ]; do [ \"$1\" = --report-path ] && r=$2; shift; done\n\
         printf '[{{\"RuleID\":\"generic-api-key\",\"File\":\"main/2026-10-06.jsonl\",\"StartLine\":99,\"Commit\":\"\",\"Secret\":\"{secret}\"}}]' > \"$r\"\nexit 3\n",
        mode = root.path().join("crash").display()
    );
    std::fs::write(bin.join("gitleaks"), fake).unwrap();
    let _ = Command::new("chmod")
        .arg("+x")
        .arg(bin.join("gitleaks"))
        .status();
    let path = format!(
        "{}:{}",
        bin.display(),
        std::env::var("PATH").unwrap_or_default()
    );
    // SAFETY: the only test in this binary, before any thread reads PATH.
    unsafe { std::env::set_var("PATH", path) };
    assert!(
        Command::new("git")
            .args(["init", "-q", "--bare"])
            .arg(&bare)
            .status()
            .unwrap()
            .success()
    );
    let config = BackupConfig {
        remote: Some(true),
        tagged: false,
        url: Some(bare.display().to_string()),
        repo: "manaflow-ai/chief-memory-test".into(),
        status: root.path().join("backup.json"),
        traces: root.path().join("traces"),
        allow: root.path().join("backup-allow.txt"),
    };
    let mut backup = Backup::new(config.clone());
    let key = format!("key {secret}");
    turn(
        &chat,
        &["hello", &key, "between", &key, "after"],
        "turn:optchat:0:1",
    );
    assert!(matches!(backup.run(&chat), Outcome::Pushed { .. }));
    let kept = std::fs::read_to_string(config.allow.with_file_name("backup-kept-out.txt")).unwrap();
    assert_eq!(
        kept,
        "main/2026-10-06.jsonl\tmessage 1\nmain/2026-10-06.jsonl\tmessage 3\n"
    );
    let pushed = git(&bare, &["log", "-p", "--all"]);
    assert!(!pushed.contains(secret) && pushed.contains("between") && pushed.contains("after"));
    std::fs::write(root.path().join("crash"), "").unwrap();
    turn(
        &chat,
        &["hello", &key, "between", &key, "after", "next"],
        "turn:optchat:1:2",
    );
    assert!(
        matches!(backup.run(&chat), Outcome::Failed { .. }),
        "a gitleaks crash is no clean scan"
    );
}
