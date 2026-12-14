//! Desktop sessions against a real daemon with its default settings (`src/hub/desktop_bridge.rs`;
//! Leo, 2026-12-01: "acpmux/cmux should be able to see the desktop sessoins"): a live Claude
//! desktop session, known only from the registry entry and transcript Claude Code wrote, is a
//! row of `acpmux ls` under its own name with no setting turned on; with
//! `agents.desktopSessions.enabled` false it is not listed.
#![cfg(unix)]

#[path = "support/daemon_env.rs"]
mod daemon_env;
// This process starts no agent.
const HERMETIC: daemon_env::Process = daemon_env::Process::deny();

use serde_json::{Value, json};
use std::fs;
use std::os::unix::fs::PermissionsExt;
use std::path::Path;
use std::process::{Output, Stdio};
use std::time::{Duration, Instant};

const SESSION: &str = "5f0c2d0e-0000-4000-8000-00000000d351";
const NAME: &str = "desktop-zoe";

/// A state folder and a home whose Claude store holds one live desktop session (this test
/// process stands in for the app's Claude Code) with a one-line transcript.
fn stage(tag: &str) -> daemon_env::Scratch {
    stage_entrypoint(tag, "claude-desktop")
}

fn stage_entrypoint(tag: &str, entrypoint: &str) -> daemon_env::Scratch {
    // Short: the socket path must stay under the macOS limit.
    let dir = daemon_env::Scratch::new(&format!("amx-dsk-{tag}"));
    fs::set_permissions(&dir, fs::Permissions::from_mode(0o700)).unwrap();
    let work = dir.join("w");
    fs::create_dir_all(&work).unwrap();
    // A `claude` profile: a session of a harness this host has no profile for is refused.
    let fake = concat!(env!("CARGO_MANIFEST_DIR"), "/tests/fake_agent.py");
    fs::write(
        dir.join("config.json"),
        json!({"harnesses": {"fake": {"argv": ["python3", fake]}, "claude": {"argv": ["python3", fake]}},
               "defaultHarness": "fake", "permissionPolicy": "approve-all"})
        .to_string(),
    )
    .unwrap();
    fs::set_permissions(dir.join("config.json"), fs::Permissions::from_mode(0o600)).unwrap();
    let cwd = work.display().to_string();
    let claude = daemon_env::home(&dir).join(".claude");
    fs::create_dir_all(claude.join("sessions")).unwrap();
    let pid = std::process::id();
    let now = std::time::SystemTime::now().duration_since(std::time::UNIX_EPOCH).unwrap();
    let entry = json!({
        "pid": pid, "sessionId": SESSION, "cwd": cwd, "entrypoint": entrypoint,
        "kind": "interactive", "name": NAME, "version": "2.1.310", "status": "idle",
        "messagingSocketPath": work.join("inbox.sock").display().to_string(),
        "startedAt": u64::try_from(now.as_millis()).unwrap(),
    });
    fs::write(claude.join(format!("sessions/{pid}.json")), entry.to_string()).unwrap();
    let project = claude.join("projects").join(cwd.replace(['/', '.'], "-"));
    fs::create_dir_all(&project).unwrap();
    let line = json!({"type": "user", "isSidechain": false, "cwd": cwd, "sessionId": SESSION,
        "uuid": "11111111-0000-4000-8000-000000000001",
        "timestamp": "2026-12-01T01:00:00.000Z",
        "message": {"role": "user", "content": "hello from the desktop app"}});
    fs::write(project.join(format!("{SESSION}.jsonl")), format!("{line}\n")).unwrap();
    dir
}

fn cli(dir: &Path, args: &[&str]) -> Output {
    daemon_env::acpmux(dir)
        .args(args)
        .env("ACPMUX_HOME", dir)
        .env("ACPMUX_LOGIN_ENV", "0")
        .current_dir(dir.join("w"))
        .stdin(Stdio::null())
        .stdout(Stdio::piped())
        .stderr(Stdio::piped())
        .output()
        .unwrap()
}

fn text(o: &Output) -> String {
    format!(
        "status {:?}\nstdout: {}\nstderr: {}",
        o.status,
        String::from_utf8_lossy(&o.stdout),
        String::from_utf8_lossy(&o.stderr)
    )
}

/// The rows of `acpmux ls --json` named [`NAME`].
fn listed(dir: &Path) -> (Vec<Value>, String) {
    let ls = cli(dir, &["ls", "--json"]);
    assert!(ls.status.success(), "{}", text(&ls));
    let out: Value = serde_json::from_slice(&ls.stdout).unwrap();
    let rows = out["sessions"].as_array().cloned().unwrap_or_default();
    (rows.into_iter().filter(|r| r["name"] == NAME).collect(), out.to_string())
}

