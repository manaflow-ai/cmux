//! A work VM never holds a harness login: the Rust twin of cmux-platform's
//! test/node/no-workload-logins.test.ts, for the forks acpmux makes.

use super::*;
use std::ffi::OsStr;

fn home_with_logins() -> tempfile::TempDir {
    let home = tempfile::tempdir().unwrap();
    for file in LOGIN_FILES {
        let path = home.path().join(file);
        std::fs::create_dir_all(path.parent().unwrap()).unwrap();
        std::fs::write(&path, b"{\"login\":\"x\"}").unwrap();
    }
    home
}

#[test]
fn the_scrub_removes_every_login_file_and_keeps_the_rest() {
    let home = home_with_logins();
    // A neighbour the harness keeps next to its login: settings stay.
    std::fs::write(home.path().join(".claude/settings.json"), b"{}").unwrap();
    let done = scrub_paths(&login_paths(home.path(), |_| None)).unwrap();
    assert_eq!(done.removed.len(), LOGIN_FILES.len());
    for file in LOGIN_FILES {
        assert!(!home.path().join(file).exists(), "{file} is still on the work VM");
    }
    assert!(home.path().join(".claude/settings.json").exists());
}

#[test]
fn every_harness_this_crate_knows_a_login_file_for_is_scrubbed() {
    // The platform's list (HarnessLoginScrub.ts) plus Gemini's, and memory_plan.rs's names.
    for file in [".claude/.credentials.json", ".codex/auth.json", ".gemini/oauth_creds.json"] {
        assert!(LOGIN_FILES.contains(&file), "{file} is not scrubbed");
    }
}

#[test]
fn a_moved_config_folder_is_scrubbed_too() {
    let home = tempfile::tempdir().unwrap();
    let moved = tempfile::tempdir().unwrap();
    std::fs::write(moved.path().join(".credentials.json"), b"x").unwrap();
    std::fs::write(moved.path().join("auth.json"), b"x").unwrap();
    let dir = moved.path().to_string_lossy().to_string();
    let paths = login_paths(home.path(), |k| {
        matches!(k, "CLAUDE_CONFIG_DIR" | "CODEX_HOME").then(|| dir.clone())
    });
    scrub_paths(&paths).unwrap();
    assert!(!moved.path().join(".credentials.json").exists());
    assert!(!moved.path().join("auth.json").exists());
}

#[test]
fn a_home_with_no_login_scrubs_clean() {
    let home = tempfile::tempdir().unwrap();
    let done = scrub_paths(&login_paths(home.path(), |_| None)).unwrap();
    assert!(done.removed.is_empty());
}

#[test]
fn a_login_that_cannot_be_removed_fails_closed() {
    // A login path that is a folder cannot be removed as a file: the scrub says so.
    let home = tempfile::tempdir().unwrap();
    std::fs::create_dir_all(home.path().join(".codex/auth.json")).unwrap();
    let err = scrub_paths(&login_paths(home.path(), |_| None)).unwrap_err();
    assert!(err.contains("auth.json"), "{err}");
}

#[test]
fn no_login_variable_reaches_a_work_vm() {
    for name in LOGIN_VARIABLES {
        assert!(super::super::run_vm_env::dropped(OsStr::new(name)), "{name} reaches a run VM");
    }
}

/// Every place acpmux forks a machine, and what runs there. `workload`: the fork runs a command
/// through `acpmux sub-fork-job`, which scrubs first. `sub-agent`: a sub-agent's harness runs on
/// the fork, behind the hidden `cloud.autoCloud` key (default off); it moves back to the agent
/// VM before that key ships. A new fork call fails here until it is listed.
const FORK_SITES: &[(&str, &str, &str)] = &[
    ("run_vm.rs", "machines.fork_sized(machine, &key, call.size)", "workload"),
    ("sub_fork.rs", "machines.fork(&machine, &client_key)", "sub-agent"),
    ("sub_fork.rs", "self.fork(machine, client_key)", "own"),
    ("sub_fork.rs", "self.fork_sized(machine, client_key, None)", "own"),
];

#[test]
fn every_fork_call_is_listed_and_every_command_fork_scrubs_before_it_runs() {
    let dir = std::path::Path::new(env!("CARGO_MANIFEST_DIR")).join("src/placement");
    let mut found = Vec::new();
    for entry in std::fs::read_dir(&dir).unwrap() {
        let path = entry.unwrap().path();
        let name = path.file_name().unwrap().to_string_lossy().to_string();
        if !name.ends_with(".rs") || name.ends_with("_tests.rs") {
            continue;
        }
        let text = std::fs::read_to_string(&path).unwrap();
        for line in text.lines() {
            let code = line.trim();
            if code.starts_with("//") || code.starts_with("fn ") || code.starts_with("async fn ") {
                continue;
            }
            if code.contains(".fork(") || code.contains(".fork_sized(") {
                let site = FORK_SITES
                    .iter()
                    .find(|(file, call, _)| *file == name && code.contains(call))
                    .unwrap_or_else(|| panic!("{name}: an unlisted fork call: {code}"));
                found.push(site);
            }
        }
    }
    for site in FORK_SITES {
        assert!(found.contains(&site), "{site:?} is listed but no longer in the source");
    }
    // The fork side of a command job scrubs before the command starts.
    let run = std::fs::read_to_string(dir.join("sub_fork_run.rs")).unwrap();
    let main = &run[run.find("pub async fn job_main").unwrap()..];
    let scrub = main.find("work_vm_login::scrub()").expect("job_main does not scrub");
    let shell = main.find("ShellHarness").unwrap();
    assert!(scrub < shell, "job_main runs the command before it scrubs");
    assert!(main.contains("workload.login_scrub_failed"));
}
