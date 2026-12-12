use super::*;
use std::path::PathBuf;

fn peer(name: Option<&str>) -> Peer {
    Peer {
        pid: 42,
        session_id: "sid".into(),
        cwd: Some(PathBuf::from("/Users/leo/fun/cmux")),
        entrypoint: Some("claude-desktop".into()),
        kind: Some("interactive".into()),
        name: name.map(str::to_owned),
        version: Some("2.1.310".into()),
        socket: None,
    }
}

#[test]
fn a_chat_is_named_by_the_session_else_its_folder() {
    assert_eq!(name_of(&peer(Some("fix the sidebar"))), "fix the sidebar");
    assert_eq!(name_of(&peer(None)), "desktop cmux");
    assert_eq!(name_of(&peer(Some("  "))), "desktop cmux");
}

#[test]
fn a_name_another_chat_has_gets_the_pid() {
    assert_eq!(unique_name("desktop cmux", "42", |_| false), "desktop cmux");
    assert_eq!(unique_name("desktop cmux", "42", |n| n == "desktop cmux"), "desktop cmux (42)");
    let both = |n: &str| n == "desktop cmux" || n == "desktop cmux (42)";
    assert_eq!(unique_name("desktop cmux", "42", both), "desktop cmux (42) 2");
}

fn thread(name: Option<&str>) -> Thread {
    Thread {
        id: "01a1bf30-e092-7232-aca1-16444234c40f".into(),
        originator: "codex_desktop".into(),
        cwd: Some(PathBuf::from("/Users/leo/fun/cmux")),
        name: name.map(str::to_owned),
        title: Some("fix the sidebar".into()),
        version: Some("0.164.0".into()),
    }
}

#[test]
fn a_codex_chat_is_named_by_the_thread_else_its_folder_and_tagged_from_its_row() {
    assert_eq!(codex_name_of(&thread(Some("sidebar"))), "sidebar");
    assert_eq!(codex_name_of(&thread(None)), "codex cmux");
    assert_eq!(
        codex_tags_of(&thread(None)),
        json!({"bridge": "codex", "origin": "codex_desktop", "origin.version": "0.164.0"})
    );
}

#[test]
fn a_send_is_bound_only_to_the_chat_whose_live_app_is_its_ancestor() {
    let chats = vec![("chat-1".to_owned(), "sid".to_owned())];
    let live = vec![peer(None)];
    let listed = vec!["claude-desktop".to_owned()];
    let none = |_: &str, _: &Peer| false;
    // acpmux (50) under bash (45) under the desktop session's claude (42).
    assert_eq!(
        bound_chat(&[50, 45, 42, 1], &chats, &live, &listed, &[], none).as_deref(),
        Some("chat-1")
    );
    // Another process tree: nothing.
    assert_eq!(bound_chat(&[50, 45, 7], &chats, &live, &listed, &[], none), None);
    // An entrypoint the setting does not list: nothing.
    assert_eq!(bound_chat(&[50, 42], &chats, &live, &["cli".to_owned()], &[], none), None);
    // A live app with no chat the bridge made: nothing.
    let other = vec![("chat-2".to_owned(), "other".to_owned())];
    assert_eq!(bound_chat(&[50, 42], &other, &live, &listed, &[], none), None);
    // A chat its session registered is bound whatever its entrypoint, by the process its
    // registration recorded.
    let recorded = |id: &str, p: &Peer| id == "chat-1" && p.pid == 42;
    let registered = ["chat-1".to_owned()];
    assert_eq!(
        bound_chat(&[50, 42], &chats, &live, &["cli".to_owned()], &registered, recorded).as_deref(),
        Some("chat-1")
    );
    // Repro: another process writes an entry naming the registered chat's session id; with
    // the setting off it is not the recorded process, so its sends are not that chat's.
    let forged = |_: &str, p: &Peer| p.pid == 99;
    assert_eq!(
        bound_chat(&[50, 42], &chats, &live, &["cli".to_owned()], &registered, forged),
        None
    );
    // Repro: the forged entry names the default listed entrypoint (claude-desktop, the one
    // `listed` holds here); a registered chat still binds only its recorded process.
    assert_eq!(bound_chat(&[50, 42], &chats, &live, &listed, &registered, forged), None);
}

