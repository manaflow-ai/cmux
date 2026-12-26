//! The 2.0.0 update keeps the chats of restored tabs (feedback restored-chats-dead, 2026-12-21).
//!
//! The release app (`com.cmuxterm.app`) runs the shared app daemon session `cmux-app` in cmux-tui's default root,
//! the session an RC or NIGHTLY that adopted it ran too, but its acpmux home is its own
//! (`~/.acpmux/builds/com.cmuxterm.app`). After the update the person's workspaces came back with chat tabs bound to
//! sessions only the other build's home held, and every one showed nothing.
//!
//! At the CLI boundary, under a temp `HOME`: the app's launch step (`cmux __adopt-build-homes`) of the release build
//! copies each local chat tab's session from the home that holds it into the release home; the source homes do not
//! change; a session already in the release home is kept; a Chief's or another Mac's tab is not taken; a chat no home
//! holds is reported unknown; a second launch copies nothing. An RC that never adopted the shared session and a DEV
//! build do nothing.

#![cfg(unix)]

use serde_json::Value;
use std::fs;
use std::path::{Path, PathBuf};
use std::process::{Command, Output, Stdio};
use std::time::{SystemTime, UNIX_EPOCH};

const RELEASE: &str = "com.cmuxterm.app";

fn bin() -> &'static str {
    env!("CARGO_BIN_EXE_cmux-tui")
}

fn temp_home(name: &str) -> PathBuf {
    static N: std::sync::atomic::AtomicU64 = std::sync::atomic::AtomicU64::new(0);
    let n = N.fetch_add(1, std::sync::atomic::Ordering::Relaxed);
    let stamp = SystemTime::now().duration_since(UNIX_EPOCH).unwrap().as_nanos();
    let home = PathBuf::from("/tmp")
        .join(format!("cmux-shared-chats-{name}-{}-{stamp}-{n}", std::process::id()));
    fs::create_dir_all(&home).unwrap();
    home
}

const FOREIGN: [&str; 14] = [
    "ACPMUX_HOME",
    "ACPMUX_SOCKET",
    "CMUX_SOCKET_PATH",
    "CMUX_BUNDLE_ID",
    "CMUX_TAG",
    "CMUX_TUI_SOCKET",
    "CMUX_CHIEF_HOME",
    "CMUX_NEXT_CHIEF_HOME",
    "CMUX_NEXT_MUX_HOME",
    "CMUX_NEXT_CHIEF_ROOT",
    "CMUX_NEXT_CHIEF_ISOLATED",
    "CMUX_NEXT_NO_ACTIVATE",
    "CMUX_NEXT_CHIEF_BUILD_ID",
    "CMUX_NEXT_ACPMUX_ROOT",
];

fn launch_as(bundle_id: &str, home: &Path) -> Output {
    let mut command = Command::new(bin());
    command
        .arg("__adopt-build-homes")
        .env("LC_ALL", "C")
        .env("HOME", home)
        .env("CMUX_BUNDLE_ID", bundle_id);
    for key in FOREIGN.iter().filter(|k| **k != "CMUX_BUNDLE_ID") {
        command.env_remove(key);
    }
    command.stdin(Stdio::null()).output().unwrap()
}

fn text(output: &Output) -> String {
    format!(
        "status {:?}\nstdout:\n{}\nstderr:\n{}",
        output.status.code(),
        String::from_utf8_lossy(&output.stdout),
        String::from_utf8_lossy(&output.stderr)
    )
}

fn answer(output: &Output) -> Value {
    let line = String::from_utf8_lossy(&output.stdout);
    serde_json::from_str(line.lines().last().unwrap_or("")).unwrap_or(Value::Null)
}

/// A chat folder: its metadata, one event segment and one offloaded blob.
fn chat(home: &Path, id: &str, marker: &str) {
    let dir = home.join("sessions").join(id);
    fs::create_dir_all(dir.join("events")).unwrap();
    fs::create_dir_all(dir.join("blobs/ab")).unwrap();
    let meta = serde_json::json!({
        "schema": "acpmux.session.v1", "id": id, "name": marker, "harness": "claude",
        "harnessArgv": [], "cwd": "/tmp", "status": "idle",
        "createdAt": 1_760_000_000_000u64, "updatedAt": 1_760_000_000_000u64,
    });
    fs::write(dir.join("session.json"), serde_json::to_vec_pretty(&meta).unwrap()).unwrap();
    fs::write(dir.join("events/000000.ndjson"), format!("{{\"seq\":1,\"marker\":\"{marker}\"}}\n"))
        .unwrap();
    fs::write(dir.join("blobs/ab/abcd.zst"), marker).unwrap();
}

