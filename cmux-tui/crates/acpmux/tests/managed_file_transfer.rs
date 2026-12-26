//! `DisableFileTransfer`, forced by an administrator: a file dropped into a chat that runs on
//! another machine is not sent there, and one for a chat on this machine still lands. Its own test
//! binary: the policy file is this process's.

// Unix only until the Windows port runs the daemon (cmux::local_socket).
#![cfg(unix)]

#[path = "support/daemon_env.rs"]
mod daemon_env;
// This process runs stand-in agents (the fake agents under tests/).
const HERMETIC: daemon_env::Process = daemon_env::Process::stand_in();

use acpmux::config::{Config, StoreMode};
use acpmux::hub::Hub;
use acpmux::rpc::{Message, method};
use acpmux::server::peer_auth::{PeerAuth, token_path};
use acpmux::server::{Origin, WsAuth, bind_ws, serve_connection_with, serve_ws_with};
use base64::Engine;
use serde_json::{Value, json};
use std::path::Path;
use std::sync::Arc;
use std::time::Duration;
use tokio::sync::mpsc;

const FAKE: &str = concat!(env!("CARGO_MANIFEST_DIR"), "/tests/fake_agent.py");

fn hub() -> Arc<Hub> {
    let mut cfg: Config = serde_json::from_value(json!({
        "harnesses": {"fake": {"argv": ["python3", FAKE], "family": "codex"}},
        "defaultHarness": "fake",
        "permissionPolicy": "approve-all"
    }))
    .unwrap();
    cfg.store.mode = StoreMode::Memory;
    let store = acpmux::store::open(&cfg.store, Path::new("/nonexistent")).unwrap();
    Hub::new(cfg, store)
}

struct Client(mpsc::Sender<String>, mpsc::Receiver<String>, i64);

impl Client {
    fn new(hub: &Arc<Hub>) -> Self {
        let (in_tx, in_rx) = mpsc::channel(64);
        let (out_tx, out_rx) = mpsc::channel(4096);
        tokio::spawn(serve_connection_with(hub.clone(), in_rx, out_tx, Origin::Local));
        Client(in_tx, out_rx, 0)
    }

    async fn call(&mut self, m: &str, params: Value) -> Value {
        self.2 += 1;
        let id = self.2;
        self.0.send(Message::request(id, m, params).to_line()).await.unwrap();
        loop {
            let line = tokio::time::timeout(Duration::from_secs(30), self.1.recv())
                .await
                .expect("an answer in time")
                .expect("the connection stays open");
            let value: Value = serde_json::from_str(&line).unwrap();
            if value.get("id") == Some(&json!(id)) {
                return value;
            }
        }
    }

    async fn chat(&mut self) -> String {
        let params = json!({"cwd": std::env::temp_dir(), "mcpServers": []});
        let made = self.call(method::SESSION_NEW, params).await;
        made["result"]["sessionId"].as_str().unwrap_or_else(|| panic!("{made}")).to_owned()
    }

    async fn put(&mut self, chat: &str) -> Value {
        let data = base64::engine::general_purpose::STANDARD.encode(b"notes");
        let params = json!({"sessionId": chat, "fileName": "notes.txt", "data": data});
        self.call(method::MUX_FILE_PUT, params).await
    }
}

/// Writes `forced` as this process's managed preferences.
fn force(path: &Path, on: bool) {
    let text = match (cfg!(target_os = "macos"), on) {
        (true, true) => {
            "<?xml version=\"1.0\" encoding=\"UTF-8\"?>\n<plist version=\"1.0\"><dict>\
             <key>DisableFileTransfer</key><true/></dict></plist>\n"
        }
        (true, false) => {
            "<?xml version=\"1.0\" encoding=\"UTF-8\"?>\n<plist version=\"1.0\"><dict></dict></plist>\n"
        }
        (false, true) => r#"{"DisableFileTransfer": true}"#,
        (false, false) => "{}",
    };
    std::fs::write(path, text).unwrap();
}

#[tokio::test]
async fn a_file_for_another_machines_chat_is_refused_while_file_transfer_is_off() {
    let home = daemon_env::process_home();
    let dir = std::env::temp_dir().join(format!("managed-transfer-{}", std::process::id()));
    std::fs::create_dir_all(&dir).unwrap();
    std::fs::create_dir_all(&home).unwrap();
    let managed = dir.join("managed");
    // SAFETY: this binary's only test, before it starts a daemon.
    unsafe { std::env::set_var("CMUX_NEXT_MANAGED_PREFS_FILE", &managed) };
    force(&managed, false);

    // B owns the chat; A, the daemon the app talks to, reaches B as a peer.
    let b = hub();
    let auth = PeerAuth::create(&dir.join("b")).unwrap();
    let token = std::fs::read_to_string(token_path(&dir.join("b"))).unwrap();
    let listener = bind_ws("127.0.0.1:0").await.unwrap();
    let port = listener.local_addr().unwrap().port();
    let auth = WsAuth { local_app: None, peer: Some(Arc::new(auth)) };
    tokio::spawn(serve_ws_with(b.clone(), listener, "tok".into(), auth));
    let far = Client::new(&b).chat().await;
    let a = hub();
    let url = format!("ws://127.0.0.1:{port}");
    a.add_peer("b", &url, Some("tok".into()), Some(token), true).await.unwrap();
    let mut app = Client::new(&a);
    let here = app.chat().await;

    // No policy: it arrives.
    let sent = app.put(&far).await;
    assert_eq!(sent["result"]["peer"], "b", "{sent}");

    // Neither does anything stop a file of that chat from being shown here.
    let shot = std::env::temp_dir().join(format!("managed-transfer-{}.png", std::process::id()));
    std::fs::write(&shot, b"\x89PNG\r\n\x1a\n\0\0\0\rIHDR and the rest of it").unwrap();
    let open = |chat: &str| json!({"sessionId": chat, "path": shot});
    let opened = app.call(method::MUX_MEDIA_OPEN, open(&far)).await;
    assert!(opened["result"]["handle"].is_string(), "{opened}");

    // The profile holds from the next file, with no restart.
    force(&managed, true);
    let refused = app.call(method::MUX_MEDIA_OPEN, open(&far)).await;
    assert_eq!(refused["error"]["data"]["reason"], "policy.fileTransfer", "{refused}");
    let near = app.call(method::MUX_MEDIA_OPEN, open(&here)).await;
    assert!(near["result"]["handle"].is_string(), "a file of this machine is shown: {near}");
    let refused = app.put(&far).await;
    assert_eq!(refused["error"]["data"]["reason"], "policy.fileTransfer", "{refused}");
    let near = app.put(&here).await;
    assert!(near["result"]["path"].is_string(), "a chat on this machine takes it: {near}");
    let _ = std::fs::remove_file(&shot);
    let _ = std::fs::remove_dir_all(&dir);
}
