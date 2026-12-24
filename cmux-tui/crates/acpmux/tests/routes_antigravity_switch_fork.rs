//! Switching accounts across isolated homes (Antigravity / Claude) inside an
//! active chat: `_acpmux/chat/route.set` refuses with `route.account_home_mismatch`
//! in every direction (built-in -> isolated, isolated A -> isolated B, isolated ->
//! built-in), and `acp.session.fork` with `live: true` and `routeId` forks cleanly
//! onto the target account with a fresh agent session in that account's home.

#[path = "support/daemon_env.rs"]
mod daemon_env;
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
const PERSON_KEY: &str = "5e1f0c2a9b8d7e6f5a4b3c2d1e0f9a8b7c6d5e4f3a2b1c0d9e8f7a6b5c4d3e2f";

fn scratch(name: &str) -> PathBuf {
    let root = std::env::temp_dir().join(format!("acpmux-{name}-{}", std::process::id()));
    let _ = std::fs::remove_dir_all(&root);
    std::fs::create_dir_all(root.join("home")).unwrap();
    std::fs::create_dir_all(root.join("config").join("harnesses")).unwrap();
    std::fs::canonicalize(&root).unwrap()
}

struct Client(mpsc::Sender<String>, mpsc::Receiver<String>, i64);

fn client(hub: &Arc<Hub>, origin: Origin) -> Client {
    let (in_tx, in_rx) = mpsc::channel(64);
    let (out_tx, out_rx) = mpsc::channel(4096);
    tokio::spawn(serve_connection_with(hub.clone(), in_rx, out_tx, origin));
    Client(in_tx, out_rx, 0)
}

async fn person_client(hub: &Arc<Hub>) -> Client {
    let _ = hub.person.install_spawn_key(PERSON_KEY);
    let mut c = client(hub, Origin::Local);
    let init = c.ok("initialize", json!({"protocolVersion": 1, "clientInfo": {"name": "t"}})).await;
    let challenge = &init["_meta"]["acpmux"]["personChallenge"];
    let proof = acpmux::hub::person::person_proof(
        PERSON_KEY,
        acpmux::hub::person::TRANSPORT_UNIX,
        challenge["nonce"].as_str().unwrap(),
        challenge["connection"].as_str().unwrap(),
    )
    .unwrap();
    let proven = c.ok("_acpmux/person_prove", json!({"proof": proof})).await;
    assert_eq!(proven["person"], true, "{proven}");
    c
}

impl Client {
    async fn call_text(&mut self, m: &str, params: Value) -> (Value, String) {
        self.2 += 1;
        let id = self.2;
        self.0.send(Message::request(id, m, params).to_line()).await.unwrap();
        let mut text = String::new();
        loop {
            let line = tokio::time::timeout(Duration::from_secs(30), self.1.recv())
                .await
                .expect("no reply in 30 s")
                .unwrap();
            let v: Value = serde_json::from_str(&line).unwrap();
            if v.get("id") == Some(&json!(id)) {
                return (v, text);
            }
            if let Some(t) = v.pointer("/params/update/content/text").and_then(Value::as_str) {
                text.push_str(t);
            }
        }
    }

    async fn ok(&mut self, m: &str, params: Value) -> Value {
        let (reply, _) = self.call_text(m, params).await;
        assert!(reply.get("error").is_none(), "{m} failed: {reply}");
        reply.get("result").cloned().unwrap_or(Value::Null)
    }

    async fn err(&mut self, m: &str, params: Value) -> Value {
        let (reply, _) = self.call_text(m, params).await;
        reply.get("error").unwrap_or_else(|| panic!("{m} succeeded: {reply}")).clone()
    }

    async fn env_of(&mut self, session: &str, var: &str) -> String {
        let params = json!({"sessionId": session, "prompt": [{"type": "text", "text": format!("env:{var}")}]});
        let (reply, text) = self.call_text("session/prompt", params).await;
        assert!(reply.get("error").is_none(), "prompt env:{var} failed: {reply}");
        text
    }
}

