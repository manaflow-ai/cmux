//! A chat started on another machine keeps the permission setting chosen here
//! (`hub/carried_policy.rs`): the person's and an agent's, started directly or as a brief, with a
//! question of that chat asked and answered here.

#![cfg(unix)]

// This process runs stand-in agents (the fake agents under tests/).

use acpmux::config::{Config, StoreMode};
use acpmux::hub::Hub;
use acpmux::rpc::{Message, method};
use acpmux::server::peer_auth::PeerAuth;
use acpmux::server::{Origin, WsAuth, bind_ws, serve_connection_with, serve_ws_with};
use serde_json::{Value, json};
use std::path::{Path, PathBuf};
use std::sync::Arc;
use std::time::Duration;
use tokio::sync::mpsc;

const FAKE: &str = concat!(env!("CARGO_MANIFEST_DIR"), "/tests/fake_agent.py");
const FAKE_CLAUDE: &str = concat!(env!("CARGO_MANIFEST_DIR"), "/tests/fake_claude.py");
const REASON: &str = "permission.person_required";

/// A machine whose person starts chats at `level` under the default policy `policy`.
fn machine(level: &str, policy: &str) -> Arc<Hub> {
    machine_with(level, policy, json!({}))
}

/// [`machine`] with the harnesses' own `defaults`.
fn machine_with(level: &str, policy: &str, defaults: Value) -> Arc<Hub> {
    let _ = &crate::HERMETIC;
    let fake = json!({"argv": ["python3", FAKE], "env": {"FAKE_FULL_ACCESS": "1"}});
    let mut cfg: Config = serde_json::from_value(json!({
        "harnesses": {"fake": fake, "claude": fake, "codex": fake, "careful": fake,
            "cc": {"argv": ["python3", FAKE_CLAUDE], "kind": "claude-stdio", "family": "claude"}},
        "defaults": defaults,
        "defaultHarness": "fake",
        "permissionPolicy": policy,
        "defaultPermissionMode": level,
        "presets": {"reader": {"harness": "fake", "policy": "deny-all"}},
        "webRoots": [std::env::temp_dir()],
        "webAskingModes": {
            "fake": ["normal", "strict"], "claude": ["default", "plan", "normal", "strict"],
            "codex": ["normal", "strict"], "careful": ["normal", "strict"],
        },
    }))
    .unwrap();
    cfg.store.mode = StoreMode::Memory;
    let store = acpmux::store::open(&cfg.store, Path::new("/nonexistent")).unwrap();
    Hub::new(cfg, store)
}

/// `here`, and `there`: a machine with settings of its own, added to `here` as peer `b`.
/// `peer`: it serves `here` as a peer daemon, else as a remote client.
async fn pair(tag: &str, here: (&str, &str), peer: bool) -> (Arc<Hub>, Arc<Hub>) {
    let careful = json!({"careful": {"policy": "approve-edits"}});
    let here = machine_with(here.0, here.1, careful);
    let there = machine("fullAccess", "approve-all");
    let home = std::env::temp_dir().join(format!("sset-{tag}-{}", std::process::id()));
    let _ = std::fs::remove_dir_all(&home);
    let auth = PeerAuth::create(&home).unwrap();
    let token = std::fs::read_to_string(acpmux::server::peer_auth::token_path(&home)).unwrap();
    let l = bind_ws("127.0.0.1:0").await.unwrap();
    let port = l.local_addr().unwrap().port();
    let auth = WsAuth { local_app: None, peer: peer.then(|| Arc::new(auth)) };
    tokio::spawn(serve_ws_with(there.clone(), l, "tok".into(), auth));
    let url = format!("ws://127.0.0.1:{port}");
    here.add_peer("b", &url, Some("tok".into()), peer.then_some(token), true).await.unwrap();
    (here, there)
}

/// The last field holds what came while something else was waited for: an event can come before the
/// reply to the request that caused it.
struct Client(mpsc::Sender<String>, mpsc::Receiver<String>, i64, Vec<Value>);

impl Client {
    fn new(hub: &Arc<Hub>, origin: Origin) -> Self {
        let (in_tx, in_rx) = mpsc::channel(64);
        let (out_tx, out_rx) = mpsc::channel(4096);
        tokio::spawn(serve_connection_with(hub.clone(), in_rx, out_tx, origin));
        Client(in_tx, out_rx, 0, Vec::new())
    }

