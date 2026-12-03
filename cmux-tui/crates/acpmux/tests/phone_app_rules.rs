//! A paired phone whose Full-access setting is on (the default) is served with the Mac app's
//! own rules (`server/pairing.rs` `origin_of`; owner-approved, Aziz 2026-12-03: the phone's
//! agent chat is the Mac app's, one to one). It reads the device's chat index and any folder of
//! the Mac a page at a time, and `initialize` says so (`appRules`). Turned off, the phone is
//! served with the Web's rules again: its open connection ends, and the next one reads neither.

#[path = "support/daemon_env.rs"]
mod daemon_env;
const HERMETIC: daemon_env::Process = daemon_env::Process::stand_in();

use acpmux::config::{Config, StoreMode};
use acpmux::hub::Hub;
use acpmux::rpc::Message;
use acpmux::server::serve_connection_device;
use serde_json::{Value, json};
use std::path::{Path, PathBuf};
use std::sync::Arc;
use std::time::Duration;
use tokio::sync::mpsc;

const FAKE: &str = concat!(env!("CARGO_MANIFEST_DIR"), "/tests/fake_agent.py");

fn dir(tag: &str) -> PathBuf {
    let d = std::env::temp_dir().join(format!("apar-{tag}-{}", std::process::id()));
    let _ = std::fs::remove_dir_all(&d);
    std::fs::create_dir_all(d.join("work")).unwrap();
    std::fs::canonicalize(&d).unwrap()
}

fn hub(d: &Path) -> Arc<Hub> {
    let mut cfg: Config = serde_json::from_value(json!({
        "harnesses": {"fake": {"argv": ["python3", FAKE], "family": "fake"}},
        "defaultHarness": "fake",
        "webRoots": [d.join("work")],
    }))
    .unwrap();
    cfg.store.mode = StoreMode::Memory;
    let store = acpmux::store::open(&cfg.store, Path::new("/nonexistent")).unwrap();
    Hub::new(cfg, store)
}

struct Phone(mpsc::Sender<String>, mpsc::Receiver<String>, i64);

impl Phone {
    fn connect(hub: &Arc<Hub>, token: &str) -> Self {
        let _ = &HERMETIC;
        let proof = hub.pairing.device_for(token).expect("a live credential");
        let (in_tx, in_rx) = mpsc::channel(64);
        let (out_tx, out_rx) = mpsc::channel(4096);
        tokio::spawn(serve_connection_device(hub.clone(), in_rx, out_tx, proof));
        Phone(in_tx, out_rx, 0)
    }

    async fn call(&mut self, m: &str, params: Value) -> Value {
        self.2 += 1;
        let id = self.2;
        self.0.send(Message::request(id, m, params).to_line()).await.unwrap();
        loop {
            let line = tokio::time::timeout(Duration::from_secs(30), self.1.recv())
                .await
                .expect("no answer")
                .expect("closed");
            let v: Value = serde_json::from_str(&line).unwrap();
            if v.get("id") == Some(&json!(id)) && v.get("method").is_none() {
                return v;
            }
        }
    }

    async fn closed(&mut self) -> bool {
        tokio::time::timeout(Duration::from_secs(10), async {
            while self.1.recv().await.is_some() {}
        })
        .await
        .is_ok()
    }
}

fn initialize() -> Value {
    json!({"protocolVersion": 1, "clientCapabilities": {}, "clientInfo": {"name": "phone", "version": "1"}})
}

/// The method is refused to this connection (not merely failing in a test hub).
fn not_served(v: &Value) -> bool {
    v["error"]["code"] == json!(-32601)
        || v["error"]["message"].as_str().is_some_and(|m| m.contains("remote"))
}