#[test]
fn a_bridged_sender_is_read_from_the_daemon_stamp() {
    let params = json!({"_meta": {"acpmux": {BRIDGED_KEY: "chat-1"}}});
    assert_eq!(bridged_sender(&params), Some("chat-1"));
    assert_eq!(bridged_sender(&json!({})), None);
}

#[test]
fn provenance_tags_come_from_the_registry_entry() {
    assert_eq!(
        tags_of(&peer(None)),
        json!({"bridge": "claude", "origin": "claude-desktop", "origin.pid": "42", "origin.version": "2.1.310"})
    );
}

/// A Claude store fixture: `sessions/<this process>.json` as Claude Code writes it for a session
/// of `entrypoint`, live (this process runs and started before the entry was written).
fn claude_fixture(tag: &str, entrypoint: &str) -> PathBuf {
    let dir = std::env::temp_dir().join(format!("acpmux-desktop-{tag}-{}", std::process::id()));
    let _ = std::fs::remove_dir_all(&dir);
    std::fs::create_dir_all(dir.join("sessions")).unwrap();
    let pid = std::process::id();
    let now = std::time::SystemTime::now().duration_since(std::time::UNIX_EPOCH).unwrap();
    let entry = json!({
        "pid": pid, "sessionId": "5f0c2d0e-0000-4000-8000-00000000d351", "cwd": "/work/cmux",
        "entrypoint": entrypoint, "kind": "interactive", "name": "desktop-zoe",
        "version": "2.1.310", "status": "idle",
        "messagingSocketPath": dir.join("inbox.sock"),
        "startedAt": u64::try_from(now.as_millis()).unwrap(),
    });
    std::fs::write(dir.join(format!("sessions/{pid}.json")), entry.to_string()).unwrap();
    // A session that ended: its entry stays, its process does not run.
    std::fs::write(dir.join("sessions/2147483646.json"), entry.to_string()).unwrap();
    dir
}

fn homes_of(claude: &std::path::Path, codex: &std::path::Path) -> HarnessHomes {
    HarnessHomes {
        claude: claude.to_path_buf(),
        codex: codex.to_path_buf(),
        antigravity: codex.join("no-antigravity"),
    }
}

fn both_apps() -> Vec<String> {
    vec!["claude-desktop".to_owned(), "codex_desktop".to_owned()]
}

/// The repro (Leo's Claude desktop chat was in no list, so a send to it found no session): a
/// live Claude desktop session is a row with its name, folder and app, read from the registry
/// entry alone, and view only while nothing acpmux may use reaches it.
#[test]
fn a_live_claude_desktop_session_is_a_view_only_row_by_default() {
    let claude = claude_fixture("claude-row", "claude-desktop");
    let homes = homes_of(&claude, &claude.join("no-codex"));
    assert_eq!(ClaudeDesktop.folder(&homes), claude.join("sessions"));
    let rows = ClaudeDesktop.live(&homes, &both_apps(), false);
    assert_eq!(rows.len(), 1, "the live session, not the ended one: {rows:?}");
    let row = &rows[0];
    assert_eq!(row.harness, "claude");
    assert_eq!(row.agent_session_id, "5f0c2d0e-0000-4000-8000-00000000d351");
    assert_eq!(row.base, "desktop-zoe");
    assert_eq!(row.suffix, std::process::id().to_string());
    assert_eq!(row.cwd.as_deref(), Some(std::path::Path::new("/work/cmux")));
    assert_eq!(row.tags["bridge"], "claude");
    assert_eq!(row.tags["origin"], "claude-desktop");
    assert_eq!(row.tags["bridge.send"], "view-only");
    // With peer-key delivery on (the default: `claude_peers::delivers`) it takes prompts, so its
    // row does not say view only.
    let bridged = ClaudeDesktop.live(&homes, &both_apps(), true);
    assert!(bridged[0].tags.get("bridge.send").is_none(), "{:?}", bridged[0].tags);
    // Nothing was written into the app's folder, and no key file was asked for.
    let mut entries: Vec<String> = std::fs::read_dir(claude.join("sessions"))
        .unwrap()
        .map(|e| e.unwrap().file_name().to_string_lossy().into_owned())
        .collect();
    entries.sort();
    let mut written = vec!["2147483646.json".to_owned(), format!("{}.json", std::process::id())];
    written.sort();
    assert_eq!(entries, written);
    let _ = std::fs::remove_dir_all(&claude);
}