    /// The CLI inside chat `id`.
    async fn agent(hub: &Arc<Hub>, id: &str) -> Self {
        let mut c = Self::new(hub, Origin::Local);
        let token = acpmux::hub::person::caller_token(id);
        c.ok(
            "initialize",
            json!({"protocolVersion": 1,
                   "_meta": {"acpmux": {"callerSession": {"sessionId": id, "token": token}}}}),
        )
        .await;
        c
    }

    async fn send(&mut self, m: &str, params: Value) -> i64 {
        self.2 += 1;
        self.0.send(Message::request(self.2, m, params).to_line()).await.unwrap();
        self.2
    }

    async fn until(&mut self, what: &str, found: impl Fn(&Value) -> bool) -> Value {
        if let Some(at) = self.3.iter().position(&found) {
            return self.3.remove(at);
        }
        let line = async {
            loop {
                let v: Value = serde_json::from_str(&self.1.recv().await.unwrap()).unwrap();
                if found(&v) {
                    return v;
                }
                self.3.push(v);
            }
        };
        tokio::time::timeout(Duration::from_secs(60), line).await.unwrap_or_else(|_| {
            panic!("no {what} in time");
        })
    }

    async fn call(&mut self, m: &str, params: Value) -> Value {
        let id = self.send(m, params).await;
        self.until(m, |v| v["id"] == id && v.get("method").is_none()).await
    }

    async fn ok(&mut self, m: &str, params: Value) -> Value {
        let r = self.call(m, params).await;
        assert!(r.get("error").is_none(), "{m}: {r}");
        r["result"].clone()
    }

    /// A chat's own policy, once its mode is known to be one that asks when `policy` is.
    async fn policy(&mut self, id: &str) -> String {
        let r = self.ok(method::MUX_INFO, json!({"sessionId": id})).await;
        let policy = r["policy"].as_str().unwrap_or("none").to_owned();
        if policy != "approve-all" && policy != "none" {
            assert_ne!(r["modes"]["currentModeId"], "full-access", "{policy}: {r}");
        }
        policy
    }

    /// The next question of chat `id` this client is told of.
    async fn question(&mut self, id: &str) -> Value {
        self.until("question", |v| {
            v["method"] == method::MUX_PERMISSION_PENDING && v["params"]["sessionId"] == id
        })
        .await["params"]
            .clone()
    }

    async fn decided(&mut self, id: &str, permission: &str) -> Value {
        self.until("decision", |v| {
            let p = &v["params"];
            v["method"] == method::MUX_EVENT
                && p["kind"] == "permission_decision"
                && p["sessionId"] == id
                && p["msg"]["permissionId"] == permission
        })
        .await["params"]["msg"]["outcome"]["optionId"]
            .clone()
    }
}

/// A scratch folder: a remote Claude Code chat starts in one, or in a checkout.
fn work() -> PathBuf {
    let dir = std::env::temp_dir().join(format!("sset-work-{}", std::process::id()));
    std::fs::create_dir_all(&dir).unwrap();
    dir
}

fn new_params(meta: Value) -> Value {
    json!({"cwd": work(), "mcpServers": [], "_meta": {"acpmux": meta}})
}

/// A start of `harness` on the other machine.
fn there(harness: &str, more: Value) -> Value {
    let mut meta = json!({"peer": "b", "harness": harness});
    for (k, v) in more.as_object().into_iter().flatten() {
        meta[k] = v.clone();
    }
    new_params(meta)
}

/// A brief for `harness` on the other machine.
fn brief(harness: &str, more: Value) -> Value {
    let mut p = json!({"host": "b", "harness": harness, "brief": "hello", "cwd": work()});
    for (k, v) in more.as_object().into_iter().flatten() {
        p[k] = v.clone();
    }
    p
}

fn id(v: &Value) -> String {
    let id = v.get("sessionId").or_else(|| v["brief"].get("sessionId"));
    id.and_then(Value::as_str).unwrap_or_else(|| panic!("a session id: {v}")).to_owned()
}

/// A chat here with policy `policy`, in a mode that asks.
async fn asking_agent(here: &Arc<Hub>, policy: &str) -> String {
    agent_in(here, policy, "strict").await
}

