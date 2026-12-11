//! The model picker's rule through the daemon RPC (`_acpmux/pick/next`, `pick_rule.rs`), as the
//! app's agent pane asks it: an account switch keeps the model the account offers, a harness switch
//! brings back that harness's last account and model, This Mac and Cloud each keep their own pick
//! (Leo 2026-12-08: "i only expect changes to be atomic.").

// Unix only until the Windows port runs the daemon (cmux::local_socket).
#![cfg(unix)]

use acpmux::config::{Config, ProfileSources, StoreMode};
use acpmux::hub::Hub;
use acpmux::rpc::Message;
use acpmux::server::{ConnAuth, Origin, serve_connection_authed};
use serde_json::{Value, json};
use std::path::{Path, PathBuf};
use std::sync::Arc;
use std::time::Duration;
use tokio::sync::mpsc;

fn home(name: &str) -> PathBuf {
    let dir = std::env::temp_dir().join(format!("acpmux-pick-next-{name}-{}", std::process::id()));
    let _ = std::fs::remove_dir_all(&dir);
    std::fs::create_dir_all(&dir).unwrap();
    let config = json!({"harnesses": {}});
    std::fs::write(dir.join("config.json"), serde_json::to_vec_pretty(&config).unwrap()).unwrap();
    dir
}

fn hub(dir: &Path) -> Arc<Hub> {
    let mut cfg =
        Config::load_from_with(&dir.join("config.json"), &ProfileSources::none()).unwrap();
    cfg.store.mode = StoreMode::Memory;
    let store = acpmux::store::open(&cfg.store, Path::new("/nonexistent")).unwrap();
    Hub::new(cfg, store)
}

/// 32 bytes as hex: the person key the app makes at each launch.
const KEY: &str = "5e1f0c2a9b8d7e6f5a4b3c2d1e0f9a8b7c6d5e4f3a2b1c0d9e8f7a6b5c4d3e2f";

struct Client(mpsc::Sender<String>, mpsc::Receiver<String>, i64);

impl Client {
    /// The app's agent pane: a LocalApp connection that proved this launch's person key.
    async fn app(hub: &Arc<Hub>) -> Self {
        hub.person.enroll(KEY, true).unwrap();
        let mut c = Self::new(hub);
        let r = c.call("initialize", json!({"protocolVersion": 1})).await;
        let challenge = &r["result"]["_meta"]["acpmux"]["personChallenge"];
        let proof = acpmux::hub::person::person_proof(
            KEY,
            acpmux::hub::person::TRANSPORT_APP,
            challenge["nonce"].as_str().unwrap_or_else(|| panic!("{r}")),
            challenge["connection"].as_str().unwrap(),
        )
        .unwrap();
        let r = c.call("_acpmux/person_prove", json!({"proof": proof})).await;
        assert!(r.get("error").is_none(), "{r}");
        c
    }

    fn new(hub: &Arc<Hub>) -> Self {
        let (in_tx, in_rx) = mpsc::channel(64);
        let (out_tx, out_rx) = mpsc::channel(4096);
        tokio::spawn(serve_connection_authed(
            hub.clone(),
            in_rx,
            out_tx,
            Origin::LocalApp,
            ConnAuth::LocalApp,
        ));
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
            let v: Value = serde_json::from_str(&line).unwrap();
            if v.get("id") == Some(&json!(id)) {
                return v;
            }
        }
    }

    /// The next pick for `change` from `current`: the answer's result.
    async fn next(&mut self, current: &Value, change: Value) -> Value {
        let r = self
            .call(
                "_acpmux/pick/next",
                json!({"current": current, "change": change, "offers": offers()}),
            )
            .await;
        assert!(r.get("error").is_none(), "{r}");
        r["result"].clone()
    }
}

fn offers() -> Value {
    let opus = json!({"id": "opus-5", "family": "claude", "efforts": ["low", "medium", "high"]});
    let sonnet =
        json!({"id": "sonnet-5", "family": "claude", "efforts": ["low", "medium", "high"]});
    let gpt = json!({"id": "gpt-6", "family": "openai", "efforts": ["low", "medium", "high"]});
    json!([
        {"harness": "claude", "family": "claude", "models": [opus, sonnet], "verdict": "ready"},
        {"harness": "claude", "account": "work", "family": "claude", "models": [sonnet], "verdict": "ready"},
        {"harness": "codex", "family": "openai", "models": [gpt], "verdict": "needs-update"},
        {"harness": "claude", "place": "cloud", "family": "claude", "models": [sonnet], "verdict": "ready"},
    ])
}