#[tokio::test]
async fn a_full_access_phone_reads_the_macs_chats_and_folders_as_the_app() {
    let d = dir("on");
    for name in ["b10", "B2", "a", ".hidden"] {
        std::fs::create_dir(d.join("work").join(name)).unwrap();
    }
    std::fs::write(d.join("work").join("notes.md"), b"x").unwrap();
    let hub = hub(&d);
    let (_, token) = hub.pairing.issue_phone("phone-iphone").unwrap();
    let mut phone = Phone::connect(&hub, &token);
    let init = phone.call("initialize", initialize()).await;
    assert_eq!(init["result"]["_meta"]["acpmux"]["appRules"], json!(true), "{init}");
    assert_eq!(init["result"]["_meta"]["acpmux"]["fullAccess"], json!(true), "{init}");

    // A folder outside every Web root, a page at a time, sorted by the daemon.
    let work = d.join("work");
    let page = phone.call("_acpmux/directories", json!({"path": work, "limit": 2})).await;
    let result = &page["result"];
    let names: Vec<&str> =
        result["entries"].as_array().unwrap().iter().map(|e| e["name"].as_str().unwrap()).collect();
    assert_eq!(names, ["a", "B2"], "{page}");
    assert_eq!(result["total"], json!(3), "folders only, no hidden ones: {page}");
    let cursor = result["nextCursor"].as_str().expect("a next page").to_owned();
    let rest = phone
        .call("_acpmux/directories", json!({"path": work, "limit": 2, "cursor": cursor}))
        .await;
    let names: Vec<&str> = rest["result"]["entries"]
        .as_array()
        .unwrap()
        .iter()
        .map(|e| e["name"].as_str().unwrap())
        .collect();
    assert_eq!(names, ["b10"], "{rest}");
    assert!(rest["result"].get("nextCursor").is_none(), "{rest}");
    let all = phone
        .call("_acpmux/directories", json!({"path": work, "hidden": true, "files": true}))
        .await;
    let names: Vec<&str> = all["result"]["entries"]
        .as_array()
        .unwrap()
        .iter()
        .map(|e| e["name"].as_str().unwrap())
        .collect();
    assert_eq!(names, [".hidden", "a", "B2", "b10", "notes.md"], "{all}");
    let root = phone.call("_acpmux/directories", json!({"path": "/", "limit": 5})).await;
    assert!(root["result"]["entries"].as_array().is_some_and(|e| !e.is_empty()), "{root}");

    // The device's chat index answers it (it may still be starting in a test hub).
    let chats = phone.call("_acpmux/chats", json!({"limit": 10})).await;
    assert!(!not_served(&chats), "{chats}");

    // A chat in any folder, with no policy: the start the Mac app makes.
    let new = phone
        .call(
            "session/new",
            json!({"cwd": d, "mcpServers": [], "_meta": {"acpmux": {"harness": "fake"}}}),
        )
        .await;
    assert!(new["result"]["sessionId"].is_string(), "{new}");
    let _ = std::fs::remove_dir_all(&d);
}

#[tokio::test]
async fn turning_full_access_off_ends_the_connection_and_the_next_has_the_webs_rules() {
    let d = dir("off");
    let hub = hub(&d);
    let (device, token) = hub.pairing.issue_phone("phone-iphone").unwrap();
    let mut phone = Phone::connect(&hub, &token);
    phone.call("initialize", initialize()).await;
    hub.pairing.set_full_access(&device.id, false).unwrap();
    assert!(phone.closed().await, "the connection outlived its rules");

    let mut phone = Phone::connect(&hub, &token);
    let init = phone.call("initialize", initialize()).await;
    assert_eq!(init["result"]["_meta"]["acpmux"]["appRules"], json!(false), "{init}");
    let folders = phone.call("_acpmux/directories", json!({"path": "/"})).await;
    assert!(not_served(&folders), "{folders}");
    let chats = phone.call("_acpmux/chats", json!({})).await;
    assert!(not_served(&chats), "{chats}");

    // Turned on again: that connection ends too, and the next has the app's rules.
    hub.pairing.set_full_access(&device.id, true).unwrap();
    assert!(phone.closed().await, "the connection outlived its rules");
    let mut phone = Phone::connect(&hub, &token);
    let init = phone.call("initialize", initialize()).await;
    assert_eq!(init["result"]["_meta"]["acpmux"]["appRules"], json!(true), "{init}");
    let _ = std::fs::remove_dir_all(&d);
}