/// A chat here with policy `policy`, in `mode`.
async fn agent_in(here: &Arc<Hub>, policy: &str, mode: &str) -> String {
    let mut app = Client::new(here, Origin::LocalApp);
    let parent = new_params(json!({"harness": "fake", "policy": policy}));
    let parent = id(&app.ok("session/new", parent).await);
    let text = json!([{"type": "text", "text": format!("set-mode: {mode}")}]);
    app.ok("session/prompt", json!({"sessionId": parent, "prompt": text})).await;
    parent
}

/// What a person's start level and default policy here give a chat there.
const PERSON: [(&str, &str, &str); 8] = [
    ("ask", "ask", "ask"),
    ("standard", "ask", "ask"),
    ("standard", "approve-reads", "approve-reads"),
    ("standard", "approve-edits", "approve-edits"),
    ("standard", "approve-all", "approve-all"),
    ("standard", "deny-all", "deny-all"),
    ("fullAccess", "deny-all", "deny-all"),
    ("fullAccess", "review", "review"),
];

/// What a brief there gets for `want`: approve-all is left to that machine's own default.
fn in_brief(want: &str) -> &str {
    if want == "approve-all" { "none" } else { want }
}

/// What the start `r` gave: the policy its chat runs under on the machine `c` talks to, or the
/// reason it was refused. A mode that never asks runs as approve-all; Claude Code's own Auto is
/// named.
async fn outcome(c: &mut Client, hub: &Arc<Hub>, r: Value) -> String {
    if let Some(e) = r.get("error") {
        return format!("refused: {}", e["data"]["reason"]);
    }
    let info = c.ok(method::MUX_INFO, json!({"sessionId": id(&r["result"])})).await;
    let mode = info["modes"]["currentModeId"].as_str().unwrap_or_default();
    let full = ["full-access", "bypassPermissions"].contains(&mode);
    let runs = match info["policy"].as_str() {
        Some(own) => own.to_owned(),
        None if full => "approve-all".to_owned(),
        None => hub.config.read().await.permission_policy.to_string(),
    };
    if mode == "auto" {
        return format!("{runs} in auto");
    }
    if full && runs != "approve-all" { format!("{runs} in full access") } else { runs }
}

/// One table of starts, each made here and on the other machine, whose own settings differ: both
/// chats get the same setting, whether or not an agent's starts are held to it here.
#[test]
fn a_chat_there_gets_the_setting_it_would_get_here() {
    big_stack(async {
        let mut differ = Vec::new();
        for hold in [false, true] {
            for (level, policy) in [
                ("ask", "ask"),
                ("standard", "approve-edits"),
                ("standard", "approve-all"),
                ("fullAccess", "ask"),
                ("fullAccess", "deny-all"),
            ] {
                // The switch says something of an agent's starts only, at any policy.
                if hold && ["approve-all", "deny-all"].contains(&policy) {
                    continue;
                }
                let tag = format!("same-{hold}-{level}-{policy}");
                let (here, b) = pair(&tag, (level, policy), true).await;
                here.config.write().await.hold_agent_starts_to_starter = hold;
                let mut app = Client::new(&here, Origin::LocalApp);
                let mut on_b = Client::new(&b, Origin::LocalApp);
                let mut starters = vec![
                    ("the person's terminal", Client::new(&here, Origin::Local)),
                    ("the person's app", Client::new(&here, Origin::LocalApp)),
                ];
                for (own, mode) in [
                    ("ask", "strict"),
                    ("approve-edits", "strict"),
                    ("deny-all", "strict"),
                    ("approve-all", "strict"),
                    ("approve-all", "full-access"),
                ] {
                    let agent = agent_in(&here, own, mode).await;
                    let who = if mode == "strict" { own } else { mode };
                    starters.push((who, Client::agent(&here, &agent).await));
                }
                // An agent in Claude Code's own mode, where the person's level gives it.
                let cc = id(&app.ok("session/new", new_params(json!({"harness": "cc"}))).await);
                starters.push(("a Claude chat", Client::agent(&here, &cc).await));
                if hold {
                    starters.drain(..2);
                }
                for (who, mut c) in starters {
                    for start in [
                        json!({"harness": "cc"}),
                        json!({"harness": "claude"}),
                        json!({"harness": "careful"}),
                        json!({"harness": "claude", "policy": "approve-all"}),
                    ] {
                        let r = c.call("session/new", new_params(start.clone())).await;
                        let want = outcome(&mut app, &here, r).await;
                        let harness = start["harness"].as_str().unwrap();
                        let r = c.call("session/new", there(harness, start.clone())).await;
                        let got = outcome(&mut on_b, &b, r).await;
                        if got != want {
                            differ.push(format!("{tag}: {who} {start}: {want} here, {got} there"));
                        }
                        // A brief takes no approve-all along: that machine refuses one its own
                        // person approved no preset for, and its own default (here `ask`) holds a
                        // start that names none.
                        let all = want.starts_with("approve-all");
                        let want = match start.get("policy") {
                            Some(_) if all => "refused: \"policy.denied\"".to_owned(),
                            None if all => "ask".to_owned(),
                            _ => want,
                        };
                        if all {
                            let mut b = b.config.write().await;
                            b.permission_policy = "ask".parse().unwrap();
                            b.default_permission_mode = Some("ask".to_owned());
                        }
                        let r = c.call(method::MUX_DISPATCH, brief(harness, start.clone())).await;
                        let got = outcome(&mut on_b, &b, r).await;
                        {
                            let mut b = b.config.write().await;
                            b.permission_policy = "approve-all".parse().unwrap();
                            b.default_permission_mode = Some("fullAccess".to_owned());
                        }
                        if got != want {
                            differ.push(format!("{tag}: {who} brief {start}: {want}, {got} there"));
                        }
                    }
                }
                here.shutdown_all().await;
                b.shutdown_all().await;
            }
        }
        assert!(differ.is_empty(), "{} differ:\n{}", differ.len(), differ.join("\n"));
    });
}

