use super::*;
use crate::config::{Config, StoreMode};
use crate::store::{MemoryStore, Tag, Watching};
use serde_json::json;
use std::path::{Path, PathBuf};
use std::time::{Duration, Instant};

fn scratch(name: &str) -> PathBuf {
    let dir = std::env::temp_dir().join(format!("acpmux-app-exit-{name}-{}", std::process::id()));
    let _ = std::fs::remove_dir_all(&dir);
    std::fs::create_dir_all(dir.join("sessions")).unwrap();
    dir
}

fn now_ms() -> u64 {
    let now = std::time::SystemTime::now().duration_since(std::time::UNIX_EPOCH).unwrap();
    u64::try_from(now.as_millis()).unwrap()
}

/// A Claude Code stand-in: a process of this test's and the registry entry naming it, recorded
/// at `started_at`.
fn app(config: &Path, sid: &str, started_at: u64) -> std::process::Child {
    let child = std::process::Command::new("sleep").arg("600").spawn().unwrap();
    let pid = child.id();
    let entry = json!({"pid": pid, "sessionId": sid, "cwd": "/w", "entrypoint": "claude-desktop",
        "startedAt": started_at});
    std::fs::write(config.join(format!("sessions/{pid}.json")), entry.to_string()).unwrap();
    child
}

fn hub(config: &Path) -> Arc<Hub> {
    let fake = crate::manifest_path("/tests/fake_agent.py");
    let mut cfg: Config = serde_json::from_value(json!({
        "harnesses": {"fake": {"argv": ["python3", fake]}},
        "defaultHarness": "fake",
    }))
    .unwrap();
    cfg.store.mode = StoreMode::Memory;
    let hub = Hub::new(cfg, Box::new(MemoryStore::default()));
    hub.harness_homes.lock().unwrap().claude = config.to_path_buf();
    hub
}

/// A watched chat of conversation `sid`, as the bridge lists it (or a restart restores it):
/// tagged with the app's pid when `pid` is given.
async fn watched(hub: &Arc<Hub>, config: &Path, sid: &str, pid: Option<u32>) -> Arc<Session> {
    let transcript = config.join(format!("{sid}.jsonl"));
    std::fs::write(&transcript, "").unwrap();
    let session = hub
        .new_session(crate::hub::NewRequest {
            cwd: Some(config.to_path_buf()),
            ..Default::default()
        })
        .await
        .unwrap();
    {
        let mut meta = session.meta.lock().unwrap();
        meta.agent_session_id = Some(sid.into());
        let tag = |v: &str| Tag { value: v.into(), expires_at: None };
        if let Some(pid) = pid {
            meta.tags.insert("bridge".into(), tag("claude"));
            meta.tags.insert("origin.pid".into(), tag(&pid.to_string()));
        }
        meta.watching = Some(Watching {
            family: "claude".into(),
            file: transcript,
            offset: 0,
            codex_items: false,
            open: None,
            ..Default::default()
        });
    }
    hub.save_meta(&session);
    hub.start_watch(&session);
    session
}

fn status(hub: &Hub, session: &Session) -> String {
    let row = hub.session_summary(session);
    assert_eq!(row["status"], row["state"], "{row}");
    row["status"].as_str().unwrap().to_owned()
}

/// Waits up to `within` for `ok`.
async fn until(within: Duration, mut ok: impl FnMut() -> bool) -> bool {
    let deadline = Instant::now() + within;
    while Instant::now() < deadline {
        if ok() {
            return true;
        }
        tokio::time::sleep(Duration::from_millis(20)).await;
    }
    ok()
}

fn armed(session: &Session) -> bool {
    followed().get(&session.id).is_some_and(|f| !f.procs.is_empty())
}

fn signal(child: &std::process::Child, sig: libc::c_int) {
    // SAFETY: a signal to this test's own child.
    assert_eq!(unsafe { libc::kill(child.id() as libc::pid_t, sig) }, 0);
}