/// Starts the daemon (listing starts none) with the settings the home holds now.
fn start(dir: &Path) {
    let started = cli(dir, &["daemon", "start"]);
    assert!(started.status.success(), "{}", text(&started));
}

fn stop(dir: &Path) {
    let _ = cli(dir, &["daemon", "stop"]);
}

#[test]
fn a_live_claude_desktop_session_is_listed_with_no_setting() {
    let dir = stage("on");
    start(&dir);
    // Listed once the daemon's start settled.
    let deadline = Instant::now() + Duration::from_secs(60);
    let row = loop {
        let (rows, all) = listed(&dir);
        if let Some(row) = rows.into_iter().next() {
            break row;
        }
        assert!(Instant::now() < deadline, "the desktop session was never listed: {all}");
        std::thread::sleep(Duration::from_millis(500));
    };
    let shown = row.to_string();
    assert!(shown.contains("claude-desktop"), "the row names the app: {shown}");
    assert!(!shown.contains("view-only"), "default peer delivery is enabled: {shown}");
    assert!(shown.contains(SESSION), "the row is the app's conversation: {shown}");
    // Nothing was written into the app's store: the entry, and no key or token beside it.
    let sessions = daemon_env::home(&dir).join(".claude/sessions");
    let entries: Vec<String> = fs::read_dir(&sessions)
        .unwrap()
        .map(|e| e.unwrap().file_name().to_string_lossy().into_owned())
        .collect();
    assert_eq!(entries, vec![format!("{}.json", std::process::id())]);
    stop(&dir);
}

#[test]
fn the_setting_turned_off_lists_no_desktop_session() {
    let dir = stage("off");
    let settings = daemon_env::home(&dir).join(".config/cmux");
    fs::create_dir_all(&settings).unwrap();
    fs::write(
        settings.join("cmux-next.json"),
        r#"{"agents":{"desktopSessions":{"enabled":false}}}"#,
    )
    .unwrap();
    start(&dir);
    // Long enough for the daemon's start to settle and a scan to have run, had one been due.
    let (first, _) = listed(&dir);
    assert!(first.is_empty(), "listed with the setting off: {first:?}");
    std::thread::sleep(Duration::from_secs(6));
    let (later, all) = listed(&dir);
    assert!(later.is_empty(), "listed with the setting off: {all}");
    // Turned on with no restart: the settings watch wakes the loop, which lists it.
    fs::write(
        settings.join("cmux-next.json"),
        r#"{"agents":{"desktopSessions":{"enabled":true}}}"#,
    )
    .unwrap();
    let deadline = Instant::now() + Duration::from_secs(60);
    loop {
        let (rows, all) = listed(&dir);
        if !rows.is_empty() {
            break;
        }
        assert!(Instant::now() < deadline, "not listed after the setting was turned on: {all}");
        std::thread::sleep(Duration::from_millis(500));
    }
    stop(&dir);
}

#[test]
fn entrypoint_changes_refresh_unchanged_session_folders_while_listing_stays_on() {
    // Repeat with fresh daemons so each change starts from a stable, complete scan. There is no
    // registry write after startup: only the settings notification can invalidate the cache.
    for attempt in 0..3 {
        let dir = stage_entrypoint(&format!("refresh-{attempt}"), "cli");
        let sessions = daemon_env::home(&dir).join(".claude/sessions");
        let modified = fs::metadata(&sessions).unwrap().modified().unwrap();
        let settings = daemon_env::home(&dir).join(".config/cmux");
        fs::create_dir_all(&settings).unwrap();
        fs::write(settings.join("cmux-next.json"), "{}").unwrap();
        start(&dir);
        std::thread::sleep(Duration::from_secs(6));
        let (rows, all) = listed(&dir);
        assert!(rows.is_empty(), "CLI session is excluded by default: {all}");
        fs::write(
            settings.join("cmux-next.json"),
            r#"{"agents":{"desktopBridge":{"entrypoints":["cli"]}}}"#,
        )
        .unwrap();
        let deadline = Instant::now() + Duration::from_secs(20);
        loop {
            let (rows, all) = listed(&dir);
            if !rows.is_empty() {
                break;
            }
            assert!(Instant::now() < deadline, "settings did not refresh the live scan: {all}");
            std::thread::sleep(Duration::from_millis(100));
        }
        assert_eq!(fs::metadata(&sessions).unwrap().modified().unwrap(), modified);
        stop(&dir);
    }
}