/// A chat started from here in Claude Code's own Auto keeps the level it came with there: its
/// agent cannot raise it to that machine's, and a policy set on it there ends it.
#[test]
fn a_chat_in_auto_there_keeps_the_level_it_came_with() {
    big_stack(async {
        let (here, b) = pair("level", ("standard", "ask"), true).await;
        let mut person = Client::new(&here, Origin::Local);
        let mut on_b = Client::new(&b, Origin::LocalApp);
        let chat = id(&person.ok("session/new", there("cc", json!({}))).await);
        let mode = async |c: &mut Client| {
            let info = c.ok(method::MUX_INFO, json!({"sessionId": chat})).await;
            info["modes"]["currentModeId"].as_str().unwrap_or_default().to_owned()
        };
        assert_eq!(mode(&mut on_b).await, "auto");
        let mut agent = Client::agent(&b, &chat).await;
        let raise = json!({"sessionId": chat, "modeId": "bypassPermissions"});
        let r = agent.call("session/set_mode", raise).await;
        assert_eq!(r["error"]["data"]["reason"], REASON, "{r}");
        let set = json!({"sessionId": chat, "policy": "deny-all"});
        on_b.ok(method::MUX_SET_POLICY, set).await;
        assert_ne!(mode(&mut on_b).await, "auto", "a policy picked for this chat");
        // The field in a request of its own is no say in it.
        let own_word = there("cc", json!({"policy": "ask", "carriedLevel": "standard"}));
        let chat = id(&person.ok("session/new", own_word).await);
        let info = on_b.ok(method::MUX_INFO, json!({"sessionId": chat})).await;
        assert_eq!(info["modes"]["currentModeId"], "default", "{info}");
        here.shutdown_all().await;
        b.shutdown_all().await;
    });
}