fn hub(root: &Path) -> Arc<Hub> {
    let mut cfg: Config = serde_json::from_value(json!({
        "harnesses": {
            "antigravity": {
                "kind": "acp",
                "family": "antigravity",
                "argv": ["python3", FAKE],
            }
        },
        "defaultHarness": "antigravity",
        "permissionPolicy": "approve-all",
    }))
    .unwrap();
    cfg.path = Some(root.join("home").join("config.json"));
    cfg.profile_sources.user_dir = Some(root.join("config").join("harnesses"));
    cfg.store.mode = StoreMode::Memory;
    let store = acpmux::store::open(&cfg.store, Path::new("/nonexistent")).unwrap();
    Hub::new(cfg, store)
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn antigravity_account_switch_forks_across_isolated_homes_and_back_to_builtin() {
    let root = scratch("agy-switch-fork");
    // SAFETY: the only test in this binary that reads or writes process env.
    unsafe {
        std::env::set_var("ACPMUX_HOME", root.join("home"));
        std::env::remove_var("GEMINI_HOME");
    }
    let hub = hub(&root);
    let mut local = person_client(&hub).await;

    let home_a = root.join("accounts").join("agy-a");
    let home_b = root.join("accounts").join("agy-b");
    local
        .ok(
            "_acpmux/route/add",
            json!({"id": "agy-a", "name": "Antigravity A", "kind": "direct-subscription",
                   "families": ["antigravity"], "accountHome": home_a}),
        )
        .await;
    local
        .ok(
            "_acpmux/route/add",
            json!({"id": "agy-b", "name": "Antigravity B", "kind": "direct-subscription",
                   "families": ["antigravity"], "accountHome": home_b}),
        )
        .await;

    // Make agy-a the family default and start a chat on Account A.
    local
        .ok("_acpmux/route/default.set", json!({"scope": "family:antigravity", "routeId": "agy-a"}))
        .await;
    let chat_a = local
        .ok("session/new", json!({"cwd": std::env::temp_dir(), "mcpServers": []}))
        .await["sessionId"]
        .as_str()
        .unwrap()
        .to_owned();
    assert_eq!(
        local.env_of(&chat_a, "GEMINI_HOME").await,
        format!("GEMINI_HOME={}", home_a.display())
    );
    assert_eq!(
        local.env_of(&chat_a, "AGY_CLI_FORCE_FILE_TOKEN_STORAGE").await,
        "AGY_CLI_FORCE_FILE_TOKEN_STORAGE=1"
    );

    // 1. In-place switch from isolated Account A -> isolated Account B refuses with account_home_mismatch.
    let err_ab =
        local.err("_acpmux/chat/route.set", json!({"sessionId": chat_a, "routeId": "agy-b"})).await;
    assert_eq!(err_ab["data"]["reason"], "route.account_home_mismatch", "{err_ab}");

    // 2. Live fork onto Account B succeeds and runs in Account B's isolated home (not Account A's!).
    let fork_b = local
        .ok("acp.session.fork", json!({"sessionId": chat_a, "live": true, "routeId": "agy-b"}))
        .await["sessionId"]
        .as_str()
        .unwrap()
        .to_owned();
    assert_ne!(fork_b, chat_a);
    assert_eq!(
        local.env_of(&fork_b, "GEMINI_HOME").await,
        format!("GEMINI_HOME={}", home_b.display())
    );
    assert_eq!(
        local.env_of(&fork_b, "AGY_CLI_FORCE_FILE_TOKEN_STORAGE").await,
        "AGY_CLI_FORCE_FILE_TOKEN_STORAGE=1"
    );
    let active_b = local.ok("_acpmux/route/list", json!({"sessionId": fork_b})).await;
    assert_eq!(active_b["active"]["routeId"], "agy-b", "{active_b}");
    // Original chat stays untouched on Account A.
    assert_eq!(
        local.env_of(&chat_a, "GEMINI_HOME").await,
        format!("GEMINI_HOME={}", home_a.display())
    );

    // 3. In-place switch from isolated Account B -> built-in login (null OR antigravity-login)
    //    must ALSO refuse with route.account_home_mismatch instead of silently keeping home_b.
    let err_null =
        local.err("_acpmux/chat/route.set", json!({"sessionId": fork_b, "routeId": null})).await;
    assert_eq!(err_null["data"]["reason"], "route.account_home_mismatch", "{err_null}");
    let err_builtin = local
        .err("_acpmux/chat/route.set", json!({"sessionId": fork_b, "routeId": "antigravity-login"}))
        .await;
    assert_eq!(err_builtin["data"]["reason"], "route.account_home_mismatch", "{err_builtin}");

    // 4. Live fork onto built-in login (routeId: null) succeeds, clears GEMINI_HOME, and overrides
    //    the family default (which is still agy-a) by binding chat:<fork> to antigravity-login.
    let fork_builtin = local
        .ok("acp.session.fork", json!({"sessionId": fork_b, "live": true, "routeId": null}))
        .await["sessionId"]
        .as_str()
        .unwrap()
        .to_owned();
    assert_eq!(local.env_of(&fork_builtin, "GEMINI_HOME").await, "GEMINI_HOME=");
    let active_builtin = local.ok("_acpmux/route/list", json!({"sessionId": fork_builtin})).await;
    assert_eq!(active_builtin["active"]["routeId"], "antigravity-login", "{active_builtin}");

    // 5. Remote/Web callers cannot retarget routes via session/fork.
    let mut web = client(&hub, Origin::Web);
    let err_web = web
        .err("acp.session.fork", json!({"sessionId": chat_a, "live": true, "routeId": "agy-b"}))
        .await;
    assert!(
        err_web["message"].as_str().unwrap_or("").contains("routes are changed only"),
        "{err_web}"
    );

    let _ = std::fs::remove_dir_all(&root);
}