fn tab(host: Option<&str>, session: &str) -> Value {
    let mut binding = serde_json::json!({"session": session, "harness": "claude"});
    if let Some(host) = host {
        binding["host"] = host.into();
    }
    serde_json::json!({"kind": "conversation", "conversation": {"agent_session": binding}})
}

/// The shared session's launch snapshot with these tabs in one workspace.
fn shared_snapshot(home: &Path, tabs: Vec<Value>) {
    let dir = home.join("Library/Application Support/cmux-tui/sessions/cmux-app-0123456789abcdef");
    fs::create_dir_all(&dir).unwrap();
    let snapshot = serde_json::json!({"tree": {"workspaces": [
        {"kind": "workspace", "screens": [{"panes": [{"id": 1, "tabs": tabs}]}]}
    ]}});
    fs::write(dir.join("launch-snapshot.json"), serde_json::to_vec(&snapshot).unwrap()).unwrap();
}

fn files(dir: &Path) -> Vec<(PathBuf, Vec<u8>)> {
    let mut out = Vec::new();
    let mut pending = vec![dir.to_path_buf()];
    while let Some(next) = pending.pop() {
        for entry in fs::read_dir(&next).into_iter().flatten().flatten() {
            let kind = entry.file_type().unwrap();
            if kind.is_dir() {
                pending.push(entry.path());
            } else if kind.is_file() {
                let rel = entry.path().strip_prefix(dir).unwrap().to_path_buf();
                out.push((rel, fs::read(entry.path()).unwrap_or_default()));
            }
        }
    }
    out.sort();
    out
}

fn name_of(home: &Path, id: &str) -> Option<String> {
    let meta: Value = serde_json::from_slice(
        &fs::read(home.join("sessions").join(id).join("session.json")).ok()?,
    )
    .ok()?;
    meta["name"].as_str().map(str::to_owned)
}