/// The setting that goes along changes nothing else of the start: a chat starts there in any
/// folder it started in before, in every harness.
#[test]
fn a_chat_starts_there_in_a_plain_folder_too() {
    big_stack(async {
        for (tag, setting) in
            [("plain-a", ("fullAccess", "ask")), ("plain-b", ("standard", "approve-all"))]
        {
            let (here, b) = pair(tag, setting, true).await;
            let mut on_b = Client::new(&b, Origin::LocalApp);
            let agent = asking_agent(&here, "ask").await;
            let mut starters = vec![Client::agent(&here, &agent).await];
            // The person's own start in full access goes as it did.
            if setting.0 == "standard" {
                starters.push(Client::new(&here, Origin::Local));
                starters.push(Client::new(&here, Origin::LocalApp));
            }
            for mut c in starters {
                for harness in ["cc", "claude", "codex"] {
                    let mut start = there(harness, json!({}));
                    start["cwd"] = json!(std::env::temp_dir());
                    let chat = id(&c.ok("session/new", start).await);
                    assert_eq!(on_b.policy(&chat).await, "approve-all", "{tag} {harness}");
                }
            }
            here.shutdown_all().await;
            b.shutdown_all().await;
        }
    });
}

/// An agent whose chat was deleted here asks there: that machine cannot look its chat up.
#[test]
fn a_starter_whose_record_is_gone_asks_there() {
    big_stack(async {
        let (here, b) = pair("gone", ("fullAccess", "approve-all"), true).await;
        let mut app = Client::new(&here, Origin::LocalApp);
        let mut on_b = Client::new(&b, Origin::LocalApp);
        let starter = asking_agent(&here, "ask").await;
        let mut agent = Client::agent(&here, &starter).await;
        app.ok(method::SESSION_DELETE, json!({"sessionId": starter})).await;
        assert!(here.resolve(&starter).is_err(), "its record is gone");
        let chat = id(&agent.ok("session/new", there("claude", json!({}))).await);
        assert_eq!(on_b.policy(&chat).await, "ask");
        let sent = agent.ok(method::MUX_DISPATCH, brief("claude", json!({}))).await;
        assert_eq!(on_b.policy(&id(&sent)).await, "ask", "brief");
        here.shutdown_all().await;
        b.shutdown_all().await;
    });
}

#[test]
fn the_persons_chat_keeps_the_setting_chosen_here() {
    big_stack(async {
        for (level, policy, want) in PERSON {
            let tag = format!("person-{level}-{policy}");
            let (here, b) = pair(&tag, (level, policy), true).await;
            let mut on_b = Client::new(&b, Origin::LocalApp);
            for origin in [Origin::Local, Origin::LocalApp] {
                let mut person = Client::new(&here, origin);
                for harness in ["claude", "codex"] {
                    let chat = id(&person.ok("session/new", there(harness, json!({}))).await);
                    assert_eq!(on_b.policy(&chat).await, want, "{tag} {harness} {origin:?}");
                }
            }
            // A policy the person names wins.
            let mut person = Client::new(&here, Origin::Local);
            for named in ["ask", "approve-all"] {
                let start = there("claude", json!({"policy": named}));
                let chat = id(&person.ok("session/new", start).await);
                assert_eq!(on_b.policy(&chat).await, named, "{tag}: named");
            }
            here.shutdown_all().await;
            b.shutdown_all().await;
        }
    });
}

#[test]
fn an_agents_chat_held_to_its_starter_is_held_there_too() {
    big_stack(async {
        let (here, b) = pair("agent", ("fullAccess", "ask"), true).await;
        here.config.write().await.hold_agent_starts_to_starter = true;
        let mut on_b = Client::new(&b, Origin::LocalApp);
        for (own, want) in [
            ("ask", "ask"),
            ("approve-reads", "approve-reads"),
            ("approve-edits", "approve-edits"),
            ("review", "review"),
            ("deny-all", "deny-all"),
            ("approve-all", "approve-all"),
        ] {
            let mut agent = Client::agent(&here, &asking_agent(&here, own).await).await;
            for harness in ["claude", "codex"] {
                let chat = id(&agent.ok("session/new", there(harness, json!({}))).await);
                assert_eq!(on_b.policy(&chat).await, want, "{own} {harness}");
                let sent = agent.ok(method::MUX_DISPATCH, brief(harness, json!({}))).await;
                assert_eq!(on_b.policy(&id(&sent)).await, in_brief(want), "brief: {own} {harness}");
            }
            // Its own narrower pick stands; a wider one is refused here.
            let chat = agent.ok("session/new", there("fake", json!({"policy": "deny-all"}))).await;
            assert_eq!(on_b.policy(&id(&chat)).await, "deny-all", "{own}: named");
            if own == "ask" {
                for (m, wider, why) in [
                    ("session/new", there("fake", json!({"policy": "approve-edits"})), REASON),
                    // That machine takes no mode at a start from here at all.
                    (
                        "session/new",
                        there("fake", json!({"mode": "full-access"})),
                        "remote.mode_refused",
                    ),
                    (
                        method::MUX_DISPATCH,
                        brief("fake", json!({"policy": "approve-edits"})),
                        REASON,
                    ),
                ] {
                    let r = agent.call(m, wider.clone()).await;
                    assert_eq!(r["error"]["data"]["reason"], why, "{m} {wider}: {r}");
                }
            }
        }
        here.shutdown_all().await;
        b.shutdown_all().await;
    });
}

