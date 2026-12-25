//! A remote (Web) connection may start a session in the folder of a
//! workspace the person's app lists (`_acpmux/workspace_roots_set`, the
//! person only, memory only): what a phone needs to open an agent chat in
//! one of the person's own workspaces. The roots keep `remote_guard`'s
//! guards: `/`, the home folder and its ancestors never count, symlinks and
//! `..` resolve first, and anything else stays refused.

// Unix only until the Windows port runs the daemon (cmux::local_socket).
#![cfg(unix)]

// This process runs stand-in agents (the fake agents under tests/).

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
const KEY: &str = "0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef";

fn dir(tag: &str) -> PathBuf {
    let d = std::env::temp_dir().join(format!("awr-{tag}-{}", std::process::id()));
    let _ = std::fs::remove_dir_all(&d);
    std::fs::create_dir_all(d.join("project")).unwrap();
    std::fs::create_dir_all(d.join("elsewhere")).unwrap();
    std::fs::canonicalize(&d).unwrap()
}

/// No webRoots: only known projects and the person's workspace folders count.
fn hub() -> Arc<Hub> {
    let mut cfg: Config = serde_json::from_value(json!({
        "harnesses": {"fclaude": {"argv": ["python3", FAKE], "family": "claude"}},
        "defaultHarness": "fclaude",
        "permissionPolicy": "ask",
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

    async fn person(hub: &Arc<Hub>) -> Self {
        let _ = hub.person.install_spawn_key(KEY);
        let mut c = Self::new(hub, Origin::Local);
        let r = c.call("initialize", json!({"protocolVersion": 1})).await;
        let challenge = &r["result"]["_meta"]["acpmux"]["personChallenge"];
        let (nonce, conn) =
            (challenge["nonce"].as_str().unwrap(), challenge["connection"].as_str().unwrap());
        let proof = acpmux::hub::person::person_proof(
            KEY,
            acpmux::hub::person::TRANSPORT_UNIX,
            nonce,
            conn,
        )
        .unwrap();
        let r = c.call("_acpmux/person_prove", json!({"proof": proof})).await;
        assert!(r.get("error").is_none(), "{r}");
        c
    }

    async fn call(&mut self, m: &str, params: Value) -> Value {
        self.2 += 1;
        let id = self.2;
        self.0.send(Message::request(id, m, params).to_line()).await.unwrap();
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

    async fn new_session(&mut self, cwd: &Path) -> Value {
        self.call("session/new", json!({"cwd": cwd, "mcpServers": []})).await
    }
}

fn refused_outside(r: &Value) -> bool {
    r["error"]["message"]
        .as_str()
        .is_some_and(|m| m.contains("known project or a configured webRoots"))
}

#[tokio::test]
async fn a_web_session_may_start_in_a_workspace_folder_the_person_set() {
    let d = dir("set");
    let hub = hub();
    let mut web = Client::new(&hub, Origin::Web);
    web.call("initialize", json!({"protocolVersion": 1})).await;
    // Before: the workspace folder is no known project.
    assert!(refused_outside(&web.new_session(&d.join("project")).await));

    // Only the person sets the folders.
    let r = web.call("_acpmux/workspace_roots_set", json!({"roots": [d.join("project")]})).await;
    assert!(r.get("error").is_some(), "{r}");
    let mut app = Client::person(&hub).await;
    let r = app.call("_acpmux/workspace_roots_set", json!({"roots": ["relative"]})).await;
    assert!(r.get("error").is_some(), "{r}");
    // `/` and home are dropped by the guard even when listed.
    let home = dirs::home_dir().unwrap();
    let r = app
        .call("_acpmux/workspace_roots_set", json!({"roots": [d.join("project"), "/", home]}))
        .await;
    assert_eq!(r["result"]["count"], 3, "{r}");

    // After: the workspace folder and a folder in it start; elsewhere stays refused,
    // and a symlink out of the workspace resolves before the check.
    let started = web.new_session(&d.join("project")).await;
    assert!(started["result"]["sessionId"].is_string(), "{started}");
    std::fs::create_dir_all(d.join("project/src")).unwrap();
    assert!(web.new_session(&d.join("project/src")).await["result"]["sessionId"].is_string());
    assert!(refused_outside(&web.new_session(&d.join("elsewhere")).await));
    std::os::unix::fs::symlink(d.join("elsewhere"), d.join("project/out")).unwrap();
    assert!(refused_outside(&web.new_session(&d.join("project/out")).await));
    assert!(refused_outside(&web.new_session(&d.join("project/../elsewhere")).await));

    // Cleared: refused again.
    app.call("_acpmux/workspace_roots_set", json!({"roots": []})).await;
    std::fs::create_dir_all(d.join("project2")).unwrap();
    assert!(refused_outside(&web.new_session(&d.join("project2")).await));
}

/// The agent and model the person's app picked last for a new chat reach a
/// remote device through `_acpmux/harnesses` (`lastPicks`), so the phone's
/// New Agent Chat starts where the Mac's does (agent, model, folder, mode). Only the person sets them;
/// a malformed set changes nothing.
#[tokio::test]
async fn the_apps_last_new_chat_picks_reach_a_remote_device() {
    let hub = hub();
    let mut web = Client::new(&hub, Origin::Web);
    web.call("initialize", json!({"protocolVersion": 1})).await;
    let before = web.call("_acpmux/harnesses", json!({})).await;
    assert!(before["result"].get("lastPicks").is_none(), "{before}");
    let picks = json!({
        "lastAgent": "codex",
        "global": {"harness": "codex", "model": "gpt-5.5"},
        "folders": [{"folder": "/Users/p/proj", "harness": "claude", "model": "claude-opus-5-5"}],
        // The folder the app last started a chat in, and its mode per agent: a phone's New Agent
        // Chat opens with both, as the Mac's New Tab does.
        "startedFolder": "/Users/p/proj",
        "modes": [{"harness": "claude", "mode": "bypassPermissions"}],
    });
    let r = web.call("_acpmux/new_chat_picks_set", picks.clone()).await;
    assert_eq!(r["error"]["data"]["reason"], "permission.person_required", "{r}");
    let mut app = Client::person(&hub).await;
    let r = app.call("_acpmux/new_chat_picks_set", picks.clone()).await;
    assert_eq!(r["result"]["count"], 1, "{r}");
    let after = web.call("_acpmux/harnesses", json!({})).await;
    assert_eq!(after["result"]["lastPicks"], picks, "{after}");
    // A relative folder or a control character refuses the whole set.
    let bad = json!({"global": {"harness": "codex\n", "model": "m"}});
    assert!(app.call("_acpmux/new_chat_picks_set", bad).await.get("error").is_some());
    let bad = json!({"folders": [{"folder": "proj", "harness": "claude", "model": "m"}]});
    assert!(app.call("_acpmux/new_chat_picks_set", bad).await.get("error").is_some());

    let kept = web.call("_acpmux/harnesses", json!({})).await;
    assert_eq!(kept["result"]["lastPicks"], picks, "{kept}");
    // A relative started folder or a mode naming no mode is dropped alone; the picks stay.
    let mut partly = picks.clone();
    partly["startedFolder"] = json!("proj");
    partly["modes"] = json!([{"harness": "claude"}, {"harness": "codex", "mode": "agent"}]);
    let r = app.call("_acpmux/new_chat_picks_set", partly).await;
    assert!(r.get("error").is_none(), "{r}");
    let after = web.call("_acpmux/harnesses", json!({})).await;
    let shown = &after["result"]["lastPicks"];
    assert!(shown.get("startedFolder").is_none(), "{shown}");
    assert_eq!(shown["modes"], json!([{"harness": "codex", "mode": "agent"}]), "{shown}");
    assert_eq!(shown["global"], picks["global"], "{shown}");
}

/// Saved prompts are the person's library: a Web client or an agent on the unix socket may list
/// them, never save or delete one, so none can replace a prompt the person types (`prompts.rs`).
/// A prompt's `name` never routes the request to a peer's session of that name.
#[tokio::test]
async fn only_the_person_saves_or_deletes_a_prompt() {
    let hub = hub();
    let mut web = Client::new(&hub, Origin::Web);
    web.call("initialize", json!({"protocolVersion": 1})).await;
    let mut agent = Client::new(&hub, Origin::Local);
    agent.call("initialize", json!({"protocolVersion": 1})).await;
    let save = json!({"name": "person-only-review", "text": "Review this diff"});
    for client in [&mut web, &mut agent] {
        let r = client.call("_acpmux/prompts_save", save.clone()).await;
        assert_eq!(r["error"]["data"]["reason"], "permission.person_required", "{r}");
        let r = client.call("_acpmux/prompts_delete", json!({"name": "person-only-review"})).await;
        assert_eq!(r["error"]["data"]["reason"], "permission.person_required", "{r}");
        let r = client.call("_acpmux/prompts_list", json!({})).await;
        assert!(r["result"]["prompts"].is_array(), "{r}");
    }
    let mut person = Client::person(&hub).await;
    let r = person.call("_acpmux/prompts_save", save).await;
    assert!(r.get("error").is_none(), "{r}");
    let listed = web.call("_acpmux/prompts_list", json!({})).await;
    assert!(
        listed["result"]["prompts"]
            .as_array()
            .unwrap()
            .iter()
            .any(|p| p["name"] == "person-only-review"),
        "{listed}"
    );
    let r = person.call("_acpmux/prompts_delete", json!({"name": "person-only-review"})).await;
    assert!(r.get("error").is_none(), "{r}");
}

/// A stashed draft is the person's: only the person's composer pushes, lists, reads or drops one,
/// and a draft comes back whole (its chips' contents too) until it is dropped (`stash.rs`).
#[tokio::test]
async fn only_the_person_stashes_and_a_stashed_draft_comes_back_whole() {
    let hub = hub();
    let mut web = Client::new(&hub, Origin::Web);
    web.call("initialize", json!({"protocolVersion": 1})).await;
    let mut agent = Client::new(&hub, Origin::Local);
    agent.call("initialize", json!({"protocolVersion": 1})).await;
    let chat = format!("stash-test-{}", std::process::id());
    let chip = json!({"id": "a", "kind": "image", "name": "a.png", "mimeType": "image/png", "size": 3, "data": "AAA"});
    for client in [&mut web, &mut agent] {
        for (m, params) in [
            ("_acpmux/stash_list", json!({"chat": chat})),
            ("_acpmux/stash_push", json!({"chat": chat, "text": "aside"})),
            ("_acpmux/stash_get", json!({"chat": chat, "id": "x"})),
            ("_acpmux/stash_drop", json!({"chat": chat, "id": "x"})),
        ] {
            let r = client.call(m, params).await;
            assert_eq!(r["error"]["data"]["reason"], "permission.person_required", "{m}: {r}");
        }
    }
    let mut person = Client::person(&hub).await;
    let r = person
        .call(
            "_acpmux/stash_push",
            json!({"chat": chat, "text": "aside", "attachments": [chip.clone()]}),
        )
        .await;
    let id = r["result"]["draft"]["id"].as_str().unwrap_or_else(|| panic!("{r}")).to_owned();
    let listed = person.call("_acpmux/stash_list", json!({"chat": chat})).await;
    assert_eq!(listed["result"]["drafts"][0]["id"], id, "{listed}");
    assert!(listed["result"]["drafts"][0]["attachments"][0].get("data").is_none(), "{listed}");
    let whole = person.call("_acpmux/stash_get", json!({"chat": chat, "id": id})).await;
    assert_eq!(whole["result"]["draft"]["attachments"][0], chip, "{whole}");
    let r = person.call("_acpmux/stash_drop", json!({"chat": chat, "id": id})).await;
    assert_eq!(r["result"]["removed"], true, "{r}");
    let after = person.call("_acpmux/stash_list", json!({"chat": chat})).await;
    assert_eq!(after["result"]["drafts"], json!([]), "{after}");
}