#[test]
fn a_claude_session_no_setting_lists_is_no_row() {
    // A terminal's Claude Code: listed only when the entrypoints setting names `cli`.
    let claude = claude_fixture("claude-cli", "cli");
    let homes = homes_of(&claude, &claude.join("no-codex"));
    assert!(ClaudeDesktop.live(&homes, &both_apps(), false).is_empty());
    let named = vec!["cli".to_owned()];
    assert_eq!(ClaudeDesktop.live(&homes, &named, false).len(), 1);
    // No store at all (the app is not installed): no row, no error.
    let none = homes_of(&claude.join("absent"), &claude.join("absent"));
    assert!(ClaudeDesktop.live(&none, &both_apps(), false).is_empty());
    assert!(CodexDesktop.live(&none, &both_apps(), false).is_empty());
    let _ = std::fs::remove_dir_all(&claude);
}

/// A Codex home fixture: the state database's rows and the writer lock a running Codex holds.
#[cfg(unix)]
#[test]
fn a_live_codex_desktop_thread_is_a_row_that_takes_prompts() {
    use crate::codex_desktop::tests::{hold, home, state_db};
    const OPEN: &str = "01a1bf30-e092-7232-aca1-16444234c40f";
    const CLOSED: &str = "01a1bf2f-23da-7010-9b8c-6c20c052be11";
    const EXEC: &str = "01a1bf2f-0000-7000-8000-000000000003";
    let dir = home();
    state_db(
        dir.path(),
        &[
            (OPEN, "codex_desktop", "/work/cmux", false),
            (CLOSED, "codex_desktop", "/work", false),
            (EXEC, "codex_exec", "/work", false),
        ],
    );
    let _open = hold(dir.path(), OPEN);
    let _exec = hold(dir.path(), EXEC);
    // The closed thread's lock file stays after its Codex ended: not held, not live.
    std::fs::File::create(
        crate::codex_desktop::lock_dir(dir.path()).join(format!("{CLOSED}.lock")),
    )
    .unwrap();
    let homes = homes_of(&dir.path().join("no-claude"), dir.path());
    assert_eq!(CodexDesktop.folder(&homes), dir.path().join("thread-writer-locks"));
    let rows = CodexDesktop.live(&homes, &both_apps(), false);
    assert_eq!(rows.len(), 1, "the open desktop thread only: {rows:?}");
    let row = &rows[0];
    assert_eq!(row.harness, "codex");
    assert_eq!(row.agent_session_id, OPEN);
    assert_eq!(row.suffix, "01a1bf30");
    assert_eq!(row.cwd.as_deref(), Some(std::path::Path::new("/work/cmux")));
    assert_eq!(row.tags["bridge"], "codex");
    assert_eq!(row.tags["origin"], "codex_desktop");
    // Codex's own queue reaches it: never view only.
    assert!(row.tags.get("bridge.send").is_none(), "{:?}", row.tags);
    // A list that names no Codex app lists none of its threads.
    assert!(CodexDesktop.live(&homes, &["claude-desktop".to_owned()], false).is_empty());
}

#[test]
fn every_listed_app_names_itself_and_its_folder() {
    let homes = homes_of(std::path::Path::new("/h/.claude"), std::path::Path::new("/h/.codex"));
    let named: Vec<(&str, PathBuf)> = APPS.iter().map(|a| (a.name(), a.folder(&homes))).collect();
    assert_eq!(
        named,
        vec![
            ("Claude", PathBuf::from("/h/.claude/sessions")),
            ("Codex", PathBuf::from("/h/.codex/thread-writer-locks")),
        ]
    );
}
