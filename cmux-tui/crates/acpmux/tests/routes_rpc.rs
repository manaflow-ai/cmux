//! Routes (ROUTES R1-R3; Lawrence 2026-10-09: "if i have a claude thread
//! that i want to switch from proxy A to proxy B, we need to be able to do
//! that without quit/restarting, very seamlessly"). Over the daemon socket:
//! routes are added as files with secrets as references only, a default
//! route reaches the harness env with every other provider variable
//! scrubbed, a chat switches to another route and its harness restarts on
//! it resuming the same agent session (idle, after a turn, or now after a
//! cancel), a failed turn names its route and fallback, and a route that
//! cannot start leaves the chat where it was.
//!
//! These tests read acpmux's home from ACPMUX_HOME, a process-wide setting, so
//! they serialize through ROUTES_TEST_LOCK.

#[path = "support/daemon_env.rs"]
mod daemon_env;
// This process runs stand-in agents (the fake agents under tests/).
const HERMETIC: daemon_env::Process = daemon_env::Process::stand_in();

use acpmux::config::{Config, StoreMode};
use acpmux::hub::Hub;
use acpmux::rpc::Message;
use acpmux::server::{ConnAuth, Origin, serve_connection_authed, serve_connection_with};
use serde_json::{Value, json};
use std::path::Path;
use std::sync::Arc;
use std::time::Duration;
use tokio::sync::{Mutex, mpsc};

const FAKE: &str = concat!(env!("CARGO_MANIFEST_DIR"), "/tests/fake_agent.py");
const PERSON_KEY: &str = "5e1f0c2a9b8d7e6f5a4b3c2d1e0f9a8b7c6d5e4f3a2b1c0d9e8f7a6b5c4d3e2f";

static ROUTES_TEST_LOCK: Mutex<()> = Mutex::const_new(());

fn scratch() -> daemon_env::Scratch {
    let root = daemon_env::Scratch::new("acpmux-routes");
    std::fs::create_dir_all(root.join("home")).unwrap();
    std::fs::create_dir_all(root.join("config").join("harnesses")).unwrap();
    root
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
                .unwrap_or_else(|_| panic!("{m} gave no reply in 30 s"))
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
        assert!(reply.get("error").is_none(), "{m}: {reply}");
        reply["result"].clone()
    }

    async fn err(&mut self, m: &str, params: Value) -> Value {
        let (reply, _) = self.call_text(m, params).await;
        reply.get("error").cloned().unwrap_or_else(|| panic!("{m} did not fail: {reply}"))
    }

    /// Start a prompt without waiting for its reply; returns once its first
    /// streamed text arrives (the turn is running).
    async fn start_prompt(&mut self, session: &str, text: &str) {
        self.2 += 1;
        let prompt = json!({"sessionId": session, "prompt": [{"type": "text", "text": text}]});
        self.0.send(Message::request(self.2, "session/prompt", prompt).to_line()).await.unwrap();
        loop {
            let line = tokio::time::timeout(Duration::from_secs(30), self.1.recv())
                .await
                .expect("the turn did not start in 30 s")
                .unwrap();
            let v: Value = serde_json::from_str(&line).unwrap();
            if v.pointer("/params/update/content/text").is_some() {
                return;
            }
        }
    }

    async fn env_of(&mut self, session: &str, name: &str) -> String {
        let prompt = json!({"sessionId": session, "prompt": [{"type": "text", "text": format!("env: {name}")}]});
        let (reply, mut text) = self.call_text("session/prompt", prompt).await;
        assert!(reply.get("error").is_none(), "{reply}");
        // The reply can overtake the turn's last streamed update.
        while !text.contains(&format!("{name}=")) {
            let line = tokio::time::timeout(Duration::from_secs(10), self.1.recv())
                .await
                .unwrap_or_else(|_| panic!("no env text: reply {reply}, text {text:?}"))
                .unwrap();
            let v: Value = serde_json::from_str(&line).unwrap();
            if let Some(t) = v.pointer("/params/update/content/text").and_then(Value::as_str) {
                text.push_str(t);
            }
        }
        // A turn that ran before this one may have streamed text first.
        let at = text.rfind(&format!("{name}=")).unwrap_or(0);
        text[at..].to_owned()
    }
}