#[test]
fn a_brief_keeps_the_setting_chosen_here() {
    big_stack(async {
        for (level, policy, want) in PERSON {
            let tag = format!("brief-{level}-{policy}");
            let (here, b) = pair(&tag, (level, policy), true).await;
            let mut on_b = Client::new(&b, Origin::LocalApp);
            let mut person = Client::new(&here, Origin::Local);
            for harness in ["claude", "codex"] {
                let sent = person.ok(method::MUX_DISPATCH, brief(harness, json!({}))).await;
                assert_eq!(on_b.policy(&id(&sent)).await, in_brief(want), "{tag} {harness}");
            }
            let named = brief("claude", json!({"policy": "deny-all"}));
            let sent = person.ok(method::MUX_DISPATCH, named).await;
            assert_eq!(on_b.policy(&id(&sent)).await, "deny-all", "{tag}: named");
            here.shutdown_all().await;
            b.shutdown_all().await;
        }
    });
}

/// A durable brief sent again finds the same chat, also when the setting here changed since.
#[test]
fn a_durable_brief_sent_again_keeps_its_first_setting() {
    big_stack(async {
        let (here, b) = pair("durable", ("standard", "ask"), true).await;
        let mut on_b = Client::new(&b, Origin::LocalApp);
        let mut person = Client::new(&here, Origin::Local);
        let sent = brief(
            "fake",
            json!({"briefId": "kept", "durable": true, "receiptToken": "1".repeat(64),
                   "allowedTools": []}),
        );
        let first = person.ok(method::MUX_DISPATCH, sent.clone()).await;
        assert_eq!(on_b.policy(&id(&first)).await, "ask", "{first}");
        here.config.write().await.permission_policy = "deny-all".parse().unwrap();
        let again = person.ok(method::MUX_DISPATCH, sent).await;
        assert_eq!(id(&first), id(&again));
        assert_eq!(on_b.policy(&id(&again)).await, "ask", "{again}");
        here.shutdown_all().await;
        b.shutdown_all().await;
    });
}

/// A machine that serves this one as a remote client takes `ask` and `deny-all` only.
#[test]
fn a_machine_that_serves_a_remote_client_still_starts_the_chat() {
    big_stack(async {
        for (policy, want) in [
            ("ask", "ask"),
            ("approve-edits", "ask"),
            ("review", "deny-all"),
            ("deny-all", "deny-all"),
        ] {
            let (here, b) = pair(&format!("remote-{policy}"), ("standard", policy), false).await;
            let mut on_b = Client::new(&b, Origin::LocalApp);
            let mut person = Client::new(&here, Origin::Local);
            let chat = id(&person.ok("session/new", there("claude", json!({}))).await);
            assert_eq!(on_b.policy(&chat).await, want, "{policy}");
            here.shutdown_all().await;
            b.shutdown_all().await;
        }
    });
}

