//! `cmux sessions …` reads the agent session ledger (docs/program-resume.md): the
//! words reach `sessions_cli` as typed, never rewritten to the engine's `agent ls`.
#![cfg(unix)]

use super::*;

#[test]
fn sessions_list_reads_the_ledger_in_every_spelling() {
    let root = unique_temp_dir("sessions-ledger");
    let ledger = root.join("ledger");
    fs::create_dir_all(&ledger).unwrap();
    fs::create_dir_all(root.join("home")).unwrap();
    let start = serde_json::json!({"v": 1, "event": "start", "harness": "claude",
        "session": "0b5c7a1e-ledger-cli", "at_ms": 1_000, "machine": "elsewhere",
        "source": "hook", "cwd": "/w", "resume": ["claude", "--resume", "0b5c7a1e-ledger-cli"]});
    let end = serde_json::json!({"v": 1, "event": "end", "harness": "claude",
        "session": "0b5c7a1e-ledger-cli", "at_ms": 2_000, "machine": "elsewhere",
        "source": "hook", "reason": "prompt_input_exit"});
    fs::write(ledger.join("elsewhere.jsonl"), format!("{start}\n{end}\n")).unwrap();
    for words in [
        &["sessions", "list", "--json"][..],
        &["sessions", "ls", "--json"],
        &["sessions", "--json"],
        &["--json", "sessions"],
        &["--json", "sessions", "list"],
    ] {
        let out = Command::new(bin())
            .args(words)
            .env("CMUX_SESSIONS_DIR", &ledger)
            .env("HOME", root.join("home"))
            .env("CODEX_HOME", root.join("home/.codex"))
            .env_remove("CLAUDE_CONFIG_DIR")
            .output()
            .unwrap();
        let stdout = String::from_utf8_lossy(&out.stdout);
        assert!(
            out.status.success(),
            "{words:?}: {stdout} {}",
            String::from_utf8_lossy(&out.stderr)
        );
        let rows: serde_json::Value = serde_json::from_str(stdout.trim())
            .unwrap_or_else(|error| panic!("{words:?} printed no ledger JSON ({error}): {stdout}"));
        let row = rows
            .as_array()
            .and_then(|rows| rows.iter().find(|row| row["session"] == "0b5c7a1e-ledger-cli"))
            .unwrap_or_else(|| panic!("{words:?}: {rows}"));
        assert_eq!(row["state"], "ended", "{row}");
        assert_eq!(row["started_at"], 1_000, "{row}");
        assert_eq!(row["ended_at"], 2_000, "{row}");
        assert_eq!(row["end_reason"], "prompt_input_exit", "{row}");
    }
    let _ = fs::remove_dir_all(&root);
}

/// `__resume-exec` runs only a one-time file the daemon wrote in its private
/// `resume-exec` folder: any other private file of the person (a typo, a
/// pasted line) is left as it was, never removed.
#[test]
fn resume_exec_leaves_any_other_file_alone() {
    use std::os::unix::fs::PermissionsExt as _;
    let root = unique_temp_dir("resume-exec-guard");
    let ssh = root.join(".ssh");
    fs::create_dir_all(&ssh).unwrap();
    std::fs::set_permissions(&ssh, std::fs::Permissions::from_mode(0o700)).unwrap();
    let key = ssh.join("id_ed25519");
    std::fs::write(&key, "private key").unwrap();
    std::fs::set_permissions(&key, std::fs::Permissions::from_mode(0o600)).unwrap();
    // The right name in the wrong folder, and a wrong name in the right one.
    let folder = root.join("resume-exec");
    fs::create_dir_all(&folder).unwrap();
    std::fs::set_permissions(&folder, std::fs::Permissions::from_mode(0o700)).unwrap();
    let named = ssh.join("AAAAAAAAAAAAAAAA.json");
    let odd = folder.join("notes.json");
    for file in [&named, &odd] {
        std::fs::write(file, r#"{"argv":["true"]}"#).unwrap();
        std::fs::set_permissions(file, std::fs::Permissions::from_mode(0o600)).unwrap();
    }
    for file in [&key, &named, &odd] {
        let out = Command::new(bin()).arg("__resume-exec").arg(file).output().unwrap();
        assert!(!out.status.success(), "{}", file.display());
        assert!(file.exists(), "{} was removed", file.display());
    }
    // The daemon's own file runs once and is gone.
    let real = folder.join("AAAAAAAAAAAAAAAA.json");
    std::fs::write(&real, r#"{"argv":["true"]}"#).unwrap();
    std::fs::set_permissions(&real, std::fs::Permissions::from_mode(0o600)).unwrap();
    let out = Command::new(bin()).arg("__resume-exec").arg(&real).output().unwrap();
    assert!(out.status.success(), "{}", String::from_utf8_lossy(&out.stderr));
    assert!(!real.exists());
    let _ = fs::remove_dir_all(&root);
}