/// The duress bench's external row: a bridged chat whose app is killed reads disconnected within
/// seconds; a stopped app is not dead, and a chat of another app that runs on is untouched.
#[tokio::test(flavor = "multi_thread")]
async fn a_killed_app_reads_disconnected_and_a_stopped_one_does_not() {
    let config = scratch("killed");
    let mut killed = app(&config, "sid-killed", now_ms());
    let mut other = app(&config, "sid-other", now_ms());
    let hub = hub(&config);
    let chat = watched(&hub, &config, "sid-killed", Some(killed.id())).await;
    let bystander = watched(&hub, &config, "sid-other", Some(other.id())).await;
    assert!(until(Duration::from_secs(5), || armed(&chat) && armed(&bystander)).await);
    hub.set_status(&chat, crate::hub::NotWaiting::Running);
    assert_ne!(status(&hub, &chat), "disconnected");
    assert_eq!(hub.session_summary(&chat)["residency"]["busy"], true);

    signal(&killed, libc::SIGSTOP);
    tokio::time::sleep(Duration::from_secs(1)).await;
    assert_ne!(status(&hub, &chat), "disconnected", "a stopped app is not dead");
    signal(&killed, libc::SIGCONT);

    let at = Instant::now();
    killed.kill().unwrap();
    killed.wait().unwrap();
    assert!(
        until(Duration::from_secs(5), || status(&hub, &chat) == "disconnected").await,
        "the kill was heard"
    );
    assert!(at.elapsed() < Duration::from_secs(5));
    // The process watcher changes the row without rewriting the stored turn status.
    assert_eq!(chat.status(), SessionStatus::Running);
    let row = hub.session_summary(&chat);
    assert_eq!(row["residency"]["resident"], false);
    assert_eq!(row["residency"]["busy"], false);
    assert!(!crate::hub::residency::costs_for_cap(&chat, chat.status(), false));
    let totals = hub.residency_status(std::slice::from_ref(&chat));
    assert_eq!(totals["resident"], 0);
    assert_eq!(totals["busy"], 0);
    assert_eq!(totals["countsForCap"], 0);
    assert_ne!(status(&hub, &bystander), "disconnected", "another app's chat is untouched");

    other.kill().unwrap();
    other.wait().unwrap();
    assert!(until(Duration::from_secs(5), || status(&hub, &bystander) == "disconnected").await);
    let _ = std::fs::remove_dir_all(&config);
}

/// A restored chat whose app exited while the daemon was down, or whose pid another process has
/// now (its entry was recorded before that process started), reads disconnected at once; a
/// watched chat nothing bridged is not followed.
#[tokio::test(flavor = "multi_thread")]
async fn a_gone_or_reused_pid_reads_disconnected_at_once() {
    let config = scratch("reused");
    let mut gone = app(&config, "sid-gone", now_ms());
    let gone_pid = gone.id();
    gone.kill().unwrap();
    gone.wait().unwrap();
    // An entry an hour older than the process under its pid: not the process that wrote it.
    let mut reused = app(&config, "sid-reused", now_ms() - 3_600_000);
    let hub = hub(&config);
    let restored = watched(&hub, &config, "sid-gone", Some(gone_pid)).await;
    let wrong = watched(&hub, &config, "sid-reused", Some(reused.id())).await;
    let plain = watched(&hub, &config, "sid-plain", None).await;
    assert!(until(Duration::from_secs(5), || status(&hub, &restored) == "disconnected").await);
    assert!(until(Duration::from_secs(5), || status(&hub, &wrong) == "disconnected").await);
    assert!(!armed(&wrong), "the other process under the pid is not followed");
    assert_ne!(status(&hub, &plain), "disconnected");
    assert!(followed().get(&plain.id).is_none(), "a chat nothing bridged is not followed");
    reused.kill().unwrap();
    reused.wait().unwrap();
    let _ = std::fs::remove_dir_all(&config);
}