/// A machine at the owner's VM boundary that records each start it is sent, leased here as `b`
/// for as long as the returned client lives.
async fn boundary(here: &Arc<Hub>) -> (Client, mpsc::Receiver<Value>) {
    use futures_util::{SinkExt, StreamExt};
    use tokio_tungstenite::tungstenite::Message as Ws;
    let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
    let port = listener.local_addr().unwrap().port();
    let (starts, started) = mpsc::channel(8);
    tokio::spawn(async move {
        let (tcp, _) = listener.accept().await.unwrap();
        let mut ws = acpmux::server::accept_ws(tcp).await.unwrap();
        while let Some(Ok(frame)) = ws.next().await {
            let Ws::Text(text) = frame else { continue };
            let Ok(Message::Request { id, method: m, params }) = Message::parse(&text) else {
                continue;
            };
            let reply = if m == method::SESSION_NEW {
                starts.send(params.unwrap_or_default()).await.unwrap();
                Message::err(id, acpmux::rpc::RpcError::invalid_params("recorded"))
            } else if m == method::INITIALIZE {
                let served = json!({"version": "0", "build": "test", "origin": "peer",
                    "features": ["trustGate"]});
                Message::ok(id, json!({"protocolVersion": 1, "_meta": {"acpmux": served}}))
            } else {
                Message::ok(id, json!({}))
            };
            if ws.send(Ws::Text(reply.to_line().into())).await.is_err() {
                return;
            }
        }
    });
    let mut link = Client::new(here, Origin::Local);
    let lease = json!({"name": "b", "url": format!("ws://127.0.0.1:{port}"), "token": "tok",
        "wait": true, "vmBoundary": true});
    link.ok("_acpmux/peer_lease", lease).await;
    (link, started)
}

/// A start at the owner's VM boundary goes as it did: that machine settles it.
#[tokio::test]
async fn a_start_at_the_vm_boundary_names_no_policy() {
    let here = machine("ask", "ask");
    let (_link, mut started) = boundary(&here).await;
    let agent = asking_agent(&here, "ask").await;
    for (who, mut c) in [
        ("person", Client::new(&here, Origin::Local)),
        ("agent", Client::agent(&here, &agent).await),
    ] {
        c.call("session/new", there("fake", json!({}))).await;
        let sent = started.recv().await.unwrap();
        assert_eq!(sent["_meta"]["acpmux"]["vmBoundary"], true, "{who}: {sent}");
        assert_eq!(sent.get("policy"), None, "{who}: {sent}");
        assert_eq!(sent["_meta"]["acpmux"].get("policy"), None, "{who}: {sent}");
    }
}

/// A browser's start here for the other machine is held as before.
#[test]
fn a_browsers_chat_there_still_asks() {
    big_stack(async {
        let (here, b) = pair("web", ("fullAccess", "approve-all"), true).await;
        let mut on_b = Client::new(&b, Origin::LocalApp);
        let mut web = Client::new(&here, Origin::Web);
        let chat = id(&web.ok("session/new", there("claude", json!({}))).await);
        assert_eq!(on_b.policy(&chat).await, "ask");
        here.shutdown_all().await;
        b.shutdown_all().await;
    });
}

/// `there`'s file of the Macs that may allow, with this Mac's key in it.
fn enroll(b: &Arc<Hub>, tag: &str) -> (PathBuf, ring::signature::EcdsaKeyPair) {
    use ring::signature::{ECDSA_P256_SHA256_FIXED_SIGNING, EcdsaKeyPair, KeyPair};
    let rng = ring::rand::SystemRandom::new();
    let pkcs8 = EcdsaKeyPair::generate_pkcs8(&ECDSA_P256_SHA256_FIXED_SIGNING, &rng).unwrap();
    let key =
        EcdsaKeyPair::from_pkcs8(&ECDSA_P256_SHA256_FIXED_SIGNING, pkcs8.as_ref(), &rng).unwrap();
    let public: String = key.public_key().as_ref().iter().map(|b| format!("{b:02x}")).collect();
    let home = std::env::temp_dir().join(format!("sset-mac-{tag}-{}", std::process::id()));
    let _ = std::fs::remove_dir_all(&home);
    std::fs::create_dir_all(&home).unwrap();
    let file = home.join(acpmux::hub::mac_approvers::FILE);
    let macs = json!({"macs": [{"id": "mac-1", "publicKey": public, "name": "This Mac"}]});
    acpmux::config::write_atomic(&file, macs.to_string().as_bytes()).unwrap();
    b.person.macs.open(file);
    (home, key)
}