#[tokio::test]
async fn the_pane_gets_each_next_pick_whole_from_the_daemon() {
    let dir = home("walk");
    let daemon = hub(&dir);
    let mut app = Client::app(&daemon).await;
    let start =
        json!({"harness": "claude", "family": "claude", "model": "opus-5", "reasoning": "high"});

    // Another account that offers the model: only the account changes.
    let personal = app.next(&start, json!({"kind": "account", "account": "personal"})).await;
    assert_eq!(personal["pick"]["model"], "opus-5");
    assert_eq!(personal["pick"]["reasoning"], "high");
    assert_eq!(personal["pick"]["account"], "personal");
    assert!(personal.get("reason").is_none(), "{personal}");

    // One that does not: the nearest it offers, and why.
    let work = app.next(&personal["pick"], json!({"kind": "account", "account": "work"})).await;
    assert_eq!(work["pick"]["model"], "sonnet-5");
    assert_eq!(work["pick"]["reasoning"], "high");
    assert_eq!(work["code"], "modelNotOffered");

    // To Codex and back: the daemon remembered Claude Code's account and model.
    let codex = app.next(&work["pick"], json!({"kind": "harness", "harness": "codex"})).await;
    assert_eq!(codex["pick"]["harness"], "codex");
    assert_eq!(codex["pick"]["model"], "gpt-6");
    let back = app.next(&codex["pick"], json!({"kind": "harness", "harness": "claude"})).await;
    assert_eq!(back["pick"]["account"], "work");
    assert_eq!(back["pick"]["model"], "sonnet-5");
    assert_eq!(back["pick"]["reasoning"], "high");

    // This Mac and Cloud each keep their own.
    let cloud = app.next(&back["pick"], json!({"kind": "place", "place": "cloud"})).await;
    assert_eq!(cloud["pick"]["place"], "cloud");
    assert_eq!(cloud["pick"]["model"], "sonnet-5");
    let low = app.next(&cloud["pick"], json!({"kind": "reasoning", "reasoning": "low"})).await;
    let mac = app.next(&low["pick"], json!({"kind": "place", "place": "this-mac"})).await;
    assert_eq!(mac["pick"], back["pick"]);
    let _ = std::fs::remove_dir_all(&dir);
}

#[tokio::test]
async fn a_malformed_ask_is_refused_not_guessed() {
    let dir = home("bad");
    let daemon = hub(&dir);
    let mut app = Client::app(&daemon).await;
    let r = app.call("_acpmux/pick/next", json!({"change": {"kind": "teleport"}})).await;
    assert_eq!(r["error"]["code"], -32602, "{r}");
    let _ = std::fs::remove_dir_all(&dir);
}

#[tokio::test]
async fn a_restarted_daemon_still_brings_each_harness_back_on_its_last_pick() {
    let dir = home("restart");
    let before = hub(&dir);
    let mut app = Client::app(&before).await;
    let start =
        json!({"harness": "claude", "family": "claude", "model": "opus-5", "reasoning": "high"});
    let work = app.next(&start, json!({"kind": "account", "account": "work"})).await;
    let codex = app.next(&work["pick"], json!({"kind": "harness", "harness": "codex"})).await;
    assert!(dir.join("pick-memory.json").is_file(), "the memory is saved beside the config");

    // A new daemon on the same home (a restart or an update): Claude Code comes back as last used.
    let after = hub(&dir);
    let mut app = Client::app(&after).await;
    let back = app.next(&codex["pick"], json!({"kind": "harness", "harness": "claude"})).await;
    assert_eq!(back["pick"]["account"], "work");
    assert_eq!(back["pick"]["model"], "sonnet-5");
    assert_eq!(back["pick"]["reasoning"], "high");
    drop(before);
    let _ = std::fs::remove_dir_all(&dir);
}

#[test]
fn concurrent_picks_persist_every_harness_account() {
    const PICKS: usize = 24;
    let dir = home("concurrent");
    let daemon = hub(&dir);
    let start = std::sync::Barrier::new(PICKS);
    std::thread::scope(|scope| {
        for index in 0..PICKS {
            let daemon = &daemon;
            let start = &start;
            scope.spawn(move || {
                let harness = format!("fixture-harness-{index}");
                let account = format!("fixture-account-{index}");
                start.wait();
                let result = daemon
                    .next_pick(&json!({
                        "current": {"harness": harness},
                        "change": {"kind": "account", "account": account},
                        "offers": []
                    }))
                    .unwrap();
                assert_eq!(result["pick"]["account"], json!(account));
            });
        }
    });

    let path = dir.join("pick-memory.json");
    let saved: Value = serde_json::from_slice(&std::fs::read(path).unwrap()).unwrap();
    let accounts = saved["accounts"].as_array().unwrap();
    assert_eq!(accounts.len(), PICKS, "a stale snapshot omitted a pick: {saved}");
    for index in 0..PICKS {
        let row = json!([
            "this-mac",
            format!("fixture-harness-{index}"),
            format!("fixture-account-{index}")
        ]);
        assert!(accounts.contains(&row), "missing {row}: {saved}");
    }
    let _ = std::fs::remove_dir_all(&dir);
}