/// The person's case: an RC (`com.cmuxterm.app.rc`) adopted the shared session and made chats in its home, NIGHTLY's
/// shared `~/.acpmux` holds older ones; then the release app took over the session.
#[test]
fn release_launch_copies_the_chats_its_restored_tabs_name() {
    let home = temp_home("release");
    let shared = home.join(".acpmux");
    let rc = home.join(".acpmux/builds/com.cmuxterm.app.rc");
    let release = home.join(".acpmux/builds").join(RELEASE);
    chat(&shared, "019a0000-0000-7000-8000-0000000000a1", "nightly-chat");
    chat(&rc, "019a0000-0000-7000-8000-0000000000b1", "rc-chat");
    chat(&shared, "019a0000-0000-7000-8000-0000000000c1", "chief-chat");
    chat(&shared, "019a0000-0000-7000-8000-0000000000d1", "older-copy");
    chat(&release, "019a0000-0000-7000-8000-0000000000d1", "release-own");
    shared_snapshot(
        &home,
        vec![
            // An older snapshot's `acp:` form of a binding.
            tab(Some("install:mac-1"), "acp:019a0000-0000-7000-8000-0000000000a1"),
            tab(None, "019a0000-0000-7000-8000-0000000000b1"),
            tab(Some("chief:default"), "019a0000-0000-7000-8000-0000000000c1"),
            tab(Some("install:mac-1"), "019a0000-0000-7000-8000-0000000000d1"),
            tab(Some("install:mac-1"), "019a0000-0000-7000-8000-0000000000e1"),
        ],
    );
    // The RC ran the shared session (it adopted it: CmuxNext `LegacyChannelSession`'s marker).
    let marker = home.join("Library/Application Support/cmux-next/tags/rc/legacy-session-adopted");
    fs::create_dir_all(marker.parent().unwrap()).unwrap();
    fs::write(&marker, "").unwrap();
    // NIGHTLY's home is idle with a daemon lock and a journal its daemon has not replayed: the copy only reads it.
    fs::write(shared.join("daemon.lock"), "").unwrap();
    fs::create_dir_all(shared.join("journal")).unwrap();
    fs::write(shared.join("journal/00000000000000000000.wal"), "pending record").unwrap();
    fs::write(shared.join("journal-projected.json"), "{\"lsn\":0}").unwrap();
    let shared_state = |shared: &Path| {
        let mut state = files(&shared.join("sessions"));
        state.extend(files(&shared.join("journal")));
        for name in ["daemon.lock", "journal-projected.json"] {
            state.push((PathBuf::from(name), fs::read(shared.join(name)).unwrap_or_default()));
        }
        state
    };
    let (shared_before, rc_before) = (shared_state(&shared), files(&rc));

    let launch = launch_as(RELEASE, &home);
    let got = answer(&launch);
    let mut wrong = Vec::new();
    if name_of(&release, "019a0000-0000-7000-8000-0000000000a1").as_deref() != Some("nightly-chat")
    {
        wrong.push("the NIGHTLY home's chat was not copied".to_owned());
    }
    if name_of(&release, "019a0000-0000-7000-8000-0000000000b1").as_deref() != Some("rc-chat") {
        wrong.push("the RC home's chat was not copied".to_owned());
    }
    let copied = release.join("sessions/019a0000-0000-7000-8000-0000000000b1");
    if fs::read_to_string(copied.join("events/000000.ndjson")).unwrap_or_default().is_empty()
        || !copied.join("blobs/ab/abcd.zst").is_file()
    {
        wrong.push("the copied chat lacks its events or blobs".to_owned());
    }
    if release.join("sessions/019a0000-0000-7000-8000-0000000000c1").exists() {
        wrong.push("a Chief tab's session was copied".to_owned());
    }
    if name_of(&release, "019a0000-0000-7000-8000-0000000000d1").as_deref() != Some("release-own") {
        wrong.push("a session the release home had was replaced".to_owned());
    }
    if shared_state(&shared) != shared_before || files(&rc) != rc_before {
        wrong.push("a source home changed".to_owned());
    }
    if !fs::File::open(shared.join("daemon.lock")).is_ok_and(|f| f.try_lock().is_ok()) {
        wrong.push("the source's daemon lock is still held after the launch".to_owned());
    }
    if got["sessions"] != "adopted:copy" || got["sessions_copied"] != 2 {
        wrong.push(format!("answer {got}"));
    }
    if got["sessions_unknown"] != serde_json::json!(["019a0000-0000-7000-8000-0000000000e1"]) {
        wrong.push(format!("unknown sessions {}", got["sessions_unknown"]));
    }
    let record: Value = serde_json::from_slice(
        &fs::read(release.join("shared-session-adoptions.json")).unwrap_or_default(),
    )
    .unwrap_or(Value::Null);
    if record["sessions"].as_array().map(Vec::len) != Some(2) {
        wrong.push(format!("record {record}"));
    }
    let after = files(&release);
    let again = launch_as(RELEASE, &home);
    if answer(&again)["sessions"] != "nothing" || files(&release) != after {
        wrong.push(format!("a second launch changed the release home\n{}", text(&again)));
    }
    let _ = fs::remove_dir_all(&home);
    assert!(
        wrong.is_empty(),
        "the release lost restored chats:\n{}\n{}",
        wrong.join("\n"),
        text(&launch)
    );
}

/// Builds that never ran the shared session copy nothing: an RC without the legacy marker, a DEV build. An RC home is
/// no source while the RC never ran the shared session either.
#[test]
fn builds_of_their_own_session_copy_nothing() {
    let home = temp_home("own");
    chat(&home.join(".acpmux"), "019a0000-0000-7000-8000-0000000000f1", "nightly-chat");
    shared_snapshot(
        &home,
        vec![tab(Some("install:mac-1"), "019a0000-0000-7000-8000-0000000000f1")],
    );
    let mut wrong = Vec::new();
    for bundle in ["com.cmuxterm.app.rc", "com.cmuxterm.app.debug.some-tag"] {
        let launch = launch_as(bundle, &home);
        let own = home.join(".acpmux/builds").join(bundle);
        if own.join("sessions").exists() || answer(&launch).get("sessions").is_some() {
            wrong.push(format!("{bundle} adopted\n{}", text(&launch)));
        }
    }
    let _ = fs::remove_dir_all(&home);
    assert!(wrong.is_empty(), "{}", wrong.join("\n"));
}