/// The question of a chat started there is asked here, and the answer given here counts there.
#[test]
fn its_question_is_asked_and_answered_here() {
    big_stack(async {
        let (here, b) = pair("question", ("ask", "ask"), true).await;
        let (home, key) = enroll(&b, "question");
        for harness in ["claude", "codex"] {
            let mut app = Client::new(&here, Origin::LocalApp);
            let chat = id(&app.ok("session/new", there(harness, json!({}))).await);
            app.ok(method::MUX_ATTACH, json!({"sessionId": chat, "limit": 0})).await;
            let ask = json!({"sessionId": chat, "prompt": [{"type": "text", "text": "ask: rm"}]});

            // Allowed here, once, signed by this Mac.
            app.send("session/prompt", ask.clone()).await;
            let q = app.question(&chat).await;
            let text = |k: &str| q[k].as_str().unwrap_or_else(|| panic!("{k}: {q}")).to_owned();
            let (permission, nonce) = (text("permissionId"), text("decisionNonce"));
            let now = std::time::SystemTime::now().duration_since(std::time::UNIX_EPOCH);
            let expires = now.unwrap().as_secs() + 120;
            let signature = super::mac_signature::mac_signature(
                &key,
                &text("personInstance"),
                "mac-1",
                &chat,
                &permission,
                q["request"]["toolCall"]["toolCallId"].as_str().unwrap(),
                "yes",
                &nonce,
                expires,
            );
            let allow = json!({"sessionId": chat, "permissionId": permission, "optionId": "yes",
                "_meta": {"acpmux": {"decisionNonce": nonce, "approverDecision":
                    {"approver": "mac-1", "expiresAt": expires, "signature": signature}}}});
            app.ok(method::MUX_PERMISSION_RESPOND, allow).await;
            assert_eq!(app.decided(&chat, &permission).await, "yes", "{harness}");

            // Denied here.
            app.until("turn end", |v| v["params"]["kind"] == "turn_end").await;
            app.send("session/prompt", ask).await;
            let q = app.question(&chat).await;
            let permission = q["permissionId"].as_str().unwrap();
            let deny = json!({"sessionId": chat, "permissionId": permission, "optionId": "no"});
            app.ok(method::MUX_PERMISSION_RESPOND, deny).await;
            assert_eq!(app.decided(&chat, permission).await, "no", "{harness}");
        }
        here.shutdown_all().await;
        b.shutdown_all().await;
        let _ = std::fs::remove_dir_all(&home);
    });
}

/// The same for a chat an agent here started, asked of the person here.
#[test]
fn a_question_of_an_agents_chat_reaches_the_person_here() {
    big_stack(async {
        let (here, b) = pair("agent-question", ("ask", "ask"), true).await;
        let mut agent = Client::agent(&here, &asking_agent(&here, "ask").await).await;
        let mut app = Client::new(&here, Origin::LocalApp);
        let direct = id(&agent.ok("session/new", there("claude", json!({}))).await);
        let text = json!([{"type": "text", "text": "ask: rm"}]);
        agent.send("session/prompt", json!({"sessionId": direct, "prompt": text})).await;
        let sent = brief("codex", json!({"brief": "ask: rm"}));
        let sent = id(&agent.ok(method::MUX_DISPATCH, sent).await);
        for chat in [direct, sent] {
            let mut waiting = Value::Null;
            for _ in 0..200 {
                let queue = app.ok(method::MUX_REVIEW_QUEUE, json!({})).await;
                let found = queue["items"].as_array().into_iter().flatten();
                if let Some(item) = found.into_iter().find(|i| i["sessionId"] == chat) {
                    waiting = item.clone();
                    break;
                }
                tokio::time::sleep(Duration::from_millis(50)).await;
            }
            assert_eq!(waiting["host"], "b", "{chat}: {waiting}");
            app.ok(method::MUX_ATTACH, json!({"sessionId": chat, "limit": 0})).await;
            let permission = waiting["permissionId"].as_str().unwrap();
            let deny = json!({"sessionId": chat, "permissionId": permission, "optionId": "no"});
            app.ok(method::MUX_PERMISSION_RESPOND, deny).await;
            assert_eq!(app.decided(&chat, permission).await, "no");
        }
        here.shutdown_all().await;
        b.shutdown_all().await;
    });
}

/// The session/new handler's future is deeper than a debug build's 2 MiB worker stack.
fn big_stack(f: impl std::future::Future<Output = ()>) {
    tokio::runtime::Builder::new_multi_thread()
        .worker_threads(2)
        .thread_stack_size(32 << 20)
        .enable_all()
        .build()
        .unwrap()
        .block_on(f);
}
