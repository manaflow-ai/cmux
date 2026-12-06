//! A New Tab page (a connection that watches the chat list and holds no chat) that nobody sees:
//! the app marks it unseen (`_acpmux/view {visible: false}`) and the daemon pushes it no list
//! updates. A model probe that finishes meanwhile changes a harness's models (Antigravity's
//! Gemini 4 Neon levels on 2026-12-06): the page hears `_acpmux/harnesses_changed` once it
//! shows again, so its model picker reads the new list. Before, the notice was dropped while the
//! page was unseen and the catch-up on show only made it read the chat list again, so the new
//! levels never showed until a reload. Driven through the protocol handler as the app's pane.

// Unix only until the Windows port runs the daemon (cmux::local_socket).
#![cfg(unix)]

#[path = "support/daemon_env.rs"]
mod daemon_env;
// This process runs stand-in agents (the fake agents under tests/).
const HERMETIC: daemon_env::Process = daemon_env::Process::stand_in();

use acpmux::config::{Config, ProfileSources, StoreMode};
use acpmux::hub::Hub;
use acpmux::rpc::{Message, method};
use acpmux::server::{Origin, serve_connection_with};
use serde_json::{Value, json};
use std::path::{Path, PathBuf};
use std::sync::Arc;
use std::time::{Duration, Instant};
use tokio::sync::mpsc;

const FAKE: &str = concat!(env!("CARGO_MANIFEST_DIR"), "/tests/fake_agent.py");

/// A home whose config.json has one ACP harness, `acme`, whose model probe lists `models`.
fn home(name: &str, models: &str) -> PathBuf {
    let dir = std::env::temp_dir()
        .join(format!("acpmux-unseen-page-harness-notes-{name}-{}", std::process::id()));
    let _ = std::fs::remove_dir_all(&dir);
    std::fs::create_dir_all(&dir).unwrap();
    let config = json!({
        "harnesses": {"acme": {"argv": ["python3", FAKE], "env": {"FAKE_PICKER": "1", "FAKE_MODELS": models}}},
        "defaultHarness": "acme",
        "permissionPolicy": "approve-all",
    });
    std::fs::write(dir.join("config.json"), serde_json::to_vec_pretty(&config).unwrap()).unwrap();
    dir
}

/// The daemon as it starts: config.json read from disk.
fn hub(dir: &Path) -> Arc<Hub> {
    let mut cfg =
        Config::load_from_with(&dir.join("config.json"), &ProfileSources::none()).unwrap();
    cfg.store.mode = StoreMode::Memory;
    let store = acpmux::store::open(&cfg.store, Path::new("/nonexistent")).unwrap();
    Hub::new(cfg, store)
}

/// The app's agent pane: its input, its output, the last request id, and the notifications it
/// received.
struct Page(mpsc::Sender<String>, mpsc::Receiver<String>, i64, Vec<Value>);

impl Page {
    fn open(hub: &Arc<Hub>) -> Self {
        let (in_tx, in_rx) = mpsc::channel(64);
        let (out_tx, out_rx) = mpsc::channel(4096);
        tokio::spawn(serve_connection_with(hub.clone(), in_rx, out_tx, Origin::LocalApp));
        Self(in_tx, out_rx, 0, Vec::new())
    }

    async fn call(&mut self, m: &str, params: Value) -> Value {
        self.2 += 1;
        let id = self.2;
        self.0.send(Message::request(id, m, params).to_line()).await.unwrap();
        loop {
            let line = tokio::time::timeout(Duration::from_secs(20), self.1.recv())
                .await
                .expect("an answer within 20 s")
                .expect("the connection stays open");
            let v: Value = serde_json::from_str(&line).unwrap();
            if v.get("id") == Some(&json!(id)) {
                assert!(v.get("error").is_none(), "{m} {v}");
                return v["result"].clone();
            }
            if v.get("id").is_none() {
                self.3.push(v);
            }
        }
    }