fn reason(error: &Value) -> &str {
    error["data"]["reason"].as_str().unwrap_or("")
}

fn hub(root: &Path) -> Arc<Hub> {
    let mut cfg: Config = serde_json::from_value(json!({
        "harnesses": {"fake": {"argv": ["python3", FAKE], "family": "claude",
                               "env": {"ANTHROPIC_API_KEY": "zzprofilekey", "FAKE_AUTH_FAIL": "1"}}},
        "defaultHarness": "fake",
        "permissionPolicy": "approve-all",
        // No automatic continuation runs behind this test's own prompts (`auto_resume.rs`).
        "autoResumeDelaysMs": [],
    }))
    .unwrap();
    cfg.path = Some(root.join("home").join("config.json"));
    cfg.profile_sources.user_dir = Some(root.join("config").join("harnesses"));
    cfg.store.mode = StoreMode::Memory;
    let store = acpmux::store::open(&cfg.store, Path::new("/nonexistent")).unwrap();
    Hub::new(cfg, store)
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn a_chat_switches_from_proxy_a_to_proxy_b_without_a_restart() {
    let _lock = ROUTES_TEST_LOCK.lock().await;
    let scratch = scratch();
    let root = scratch.path();
    // SAFETY: ROUTES_TEST_LOCK serializes the process-wide environment used by these tests.
    unsafe {
        std::env::set_var("ACPMUX_HOME", root.join("home"));
        std::env::set_var("ROUTES_TEST_KEY", "zzroutekey");
        // A provider variable the daemon inherited: a route never passes it on.
        std::env::set_var("ANTHROPIC_AUTH_TOKEN", "zzinherited");
    }
    let hub = hub(root);
    let mut local = person_client(&hub).await;

    // A setup-token connection may have used a custom id and notes before this upgrade.
    let routes = root.join("config").join("routes");
    std::fs::create_dir_all(&routes).unwrap();
    std::fs::write(
        routes.join("work-claude.toml"),
        r#"
kind = "claude-token"
families = ["claude"]
provider = "anthropic"
secret = "keychain:work-claude"
notes = "The work account"
"#,
    )
    .unwrap();
    let legacy = local.ok("_acpmux/route/show", json!({"id": "work-claude"})).await;
    assert_eq!(legacy["notes"], "The work account");
    let connections = local.ok("_acpmux/connections", json!({})).await;
    assert!(
        connections["connections"]
            .as_array()
            .unwrap()
            .iter()
            .any(|row| { row["id"] == "work-claude" && row["serves_cloud"] == true })
    );
    std::fs::remove_file(routes.join("work-claude.toml")).unwrap();

    // The generic edit RPC can rename a managed setup-token route without changing its key.
    local
        .ok("_acpmux/connections/claude_token.add", json!({"secret": "keychain:fixture-token"}))
        .await;
    let managed = routes.join("claude-token.toml");
    let stored_instance =
        || acpmux::routes::find(Some(&routes), "claude-token").unwrap().file.credential_instance;
    let before = stored_instance().expect("the managed route has a persisted credential identity");
    let renamed =
        local.ok("_acpmux/route/edit", json!({"id": "claude-token", "name": "Renamed"})).await;
    assert_eq!(renamed["name"], "Renamed");
    assert_eq!(renamed["secret"], "keychain:fixture-token");
    assert_eq!(stored_instance().as_deref(), Some(before.as_str()));
    local
        .err("_acpmux/route/edit", json!({"id": "claude-token", "secret": "keychain:different"}))
        .await;
    // cmux#59852: a setup token serves chats on this Mac too, so it can be Claude's default here.
    let state = root.join("home");
    local
        .ok(
            "_acpmux/route/default.set",
            json!({"scope": "family:claude", "routeId": "claude-token"}),
        )
        .await;
    let bound = acpmux::routes::bindings(&state);
    assert_eq!(bound.families.get("claude").map(String::as_str), Some("claude-token"));
    acpmux::routes::set_binding(&state, "family:claude", None).unwrap();
    std::fs::remove_file(&managed).unwrap();

    local
        .ok("_acpmux/connections/claude_token.add", json!({"secret": "keychain:replacement-token"}))
        .await;
    let stale = local
        .err(
            "_acpmux/account/set",
            json!({"id": "claude-token", "name": "Stale name", "instance": before}),
        )
        .await;
    assert_eq!(stale["message"], "the connection changed while it was open");
    let current = local.ok("_acpmux/connections", json!({})).await;
    let replacement = current["connections"]
        .as_array()
        .unwrap()
        .iter()
        .find(|row| row["id"] == "claude-token")
        .unwrap();
    assert_ne!(replacement["credential_instance"], before);
    assert_eq!(replacement["label"], "Claude Code token");
    let renamed = local.ok("_acpmux/account/set", json!({
        "id": "claude-token", "name": "Current name", "instance": replacement["credential_instance"],
    })).await;
    assert_eq!(renamed["name"], "Current name");
    std::fs::remove_file(&managed).unwrap();

    // Routes are files; a secret is a reference, never the value.
    let a = local
        .ok(
            "_acpmux/route/add",
            json!({"id": "proxy-a", "name": "Proxy A", "kind": "subrouter",
                   "anthropicBaseUrl": "http://127.0.0.1:9/a"}),
        )
        .await;
    assert_eq!(a["kind"], "subrouter", "{a}");
    assert!(root.join("config").join("routes").join("proxy-a.toml").exists());
    local
        .ok(
            "_acpmux/route/add",
            json!({"id": "proxy-b", "kind": "custom-anthropic", "anthropicBaseUrl": "http://127.0.0.1:9/b",
                   "auth": "api-key", "secret": "env:ROUTES_TEST_KEY"}),
        )
        .await;
    let inline = local
        .err(
            "_acpmux/route/add",
            json!({"id": "leaky", "kind": "custom-anthropic", "anthropicBaseUrl": "http://127.0.0.1:9/c",
                   "auth": "api-key", "secret": "sk-ant-zzz"}),
        )
        .await;
    assert_eq!(reason(&inline), "route.secret_inline", "{inline}");
    assert!(!root.join("config").join("routes").join("leaky.toml").exists());
    let dup = local
        .err(
            "_acpmux/route/add",
            json!({"id": "proxy-a", "kind": "subrouter", "anthropicBaseUrl": "http://x"}),
        )
        .await;
    assert_eq!(reason(&dup), "route.exists", "{dup}");
    let listed = local.ok("_acpmux/route/list", json!({})).await;
    let ids: Vec<&str> =
        listed["routes"].as_array().unwrap().iter().filter_map(|r| r["id"].as_str()).collect();
    assert_eq!(ids, ["proxy-a", "proxy-b"], "{listed}");
    let shown = local.ok("_acpmux/route/show", json!({"id": "proxy-b"})).await;
    assert_eq!(shown["secret"], "env:ROUTES_TEST_KEY", "the reference only: {shown}");

    // Only the unix socket writes routes; Web never reads them.
    let mut app = client(&hub, Origin::LocalApp);
    app.err(
        "_acpmux/route/add",
        json!({"id": "x", "kind": "subrouter", "anthropicBaseUrl": "http://x"}),
    )
    .await;
    app.ok("_acpmux/route/list", json!({})).await;
    let mut web = client(&hub, Origin::Web);
    web.err("_acpmux/route/list", json!({})).await;

    // The default route reaches the harness; the profile's key and the
    // inherited token do not.
    local.ok("_acpmux/route/default.set", json!({"scope": "global", "routeId": "proxy-a"})).await;
    let new = local.ok("session/new", json!({"cwd": std::env::temp_dir(), "mcpServers": []})).await;
    let id = new["sessionId"].as_str().unwrap().to_owned();
    assert_eq!(
        local.env_of(&id, "ANTHROPIC_BASE_URL").await,
        "ANTHROPIC_BASE_URL=http://127.0.0.1:9/a"
    );
    assert_eq!(local.env_of(&id, "ANTHROPIC_API_KEY").await, "ANTHROPIC_API_KEY=");
    assert_eq!(local.env_of(&id, "ANTHROPIC_AUTH_TOKEN").await, "ANTHROPIC_AUTH_TOKEN=");
    let agent_session =
        local.ok("_acpmux/info", json!({"sessionId": id})).await["agentSessionId"].clone();
    assert!(agent_session.is_string(), "{agent_session}");

    // Switch the chat: the harness restarts on proxy B and resumes the same
    // agent session; A's endpoint is gone and B's key is there.
    let switched = local
        .ok(
            "_acpmux/chat/route.set",
            json!({"sessionId": id, "routeId": "proxy-b", "when": "after-turn"}),
        )
        .await;
    assert_eq!(switched["applied"], "now", "an idle chat switches now: {switched}");
    assert_eq!(
        local.env_of(&id, "ANTHROPIC_BASE_URL").await,
        "ANTHROPIC_BASE_URL=http://127.0.0.1:9/b"
    );
    assert_eq!(local.env_of(&id, "ANTHROPIC_API_KEY").await, "ANTHROPIC_API_KEY=zzroutekey");
    let info = local.ok("_acpmux/info", json!({"sessionId": id})).await;
    assert_eq!(info["agentSessionId"], agent_session, "the same agent session resumed: {info}");
    let active = local.ok("_acpmux/route/list", json!({"sessionId": id})).await;
    assert_eq!(active["active"], json!({"routeId": "proxy-b", "scope": "chat"}), "{active}");
    assert_eq!(
        local.env_of(&id, "ANTHROPIC_BASE_URL").await,
        "ANTHROPIC_BASE_URL=http://127.0.0.1:9/b",
        "the original chat keeps its active route after the unavailable switch",
    );

    // A Web guest, paired device, non-owner peer, or autonomous agent never lists or picks a
    // chat's route: the chat keeps its own.
    let authed = |origin: Origin, auth: ConnAuth| {
        let (in_tx, in_rx) = mpsc::channel(64);
        let (out_tx, out_rx) = mpsc::channel(4096);
        tokio::spawn(serve_connection_authed(hub.clone(), in_rx, out_tx, origin, auth));
        Client(in_tx, out_rx, 0)
    };
    for (origin, auth, via) in [
        (Origin::Web, ConnAuth::ListenerToken, None),
        (Origin::Peer, ConnAuth::MeshControl, None),
        (Origin::Peer, ConnAuth::PeerToken, Some("web")),
        (Origin::Peer, ConnAuth::PeerToken, Some("device")),
    ] {
        let mut remote = authed(origin, auth);
        remote
            .ok("initialize", json!({"protocolVersion": 1, "clientInfo": {"name": "remote"}}))
            .await;
        let mut set = json!({"sessionId": id, "routeId": "proxy-a", "when": "after-turn"});
        let mut list = json!({"sessionId": id});
        if let Some(v) = via {
            set["_meta"] = json!({"acpmux": {"via": v}});
            list["_meta"] = json!({"acpmux": {"via": v}});
        }
        remote.err("_acpmux/chat/route.set", set).await;
        remote.err("_acpmux/route/list", list).await;
    }
    // An owner peer (`vm_boundary::owner`, non-agent) is still refused global route listing,
    // defaults, and mutations, but may list this session's routes and switch this chat's route.
    let mut owner_peer = authed(Origin::Peer, ConnAuth::PeerToken);
    owner_peer
        .ok("initialize", json!({"protocolVersion": 1, "clientInfo": {"name": "owner-peer"}}))
        .await;
    owner_peer.err("_acpmux/route/list", json!({})).await;
    owner_peer.err("_acpmux/route/show", json!({"id": "proxy-a"})).await;
    owner_peer
        .err("_acpmux/route/default.set", json!({"scope": "family:claude", "routeId": "proxy-a"}))
        .await;
    let peer_listed = owner_peer.ok("_acpmux/route/list", json!({"sessionId": id})).await;
    assert_eq!(
        peer_listed["active"],
        json!({"routeId": "proxy-b", "scope": "chat"}),
        "{peer_listed}"
    );
    owner_peer
        .ok(
            "_acpmux/chat/route.set",
            json!({"sessionId": id, "routeId": "proxy-a", "when": "after-turn"}),
        )
        .await;
    assert_eq!(
        local.env_of(&id, "ANTHROPIC_BASE_URL").await,
        "ANTHROPIC_BASE_URL=http://127.0.0.1:9/a"
    );
    owner_peer
        .ok(
            "_acpmux/chat/route.set",
            json!({"sessionId": id, "routeId": "proxy-b", "when": "after-turn"}),
        )
        .await;
    assert_eq!(
        local.env_of(&id, "ANTHROPIC_BASE_URL").await,
        "ANTHROPIC_BASE_URL=http://127.0.0.1:9/b"
    );
    let kept = local.ok("_acpmux/route/list", json!({"sessionId": id})).await;
    assert_eq!(kept["active"], json!({"routeId": "proxy-b", "scope": "chat"}), "{kept}");

    // With a session, the list names its family and which routes serve it: the
    // composer's Account menu offers only those.
    local
        .ok(
            "_acpmux/route/add",
            json!({"id": "codex-only", "kind": "custom-openai", "families": ["codex"],
                   "openaiBaseUrl": "http://127.0.0.1:9/o"}),
        )
        .await;
    let listed = local.ok("_acpmux/route/list", json!({"sessionId": id})).await;
    assert_eq!(listed["family"], "claude", "{listed}");
    let serves = |route: &str| {
        listed["routes"]
            .as_array()
            .unwrap()
            .iter()
            .find(|r| r["id"] == route)
            .map(|r| r["serves"].clone())
    };
    assert_eq!(serves("proxy-b"), Some(json!(true)), "{listed}");
    assert_eq!(serves("codex-only"), Some(json!(false)), "{listed}");
    let bare = local.ok("_acpmux/route/list", json!({})).await;
    assert!(bare["routes"][0].get("serves").is_none(), "no session, no serves: {bare}");

    // During a turn: "now" stops it and switches; "after-turn" lets it end.
    local.start_prompt(&id, "slow").await;
    let now = local
        .ok("_acpmux/chat/route.set", json!({"sessionId": id, "routeId": "proxy-a", "when": "now"}))
        .await;
    assert_eq!(now["applied"], "after-cancel", "{now}");
    assert_eq!(
        local.env_of(&id, "ANTHROPIC_BASE_URL").await,
        "ANTHROPIC_BASE_URL=http://127.0.0.1:9/a"
    );
    local.start_prompt(&id, "slow").await;
    let later =
        local.ok("_acpmux/chat/route.set", json!({"sessionId": id, "routeId": "proxy-b"})).await;
    assert_eq!(later["applied"], "after-turn", "{later}");
    assert_eq!(
        local.env_of(&id, "ANTHROPIC_BASE_URL").await,
        "ANTHROPIC_BASE_URL=http://127.0.0.1:9/b"
    );
    let info = local.ok("_acpmux/info", json!({"sessionId": id})).await;
    assert_eq!(info["agentSessionId"], agent_session, "still the same agent session: {info}");

    // A failed turn names its route and the fallback to offer; with
    // autoFallback the chat moves onto it by itself.
    local.ok("_acpmux/route/edit", json!({"id": "proxy-b", "fallback": ["proxy-a"]})).await;
    // This fixture uses the fake agent's sign-in refusal. A usage limit would
    // hold the next prompt for the account reset before it could test overload.
    let auth_error = json!({"sessionId": id, "prompt": [{"type": "text", "text": "limit: now"}]});
    let (failed, _) = local.call_text("session/prompt", auth_error.clone()).await;
    let data = &failed["error"]["data"];
    assert_eq!(data["route"]["routeId"], "proxy-b", "{failed}");
    assert_eq!(data["fallback"], json!({"routeId": "proxy-a", "name": "Proxy A"}), "{failed}");
    // An overload with no status code is the route's failure too. Keep this
    // probe on a fresh chat because the limit fixture above intentionally
    // leaves the original chat rate-held.
    let overload_session =
        local.ok("session/new", json!({"cwd": std::env::temp_dir(), "mcpServers": []})).await;
    let overload_id = overload_session["sessionId"].as_str().unwrap().to_owned();
    local
        .ok("_acpmux/chat/route.set", json!({"sessionId": overload_id, "routeId": "proxy-b"}))
        .await;
    let overloaded = json!({
        "sessionId": overload_id,
        "prompt": [{"type": "text", "text": "overloaded: now"}]
    });
    let (failed, _) = local.call_text("session/prompt", overloaded).await;
    let data = &failed["error"]["data"];
    assert_eq!(data["route"]["routeId"], "proxy-b", "{failed}");
    assert_eq!(data["fallback"], json!({"routeId": "proxy-a", "name": "Proxy A"}), "{failed}");
    local.ok("_acpmux/route/edit", json!({"id": "proxy-b", "autoFallback": true})).await;
    // Use a fresh chat for the prompt-time regression: the preceding limit
    // fixture intentionally leaves the original chat rate-held. The fresh
    // chat exercises the same automatic fallback without inheriting that hold.
    let fresh =
        local.ok("session/new", json!({"cwd": std::env::temp_dir(), "mcpServers": []})).await;
    let fresh_id = fresh["sessionId"].as_str().unwrap().to_owned();
    local.ok("_acpmux/chat/route.set", json!({"sessionId": fresh_id, "routeId": "proxy-b"})).await;
    let fresh_overload =
        json!({"sessionId": fresh_id, "prompt": [{"type": "text", "text": "overloaded: fresh"}]});
    let (failed, _) = local.call_text("session/prompt", fresh_overload).await;
    assert_eq!(failed["error"]["data"]["fallback"]["applied"], true, "{failed}");
    // With automatic continuations disabled, the retry mark from the failed
    // turn must not strand the next ordinary prompt behind the quiet restart.
    assert_eq!(
        local.env_of(&fresh_id, "ANTHROPIC_BASE_URL").await,
        "ANTHROPIC_BASE_URL=http://127.0.0.1:9/a",
        "the first prompt after fallback must run on the replacement child",
    );

    // A route that cannot start this chat (one of another family) is refused before the binding
    // changes: the chat stays on proxy B. (A Claude setup token is no such route: it serves chats
    // on this Mac too, cmux#59852.)
    local
        .ok(
            "_acpmux/route/add",
            json!({"id": "codex-only", "kind": "direct-api-key", "families": ["codex"],
                   "secret": "keychain:codex-only-key"}),
        )
        .await;
    let down = local
        .err("_acpmux/chat/route.set", json!({"sessionId": id, "routeId": "codex-only"}))
        .await;
    assert_eq!(reason(&down), "route.invalid", "{down}");
    let active = local.ok("_acpmux/route/list", json!({"sessionId": id})).await;
    assert_eq!(active["active"], json!({"routeId": "proxy-b", "scope": "chat"}), "{active}");

    // The probe names the failure instead of a sign-in banner.
    let probe = local.ok("_acpmux/route/test", json!({"id": "proxy-a"})).await;
    assert_eq!(probe["status"], "unreachable", "{probe}");

    // Remove keeps a backup; restore brings the same file back.
    local
        .ok("_acpmux/route/default.set", json!({"scope": "family:claude", "routeId": "proxy-a"}))
        .await;
    let removed = local.ok("_acpmux/route/remove", json!({"id": "proxy-a"})).await;
    assert!(!root.join("config").join("routes").join("proxy-a.toml").exists());
    // No default names a removed route: new chats fall back instead of failing on it.
    let bindings = local.ok("_acpmux/route/list", json!({})).await["bindings"].clone();
    assert!(bindings.get("global").is_none(), "{bindings}");
    assert!(bindings["families"].get("claude").is_none(), "{bindings}");
    let restored = local.ok("_acpmux/route/restore", json!({"backup": removed["backup"]})).await;
    assert_eq!(restored["name"], "Proxy A", "{restored}");
}

/// A confirmed switch (the pane's alert): it stops the running turn, the next turn runs on the new
/// account, and the conversation is the same agent session. Only with "now": a switch that waits
/// for the turn has nothing to stop.
#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn a_confirmed_switch_stops_the_turn_and_keeps_the_session() {
    let _lock = ROUTES_TEST_LOCK.lock().await;
    let scratch = scratch();
    let root = scratch.path();
    // SAFETY: ROUTES_TEST_LOCK serializes the process-wide environment used by these tests.
    unsafe {
        std::env::set_var("ACPMUX_HOME", root.join("home"));
    }
    let hub = hub(root);
    let mut local = client(&hub, Origin::Local);
    for (id, url) in [("proxy-a", "http://127.0.0.1:9/a"), ("proxy-b", "http://127.0.0.1:9/b")] {
        let route = json!({"id": id, "kind": "subrouter", "anthropicBaseUrl": url});
        local.ok("_acpmux/route/add", route).await;
    }
    local.ok("_acpmux/route/default.set", json!({"scope": "global", "routeId": "proxy-a"})).await;
    let new = local.ok("session/new", json!({"cwd": std::env::temp_dir(), "mcpServers": []})).await;
    let id = new["sessionId"].as_str().unwrap().to_owned();
    assert_eq!(
        local.env_of(&id, "ANTHROPIC_BASE_URL").await,
        "ANTHROPIC_BASE_URL=http://127.0.0.1:9/a"
    );
    let agent_session =
        local.ok("_acpmux/info", json!({"sessionId": id})).await["agentSessionId"].clone();
    assert!(agent_session.is_string(), "{agent_session}");

    local.start_prompt(&id, "slow").await;
    let set =
        json!({"sessionId": id, "routeId": "proxy-b", "when": "after-turn", "stopWork": true});
    assert_eq!(reason(&local.err("_acpmux/chat/route.set", set).await), "route.invalid");
    let set = json!({"sessionId": id, "routeId": "proxy-b", "when": "now", "stopWork": true});
    let confirmed = local.ok("_acpmux/chat/route.set", set).await;
    assert_eq!(confirmed["applied"], "after-cancel", "{confirmed}");
    assert_eq!(
        local.env_of(&id, "ANTHROPIC_BASE_URL").await,
        "ANTHROPIC_BASE_URL=http://127.0.0.1:9/b"
    );
    let info = local.ok("_acpmux/info", json!({"sessionId": id})).await;
    assert_eq!(info["agentSessionId"], agent_session, "the same agent session resumed: {info}");
}