/// A new process for the conversation (a restarted app the bridge lists again) brings the chat
/// back, and its exit is heard in turn.
#[tokio::test(flavor = "multi_thread")]
async fn a_restarted_app_is_followed_again() {
    let config = scratch("restarted");
    let mut first = app(&config, "sid-again", now_ms());
    let hub = hub(&config);
    let chat = watched(&hub, &config, "sid-again", Some(first.id())).await;
    assert!(until(Duration::from_secs(5), || armed(&chat)).await);
    first.kill().unwrap();
    first.wait().unwrap();
    assert!(until(Duration::from_secs(5), || status(&hub, &chat) == "disconnected").await);

    let mut second = app(&config, "sid-again", now_ms());
    hub.follow_app(&chat, Some(second.id()));
    assert!(until(Duration::from_secs(5), || status(&hub, &chat) != "disconnected").await);
    second.kill().unwrap();
    second.wait().unwrap();
    assert!(until(Duration::from_secs(5), || status(&hub, &chat) == "disconnected").await);
    let _ = std::fs::remove_dir_all(&config);
}

/// Closes `chat` as an earlier run's end or a person's stop would: `closed_at` on record, or none.
fn close(hub: &Hub, chat: &Session, closed_at: Option<u64>) {
    hub.edit_test_meta(chat, |m| {
        m.status = SessionStatus::Closed;
        m.close = closed_at.map(|closed_at| crate::close_why::CloseRecord {
            closed_at,
            actor: crate::close_why::CloseActor::new("cli"),
            reason: "test".into(),
            outcome: "dropped".into(),
        });
    });
}

/// Leo, 2026-12-04: "im not sure why you keep showing as unreachable". A coordinator ran in a
/// cmux terminal for a day while its registered chat read closed, so every reader took it as
/// gone. A live process for the conversation reopens a chat closed by nobody on record or in an
/// earlier run; a stop during this run stands.
#[tokio::test(flavor = "multi_thread")]
async fn a_live_app_reopens_its_closed_chat_unless_stopped_this_run() {
    let config = scratch("reopen");
    let started = now_ms();
    let mut running = app(&config, "sid-live", started);
    let mut stopped = app(&config, "sid-stopped", started);
    let mut earlier = app(&config, "sid-earlier", started);
    let hub = hub(&config);
    let chat = watched(&hub, &config, "sid-live", Some(running.id())).await;
    let kept = watched(&hub, &config, "sid-stopped", Some(stopped.id())).await;
    let old = watched(&hub, &config, "sid-earlier", Some(earlier.id())).await;
    assert!(until(Duration::from_secs(5), || armed(&chat) && armed(&kept) && armed(&old)).await);

    close(&hub, &chat, None);
    close(&hub, &kept, Some(started + 1_000));
    close(&hub, &old, Some(started - 60_000));
    assert_eq!(status(&hub, &chat), "closed");
    // Followed again, as a renewal, a bridge scan or a daemon restart follows it.
    for (session, child) in [(&chat, &running), (&kept, &stopped), (&old, &earlier)] {
        hub.follow_app(session, Some(child.id()));
    }
    assert!(
        until(Duration::from_secs(5), || status(&hub, &chat) != "closed").await,
        "a chat closed by nobody on record reads open while its app runs"
    );
    assert!(
        until(Duration::from_secs(5), || status(&hub, &old) != "closed").await,
        "a close from an earlier run does not outlive this one"
    );
    tokio::time::sleep(Duration::from_millis(300)).await;
    assert_eq!(status(&hub, &kept), "closed", "a stop during this run stands");

    running.kill().unwrap();
    running.wait().unwrap();
    assert!(until(Duration::from_secs(5), || status(&hub, &chat) == "disconnected").await);
    for child in [&mut stopped, &mut earlier] {
        child.kill().unwrap();
        child.wait().unwrap();
    }
    let _ = std::fs::remove_dir_all(&config);
}

#[test]
fn workspace_roster_forgets_a_bridged_terminal_when_its_process_exits() {
    let id = "workspace-roster-bridged-test";
    let driver = (42, Some(100));
    let mut state = Followed::default();
    state.procs.insert(driver);
    state.placement = Some((driver, "ws".into(), "tab".into()));
    followed().insert(id.into(), state);
    assert_eq!(placement(id), Some(("ws".into(), "tab".into())));
    followed().get_mut(id).unwrap().procs.remove(&driver);
    assert_eq!(placement(id), None);
    followed().remove(id);
}