    /// What the app sends when the page goes out of sight or comes back
    /// (`AgentPaneTransport+Visibility.swift`), then one round trip: the connection reads in
    /// order, so the daemon has taken it by the answer.
    async fn seen(&mut self, visible: bool) {
        let note = Message::notification(method::MUX_VIEW, json!({"visible": visible}));
        self.0.send(note.to_line()).await.unwrap();
        self.call("_acpmux/status", json!({})).await;
    }

    /// The `_acpmux/harnesses_changed` notices that came before `until` (with those buffered
    /// during calls); with `first`, it stops waiting `QUIET` after the first one instead.
    async fn notices(&mut self, until: Instant, first: bool) -> Vec<Value> {
        let mut end = until;
        let mut got: Vec<Value> = std::mem::take(&mut self.3)
            .into_iter()
            .filter(|n| n["method"] == method::MUX_HARNESSES_CHANGED)
            .collect();
        loop {
            if first && !got.is_empty() {
                end = end.min(Instant::now() + QUIET);
            }
            let Some(left) = end.checked_duration_since(Instant::now()) else { return got };
            let Ok(line) = tokio::time::timeout(left, self.1.recv()).await else { return got };
            let line = line.expect("the connection stays open");
            let v: Value = serde_json::from_str(&line).unwrap();
            if v["method"] == method::MUX_HARNESSES_CHANGED {
                got.push(v);
            }
        }
    }

    /// The notices of the next 10 s, from the first one on: it waits for one, then `QUIET`.
    async fn told(&mut self) -> Vec<Value> {
        self.notices(Instant::now() + Duration::from_secs(10), true).await
    }

    /// The notices of the next `QUIET`: none is the answer a test wants.
    async fn quiet(&mut self) -> Vec<Value> {
        self.notices(Instant::now() + QUIET, false).await
    }
}

/// How long a page waits for a notice that should not come (or a second one).
const QUIET: Duration = Duration::from_millis(500);

/// Whether `notices` holds one naming the harness `acme`.
fn names_acme(notices: &[Value]) -> bool {
    notices.iter().any(|n| {
        n["params"]["harnesses"].as_array().is_some_and(|names| names.contains(&json!("acme")))
    })
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn an_unseen_new_tab_page_hears_the_model_list_that_changed_once_it_shows() {
    let dir = home("probe", "gemini-4-neon");
    let daemon = hub(&dir);
    let mut page = Page::open(&daemon);
    // A New Tab page: it watches the chat list and holds no chat. Another one stays in sight.
    page.call(method::MUX_WATCH, json!({"enabled": true})).await;
    page.3.clear();
    let mut shown = Page::open(&daemon);
    shown.call(method::MUX_WATCH, json!({"enabled": true})).await;
    shown.3.clear();

    // Nobody sees it (its window is covered): the app tells the daemon.
    page.seen(false).await;
    // The model probe answers with a list the daemon did not have, and writes it.
    daemon.refresh_models().await;
    let told = shown.told().await;
    assert!(names_acme(&told), "the page in sight hears the probe's list: {told:?}");
    assert_eq!(page.quiet().await, Vec::<Value>::new(), "an unseen page is pushed nothing");

    // It shows again: it hears that the model list changed, once.
    page.seen(true).await;
    let notices = page.told().await;
    assert_eq!(notices.len(), 1, "one notice for what changed while unseen: {notices:?}");
    assert!(names_acme(&notices), "{notices:?}");
    // The read the notice makes the page do lists the probed model.
    let models = page.call("_acpmux/models", json!({})).await;
    assert!(models.to_string().contains("gemini-4-neon"), "{models}");

    // Out of sight and back with nothing changed: no notice.
    page.seen(false).await;
    page.seen(true).await;
    assert_eq!(page.quiet().await, Vec::<Value>::new(), "nothing changed, nothing told");
    let _ = std::fs::remove_dir_all(&dir);
}