/// A fork on another account keeps the chat's model where the harness reports it as a config option,
/// as a switch in place does.
#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn a_fork_on_another_account_keeps_the_model() {
    let _lock = ROUTES_TEST_LOCK.lock().await;
    let scratch = scratch();
    let root = scratch.path();
    // SAFETY: ROUTES_TEST_LOCK serializes the process-wide environment used by these tests.
    unsafe {
        std::env::set_var("ACPMUX_HOME", root.join("home"));
    }
    let hub = hub(root);
    let mut local = client(&hub, Origin::Local);
    for (id, url) in [("proxy-a", "http://127.0.0.1:9/a"), ("proxy-b", "http://127.0.0.1:9/b")] {
        let route = json!({"id": id, "kind": "subrouter", "anthropicBaseUrl": url});
        local.ok("_acpmux/route/add", route).await;
    }
    local.ok("_acpmux/route/default.set", json!({"scope": "global", "routeId": "proxy-a"})).await;
    let new = local.ok("session/new", json!({"cwd": std::env::temp_dir(), "mcpServers": []})).await;
    let id = new["sessionId"].as_str().unwrap().to_owned();
    let pick = json!({"sessionId": id, "configId": "model", "value": "m2"});
    local.ok("session/set_config_option", pick).await;
    // A turn first: the chat has a conversation to fork.
    local.env_of(&id, "ANTHROPIC_BASE_URL").await;

    let fork = json!({"sessionId": id, "live": true, "routeId": "proxy-b"});
    let fork = local.ok("acp.session.fork", fork).await["sessionId"].as_str().unwrap().to_owned();
    let routes = local.ok("_acpmux/route/list", json!({"sessionId": fork})).await;
    assert_eq!(routes["active"]["routeId"], "proxy-b", "{routes}");
    let info = local.ok("_acpmux/info", json!({"sessionId": fork})).await;
    assert_eq!(info["model"], "m2", "{info}");
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn a_fork_uses_the_account_selected_after_a_429() {
    let _lock = ROUTES_TEST_LOCK.lock().await;
    let scratch = scratch();
    let root = scratch.path();
    unsafe {
        std::env::set_var("ACPMUX_HOME", root.join("home"));
        std::env::set_var("ROUTES_TEST_KEY", "zzroutekey");
    }
    let hub = hub(root);
    let mut local = person_client(&hub).await;
    local
        .ok(
            "_acpmux/route/add",
            json!({"id": "proxy-a", "kind": "subrouter", "anthropicBaseUrl": "http://127.0.0.1:9/a"}),
        )
        .await;
    local
        .ok(
            "_acpmux/route/add",
            json!({"id": "proxy-b", "kind": "custom-anthropic", "anthropicBaseUrl": "http://127.0.0.1:9/b",
                   "auth": "api-key", "secret": "env:ROUTES_TEST_KEY"}),
        )
        .await;
    local.ok("_acpmux/route/default.set", json!({"scope": "global", "routeId": "proxy-a"})).await;
    let parent = local
        .ok("session/new", json!({"cwd": std::env::temp_dir(), "mcpServers": []}))
        .await["sessionId"]
        .as_str()
        .unwrap()
        .to_owned();
    assert_eq!(
        local.env_of(&parent, "ANTHROPIC_BASE_URL").await,
        "ANTHROPIC_BASE_URL=http://127.0.0.1:9/a"
    );

    let (failed, _) = local
        .call_text(
            "session/prompt",
            json!({"sessionId": parent, "prompt": [{"type": "text", "text": "rate-fail-n:1:API Error: Request rejected (429) · This request would exceed your account's rate limit"}]}),
        )
        .await;
    assert!(failed["error"]["message"].as_str().unwrap_or("").contains("429"), "{failed}");

    local.ok("_acpmux/chat/route.set", json!({"sessionId": parent, "routeId": "proxy-b"})).await;

    let child = local
        .ok("session/fork", json!({"sessionId": parent, "cwd": std::env::temp_dir()}))
        .await["sessionId"]
        .as_str()
        .unwrap()
        .to_owned();
    assert_eq!(
        local.env_of(&child, "ANTHROPIC_BASE_URL").await,
        "ANTHROPIC_BASE_URL=http://127.0.0.1:9/b",
        "a fork keeps the account selected after the parent's 429",
    );

    // A child's subsequent account switch must be independent of its parent.
    local.ok("_acpmux/chat/route.set", json!({"sessionId": child, "routeId": "proxy-a"})).await;
    let grandchild = local
        .ok("session/fork", json!({"sessionId": child, "cwd": std::env::temp_dir()}))
        .await["sessionId"]
        .as_str()
        .unwrap()
        .to_owned();
    let sibling = local
        .ok("session/fork", json!({"sessionId": parent, "cwd": std::env::temp_dir()}))
        .await["sessionId"]
        .as_str()
        .unwrap()
        .to_owned();
    let saved = acpmux::routes::bindings(&root.join("home"));
    for (session, route, endpoint) in [
        (&parent, "proxy-b", "ANTHROPIC_BASE_URL=http://127.0.0.1:9/b"),
        (&child, "proxy-a", "ANTHROPIC_BASE_URL=http://127.0.0.1:9/a"),
        (&grandchild, "proxy-a", "ANTHROPIC_BASE_URL=http://127.0.0.1:9/a"),
        (&sibling, "proxy-b", "ANTHROPIC_BASE_URL=http://127.0.0.1:9/b"),
    ] {
        assert_eq!(saved.chats.get(session).map(String::as_str), Some(route), "{session}");
        assert_eq!(local.env_of(session, "ANTHROPIC_BASE_URL").await, endpoint, "{session}");
    }
}
