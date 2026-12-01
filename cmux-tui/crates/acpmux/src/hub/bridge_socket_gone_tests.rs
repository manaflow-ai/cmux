use crate::config::{Config, StoreMode};
use crate::hub::{Hub, PromptOptions};
use crate::store::{MemoryStore, Watching};
use serde_json::json;
use std::path::PathBuf;

fn scratch(name: &str) -> PathBuf {
    let dir = std::env::temp_dir().join(format!("acpmux-bridge-{name}-{}", std::process::id()));
    let _ = std::fs::remove_dir_all(&dir);
    std::fs::create_dir_all(dir.join("sessions")).unwrap();
    dir
}

#[cfg(unix)]
fn fake_socket_entry(config: &std::path::Path, sid: &str) -> (u32, PathBuf, Option<u64>) {
    let pid = std::process::id();
    let sock = config.join("inbox.sock");
    let _listener = std::os::unix::net::UnixListener::bind(&sock).unwrap();
    let now = std::time::SystemTime::now().duration_since(std::time::UNIX_EPOCH).unwrap();
    let started = u64::try_from(now.as_millis()).ok();
    let entry = json!({
        "pid": pid,
        "sessionId": sid,
        "cwd": "/w",
        "entrypoint": "cli",
        "messagingSocketPath": sock,
        "startedAt": started,
    });
    std::fs::write(config.join(format!("sessions/{pid}.json")), entry.to_string()).unwrap();
    (pid, sock, started)
}

/// A registered chat whose process still runs after its inbox Unix socket was unlinked from disk
/// (e.g. `/tmp` cleanup on a long-lived session) cannot receive deliveries until restarted and
/// re-registered: fail immediately (`retryable: false`) instead of retrying for 24 h, and mark
/// `bridge.unreachable` so `acpmux ls` surfaces it.
#[cfg(unix)]
#[tokio::test]
async fn a_registered_chat_whose_inbox_socket_is_gone_fails_and_marks_unreachable() {
    let config = scratch("registered-socket-gone");
    let transcript = config.join("sid-sock-gone.jsonl");
    std::fs::write(&transcript, "").unwrap();
    let (pid, sock, started) = fake_socket_entry(&config, "sid-sock-gone");

    let mut cfg: Config = serde_json::from_value(json!({
        "harnesses": {"fake": {"argv": ["python3", concat!(env!("CARGO_MANIFEST_DIR"), "/tests/fake_agent.py")]}},
        "defaultHarness": "fake",
    }))
    .unwrap();
    cfg.store.mode = StoreMode::Memory;
    let hub = Hub::new(cfg, Box::new(MemoryStore::default()));
    hub.set_surge_inbox(Some(true));
    hub.harness_homes.lock().unwrap().claude = config.clone();
    let session = hub
        .new_session(crate::hub::NewRequest { cwd: Some(config.clone()), ..Default::default() })
        .await
        .unwrap();
    {
        let mut meta = session.meta.lock().unwrap();
        meta.agent_session_id = Some("sid-sock-gone".into());
        for (k, v) in [("bridge", "claude"), (crate::hub::register::REGISTERED_TAG, "true")] {
            meta.tags.insert(k.into(), crate::store::Tag { value: v.into(), expires_at: None });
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
    crate::hub::register::mark_registered_for_test(&session.id);

    let acpmux_home = crate::config::home();
    let kept = crate::claude_peers::ChildToken {
        pid,
        socket: sock.clone(),
        token: "test-child-token".into(),
        started,
        ..Default::default()
    };
    crate::claude_peers::save_token(&acpmux_home, &session.id, &kept).unwrap();
    struct CleanToken(PathBuf, String);
    impl Drop for CleanToken {
        fn drop(&mut self) {
            crate::claude_peers::forget_token(&self.0, &self.1);
        }
    }
    let _clean = CleanToken(acpmux_home, session.id.clone());

    // Simulate /tmp cleanup unlinking the listening socket while the process stays alive.
    std::fs::remove_file(&sock).unwrap();

    let blocks = vec![json!({"type": "text", "text": "hi"})];
    let err = hub
        .prompt_with(&session, blocks, "acpmux-outbox#1", false, PromptOptions::default())
        .await
        .unwrap_err();
    let name = session.meta().name;
    assert!(err.message.contains("bridge.socket_gone"), "{}", err.message);
    assert!(err.message.contains(&format!("acpmux register {name}")), "{}", err.message);
    let data = err.data.unwrap();
    assert_eq!(data["reason"], "bridge.socket_gone");
    assert_eq!(data["retryable"], false, "unlinked socket on live pid must not retry for 24h");
    let row = session.meta().tags.get("bridge.unreachable").map(|t| t.value.clone());
    let row = row.expect("the chat row marks bridge.unreachable");
    assert!(row.starts_with("inbox socket gone:"), "{row}");
}
