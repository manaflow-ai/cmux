#![cfg(unix)]
//! I17: a phone's New Agent Chat in a workspace with no folder starts in that workspace's own
//! agent-home folder, as the Mac's own New Agent Chat does (cmux-tui-core `agent_start`). The
//! folder is made by the guard (owner-only, marked made by cmux) and admitted outside the Web
//! roots; any other folder outside them is still refused.

#[path = "support/daemon_env.rs"]
mod daemon_env;
// This process runs stand-in agents (the fake agents under tests/).
const HERMETIC: daemon_env::Process = daemon_env::Process::stand_in();

use acpmux::config::{Config, StoreMode};
use acpmux::hub::Hub;
use acpmux::rpc::Message;
use acpmux::server::{Origin, serve_connection_with};
use serde_json::{Value, json};
use std::path::{Path, PathBuf};
use std::sync::Arc;
use std::time::Duration;
use tokio::sync::mpsc;

const FAKE: &str = concat!(env!("CARGO_MANIFEST_DIR"), "/tests/fake_agent.py");

fn dir(tag: &str) -> PathBuf {
    let d = std::env::temp_dir().join(format!("agh-{tag}-{}", std::process::id()));
    let _ = std::fs::remove_dir_all(&d);
    std::fs::create_dir_all(d.join("work")).unwrap();
    std::fs::canonicalize(&d).unwrap()
}

fn hub(d: &Path) -> Arc<Hub> {
    let mut cfg: Config = serde_json::from_value(json!({
        "harnesses": {"fake": {"argv": ["python3", FAKE]}},
        "defaultHarness": "fake",
        "permissionPolicy": "ask",
        "webRoots": [d.join("work")],
        "webAskingModes": {"fake": ["normal", "strict"]},
    }))
    .unwrap();
    cfg.store.mode = StoreMode::Memory;
    let store = acpmux::store::open(&cfg.store, Path::new("/nonexistent")).unwrap();
    Hub::new(cfg, store)
}

struct Client(mpsc::Sender<String>, mpsc::Receiver<String>, i64);

impl Client {
    fn new(hub: &Arc<Hub>, origin: Origin) -> Self {
        let (in_tx, in_rx) = mpsc::channel(64);
        let (out_tx, out_rx) = mpsc::channel(4096);
        tokio::spawn(serve_connection_with(hub.clone(), in_rx, out_tx, origin));
        Client(in_tx, out_rx, 0)
    }

    async fn new_in(&mut self, cwd: &Path) -> Value {
        self.2 += 1;
        let id = self.2;
        let params =
            json!({"cwd": cwd, "mcpServers": [], "_meta": {"acpmux": {"harness": "fake"}}});
        self.0.send(Message::request(id, "session/new", params).to_line()).await.unwrap();
        loop {
            let line = tokio::time::timeout(Duration::from_secs(20), self.1.recv())
                .await
                .unwrap()
                .unwrap();
            let v: Value = serde_json::from_str(&line).unwrap();
            if v.get("id") == Some(&json!(id)) {
                return v;
            }
        }
    }
}

#[tokio::test]
async fn a_web_chat_in_a_workspaces_agent_home_folder_starts_there_and_no_other_outside_folder_does()
 {
    let d = dir("start");
    let base = acpmux::trust::agent_home_root().expect("a data folder");
    // The account's data folder exists on every Mac (`~/Library/Application Support`); the
    // folders cmux names under it may not yet.
    std::fs::create_dir_all(base.parent().and_then(Path::parent).unwrap()).unwrap();
    let hub = hub(&d);
    let mut web = Client::new(&hub, Origin::Web);

    let folder = base.join("0b8c6f3e-1c2d-4e5f-8a9b-workspace");
    let started = web.new_in(&folder).await;
    assert!(
        started["result"]["sessionId"].is_string(),
        "the chat started in the workspace's folder: {started}"
    );
    let made = std::fs::canonicalize(&folder).unwrap();
    assert!(made.join(acpmux::trust::AGENT_HOME_MARKER).is_file(), "marked as made by cmux");
    use std::os::unix::fs::PermissionsExt;
    assert_eq!(std::fs::metadata(&made).unwrap().permissions().mode() & 0o777, 0o700, "owner-only");

    // Started again (a second chat, the same workspace): the same folder.
    let again = web.new_in(&folder).await;
    assert!(again["result"]["sessionId"].is_string(), "{again}");

    // Not a workspace's folder: deeper in the base, the base itself, a name that is no key, or
    // a folder elsewhere outside the roots. Each keeps the Web rules and makes nothing.
    for cwd in [base.join("w/deeper"), base.clone(), base.join("a b"), d.join("elsewhere")] {
        let refused = web.new_in(&cwd).await;
        assert!(refused.get("error").is_some(), "{} was admitted: {refused}", cwd.display());
        assert!(!cwd.exists() || cwd == base, "{} was made", cwd.display());
    }
    let _ = std::fs::remove_dir_all(&d);
}
