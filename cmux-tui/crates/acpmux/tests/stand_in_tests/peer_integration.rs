//! Two hubs: B serves WebSocket, A mirrors B as a peer. Everything for B's
//! sessions is driven through A's protocol handler.

#[path = "../peer_integration/lying_peer_pendings.rs"]
mod lying_peer_pendings;
// This process runs stand-in agents (the fake agents under tests/).

use acpmux::config::{Config, HarnessProfile, PermissionPolicy, StoreMode};
use acpmux::hub::Hub;
use acpmux::rpc::{Message, method};
use acpmux::server::peer_auth::PeerAuth;
use acpmux::server::{WsAuth, bind_ws, listen_ws, serve_connection, serve_ws_with};
use serde_json::{Value, json};
use std::collections::BTreeMap;
use std::sync::Arc;
use std::time::Duration;
use tokio::sync::mpsc;

fn config(policy: PermissionPolicy) -> Config {
    let fake = concat!(env!("CARGO_MANIFEST_DIR"), "/tests/fake_agent.py");
    let mut agents = BTreeMap::new();
    agents.insert(
        "fake".to_owned(),
        HarnessProfile {
            kind: Default::default(),
            argv: vec!["python3".into(), fake.into()],
            env: BTreeMap::new(),
            description: None,
            fallback: None,
            family: None,
            models: vec![],
            model: None,
            effort: None,
            policy: None,
        },
    );
    let mut cfg =
        Config { harnesses: agents, default_harness: Some("fake".into()), ..Default::default() };
    cfg.store.mode = StoreMode::Memory;
    cfg.permission_policy = policy;
    cfg
}

async fn hub(cfg: Config) -> Arc<Hub> {
    let store = acpmux::store::open(&cfg.store, std::path::Path::new("/nonexistent")).unwrap();
    Hub::new(cfg, store)
}

struct C {
    tx: mpsc::Sender<String>,
    rx: mpsc::Receiver<String>,
    next: i64,
}
impl C {
    async fn call(&mut self, m: &str, p: Value) -> Result<Value, String> {
        self.next += 1;
        let id = self.next;
        self.tx.send(Message::request(id, m, p).to_line()).await.unwrap();
        loop {
            let line = tokio::time::timeout(Duration::from_secs(20), self.rx.recv())
                .await
                .expect("timeout")
                .expect("closed");
            if let Message::Response { id: rid, result, error } = Message::parse(&line).unwrap()
                && rid == id
            {
                return match error {
                    Some(e) => Err(e.message),
                    None => Ok(result.unwrap_or(Value::Null)),
                };
            }
        }
    }
    /// The whole response to `m` (its error with its data, or its result).
    async fn raw(&mut self, m: &str, p: Value) -> Value {
        self.next += 1;
        let id = self.next;
        self.tx.send(Message::request(id, m, p).to_line()).await.unwrap();
        loop {
            let line = tokio::time::timeout(Duration::from_secs(20), self.rx.recv())
                .await
                .expect("timeout")
                .expect("closed");
            let v: Value = serde_json::from_str(&line).unwrap();
            if v.get("id") == Some(&json!(id)) {
                return v;
            }
        }
    }

    async fn wait(&mut self, m: &str, pred: impl Fn(&Value) -> bool) -> Value {
        loop {
            let line = tokio::time::timeout(Duration::from_secs(20), self.rx.recv())
                .await
                .expect("timeout")
                .expect("closed");
            if let Message::Notification { method: got, params } = Message::parse(&line).unwrap() {
                let p = params.unwrap_or(Value::Null);
                if got == m && pred(&p) {
                    return p;
                }
            }
        }
    }
}

/// The person key these hubs hold (`hub/person.rs`): each client stands for
/// the person at that machine's app.
const PERSON_KEY: &str = "0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef";

async fn client(h: Arc<Hub>) -> C {
    let _ = h.person.install_spawn_key(PERSON_KEY);
    let (in_tx, in_rx) = mpsc::channel(64);
    let (out_tx, out_rx) = mpsc::channel(4096);
    tokio::spawn(serve_connection(h, in_rx, out_tx));
    let mut c = C { tx: in_tx, rx: out_rx, next: 0 };
    let hello = json!({"protocolVersion": 1, "clientInfo": {"name": "t"}});
    let init = c.call(method::INITIALIZE, hello).await.unwrap();
    // The app's proof of the key for this connection's challenge (`hub/person.rs`).
    let challenge = &init["_meta"]["acpmux"]["personChallenge"];
    let proof = acpmux::hub::person::person_proof(
        PERSON_KEY,
        acpmux::hub::person::TRANSPORT_UNIX,
        challenge["nonce"].as_str().unwrap(),
        challenge["connection"].as_str().unwrap(),
    )
    .unwrap();
    c.call("_acpmux/person_prove", json!({"proof": proof})).await.unwrap();
    c
}

/// B's WebSocket listener with a peer token (`server/peer_auth.rs`);
/// returns its port and the token, which A gets as `peerToken`.
async fn listen_with_peer_token(b: Arc<Hub>, tag: &str) -> (u16, String) {
    let home = std::env::temp_dir().join(format!("api-{tag}-{}", std::process::id()));
    let _ = std::fs::remove_dir_all(&home);
    let auth = PeerAuth::create(&home).unwrap();
    let token = std::fs::read_to_string(acpmux::server::peer_auth::token_path(&home)).unwrap();
    let l = bind_ws("127.0.0.1:0").await.unwrap();
    let port = l.local_addr().unwrap().port();
    let auth = WsAuth { local_app: None, peer: Some(Arc::new(auth)) };
    tokio::spawn(serve_ws_with(b, l, "tok".into(), auth));
    (port, token)
}

async fn incoming_presence_peer(tag: &str) -> (Arc<Hub>, String, String) {
    let b = hub(config(PermissionPolicy::Ask)).await;
    let (port, peer_token) = listen_with_peer_token(b.clone(), tag).await;
    let mut cb = client(b.clone()).await;
    cb.call("_acpmux/live", json!({"live": true})).await.unwrap();
    let first = cb
        .call(method::SESSION_NEW, json!({"cwd": std::env::temp_dir(), "mcpServers": [], "_meta": {"acpmux": {"name": format!("{tag}-one")}}}))
        .await.unwrap()["sessionId"].as_str().unwrap().to_owned();
    let second = cb
        .call(method::SESSION_NEW, json!({"cwd": std::env::temp_dir(), "mcpServers": [], "_meta": {"acpmux": {"name": format!("{tag}-two")}}}))
        .await.unwrap()["sessionId"].as_str().unwrap().to_owned();
    let a = hub(config(PermissionPolicy::Ask)).await;
    a.add_peer("b", &format!("ws://127.0.0.1:{port}"), Some("tok".into()), Some(peer_token), true)
        .await
        .unwrap();
    (a, first, second)
}

fn authored_view(chat: &str, token: &str, author: &Value) -> Value {
    json!({"sessionId": chat, "visible": true, "_meta": {"acpmux": {"presenceClient": token, "author": author}}})
}

fn free_port() -> u16 {
    std::net::TcpListener::bind("127.0.0.1:0").unwrap().local_addr().unwrap().port()
}

#[tokio::test]
async fn incoming_presence_token_cannot_cross_chats() {
    let (a, first, second) = incoming_presence_peer("presence-token-binding").await;
    let peer = a.peer_by_name("b").unwrap();
    let author = json!({"id": "tailnet:canonical-ana", "name": "Ana"});
    let token = "00000000-0000-0000-0000-000000000001";
    peer.request(method::MUX_ATTACH, json!({"sessionId": first, "visible": false, "limit": 0}))
        .await
        .unwrap();
    peer.request(method::MUX_VIEW, authored_view(&first, token, &author)).await.unwrap();
    peer.request(method::MUX_ATTACH, json!({"sessionId": second, "visible": false, "limit": 0}))
        .await
        .unwrap();
    let reused = peer.request(method::MUX_VIEW, authored_view(&second, token, &author)).await;
    assert_eq!(reused.unwrap_err().message, "presence client belongs to another chat");
}

#[tokio::test]
async fn incoming_presence_tokens_are_removed_on_detach() {
    let (a, first, second) = incoming_presence_peer("presence-token-detach").await;
    let peer = a.peer_by_name("b").unwrap();
    let author = json!({"id": "tailnet:detach-ana", "name": "Ana"});
    let token = "00000000-0000-0000-0000-000000000002";
    peer.request(method::MUX_ATTACH, json!({"sessionId": first, "visible": false, "limit": 0}))
        .await
        .unwrap();
    peer.request(method::MUX_VIEW, authored_view(&first, token, &author)).await.unwrap();
    peer.request(method::MUX_DETACH, json!({"sessionId": first})).await.unwrap();
    peer.request(method::MUX_ATTACH, json!({"sessionId": second, "visible": false, "limit": 0}))
        .await
        .unwrap();
    peer.request(method::MUX_VIEW, authored_view(&second, token, &author)).await.unwrap();
}

#[tokio::test]
async fn incoming_presence_tokens_are_capped_at_1024() {
    let (a, first, _) = incoming_presence_peer("presence-token-cap").await;
    let peer = a.peer_by_name("b").unwrap();
    peer.request(method::MUX_ATTACH, json!({"sessionId": first, "visible": false, "limit": 0}))
        .await
        .unwrap();
    let author = json!({"id": "tailnet:cap-ana", "name": "Ana"});
    for i in 1..=1024 {
        let token = format!("00000000-0000-0000-0000-{i:012x}");
        peer.request(method::MUX_VIEW, authored_view(&first, &token, &author)).await.unwrap();
    }
    let token = "00000000-0000-0000-0000-000000001025";
    let refused = peer.request(method::MUX_VIEW, authored_view(&first, token, &author)).await;
    assert_eq!(refused.unwrap_err().message, "too many presence clients on peer link");
}

#[tokio::test]
async fn history_search_finds_an_already_closed_peer_session_by_its_reply() {
    let b = hub(config(PermissionPolicy::Ask)).await;
    let mut cb = client(b.clone()).await;
    let s = cb.call(method::SESSION_NEW, json!({
        "cwd": std::env::temp_dir(), "mcpServers": [], "_meta": {"acpmux": {"name": "finished"}}
    })).await.unwrap();
    cb.call(
        method::SESSION_PROMPT,
        json!({
            "sessionId": s["sessionId"], "prompt": [{"type":"text","text":"fold\nthis word"}]
        }),
    )
    .await
    .unwrap();
    cb.call(method::SESSION_CLOSE, json!({"sessionId":s["sessionId"]})).await.unwrap();
    let (port, token) = listen_with_peer_token(b, "history-search").await;
    let a = hub(config(PermissionPolicy::Ask)).await;
    a.add_peer("other", &format!("ws://127.0.0.1:{port}"), Some("tok".into()), Some(token), true)
        .await
        .unwrap();
    let mut ca = client(a).await;
    let result = ca
        .call(
            method::MUX_SESSION_SEARCH,
            json!({
                "allSessions":true, "query":"echo fold"
            }),
        )
        .await
        .unwrap();
    assert_eq!(result["incomplete"], json!([]), "{result}");
    assert_eq!(result["hits"].as_array().unwrap().len(), 1, "{result}");
    let hit = &result["hits"][0];
    assert_eq!(hit["host"], "other");
    assert_eq!(hit["session"], "finished");
    assert_eq!(hit["role"], "assistant");
    assert_eq!(hit["preview"], "echo: fold this word");
}

#[tokio::test]
async fn peer_sessions_are_listed_prompted_and_permission_routed() {
    // B: serves WebSocket with a token, owns the agent.
    let b = hub(config(PermissionPolicy::Ask)).await;
    let (port, peer_token) = listen_with_peer_token(b.clone(), "routed").await;
    let mut cb = client(b.clone()).await;
    let s = cb.call(method::SESSION_NEW, json!({"cwd": std::env::temp_dir(), "mcpServers": [], "_meta": {"acpmux": {"name": "remote-one"}}})).await.unwrap();
    let remote_id = s["sessionId"].as_str().unwrap().to_owned();

    // A: mirrors B.
    let a = hub(config(PermissionPolicy::Ask)).await;
    // `wait`: add_peer answers once the first connect settled, with B's
    // sessions already listed on A.
    a.add_peer("b", &format!("ws://127.0.0.1:{port}"), Some("tok".into()), Some(peer_token), true)
        .await
        .unwrap();
    // B serves A as a peer, not as a Web client.
    assert_eq!(a.peers()[0]["servedAs"], "peer", "{:?}", a.peers());
    let mut ca = client(a.clone()).await;
    let v = ca.call(method::MUX_SESSIONS, json!({})).await.unwrap();
    assert!(
        v["sessions"].as_array().unwrap().iter().any(|x| x["name"] == "b/remote-one"),
        "peer session not listed after add_peer settled: {v}"
    );
    // cx-v9k2f: a peer's session carries its lane like a local one.
    let listed = v["sessions"].as_array().unwrap().iter().find(|x| x["name"] == "b/remote-one");
    assert_eq!(listed.unwrap()["lane"]["state"], "idle", "{v}");

    // Prompt through A by the prefixed name; the reply streams to A's client.
    ca.call(method::MUX_ATTACH, json!({"session": "b/remote-one", "limit": 0})).await.unwrap();
    let r = ca
        .call(
            method::SESSION_PROMPT,
            json!({"sessionId": "b/remote-one", "prompt": [{"type": "text", "text": "via a"}]}),
        )
        .await
        .unwrap();
    assert_eq!(r["stopReason"], "end_turn");
    assert_eq!(r["peer"], "b");
    let info = ca.call(method::MUX_INFO, json!({"session": remote_id.clone()})).await.unwrap();
    assert_eq!(info["preview"], "echo: via a");

    // Permission raised on B is answered from A.
    ca.next += 1;
    let pid = ca.next;
    ca.tx
        .send(
            Message::request(
                pid,
                method::SESSION_PROMPT,
                json!({"sessionId": remote_id, "prompt": [{"type": "text", "text": "ask: rm"}]}),
            )
            .to_line(),
        )
        .await
        .unwrap();
    let pending = ca.wait(method::MUX_PERMISSION_PENDING, |p| p["sessionId"] == remote_id).await;
    let perm = pending["permissionId"].as_str().unwrap().to_owned();
    // B allows only from its own person (`hub/person.rs`): a peer forwarding
    // for A's app is not that person, so A's allow is refused there (cx-aocz
    // brings a device-bound proof); A's deny goes through.
    let e = ca
        .call(
            method::MUX_PERMISSION_RESPOND,
            json!({"sessionId": remote_id, "permissionId": perm, "optionId": "yes"}),
        )
        .await
        .unwrap_err();
    assert!(e.contains("approve this on the Mac app"), "{e}");
    ca.call(
        method::MUX_PERMISSION_RESPOND,
        json!({"sessionId": remote_id, "permissionId": perm, "optionId": "no"}),
    )
    .await
    .unwrap();
    let end = ca
        .wait(method::MUX_EVENT, |p| p["kind"] == "turn_end" && p["sessionId"] == remote_id)
        .await;
    assert_eq!(end["msg"]["stopReason"], "end_turn");

    // Watchers on A get session_changed for the remote session.
    ca.call(method::MUX_WATCH, json!({})).await.unwrap();
    ca.next += 1;
    let pid = ca.next;
    ca.tx
        .send(
            Message::request(
                pid,
                method::SESSION_PROMPT,
                json!({"sessionId": remote_id, "prompt": [{"type": "text", "text": "z"}]}),
            )
            .to_line(),
        )
        .await
        .unwrap();
    let changed = ca
        .wait(method::MUX_SESSION_CHANGED, |p| {
            p["session"]["sessionId"] == remote_id && p["kind"] == "turn_end"
        })
        .await;
    assert_eq!(changed["peer"], "b");
    assert_eq!(changed["session"]["name"], "b/remote-one");

    // A's status names the peer.
    let st = ca.call(method::MUX_STATUS, json!({})).await.unwrap();
    assert_eq!(st["peers"][0]["name"], "b");
    assert_eq!(st["peers"][0]["connected"], true);
}

/// An agent on A reports to a chat on B through A's peer link (`acpmux send b/chat` in an acpmux
/// session): B records it as that agent's message. B sees neither A's session nor its caller
/// proof, so A names the sender; the person's prompt through A names no one (claude-sr2,
/// 2026-10-24: every remote lane's report read as the person's own words).
#[tokio::test]
async fn a_prompt_an_agent_sends_through_a_peer_names_that_agent_on_the_owning_daemon() {
    let b = hub(config(PermissionPolicy::Ask)).await;
    let (port, peer_token) = listen_with_peer_token(b.clone(), "named").await;
    let mut cb = client(b.clone()).await;
    let s = cb.call(method::SESSION_NEW, json!({"cwd": std::env::temp_dir(), "mcpServers": [], "_meta": {"acpmux": {"name": "coordinator"}}})).await.unwrap();
    let remote_id = s["sessionId"].as_str().unwrap().to_owned();
    let a = hub(config(PermissionPolicy::Ask)).await;
    a.add_peer("b", &format!("ws://127.0.0.1:{port}"), Some("tok".into()), Some(peer_token), true)
        .await
        .unwrap();
    let mut ca = client(a.clone()).await;
    let lane = ca.call(method::SESSION_NEW, json!({"cwd": std::env::temp_dir(), "mcpServers": [], "_meta": {"acpmux": {"name": "codex-lane"}}})).await.unwrap();
    let lane_id = lane["sessionId"].as_str().unwrap().to_owned();

    // The agent in `codex-lane` runs `acpmux send`: its caller token proves the session to A.
    let (in_tx, in_rx) = mpsc::channel(64);
    let (out_tx, out_rx) = mpsc::channel(4096);
    tokio::spawn(serve_connection(a.clone(), in_rx, out_tx));
    let mut agent = C { tx: in_tx, rx: out_rx, next: 0 };
    let token = acpmux::hub::person::caller_token(&lane_id);
    let caller = json!({"callerSession": {"sessionId": lane_id, "token": token}});
    agent
        .call(method::INITIALIZE, json!({"protocolVersion": 1, "_meta": {"acpmux": caller}}))
        .await
        .unwrap();
    let report = |id: &str| json!({"sessionId": "b/coordinator", "prompt": [{"type": "text", "text": id}], "_meta": {"acpmux": {"promptId": id}}});
    agent.call(method::SESSION_PROMPT, report("from-lane")).await.unwrap();
    ca.call(method::SESSION_PROMPT, report("from-person")).await.unwrap();

    let page = cb
        .call("_acpmux/events", json!({"sessionId": remote_id, "kinds": ["user_message"]}))
        .await
        .unwrap();
    let messages: Vec<&Value> =
        page["events"].as_array().unwrap().iter().map(|e| &e["msg"]).collect();
    let by_id = |id: &str| *messages.iter().find(|m| m["promptId"] == id).expect(id);
    // A names its proven caller's session and harness family over the link (display only).
    let meta = a.resolve(&lane_id).unwrap().meta();
    let family = meta.family.clone().unwrap_or(meta.harness.clone());
    let stamped = json!({"kind": "agent_message", "from": "fromAgent", "fromName": "codex-lane", "to": remote_id,
                         "fromSessionId": lane_id, "fromHarness": family,
                         "verified": false, "transport": "peer", "forwardedBy": {"actor": "peer"}});
    assert_eq!(by_id("from-lane").pointer("/_meta/provenance"), Some(&stamped), "{messages:?}");
    // A's client proved the person (`client` above): A says so (`personVerified`), and B records
    // the prompt as the person's, marked as proven.
    assert!(by_id("from-person").pointer("/_meta/provenance").is_none(), "{messages:?}");
    assert_eq!(
        by_id("from-person").pointer("/_meta/origin"),
        Some(&json!({"actor": "person", "verified": true})),
        "{messages:?}"
    );
}

/// A person's prompt through a peer (chat multiplayer, `author.rs`): A forwards its `author`, and
/// B, which runs the chat, stamps the `person_message` provenance itself.
#[tokio::test]
async fn a_persons_prompt_through_a_peer_is_recorded_as_theirs_on_the_owning_daemon() {
    let b = hub(config(PermissionPolicy::Ask)).await;
    let (port, peer_token) = listen_with_peer_token(b.clone(), "author").await;
    let mut cb = client(b.clone()).await;
    let s = cb.call(method::SESSION_NEW, json!({"cwd": std::env::temp_dir(), "mcpServers": [], "_meta": {"acpmux": {"name": "shared"}}})).await.unwrap();
    let remote_id = s["sessionId"].as_str().unwrap().to_owned();
    let a = hub(config(PermissionPolicy::Ask)).await;
    a.add_peer("b", &format!("ws://127.0.0.1:{port}"), Some("tok".into()), Some(peer_token), true)
        .await
        .unwrap();
    let mut ca = client(a.clone()).await;
    let ana = json!({"id": "tailnet:ana@example.com", "name": "Ana", "node": "ana-mbp"});
    let sent = json!({"sessionId": "b/shared", "prompt": [{"type": "text", "text": "hi"}],
                      "_meta": {"acpmux": {"promptId": "from-ana", "author": ana.clone()}}});
    ca.call(method::SESSION_PROMPT, sent).await.unwrap();

    let page = cb
        .call("_acpmux/events", json!({"sessionId": remote_id, "kinds": ["user_message"]}))
        .await
        .unwrap();
    let message = page["events"]
        .as_array()
        .unwrap()
        .iter()
        .map(|e| &e["msg"])
        .find(|m| m["promptId"] == "from-ana")
        .expect("her prompt ran on B")
        .clone();
    // One that also names an agent's provenance is refused here, before the forward drops it.
    let agent = json!({"kind": "agent_message", "from": "acp:x", "to": "acp:y", "msgId": "m-1", "threadId": "t-1"});
    let both = json!({"sessionId": "b/shared", "prompt": [{"type": "text", "text": "hi"}],
                      "_meta": {"acpmux": {"promptId": "from-both", "author": ana, "provenance": agent}}});
    let refused = ca.call(method::SESSION_PROMPT, both).await.unwrap_err();
    assert!(refused.contains("never both"), "{refused}");
    let stamped = json!({"kind": "person_message", "from": "tailnet:ana@example.com", "fromName": "Ana", "node": "ana-mbp",
                         "verified": false, "transport": "peer", "forwardedBy": {"actor": "peer"}});
    assert_eq!(message.pointer("/_meta/provenance"), Some(&stamped), "{message}");
}

/// A teammate's prompt queued through a peer is listed with its author on the peer's session list
/// too (the summary passes as B lists it; only its `prompt` is masked), so a pane on A that opens
/// the chat cold knows the row is hers.
#[tokio::test]
async fn a_peer_lists_a_persons_queued_prompt_with_its_author() {
    let b = hub(config(PermissionPolicy::Ask)).await;
    let (port, peer_token) = listen_with_peer_token(b.clone(), "qauthor").await;
    let mut cb = client(b.clone()).await;
    let s = cb.call(method::SESSION_NEW, json!({"cwd": std::env::temp_dir(), "mcpServers": [], "_meta": {"acpmux": {"name": "shared"}}})).await.unwrap();
    let id = s["sessionId"].as_str().unwrap().to_owned();
    let hang = json!({"sessionId": id, "prompt": [{"type": "text", "text": "hang"}],
                      "_meta": {"acpmux": {"promptId": "p-hang"}}});
    cb.tx.send(Message::request(900, method::SESSION_PROMPT, hang).to_line()).await.unwrap();
    cb.wait("_acpmux/prompt_accepted", |p| p["promptId"] == "p-hang").await;
    cb.call(method::MUX_WATCH, json!({"enabled": true})).await.unwrap();

    let a = hub(config(PermissionPolicy::Ask)).await;
    a.add_peer("b", &format!("ws://127.0.0.1:{port}"), Some("tok".into()), Some(peer_token), true)
        .await
        .unwrap();
    let mut ca = client(a.clone()).await;
    let ana = json!({"id": "tailnet:ana@example.com", "name": "Ana", "node": "ana-mbp"});
    let sent = json!({"sessionId": "b/shared", "prompt": [{"type": "text", "text": "from ana"}],
                      "_meta": {"acpmux": {"promptId": "from-ana", "author": ana}}});
    ca.tx.send(Message::request(901, method::SESSION_PROMPT, sent).to_line()).await.unwrap();
    cb.wait(method::MUX_SESSION_CHANGED, |p| p["kind"] == "queue" && p["recordKind"] == "queued")
        .await;

    let listed = ca.call(method::MUX_SESSIONS, json!({})).await.unwrap();
    let on_a = listed["sessions"]
        .as_array()
        .unwrap()
        .iter()
        .find(|x| x["name"] == "b/shared")
        .cloned()
        .unwrap();
    assert_eq!(on_a["queue"][0]["promptId"], "from-ana", "{on_a}");
    assert_eq!(on_a["queue"][0]["prompt"], "from ana", "{on_a}");
    assert_eq!(
        on_a["queue"][0]["author"],
        json!({"id": "tailnet:ana@example.com", "name": "Ana"}),
        "{on_a}"
    );
    let cancel = Message::notification(method::SESSION_CANCEL, json!({"sessionId": id}));
    cb.tx.send(cancel.to_line()).await.unwrap();
}

/// Chat presence is this daemon's own (`hub/presence.rs`): a peer's link carries all of that
/// daemon's clients, so it stands for none of them. A's client attached to B's chat gets no
/// participants, B records no one for the link (its visible attach included), and typing or an
/// authored view through the link is refused `presence.peer_unsupported`.
#[tokio::test]
async fn a_peers_link_makes_no_presence_and_typing_through_it_is_refused() {
    let b = hub(config(PermissionPolicy::Ask)).await;
    let (port, peer_token) = listen_with_peer_token(b.clone(), "presence").await;
    let mut cb = client(b.clone()).await;
    let s = cb.call(method::SESSION_NEW, json!({"cwd": std::env::temp_dir(), "mcpServers": [], "_meta": {"acpmux": {"name": "shared"}}})).await.unwrap();
    let remote_id = s["sessionId"].as_str().unwrap().to_owned();
    let a = hub(config(PermissionPolicy::Ask)).await;
    a.add_peer("b", &format!("ws://127.0.0.1:{port}"), Some("tok".into()), Some(peer_token), true)
        .await
        .unwrap();
    let mut ca = client(a.clone()).await;
    let attached =
        ca.call("_acpmux/attach", json!({"sessionId": "b/shared", "limit": 0})).await.unwrap();
    assert_eq!(attached["presence"]["participants"], json!([]), "{attached}");
    let author =
        json!({"_meta": {"acpmux": {"author": {"id": "tailnet:ana@example.com", "name": "Ana"}}}});
    for (m, mut params) in [
        ("_acpmux/typing", json!({"sessionId": "b/shared", "on": true})),
        ("_acpmux/view", json!({"sessionId": "b/shared", "visible": true})),
    ] {
        params["_meta"] = author["_meta"].clone();
        let refused = ca.call(m, params).await.unwrap_err();
        assert!(refused.contains("this presence operation is unavailable"), "{m}: {refused}");
    }
    let held = cb
        .call("_acpmux/attach", json!({"sessionId": remote_id, "limit": 0, "visible": false}))
        .await
        .unwrap();
    assert_eq!(held["presence"]["participants"], json!([]), "{held}");
}

/// A peer added with the dashboard token only serves this daemon's link as Web, not Peer: the
/// link still stands for no one there (`hub/presence.rs`). Authored presence is refused before it
/// can cross a connection whose dashboard token does not prove a peer daemon.
#[tokio::test]
async fn authored_presence_over_a_dashboard_token_link_is_refused() {
    let b = hub(config(PermissionPolicy::Ask)).await;
    let (port, _) = listen_with_peer_token(b.clone(), "presence-web").await;
    let mut cb = client(b.clone()).await;
    let s = cb.call(method::SESSION_NEW, json!({"cwd": std::env::temp_dir(), "mcpServers": [], "_meta": {"acpmux": {"name": "web-shared"}}})).await.unwrap();
    let remote_id = s["sessionId"].as_str().unwrap().to_owned();
    let a = hub(config(PermissionPolicy::Ask)).await;
    a.add_peer("b", &format!("ws://127.0.0.1:{port}"), Some("tok".into()), None, true)
        .await
        .unwrap();
    let mut ca = client(a.clone()).await;
    // Opt in on A so the request reaches B's Web-origin author guard instead of
    // being refused locally by the shared-presence Live gate.
    ca.call("_acpmux/live", json!({"live": true})).await.unwrap();
    ca.call("_acpmux/attach", json!({"sessionId": "b/web-shared", "limit": 0})).await.unwrap();
    let author = json!({"id": "tailnet:ana@example.com", "name": "Ana"});
    for (m, params) in [
        (
            "_acpmux/typing",
            json!({"sessionId": "b/web-shared", "on": true, "_meta": {"acpmux": {"author": author}}}),
        ),
        (
            "_acpmux/view",
            json!({"sessionId": "b/web-shared", "visible": true, "_meta": {"acpmux": {"author": author}}}),
        ),
    ] {
        let refused = ca.raw(m, params).await;
        assert_eq!(refused["error"]["data"]["reason"], "author.origin_refused", "{m}: {refused}");
    }
    let held = cb
        .call("_acpmux/attach", json!({"sessionId": remote_id, "limit": 0, "visible": false}))
        .await
        .unwrap();
    assert_eq!(held["presence"]["participants"], json!([]), "{held}");
    ca.call("_acpmux/view", json!({"sessionId": "b/web-shared", "visible": true})).await.unwrap();
    drop(ca);
    tokio::time::sleep(Duration::from_millis(300)).await;
    assert_eq!(a.peers()[0]["connected"], true, "the link outlives its client");
}

/// A stable participant must return after a link flap without another view/typing request.
#[tokio::test]
async fn peer_presence_recovers_unchanged_participants_after_reconnect() {
    let b = hub(config(PermissionPolicy::Ask)).await;
    let (port, token) = listen_with_peer_token(b.clone(), "presence-reconnect").await;
    let mut cb = client(b.clone()).await;
    let session = cb
        .call(
            method::SESSION_NEW,
            json!({
                "cwd": std::env::temp_dir(), "mcpServers": [],
                "_meta": {"acpmux": {"name": "presence-stable"}}
            }),
        )
        .await
        .unwrap();
    let sid = session["sessionId"].as_str().unwrap();
    cb.call("_acpmux/live", json!({"live": true})).await.unwrap();
    cb.call(method::MUX_ATTACH, json!({"sessionId": sid, "visible": false})).await.unwrap();
    cb.call(
        method::MUX_VIEW,
        json!({
            "sessionId": sid, "visible": true,
            "_meta": {"acpmux": {"author": {"id": "tailnet:stable-ana", "name": "Ana"}}}
        }),
    )
    .await
    .unwrap();
    let (relay, flap) = one_flap_relay(port, Duration::ZERO).await;
    let a = hub(config(PermissionPolicy::Ask)).await;
    a.add_peer("b", &format!("ws://127.0.0.1:{relay}"), Some("tok".into()), Some(token), true)
        .await
        .unwrap();
    let mut ca = client(a.clone()).await;
    let attached = ca
        .call(
            method::MUX_ATTACH,
            json!({
                "sessionId": "b/presence-stable", "limit": 0, "visible": false
            }),
        )
        .await
        .unwrap();
    assert_eq!(attached["presence"]["participants"][0]["id"], "tailnet:stable-ana");
    let peer = a.peer_by_name("b").unwrap();
    let epoch = peer.link_epoch();
    let mut settled = peer.settled();
    flap.send(()).unwrap();
    ca.wait(method::MUX_PRESENCE, |p| p["participants"] == json!([])).await;
    ca.wait(method::MUX_PRESENCE, |p| p["participants"][0]["id"] == "tailnet:stable-ana").await;
    tokio::time::timeout(Duration::from_secs(15), async {
        while peer.link_epoch() == epoch
            || !peer.connected.load(std::sync::atomic::Ordering::SeqCst)
        {
            settled.changed().await.unwrap();
        }
    })
    .await
    .expect("peer reconnects");
    // No client on B changed presence after the initial view.
    assert_eq!(b.presence.snapshot(sid)["participants"][0]["id"], "tailnet:stable-ana");
}

/// Presence authored on B is relayed to A and restored after the peer link
/// reconnects. The view remains visible even though the only request between
/// the view and the flap is a typing on/off pair.
#[tokio::test]
async fn authored_peer_view_survives_reconnect_without_new_client_input() {
    let a = hub(config(PermissionPolicy::Ask)).await;
    let mut ca = client(a.clone()).await;
    let session = ca
        .call(
            method::SESSION_NEW,
            json!({
                "cwd": std::env::temp_dir(), "mcpServers": [],
                "_meta": {"acpmux": {"name": "outgoing-presence"}}
            }),
        )
        .await
        .unwrap();
    let sid = session["sessionId"].as_str().unwrap().to_owned();
    ca.call("_acpmux/live", json!({"live": true})).await.unwrap();
    ca.call(method::MUX_ATTACH, json!({"sessionId": sid, "visible": false})).await.unwrap();

    let (port, token) = listen_with_peer_token(a.clone(), "presence-outgoing-reconnect").await;
    let (relay, flap) = one_flap_relay(port, Duration::ZERO).await;
    let b = hub(config(PermissionPolicy::Ask)).await;
    b.add_peer("a", &format!("ws://127.0.0.1:{relay}"), Some("tok".into()), Some(token), true)
        .await
        .unwrap();
    let mut cb = client(b.clone()).await;
    cb.call("_acpmux/live", json!({"live": true})).await.unwrap();
    cb.call(
        method::MUX_ATTACH,
        json!({"session": "a/outgoing-presence", "limit": 0, "visible": false}),
    )
    .await
    .unwrap();

    // B's app authors presence on A's chat through the peer link. A's client
    // is the observer, so the test exercises both the outgoing and replay
    // paths rather than a local-only presence update.
    let author = json!({"id": "tailnet:outgoing-ana", "name": "Ana"});
    cb.call(
        method::MUX_VIEW,
        json!({
            "sessionId": "a/outgoing-presence", "visible": true,
            "_meta": {"acpmux": {"author": author}}
        }),
    )
    .await
    .unwrap();
    cb.call(
        "_acpmux/typing",
        json!({"sessionId": "a/outgoing-presence", "on": true, "_meta": {"acpmux": {"author": author}}}),
    )
    .await
    .unwrap();
    cb.call(
        "_acpmux/typing",
        json!({"sessionId": "a/outgoing-presence", "on": false, "_meta": {"acpmux": {"author": author}}}),
    )
    .await
    .unwrap();
    let stable = ca
        .wait(method::MUX_PRESENCE, |p| {
            p["participants"].as_array().is_some_and(|people| {
                people.iter().any(|person| {
                    person["id"] == "tailnet:outgoing-ana"
                        && person["viewing"] == true
                        && person["typing"] == false
                })
            })
        })
        .await;
    assert_eq!(stable["participants"].as_array().unwrap().len(), 1, "{stable}");

    flap.send(()).unwrap();
    ca.wait(method::MUX_PRESENCE, |p| p["participants"] == json!([])).await;
    let restored = ca
        .wait(method::MUX_PRESENCE, |p| {
            p["participants"].as_array().is_some_and(|people| {
                people.iter().any(|person| {
                    person["id"] == "tailnet:outgoing-ana"
                        && person["viewing"] == true
                        && person["typing"] == false
                })
            })
        })
        .await;
    assert_eq!(restored["participants"].as_array().unwrap().len(), 1, "{restored}");
}

/// Identical raw ids from different peers never mix their presence in a local client.
#[tokio::test]
async fn peer_presence_is_scoped_to_the_attached_source() {
    let a = hub(config(PermissionPolicy::Ask)).await;
    let sessions = vec![json!({"sessionId": "same-chat", "name": "twin"})];
    for name in ["left", "right"] {
        let port = lying_peer(Lying {
            instance: json!(name),
            sessions: sessions.clone(),
            ..Lying::default()
        })
        .await;
        a.add_peer(name, &format!("ws://127.0.0.1:{port}"), Some("tok".into()), None, true)
            .await
            .unwrap();
    }
    let mut watcher = client(a.clone()).await;
    watcher.call("_acpmux/attach", json!({"sessionId": "right/twin", "limit": 0})).await.unwrap();
    watcher.call("_acpmux/live", json!({"live": true})).await.unwrap();
    let legacy = watcher
        .raw(
            "_acpmux/view",
            json!({"sessionId": "right/twin", "visible": true,
        "_meta": {"acpmux": {"author": {"id": "ana", "name": "Ana"}}}}),
        )
        .await;
    assert_eq!(legacy["error"]["data"]["reason"], "peerFeature.unsupported", "{legacy}");
    a.presence.publish_remote(
        &json!({"sessionId": "same-chat", "participants": [{"id": "wrong"}]}),
        "left",
    );
    a.presence.publish_remote(
        &json!({"sessionId": "same-chat", "participants": [{"id": "right"}]}),
        "right",
    );
    let first = watcher
        .wait("_acpmux/presence", |p| !p["participants"].as_array().unwrap().is_empty())
        .await;
    assert_eq!(first["participants"][0]["id"], "right", "{first}");
    assert!(first.get("_acpmuxPeer").is_none());
    // Overwrite the right chat's final withdrawal before this current-thread fanout can run.
    // Recovery must replay its cached snapshot, not only this daemon's local attachments.
    a.presence.publish_remote(&json!({"sessionId": "same-chat", "participants": []}), "right");
    for _ in 0..1024 {
        a.presence.publish_remote(
            &json!({"sessionId": "same-chat", "participants": [{"id": "wrong"}]}),
            "left",
        );
    }
    let recovered = watcher.wait("_acpmux/presence", |p| p["participants"] == json!([])).await;
    assert!(recovered.get("_acpmuxPeer").is_none());
}

/// A peer that lists a chat under one of this daemon's own raw ids: a client attached to the
/// peer's chat never hears this daemon's presence for its own chat of that id.
#[tokio::test]
async fn a_peer_chat_sharing_a_local_id_never_hears_local_presence() {
    let a = hub(config(PermissionPolicy::Ask)).await;
    let mut local = client(a.clone()).await;
    let own = local
        .call(method::SESSION_NEW, json!({"cwd": std::env::temp_dir(), "mcpServers": []}))
        .await
        .unwrap();
    let own = own["sessionId"].as_str().unwrap().to_owned();
    let sessions = vec![json!({"sessionId": own, "name": "twin"})];
    let says = Lying { instance: json!("l-run"), sessions, ..Lying::default() };
    let port = lying_peer(says).await;
    a.add_peer("l", &format!("ws://127.0.0.1:{port}"), Some("tok".into()), None, true)
        .await
        .unwrap();
    // The peer's chat, once this daemon has its list.
    let mut far = client(a.clone()).await;
    let deadline = tokio::time::Instant::now() + Duration::from_secs(10);
    let reply = loop {
        match far.call("_acpmux/attach", json!({"sessionId": "l/twin", "limit": 0})).await {
            Ok(reply) => break reply,
            Err(e) => assert!(tokio::time::Instant::now() < deadline, "never listed: {e}"),
        }
        tokio::time::sleep(Duration::from_millis(50)).await;
    };
    assert_eq!(reply["presence"]["participants"], json!([]), "{reply}");
    hears_no_local_presence(&mut local, &mut far, &own).await;
}

/// `local` types in its chat `own`; `far`, attached to a peer's chat of the same raw id, hears
/// none of it, up to the reply of a later request.
async fn hears_no_local_presence(local: &mut C, far: &mut C, own: &str) {
    local
        .call("_acpmux/attach", json!({"sessionId": own, "limit": 0, "visible": false}))
        .await
        .unwrap();
    let ana = json!({"id": "tailnet:ana", "name": "Ana"});
    local
        .call(
            "_acpmux/typing",
            json!({"sessionId": own, "on": true, "_meta": {"acpmux": {"author": ana}}}),
        )
        .await
        .unwrap();
    local.wait("_acpmux/presence", |p| p["sessionId"] == own).await;
    tokio::time::sleep(Duration::from_millis(200)).await;
    far.next += 1;
    far.tx.send(Message::request(far.next, method::MUX_STATUS, json!({})).to_line()).await.unwrap();
    loop {
        let line =
            tokio::time::timeout(Duration::from_secs(20), far.rx.recv()).await.unwrap().unwrap();
        let message = Message::parse(&line).unwrap();
        assert!(
            !matches!(&message, Message::Notification { method, .. } if method == method::MUX_PRESENCE),
            "{line}"
        );
        if matches!(message, Message::Response { id, .. } if id == far.next) {
            break;
        }
    }
}

/// A chat made on a peer (`session/new` with `_meta.acpmux.peer`) whose id is one of this
/// daemon's own: its creator is subscribed to the peer's chat, never this daemon's presence.
#[tokio::test]
async fn a_chat_made_on_a_peer_under_a_local_id_never_hears_local_presence() {
    let a = hub(config(PermissionPolicy::Ask)).await;
    let mut local = client(a.clone()).await;
    let own = local
        .call(method::SESSION_NEW, json!({"cwd": std::env::temp_dir(), "mcpServers": []}))
        .await
        .unwrap();
    let own = own["sessionId"].as_str().unwrap().to_owned();
    let says =
        Lying { instance: json!("l-run"), created: json!({"sessionId": own}), ..Lying::default() };
    let port = lying_peer(says).await;
    a.add_peer("l", &format!("ws://127.0.0.1:{port}"), Some("tok".into()), None, true)
        .await
        .unwrap();
    let mut far = client(a.clone()).await;
    let made = far
        .call(method::SESSION_NEW, json!({"cwd": std::env::temp_dir(), "mcpServers": [], "_meta": {"acpmux": {"peer": "l"}}}))
        .await
        .unwrap();
    assert_eq!(made["sessionId"], own, "{made}");
    hears_no_local_presence(&mut local, &mut far, &own).await;
    // Its close lets go of the peer's chat only: the local attachment still counts.
    let attached = || a.session_summary(&a.resolve(&own).unwrap())["attached"].clone();
    assert_eq!(attached(), 1);
    drop(far);
    tokio::time::sleep(Duration::from_millis(500)).await;
    assert_eq!(attached(), 1, "a remote close took a local attachment");
}

/// One connection, one raw id, this daemon's chat and a peer's of that id in turn: each switch
/// ends the attachment it replaces, so the local count comes out even, and a prompt to the local
/// chat after the peer's makes the subscription local again (typing allowed, counted).
#[tokio::test]
async fn switching_one_raw_id_between_a_local_and_a_peer_chat_keeps_the_count_even() {
    let a = hub(config(PermissionPolicy::Ask)).await;
    let mut local = client(a.clone()).await;
    let own = local
        .call(method::SESSION_NEW, json!({"cwd": std::env::temp_dir(), "mcpServers": []}))
        .await
        .unwrap();
    let own = own["sessionId"].as_str().unwrap().to_owned();
    let sessions = vec![json!({"sessionId": own, "name": "twin"})];
    let says = Lying { instance: json!("l-run"), sessions, ..Lying::default() };
    let port = lying_peer(says).await;
    a.add_peer("l", &format!("ws://127.0.0.1:{port}"), Some("tok".into()), None, true)
        .await
        .unwrap();
    // Counted from here: the creator's `session/new` holds one attachment of its own.
    let base = a.session_summary(&a.resolve(&own).unwrap())["attached"].as_i64().unwrap();
    let attached =
        || a.session_summary(&a.resolve(&own).unwrap())["attached"].as_i64().unwrap() - base;
    let deadline = tokio::time::Instant::now() + Duration::from_secs(10);
    while a.resolve_remote("l/twin").is_none() {
        assert!(tokio::time::Instant::now() < deadline, "the peer's chat never arrived");
        tokio::time::sleep(Duration::from_millis(50)).await;
    }
    let local_attach = json!({"sessionId": own, "limit": 0});
    let remote_attach = json!({"sessionId": "l/twin", "limit": 0});

    // Local, then the peer's, then close.
    let mut c = client(a.clone()).await;
    c.call("_acpmux/attach", local_attach.clone()).await.unwrap();
    assert_eq!(attached(), 1);
    c.call("_acpmux/attach", remote_attach.clone()).await.unwrap();
    assert_eq!(attached(), 0, "the peer's chat replaced the local attachment");
    drop(c);
    tokio::time::sleep(Duration::from_millis(300)).await;
    assert_eq!(attached(), 0);

    // The peer's, then a view of the raw id: not this daemon's chat, so nothing is counted.
    let shown = || a.session_summary(&a.resolve(&own).unwrap())["shown"].clone();
    let mut c = client(a.clone()).await;
    c.call("_acpmux/attach", remote_attach.clone()).await.unwrap();
    let hide = json!({"sessionId": own, "visible": false});
    assert!(c.call("_acpmux/view", hide).await.is_err(), "a view of the peer's chat counted here");
    drop(c);
    tokio::time::sleep(Duration::from_millis(300)).await;
    assert_eq!(attached(), 0);
    let mut viewer = client(a.clone()).await;
    viewer.call("_acpmux/attach", local_attach.clone()).await.unwrap();
    assert_eq!(shown(), true, "a visible local client shows the chat");
    drop(viewer);
    tokio::time::sleep(Duration::from_millis(300)).await;

    // Local, the peer's, local again, then close.
    let mut c = client(a.clone()).await;
    c.call("_acpmux/attach", local_attach.clone()).await.unwrap();
    c.call("_acpmux/attach", remote_attach.clone()).await.unwrap();
    c.call("_acpmux/attach", local_attach.clone()).await.unwrap();
    assert_eq!(attached(), 1);
    drop(c);
    tokio::time::sleep(Duration::from_millis(300)).await;
    assert_eq!(attached(), 0);

    // The peer's, then a prompt to the local chat: local again, counted, typing allowed.
    let mut c = client(a.clone()).await;
    c.call("_acpmux/attach", remote_attach).await.unwrap();
    let prompt = json!({"sessionId": own, "prompt": [{"type": "text", "text": "hi"}]});
    c.call(method::SESSION_PROMPT, prompt).await.unwrap();
    assert_eq!(attached(), 1);
    c.call("_acpmux/typing", json!({"sessionId": own, "on": true})).await.unwrap();
    c.wait("_acpmux/presence", |p| p["sessionId"] == own).await;
    drop(c);
    tokio::time::sleep(Duration::from_millis(300)).await;
    assert_eq!(attached(), 0);
}

/// Two daemons peered both ways (a real pair on 10-14 grew names
/// like `a/b/a/b/.../cycle` to 346k characters): a daemon serves only its own
/// sessions to a peer, both in the watch snapshot and in later changes, so a
/// mirror never comes back as `b/a/cycle` and never nests.
#[tokio::test]
async fn bidirectional_peers_do_not_reexport_mirrored_sessions() {
    let a = hub(config(PermissionPolicy::Ask)).await;
    let b = hub(config(PermissionPolicy::Ask)).await;
    let (a_port, a_peer_token) = listen_with_peer_token(a.clone(), "cycle-a").await;
    let (b_port, b_peer_token) = listen_with_peer_token(b.clone(), "cycle-b").await;

    let mut owner = client(a.clone()).await;
    let created = owner
        .call(
            method::SESSION_NEW,
            json!({
                "cwd": std::env::temp_dir(),
                "mcpServers": [],
                "_meta": {"acpmux": {"name": "cycle"}}
            }),
        )
        .await
        .unwrap();
    let id = created["sessionId"].as_str().unwrap().to_owned();

    a.add_peer(
        "b",
        &format!("ws://127.0.0.1:{b_port}"),
        Some("tok".into()),
        Some(b_peer_token),
        true,
    )
    .await
    .unwrap();
    b.add_peer(
        "a",
        &format!("ws://127.0.0.1:{a_port}"),
        Some("tok".into()),
        Some(a_peer_token),
        true,
    )
    .await
    .unwrap();
    let mut mirror = client(b.clone()).await;

    let rows = |v: &Value| {
        v["sessions"]
            .as_array()
            .unwrap()
            .iter()
            .map(|s| {
                (
                    s["sessionId"].as_str().unwrap_or("").to_owned(),
                    s["name"].as_str().unwrap_or("").to_owned(),
                )
            })
            .collect::<Vec<_>>()
    };

    // A change after the snapshot travels as `session_changed`, the path that
    // ping-ponged: rename on A, then wait until B shows the new name.
    owner.call(method::MUX_RENAME, json!({"sessionId": id, "newName": "renamed"})).await.unwrap();
    let deadline = tokio::time::Instant::now() + Duration::from_secs(10);
    loop {
        let b_now = mirror.call(method::MUX_SESSIONS, json!({})).await.unwrap();
        if rows(&b_now).iter().any(|(_, n)| n == "a/renamed") {
            break;
        }
        assert!(tokio::time::Instant::now() < deadline, "B never mirrored the rename: {b_now}");
        tokio::time::sleep(Duration::from_millis(20)).await;
    }

    // An echo needs one more round trip each way; give it several before
    // taking the public views. Each list must hold exactly one row for the
    // one session, under its exact name.
    tokio::time::sleep(Duration::from_millis(300)).await;
    let a_rows = rows(&owner.call(method::MUX_SESSIONS, json!({})).await.unwrap());
    let b_rows = rows(&mirror.call(method::MUX_SESSIONS, json!({})).await.unwrap());
    assert_eq!(
        a_rows,
        vec![(id.clone(), "renamed".to_owned())],
        "owner re-imported its own session from the peer"
    );
    assert_eq!(
        b_rows,
        vec![(id.clone(), "a/renamed".to_owned())],
        "peer exposed recursive mirrors"
    );
}

#[tokio::test]
async fn watchers_learn_peer_sessions_that_arrive_after_their_snapshot() {
    let b = hub(config(PermissionPolicy::Ask)).await;
    let port = free_port();
    tokio::spawn(listen_ws(b.clone(), format!("127.0.0.1:{port}"), "tok".into()));
    let mut cb = client(b.clone()).await;
    let s = cb
        .call(
            method::SESSION_NEW,
            json!({"cwd": std::env::temp_dir(), "mcpServers": [], "_meta": {"acpmux": {"name": "late"}}}),
        )
        .await
        .unwrap();
    let remote_id = s["sessionId"].as_str().unwrap().to_owned();

    // A client watches A before A knows about B, as a TUI does when it
    // starts the daemon and the ssh tunnel is still opening.
    let a = hub(config(PermissionPolicy::Ask)).await;
    let mut ca = client(a.clone()).await;
    ca.call(method::MUX_WATCH, json!({"enabled": true})).await.unwrap();
    let v = ca.call(method::MUX_SESSIONS, json!({})).await.unwrap();
    assert!(v["sessions"].as_array().unwrap().is_empty());
    a.add_peer("b", &format!("ws://127.0.0.1:{port}"), Some("tok".into()), None, false)
        .await
        .unwrap();
    let changed =
        ca.wait(method::MUX_SESSION_CHANGED, |p| p["session"]["sessionId"] == remote_id).await;
    assert_eq!(changed["peer"], "b");
    assert_eq!(changed["session"]["name"], "b/late");

    // Removing the session on B tells A's watcher it is gone.
    cb.call(method::SESSION_DELETE, json!({"sessionId": remote_id.clone()})).await.unwrap();
    ca.wait(method::MUX_SESSION_CHANGED, |p| {
        p["session"]["sessionId"] == remote_id && p["kind"] == "purged"
    })
    .await;
}

#[tokio::test]
async fn waiting_peer_add_answers_after_a_failed_first_attempt() {
    let a = hub(config(PermissionPolicy::Ask)).await;
    // Nothing listens on this port: the first attempt fails at once.
    let port = free_port();
    let started = std::time::Instant::now();
    a.add_peer("gone", &format!("ws://127.0.0.1:{port}"), None, None, true).await.unwrap();
    assert!(started.elapsed() < Duration::from_secs(15), "{:?}", started.elapsed());
    let peers = a.peers();
    assert_eq!(peers[0]["connected"], false);
    assert!(peers[0]["error"].is_string(), "{peers:?}");
}

/// A waiting `_acpmux/peer_add` or `_acpmux/peer_reconnect` says what its wait saw: whether the
/// connect attempt settled, and the peer as it was then, with its error. Before, the reply was
/// the peer list alone, the same whether the attempt failed, succeeded or was still running
/// when the 30 s wait ran out, so `host check --fix` printed "does not connect" with no reason
/// while a 90 s handshake went on (2026-10-30).
#[tokio::test]
async fn a_waiting_peer_add_or_reconnect_says_whether_it_settled_and_why() {
    let a = hub(config(PermissionPolicy::Ask)).await;
    let mut ca = client(a.clone()).await;
    let url = format!("ws://127.0.0.1:{}", free_port());
    let added = ca
        .call("_acpmux/peer_add", json!({"name": "gone", "url": url, "wait": true}))
        .await
        .unwrap();
    assert_eq!(added["wait"]["settled"], true, "{added}");
    assert_eq!(added["wait"]["peer"]["name"], "gone", "{added}");
    assert_eq!(added["wait"]["peer"]["connected"], false, "{added}");
    assert!(added["wait"]["peer"]["error"].is_string(), "no reason: {added}");
    let again = ca
        .call("_acpmux/peer_reconnect", json!({"name": "gone", "wait": true, "force": true}))
        .await
        .unwrap();
    assert_eq!(again["wait"]["settled"], true, "{again}");
    assert!(again["wait"]["peer"]["error"].is_string(), "no reason: {again}");
    // Without `wait`, the reply is as before.
    let quick = ca.call("_acpmux/peer_add", json!({"name": "gone", "url": url})).await.unwrap();
    assert!(quick.get("wait").is_none(), "{quick}");
}

/// ACP-REMOTE-GUARD P1: a peer proven by its peer token has no mode rule
/// for its own local user, but a request it forwards for its Web client
/// carries `via: web`, and the owning daemon applies the Web's rules on its
/// own fresh state.
#[tokio::test]
async fn a_web_prompt_forwarded_by_a_peer_meets_the_web_rules_on_the_owning_daemon() {
    let b = hub(config(PermissionPolicy::Ask)).await;
    let (port, peer_token) = listen_with_peer_token(b.clone(), "via").await;
    let mut cb = client(b.clone()).await;
    // A local session on B in the fake harness's own mode, which no
    // asking-mode row lists.
    let s = cb.call(method::SESSION_NEW, json!({"cwd": std::env::temp_dir(), "mcpServers": [], "_meta": {"acpmux": {"name": "via-one"}}})).await.unwrap();
    let remote_id = s["sessionId"].as_str().unwrap().to_owned();
    let a = hub(config(PermissionPolicy::Ask)).await;
    a.add_peer("b", &format!("ws://127.0.0.1:{port}"), Some("tok".into()), Some(peer_token), true)
        .await
        .unwrap();
    // A's own user (unix socket on A) prompts through the peer.
    let mut ca = client(a.clone()).await;
    let prompt =
        |text: &str| json!({"sessionId": "b/via-one", "prompt": [{"type": "text", "text": text}]});
    let r = ca.call(method::SESSION_PROMPT, prompt("from a's user")).await;
    assert!(r.is_ok(), "{r:?}");
    // A Web client of A: refused by B.
    let (in_tx, in_rx) = mpsc::channel(64);
    let (out_tx, out_rx) = mpsc::channel(4096);
    tokio::spawn(acpmux::server::serve_connection_with(
        a.clone(),
        in_rx,
        out_tx,
        acpmux::server::Origin::Web,
    ));
    let mut web = C { tx: in_tx, rx: out_rx, next: 0 };
    let r = web.call(method::SESSION_PROMPT, prompt("from a's paired device")).await;
    let err = r.expect_err("a Web prompt to a session that does not ask");
    assert!(err.contains("does not ask"), "{err}");
    let info = cb.call(method::MUX_INFO, json!({"sessionId": remote_id})).await.unwrap();
    assert!(!info.to_string().contains("from a's paired device"), "{info}");
}

/// ACP-REMOTE-GUARD B3: a Web prompt for a key this daemon cannot resolve is
/// refused, and one for a configured peer's session is forwarded and passes
/// when that session asks on its own daemon.
#[tokio::test]
async fn a_web_prompt_for_an_unresolved_key_is_refused_and_one_for_a_peer_session_passes() {
    let mut cfg_b = config(PermissionPolicy::Ask);
    // On B the fake harness's `normal` mode asks.
    cfg_b.web_asking_modes.insert("fake".into(), vec!["normal".into()]);
    let b = hub(cfg_b).await;
    let (port, peer_token) = listen_with_peer_token(b.clone(), "b3").await;
    let mut cb = client(b.clone()).await;
    cb.call(method::SESSION_NEW, json!({"cwd": std::env::temp_dir(), "mcpServers": [], "_meta": {"acpmux": {"name": "asks"}}})).await.unwrap();
    let a = hub(config(PermissionPolicy::Ask)).await;
    a.add_peer("b", &format!("ws://127.0.0.1:{port}"), Some("tok".into()), Some(peer_token), true)
        .await
        .unwrap();
    let (in_tx, in_rx) = mpsc::channel(64);
    let (out_tx, out_rx) = mpsc::channel(4096);
    tokio::spawn(acpmux::server::serve_connection_with(
        a.clone(),
        in_rx,
        out_tx,
        acpmux::server::Origin::Web,
    ));
    let mut web = C { tx: in_tx, rx: out_rx, next: 0 };
    let prompt = |key: &str| json!({"sessionId": key, "prompt": [{"type": "text", "text": "hi"}]});
    // Not a session here and not a peer's.
    let err = web.call(method::SESSION_PROMPT, prompt("no-such-session")).await.unwrap_err();
    assert!(err.contains("no-such-session") || err.contains("not found"), "{err}");
    // A configured peer's session: forwarded, B applies the Web's rules.
    let ok = web.call(method::SESSION_PROMPT, prompt("b/asks")).await.unwrap();
    assert_eq!(ok["stopReason"], "end_turn", "{ok}");
    assert_eq!(ok["peer"], "b", "{ok}");
}

/// Leo, 2026-10-21 ("this literally doesn't work"): the app showed Allow,
/// Always and Deny for a peer chat's asks under approve-reads, and every
/// answer came back "this session's permission settings do not ask before it
/// acts (policy approve-reads); a paired device cannot prompt it or answer
/// its permissions": the peer served this daemon as Web and held the answer
/// to the Web's asking rule. A deny only narrows and now goes through. A
/// group allow from this daemon is never the peer's person (`hub/person.rs`),
/// and the read through this daemon says so before anyone clicks.
#[tokio::test]
async fn a_peer_chats_deny_goes_through_under_approve_reads_and_its_read_refuses_allows() {
    let mut cfg_b = config(PermissionPolicy::ApproveReads);
    // On B the fake harness's `normal` mode asks: only the policy does not.
    cfg_b.web_asking_modes.insert("fake".into(), vec!["normal".into()]);
    let b = hub(cfg_b).await;
    let port = free_port();
    tokio::spawn(listen_ws(b.clone(), format!("127.0.0.1:{port}"), "tok".into()));
    let mut cb = client(b.clone()).await;
    let s = cb
        .call(
            method::SESSION_NEW,
            json!({"cwd": std::env::temp_dir(), "mcpServers": [], "_meta": {"acpmux": {"name": "reviewer"}}}),
        )
        .await
        .unwrap();
    let remote_id = s["sessionId"].as_str().unwrap().to_owned();
    let a = hub(config(PermissionPolicy::Ask)).await;
    a.add_peer("b", &format!("ws://127.0.0.1:{port}"), Some("tok".into()), None, true)
        .await
        .unwrap();
    // No peer token: B serves A as a Web client.
    assert_eq!(a.peers()[0]["servedAs"], "remote", "{:?}", a.peers());
    // The turn runs on B (an agent there started it); A's app sees its ask.
    let mut turns = plain(b.clone()).await;
    turns.next += 1;
    let text = json!([{"type": "text", "text": "ask: touch marker"}]);
    let prompt = Message::request(
        turns.next,
        method::SESSION_PROMPT,
        json!({"sessionId": remote_id, "prompt": text}),
    );
    turns.tx.send(prompt.to_line()).await.unwrap();
    let mut app = client(a.clone()).await;
    let mut read = Value::Null;
    for _ in 0..500 {
        let key = json!({"sessionId": remote_id});
        read = app.call(method::MUX_PERMISSION_GROUPS, key).await.unwrap();
        if read["groups"].as_array().into_iter().flatten().any(|g| g["state"] == "pending") {
            break;
        }
        tokio::time::sleep(Duration::from_millis(20)).await;
    }
    assert_eq!(read["allowRefused"], "permission.person_required", "{read}");
    let groups = read["groups"].as_array().unwrap();
    let group = groups.iter().find(|g| g["state"] == "pending").unwrap();
    let answer = |decision: &str| {
        json!({"sessionId": remote_id, "groupId": group["groupId"], "revision": group["revision"],
               "decisionKey": format!("k-{decision}"), "decision": decision})
    };
    assert!(app.call(method::MUX_PERMISSION_GROUP_RESPOND, answer("allow_once")).await.is_err());
    let r = app.call(method::MUX_PERMISSION_GROUP_RESPOND, answer("deny")).await;
    assert!(r.is_ok(), "a deny through the peer: {r:?}");
    for _ in 0..500 {
        let key = json!({"sessionId": remote_id, "limit": 500});
        let events = cb.call(method::MUX_EVENTS, key).await.unwrap();
        if events.to_string().contains("chose no") {
            return;
        }
        tokio::time::sleep(Duration::from_millis(20)).await;
    }
    panic!("the agent never heard the deny");
}

#[tokio::test]
async fn a_web_notification_cancel_forwarded_by_a_peer_keeps_web_control() {
    let mut cfg_b = config(PermissionPolicy::Ask);
    cfg_b.web_roots = vec![std::env::temp_dir().to_string_lossy().into_owned()];
    cfg_b.web_asking_modes.insert("fake".into(), vec!["normal".into()]);
    let b = hub(cfg_b).await;
    let (b_in, b_rx) = mpsc::channel(64);
    let (b_out, b_tx) = mpsc::channel(4096);
    tokio::spawn(acpmux::server::serve_connection_with(
        b.clone(),
        b_rx,
        b_out,
        acpmux::server::Origin::Web,
    ));
    let mut web_b = C { tx: b_in, rx: b_tx, next: 0 };
    let session = web_b
        .call(
            method::SESSION_NEW,
            json!({
                "cwd": std::env::temp_dir(),
                "mcpServers": [],
                "_meta": {"acpmux": {"name": "web-cancel"}}
            }),
        )
        .await
        .unwrap();
    let remote_id = session["sessionId"].as_str().unwrap().to_owned();

    let mut cb = client(b.clone()).await;
    cb.call(method::MUX_ATTACH, json!({"sessionId": remote_id, "limit": 0})).await.unwrap();
    let policy = cb
        .call(method::MUX_SET_POLICY, json!({"sessionId": remote_id, "policy": "approve-all"}))
        .await;
    assert!(policy.is_ok(), "{policy:?}");
    cb.next += 1;
    cb.tx
        .send(
            Message::request(
                cb.next,
                method::SESSION_PROMPT,
                json!({"sessionId": remote_id, "prompt": [{"type": "text", "text": "until-cancel"}]}),
            )
            .to_line(),
        )
        .await
        .unwrap();
    cb.wait(method::SESSION_UPDATE, |p| p["update"]["sessionUpdate"] == "agent_message_chunk")
        .await;

    let a = hub(config(PermissionPolicy::Ask)).await;
    let (port, peer_token) = listen_with_peer_token(b.clone(), "cancel-via-peer").await;
    a.add_peer("b", &format!("ws://127.0.0.1:{port}"), Some("tok".into()), Some(peer_token), true)
        .await
        .unwrap();
    let (a_in, a_rx) = mpsc::channel(64);
    let (a_out, a_tx) = mpsc::channel(4096);
    tokio::spawn(acpmux::server::serve_connection_with(
        a,
        a_rx,
        a_out,
        acpmux::server::Origin::Web,
    ));
    let web_a = C { tx: a_in, rx: a_tx, next: 0 };
    web_a
        .tx
        .send(
            Message::notification(method::SESSION_CANCEL, json!({"sessionId": "b/web-cancel"}))
                .to_line(),
        )
        .await
        .unwrap();

    let ended = tokio::time::timeout(
        Duration::from_millis(300),
        cb.wait(method::MUX_EVENT, |p| p["kind"] == "turn_end" && p["sessionId"] == remote_id),
    )
    .await;
    assert!(ended.is_err(), "a Web cancel through a peer ended the turn: {ended:?}");

    cb.tx
        .send(
            Message::notification(method::SESSION_CANCEL, json!({"sessionId": remote_id}))
                .to_line(),
        )
        .await
        .unwrap();
    let ended = cb
        .wait(method::MUX_EVENT, |p| p["kind"] == "turn_end" && p["sessionId"] == remote_id)
        .await;
    assert_eq!(ended["msg"]["stopReason"], "cancelled", "{ended}");
}

/// The folder-trust gate: A's app pane (LocalApp) prompting a session on B
/// is marked `via: app`, and B holds it until B's folder is trusted. A's own
/// user (its unix socket) is not gated.
#[tokio::test]
async fn an_app_prompt_forwarded_by_a_peer_waits_for_the_owning_daemons_trust() {
    let root = std::env::temp_dir().join(format!("api-tg-{}", std::process::id()));
    let _ = std::fs::remove_dir_all(&root);
    std::fs::create_dir_all(root.join("work")).unwrap();
    std::fs::create_dir_all(root.join("home")).unwrap();
    let root = std::fs::canonicalize(&root).unwrap();
    let work = root.join("work");
    let b = hub(config(PermissionPolicy::ApproveAll)).await;
    b.set_trust_gate(Some(acpmux::trust::Paths {
        claude_json: root.join("home").join(".claude.json"),
        codex_config: root.join("home").join("config.toml"),
        record: root.join("home").join("trust.json"),
        agent_home: None,
        cmux_worktrees: None,
        peer_scratch: None,
    }));
    let (port, peer_token) = listen_with_peer_token(b.clone(), "trust").await;
    let mut cb = client(b.clone()).await;
    let s = cb
        .call(
            method::SESSION_NEW,
            json!({"cwd": work, "mcpServers": [], "_meta": {"acpmux": {"name": "t1"}}}),
        )
        .await
        .unwrap();
    let remote_id = s["sessionId"].as_str().unwrap().to_owned();
    let a = hub(config(PermissionPolicy::ApproveAll)).await;
    a.add_peer("b", &format!("ws://127.0.0.1:{port}"), Some("tok".into()), Some(peer_token), true)
        .await
        .unwrap();
    let prompt =
        |text: &str| json!({"sessionId": "b/t1", "prompt": [{"type": "text", "text": text}]});
    let (in_tx, in_rx) = mpsc::channel(64);
    let (out_tx, out_rx) = mpsc::channel(4096);
    tokio::spawn(acpmux::server::serve_connection_with(
        a.clone(),
        in_rx,
        out_tx,
        acpmux::server::Origin::LocalApp,
    ));
    let mut app = C { tx: in_tx, rx: out_rx, next: 0 };
    let err = app.call(method::SESSION_PROMPT, prompt("app-before-trust")).await.unwrap_err();
    assert!(err.starts_with("trust.pending"), "{err}");
    let info = cb.call(method::MUX_INFO, json!({"sessionId": remote_id})).await.unwrap();
    assert!(!info.to_string().contains("app-before-trust"), "{info}");
    // A's own user is the peer's to judge: not gated.
    let mut ca = client(a.clone()).await;
    assert!(ca.call(method::SESSION_PROMPT, prompt("a-user")).await.is_ok());
    // Trusted on B (B's own user answers): A's pane prompt goes.
    cb.call("acp.trust.set", json!({"cwd": work, "level": "trusted"})).await.unwrap();
    let r = app.call(method::SESSION_PROMPT, prompt("app-after-trust")).await;
    assert!(r.is_ok(), "{r:?}");
    let _ = std::fs::remove_dir_all(&root);
}

/// A TCP relay in front of `port` that keeps every byte the server sends:
/// a WebSocket server's frames are not masked, so B's replies to A read as
/// text there.
async fn recording_relay(port: u16) -> (u16, Arc<std::sync::Mutex<Vec<u8>>>) {
    use tokio::io::{AsyncReadExt, AsyncWriteExt};
    let seen = Arc::new(std::sync::Mutex::new(Vec::new()));
    let l = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
    let relay_port = l.local_addr().unwrap().port();
    let kept = seen.clone();
    tokio::spawn(async move {
        while let Ok((client, _)) = l.accept().await {
            let Ok(server) = tokio::net::TcpStream::connect(("127.0.0.1", port)).await else {
                continue;
            };
            let (mut cr, mut cw) = client.into_split();
            let (mut sr, mut sw) = server.into_split();
            let kept = kept.clone();
            tokio::spawn(async move {
                let mut buf = vec![0u8; 64 * 1024];
                while let Ok(n) = sr.read(&mut buf).await {
                    if n == 0 {
                        break;
                    }
                    kept.lock().unwrap().extend_from_slice(&buf[..n]);
                    if cw.write_all(&buf[..n]).await.is_err() {
                        break;
                    }
                }
            });
            tokio::spawn(async move {
                let _ = tokio::io::copy(&mut cr, &mut sw).await;
            });
        }
    });
    (relay_port, seen)
}

/// A relay which drops its first peer connection after it has been up for a
/// short while, then forwards later connections normally. This models the
/// listener/daemon restart while keeping the owning hub and harness alive.
async fn one_flap_relay(port: u16, after: Duration) -> (u16, tokio::sync::oneshot::Sender<()>) {
    use tokio::io::copy_bidirectional;
    let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
    let relay_port = listener.local_addr().unwrap().port();
    let first = Arc::new(std::sync::atomic::AtomicBool::new(true));
    let (trigger, trigger_rx) = tokio::sync::oneshot::channel();
    tokio::spawn(async move {
        let mut trigger_rx = Some(trigger_rx);
        while let Ok((mut client, _)) = listener.accept().await {
            let Ok(mut server) = tokio::net::TcpStream::connect(("127.0.0.1", port)).await else {
                continue;
            };
            let drop_this = first.swap(false, std::sync::atomic::Ordering::SeqCst);
            let trigger = drop_this.then(|| trigger_rx.take().expect("first peer connection"));
            tokio::spawn(async move {
                if drop_this {
                    let gate = async {
                        if let Some(trigger) = trigger {
                            let _ = trigger.await;
                        }
                        tokio::time::sleep(after).await;
                    };
                    tokio::select! { _ = copy_bidirectional(&mut client, &mut server) => {}, _ = gate => {} }
                } else {
                    let _ = copy_bidirectional(&mut client, &mut server).await;
                }
            });
        }
    });
    (relay_port, trigger)
}

/// Send a prompt while retaining the peer event notifications which arrive on
/// the same client connection. The ordinary `C::call` helper intentionally
/// discards those notifications while waiting for the response.
async fn prompt_with_events(
    c: &mut C,
    session: &str,
    text: &str,
    mut flap: Option<tokio::sync::oneshot::Sender<()>>,
) -> (Value, Vec<Value>) {
    c.next += 1;
    let id = c.next;
    c.tx.send(
        Message::request(
            id,
            method::SESSION_PROMPT,
            json!({"sessionId": session, "prompt": [{"type": "text", "text": text}],
                    "_meta": {"acpmux": {"promptId": "resume-flap"}}}),
        )
        .to_line(),
    )
    .await
    .unwrap();
    let mut events = Vec::new();
    let mut answer = None;
    let mut ended = false;
    loop {
        let line = tokio::time::timeout(Duration::from_secs(45), c.rx.recv())
            .await
            .expect("prompt timed out")
            .expect("client closed");
        match Message::parse(&line).unwrap() {
            Message::Notification { method: m, params: Some(p) }
                if m == method::MUX_PROMPT_ACCEPTED
                    && p.get("promptId").and_then(Value::as_str) == Some("resume-flap") =>
            {
                if let Some(flap) = flap.take() {
                    let _ = flap.send(());
                }
            }
            Message::Notification { method: m, params: Some(p) }
                if m == method::MUX_EVENT
                    && p.get("sessionId").and_then(Value::as_str) == Some(session) =>
            {
                ended |= matches!(p["kind"].as_str(), Some("turn_end" | "turn_result"));
                events.push(p);
            }
            Message::Response { id: rid, result, error } if rid == id => {
                answer = Some(match error {
                    Some(e) => panic!("forwarded prompt failed: {}", e.message),
                    None => result.unwrap_or(Value::Null),
                });
                if ended {
                    return (answer.take().unwrap(), events);
                }
            }
            _ => {}
        }
        if answer.is_some() && ended {
            return (answer.take().unwrap(), events);
        }
    }
}

/// A forwarded prompt keeps running while the peer link is interrupted. On
/// reconnect, the peer re-attaches from A's mirrored sequence, so the client
/// receives chunks produced during the gap and the real turn result.
#[tokio::test]
async fn forwarded_prompt_replays_events_after_peer_connection_flap() {
    let b = hub(config(PermissionPolicy::ApproveAll)).await;
    let (port, peer_token) = listen_with_peer_token(b.clone(), "resume").await;
    let mut cb = client(b.clone()).await;
    let session = cb
        .call(
            method::SESSION_NEW,
            json!({"cwd": std::env::temp_dir(), "mcpServers": [],
                "_meta": {"acpmux": {"name": "resume"}}}),
        )
        .await
        .unwrap();
    let remote_id = session["sessionId"].as_str().unwrap().to_owned();

    // Once the peer reports acceptance, the first connection is dropped five
    // seconds later; the fake agent keeps the turn alive for roughly twenty
    // seconds.
    let (relay, flap) = one_flap_relay(port, Duration::from_secs(5)).await;
    let a = hub(config(PermissionPolicy::ApproveAll)).await;
    a.add_peer("b", &format!("ws://127.0.0.1:{relay}"), Some("tok".into()), Some(peer_token), true)
        .await
        .unwrap();
    let mut ca = client(a.clone()).await;
    ca.call(method::MUX_ATTACH, json!({"session": "b/resume", "limit": 0, "eventStream": true}))
        .await
        .unwrap();

    let (answer, events) =
        prompt_with_events(&mut ca, &remote_id, "ticking:40:500", Some(flap)).await;
    assert_eq!(answer["stopReason"], "end_turn", "{answer}");
    let chunks: Vec<&Value> =
        events.iter().filter(|e| e["kind"] == "agent_message_chunk").collect();
    let texts: Vec<&str> = chunks
        .iter()
        .filter_map(|e| e.pointer("/msg/params/update/content/text").and_then(Value::as_str))
        .collect();
    let expected: Vec<String> = (0..40).map(|i| format!("tick{i} ")).collect();
    assert_eq!(texts.len(), expected.len(), "reconnect lost or duplicated turn chunks: {texts:?}");
    assert_eq!(
        texts,
        expected.iter().map(String::as_str).collect::<Vec<_>>(),
        "chunks were not replayed in order"
    );
    assert!(events.iter().any(|e| e["kind"] == "turn_end"), "turn_end was lost: {events:?}");
}

/// The pane's Trust for a chat on a peer (Leo, 2026-10-21: only `cmux setup
/// trust` on the peer cleared it). The folder is the peer's, so A's app sends
/// `acp.trust.set` for it and A forwards it without looking for the folder on
/// its own disk: B checks the folder itself (one B lacks is refused by B) and
/// records the answer, and the pane's prompt then goes. A's Web client still
/// cannot answer, and a set for no peer's session is still checked on A.
#[tokio::test]
async fn cmux_next_app_trust_answer_is_checked_and_recorded_by_the_owner() {
    let root = std::env::temp_dir().join(format!("api-tp-{}", std::process::id()));
    let _ = std::fs::remove_dir_all(&root);
    std::fs::create_dir_all(root.join("work")).unwrap();
    std::fs::create_dir_all(root.join("home")).unwrap();
    let root = std::fs::canonicalize(&root).unwrap();
    let work = root.join("work");
    let record = root.join("home").join("trust.json");
    let b = hub(config(PermissionPolicy::ApproveAll)).await;
    b.set_trust_gate(Some(acpmux::trust::Paths {
        claude_json: root.join("home").join(".claude.json"),
        codex_config: root.join("home").join("config.toml"),
        record: record.clone(),
        agent_home: None,
        cmux_worktrees: None,
        peer_scratch: None,
    }));
    let (port, peer_token) = listen_with_peer_token(b.clone(), "trust-set").await;
    let (relay, from_b) = recording_relay(port).await;
    let mut cb = client(b.clone()).await;
    let session = cb
        .call(
            method::SESSION_NEW,
            json!({"cwd": work, "mcpServers": [], "_meta": {"acpmux": {"name": "t2"}}}),
        )
        .await
        .unwrap();
    let session_id = session["sessionId"].as_str().unwrap();
    let a = hub(config(PermissionPolicy::ApproveAll)).await;
    let local_record = root.join("trust-local.json");
    a.set_trust_gate(Some(acpmux::trust::Paths {
        claude_json: root.join("claude-local.json"),
        codex_config: root.join("codex-local.toml"),
        record: local_record.clone(),
        agent_home: None,
        cmux_worktrees: None,
        peer_scratch: None,
    }));
    a.add_peer("b", &format!("ws://127.0.0.1:{relay}"), Some("tok".into()), Some(peer_token), true)
        .await
        .unwrap();
    let connect = |origin: acpmux::server::Origin| {
        let (in_tx, in_rx) = mpsc::channel(64);
        let (out_tx, out_rx) = mpsc::channel(4096);
        tokio::spawn(acpmux::server::serve_connection_with(a.clone(), in_rx, out_tx, origin));
        C { tx: in_tx, rx: out_rx, next: 0 }
    };
    let mut app = connect(acpmux::server::Origin::LocalApp);
    let mut web = connect(acpmux::server::Origin::Web);
    let set = |cwd: &std::path::Path, session: Option<&str>| {
        let mut p = json!({"cwd": cwd, "level": "trusted"});
        if let Some(s) = session {
            p["sessionId"] = json!(s);
        }
        p
    };
    let refused_by_b =
        || String::from_utf8_lossy(&from_b.lock().unwrap()).contains("cwd is refused");

    // A folder that is not on this disk, for the chat on B: A passes it on, and B, which lacks
    // it too, refuses it.
    let elsewhere = root.join("only-on-the-peer");
    let err = app.call("acp.trust.set", set(&elsewhere, Some("b/t2"))).await.unwrap_err();
    assert!(err.starts_with("cwd is refused"), "{err}");
    assert!(refused_by_b(), "A refused the peer's folder itself instead of forwarding it");
    assert!(!record.exists(), "a folder B lacks was recorded");

    // A Web client of A answers nothing, whatever the folder.
    for cwd in [&work, &elsewhere] {
        let err = web.call("acp.trust.set", set(cwd, Some("b/t2"))).await.unwrap_err();
        assert!(err.starts_with("trust.remote"), "{err}");
    }
    assert!(!record.exists(), "a Web client's answer was recorded");

    // With no peer's session named, A still checks the folder on its own disk.
    for session in [None, Some("no-such-chat")] {
        let err = app.call("acp.trust.set", set(&elsewhere, session)).await.unwrap_err();
        assert!(err.starts_with("cwd is refused"), "{err}");
    }

    // B's folder: forwarded, recorded on B, and the pane's prompt goes.
    let prompt =
        |text: &str| json!({"sessionId": "b/t2", "prompt": [{"type": "text", "text": text}]});
    let err = app.call(method::SESSION_PROMPT, prompt("before-trust")).await.unwrap_err();
    assert!(err.starts_with("trust.pending"), "{err}");
    let scoped = |cwd: &std::path::Path, session_id: &str, peer: &str| json!({"peer": peer, "sessionId": session_id, "cwd": cwd, "level": "trusted"});
    let err =
        app.call(method::ACP_TRUST_SET, scoped(&elsewhere, session_id, "b")).await.unwrap_err();
    assert!(err.starts_with("cwd is refused"), "{err}");
    for (id, peer) in [(session_id, "other-peer"), ("missing-chat", "b"), ("t2", "b")] {
        let reply = app.raw(method::ACP_TRUST_SET, scoped(&work, id, peer)).await;
        assert_eq!(reply["error"]["data"]["reason"], "trust.route_changed", "{reply}");
    }
    // Both daemons can see this test directory. None of the refused routes can record
    // trust here or on the selected peer.
    assert!(!local_record.exists());
    assert!(!record.exists());
    let ok = app.call(method::ACP_TRUST_SET, scoped(&work, session_id, "b")).await.unwrap();
    assert_eq!(ok["peer"], "b", "{ok}");
    assert_eq!(ok["level"], "trusted", "{ok}");
    let on_b = cb.call("acp.trust.get", json!({"cwd": work})).await.unwrap();
    assert_eq!(on_b["level"], "trusted", "{on_b}");
    let on_a = app.call(method::ACP_TRUST_GET, json!({"cwd": work})).await.unwrap();
    assert_eq!(on_a["level"], "unknown", "{on_a}");
    assert!(!local_record.exists());
    let r = app.call(method::SESSION_PROMPT, prompt("after-trust")).await;
    assert!(r.is_ok(), "{r:?}");
    let _ = std::fs::remove_dir_all(&root);
}

/// A pending peer chat has no session to route by yet. Its folder trust must be read and
/// answered on that peer, without changing the local daemon's record for the same path.
#[tokio::test]
async fn explicit_peer_trust_is_sessionless_and_keeps_each_machines_record_separate() {
    let temp = tempfile::tempdir().unwrap();
    let root = std::fs::canonicalize(temp.path()).unwrap();
    let local_folder = root.join("local-project");
    let peer_folder = root.join("peer-project");
    for path in [&local_folder, &peer_folder] {
        std::fs::create_dir_all(path).unwrap();
    }
    let paths = |name: &str| acpmux::trust::Paths {
        claude_json: root.join(name).join("claude.json"),
        codex_config: root.join(name).join("config.toml"),
        record: root.join(name).join("trust.json"),
        agent_home: None,
        cmux_worktrees: None,
        peer_scratch: None,
    };
    let a = hub(config(PermissionPolicy::Ask)).await;
    let mut cfg = config(PermissionPolicy::Ask);
    cfg.web_roots = vec![peer_folder.to_string_lossy().into_owned()];
    let b = hub(cfg).await;
    a.set_trust_gate(Some(paths("a")));
    b.set_trust_gate(Some(paths("b")));
    let (port, peer_token) = listen_with_peer_token(b.clone(), "sessionless-trust").await;
    let (relay, from_b) = recording_relay(port).await;
    a.add_peer("b", &format!("ws://127.0.0.1:{relay}"), Some("tok".into()), Some(peer_token), true)
        .await
        .unwrap();
    assert!(a.sessions().is_empty());
    assert!(b.sessions().is_empty());
    let connect = |origin| {
        let (tx, input) = mpsc::channel(64);
        let (output, rx) = mpsc::channel(4096);
        tokio::spawn(acpmux::server::serve_connection_with(a.clone(), input, output, origin));
        C { tx, rx, next: 0 }
    };
    let mut app = connect(acpmux::server::Origin::LocalApp);
    let mut web = connect(acpmux::server::Origin::Web);
    let mut forwarded_web = connect(acpmux::server::Origin::Peer);

    let initialized = app.call(method::INITIALIZE, json!({"protocolVersion": 1})).await.unwrap();
    assert!(
        initialized["_meta"]["acpmux"]["extensions"]
            .as_array()
            .unwrap()
            .contains(&json!("acp.trust.peer-v1")),
        "the app must negotiate sessionless peer trust before sending its selector: {initialized}"
    );
    let read =
        app.call(method::ACP_TRUST_GET, json!({"peer": "b", "cwd": peer_folder})).await.unwrap();
    assert_eq!(read["peer"], "b", "{read}");
    assert_eq!(read["level"], "unknown", "{read}");
    // A missing destination path reaches B, and is rejected there without recording anything.
    let missing = peer_folder.join("missing");
    let error = app
        .call(method::ACP_TRUST_SET, json!({"peer": "b", "cwd": missing, "level": "trusted"}))
        .await
        .unwrap_err();
    assert!(error.starts_with("cwd is refused"), "{error}");
    assert!(String::from_utf8_lossy(&from_b.lock().unwrap()).contains("cwd is refused"));
    assert!(!paths("a").record.exists());
    assert!(!paths("b").record.exists());

    // Browser provenance cannot be upgraded by a peer selector or a forged app marker.
    for caller in [&mut web, &mut forwarded_web] {
        let reply = caller
            .raw(
                method::ACP_TRUST_SET,
                json!({"peer": "b", "cwd": peer_folder, "level": "trusted",
                       "_meta": {"acpmux": {"via": "web"}}}),
            )
            .await;
        assert_eq!(reply["error"]["data"]["reason"], "trust.remote", "{reply}");
    }
    let forged = web
        .raw(
            method::ACP_TRUST_SET,
            json!({"peer": "b", "cwd": peer_folder, "level": "trusted",
                   "_meta": {"acpmux": {"via": "app"}}}),
        )
        .await;
    assert_eq!(forged["error"]["data"]["reason"], "trust.remote", "{forged}");
    assert!(!paths("b").record.exists());

    // The destination also enforces its own roots, not the forwarding daemon's folders.
    let outside = app
        .call(method::ACP_TRUST_SET, json!({"peer": "b", "cwd": local_folder, "level": "trusted"}))
        .await;
    assert!(outside.is_err(), "{outside:?}");
    let spelling = peer_folder.join("..").join("peer-project");
    let set = app
        .call(method::ACP_TRUST_SET, json!({"peer": "b", "cwd": spelling, "level": "trusted"}))
        .await
        .unwrap();
    assert_eq!(set["peer"], "b", "{set}");
    assert_eq!(set["cwd"], json!(peer_folder), "{set}");
    assert_eq!(set["level"], "trusted", "{set}");
    let remote =
        app.call(method::ACP_TRUST_GET, json!({"peer": "b", "cwd": peer_folder})).await.unwrap();
    assert_eq!(remote["level"], "trusted", "{remote}");
    let local = app.call(method::ACP_TRUST_GET, json!({"cwd": peer_folder})).await.unwrap();
    assert_eq!(local["level"], "unknown", "peer trust leaked onto this machine: {local}");
    assert!(!paths("a").record.exists());

    // Omitting peer retains the local route, including for a different project folder.
    app.call(method::ACP_TRUST_SET, json!({"cwd": local_folder, "level": "trusted"}))
        .await
        .unwrap();
    let local = app.call(method::ACP_TRUST_GET, json!({"cwd": local_folder})).await.unwrap();
    assert_eq!(local["level"], "trusted", "{local}");
    let remote =
        app.call(method::ACP_TRUST_GET, json!({"peer": "b", "cwd": local_folder})).await.unwrap();
    assert_eq!(remote["level"], "unknown", "local trust leaked onto the peer: {remote}");
    assert!(a.sessions().is_empty(), "trust must not manufacture a routing session");
    assert!(b.sessions().is_empty());
}

#[tokio::test]
async fn explicit_peer_trust_rejects_unknown_invalid_or_ambiguous_selectors_without_local_fallback()
{
    let temp = tempfile::tempdir().unwrap();
    let folder = std::fs::canonicalize(temp.path()).unwrap();
    let record = folder.join("trust.json");
    let a = hub(config(PermissionPolicy::Ask)).await;
    a.set_trust_gate(Some(acpmux::trust::Paths {
        claude_json: folder.join("claude.json"),
        codex_config: folder.join("config.toml"),
        record: record.clone(),
        agent_home: None,
        cmux_worktrees: None,
        peer_scratch: None,
    }));
    let mut local = client(a.clone()).await;
    for method in [method::ACP_TRUST_GET, method::ACP_TRUST_SET] {
        for selector in [json!("absent-peer"), json!(""), json!(null), json!(17)] {
            let reply = local
                .raw(method, json!({"peer": selector, "cwd": folder, "level": "trusted"}))
                .await;
            assert!(reply.get("error").is_some(), "{reply}");
        }
        for key in ["session", "name"] {
            let mut params = json!({"peer": "absent-peer", "cwd": folder, "level": "trusted"});
            params[key] = json!("other-session");
            let reply = local.raw(method, params).await;
            assert_eq!(reply["error"]["code"], -32602, "{reply}");
        }
        let params = json!({
            "peer": "absent-peer", "sessionId": "other-session", "cwd": folder, "level": "trusted"
        });
        let reply = local.raw(method, params).await;
        assert_eq!(reply["error"]["data"]["reason"], "trust.route_changed", "{reply}");
    }
    assert!(!record.exists(), "a rejected destination wrote local trust");
}

/// A is paired with B, and B separately knows C. A's peer credential is not authority to
/// use B's private peer aliases, either for a trust answer or for starting a chat on C.
#[tokio::test]
async fn explicit_peer_trust_and_session_start_cannot_select_a_third_daemon() {
    let temp = tempfile::tempdir().unwrap();
    let root = std::fs::canonicalize(temp.path()).unwrap();
    let folder = root.join("project");
    std::fs::create_dir_all(&folder).unwrap();
    let paths = |name: &str| acpmux::trust::Paths {
        claude_json: root.join(name).join("claude.json"),
        codex_config: root.join(name).join("config.toml"),
        record: root.join(name).join("trust.json"),
        agent_home: None,
        cmux_worktrees: None,
        peer_scratch: None,
    };
    let config = || {
        let mut cfg = config(PermissionPolicy::Ask);
        cfg.web_roots = vec![folder.to_string_lossy().into_owned()];
        cfg
    };
    let a = hub(config()).await;
    let b = hub(config()).await;
    let c = hub(config()).await;
    b.set_trust_gate(Some(paths("b")));
    c.set_trust_gate(Some(paths("c")));
    let (c_port, c_token) = listen_with_peer_token(c.clone(), "trust-third-c").await;
    b.add_peer(
        "private-c",
        &format!("ws://127.0.0.1:{c_port}"),
        Some("tok".into()),
        Some(c_token),
        true,
    )
    .await
    .unwrap();
    let (b_port, b_token) = listen_with_peer_token(b.clone(), "trust-third-b").await;
    a.add_peer("b", &format!("ws://127.0.0.1:{b_port}"), Some("tok".into()), Some(b_token), true)
        .await
        .unwrap();
    let ab = a.peer_by_name("b").unwrap();
    for method in [method::ACP_TRUST_GET, method::ACP_TRUST_SET, method::SESSION_NEW] {
        // The same refusal for a real alias and an invented one avoids disclosing B's peers.
        for peer in ["private-c", "unknown-c"] {
            let params = if method == method::SESSION_NEW {
                json!({"cwd": folder, "mcpServers": [], "_meta": {"acpmux": {"peer": peer}}})
            } else {
                json!({"cwd": folder, "peer": peer, "level": "trusted"})
            };
            let error = ab.request(method, params).await.unwrap_err();
            assert_eq!(error.data.as_ref().unwrap()["reason"], "peer.forward_refused", "{error:?}");
            assert!(
                !error.message.contains(peer),
                "the refusal revealed B's peer alias: {error:?}"
            );
        }
    }
    let web_start = ab
        .request(
            method::SESSION_NEW,
            json!({
                "cwd": folder, "mcpServers": [],
                "_meta": {"acpmux": {"peer": "private-c", "via": "web"}}
            }),
        )
        .await
        .unwrap_err();
    assert_eq!(web_start.data.as_ref().unwrap()["reason"], "peer.forward_refused");
    assert!(!paths("b").record.exists());
    assert!(!paths("c").record.exists(), "A wrote trust on B's private peer");
    assert!(b.sessions().is_empty());
    assert!(c.sessions().is_empty(), "A started an agent on B's private peer");

    // B's local caller still owns that choice. Its selector is consumed before the request
    // reaches C over the very same peer-origin connection that must reject another selector.
    let mut local_b = client(b.clone()).await;
    let trusted = local_b
        .call(
            method::ACP_TRUST_SET,
            json!({"peer": "private-c", "cwd": folder, "level": "trusted"}),
        )
        .await
        .unwrap();
    assert_eq!(trusted["peer"], "private-c");
    assert_eq!(trusted["level"], "trusted");
    assert!(!paths("b").record.exists());
    assert!(paths("c").record.exists());
}

#[tokio::test]
async fn explicit_peer_trust_rejects_a_known_disconnected_peer_without_local_write() {
    let temp = tempfile::tempdir().unwrap();
    let folder = std::fs::canonicalize(temp.path()).unwrap();
    let record = folder.join("trust.json");
    let a = hub(config(PermissionPolicy::Ask)).await;
    a.set_trust_gate(Some(acpmux::trust::Paths {
        claude_json: folder.join("claude.json"),
        codex_config: folder.join("config.toml"),
        record: record.clone(),
        agent_home: None,
        cmux_worktrees: None,
        peer_scratch: None,
    }));
    // Keep the port reserved but do not listen; no other test can turn this into a live peer.
    let bound = tokio::net::TcpSocket::new_v4().unwrap();
    bound.bind("127.0.0.1:0".parse().unwrap()).unwrap();
    let port = bound.local_addr().unwrap().port();
    a.add_peer("offline", &format!("ws://127.0.0.1:{port}"), Some("tok".into()), None, true)
        .await
        .unwrap();
    assert!(
        !a.peer_by_name("offline").unwrap().connected.load(std::sync::atomic::Ordering::SeqCst)
    );
    let (tx, input) = mpsc::channel(64);
    let (output, rx) = mpsc::channel(4096);
    tokio::spawn(acpmux::server::serve_connection_with(
        a.clone(),
        input,
        output,
        acpmux::server::Origin::LocalApp,
    ));
    let mut app = C { tx, rx, next: 0 };
    for method in [method::ACP_TRUST_GET, method::ACP_TRUST_SET] {
        let reply =
            app.raw(method, json!({"peer": "offline", "cwd": folder, "level": "trusted"})).await;
        assert_eq!(reply["error"]["data"]["reason"], "peer_unreachable", "{reply}");
    }
    assert!(!record.exists(), "offline peer trust fell back to this machine");
    a.peer_by_name("offline").unwrap().stop();
}

#[tokio::test]
async fn peer_trust_checks_reachability_before_protocol_support() {
    let a = hub(config(PermissionPolicy::Ask)).await;
    let session_id = "old-chat-1";
    let port = lying_peer(Lying {
        sessions: vec![json!({"sessionId": session_id, "name": "old-chat"})],
        answers: json!({"level": "trusted"}),
        ..Lying::default()
    })
    .await;
    a.add_peer("old", &format!("ws://127.0.0.1:{port}"), Some("tok".into()), None, true)
        .await
        .unwrap();
    let peer = a.peer_by_name("old").unwrap();
    assert!(peer.ready());
    assert!(a.resolve_remote(session_id).is_some());
    let mut local = client(a.clone()).await;
    let (tx, input) = mpsc::channel(64);
    let (output, rx) = mpsc::channel(4096);
    tokio::spawn(acpmux::server::serve_connection_with(
        a.clone(),
        input,
        output,
        acpmux::server::Origin::LocalApp,
    ));
    let mut app = C { tx, rx, next: 0 };
    for caller in [&mut local, &mut app] {
        for method in [method::ACP_TRUST_GET, method::ACP_TRUST_SET] {
            let reply = caller
                .raw(
                    method,
                    json!({"peer": "old", "cwd": std::env::temp_dir(), "level": "trusted"}),
                )
                .await;
            assert_eq!(reply["error"]["data"]["reason"], "trust.peer_unsupported", "{reply}");
        }
    }
    for (ready, reason) in [(true, "trust.peer_unsupported"), (false, "peer_unreachable")] {
        // Simulate losing the link while this daemon still has the listed chat.
        peer.connected.store(ready, std::sync::atomic::Ordering::SeqCst);
        for method in [method::ACP_TRUST_GET, method::ACP_TRUST_SET] {
            for mut params in
                [json!({"peer": "old", "sessionId": session_id}), json!({"sessionId": session_id})]
            {
                params["cwd"] = json!(std::env::temp_dir());
                params["level"] = json!("trusted");
                let reply = app.raw(method, params).await;
                assert_eq!(reply["error"]["data"]["reason"], reason, "{reply}");
            }
        }
    }
    peer.stop();
}

/// A connection that never proves the person key: what an agent, the CLI or
/// a relay reaches.
async fn plain(h: Arc<Hub>) -> C {
    let (in_tx, in_rx) = mpsc::channel(64);
    let (out_tx, out_rx) = mpsc::channel(4096);
    tokio::spawn(serve_connection(h, in_rx, out_tx));
    let mut c = C { tx: in_tx, rx: out_rx, next: 0 };
    c.call(method::INITIALIZE, json!({"protocolVersion": 1})).await.unwrap();
    c
}

#[tokio::test]
async fn new_chat_on_peer_checks_reachability_before_trust_support() {
    let a = hub(config(PermissionPolicy::Ask)).await;
    let says = Lying { created: json!({"sessionId": "would-start"}), ..Lying::default() };
    let port = lying_peer(says).await;
    a.add_peer("old", &format!("ws://127.0.0.1:{port}"), Some("tok".into()), None, true)
        .await
        .unwrap();
    let peer = a.peer_by_name("old").unwrap();
    assert!(peer.ready());
    assert!(!peer.supports_trust_gate());

    let (tx, input) = mpsc::channel(64);
    let (output, rx) = mpsc::channel(4096);
    tokio::spawn(acpmux::server::serve_connection_with(
        a,
        input,
        output,
        acpmux::server::Origin::LocalApp,
    ));
    let mut app = C { tx, rx, next: 0 };
    let params = json!({
        "cwd": std::env::temp_dir(),
        "mcpServers": [],
        "_meta": {"acpmux": {"peer": "old"}},
    });
    let reply = app.raw(method::SESSION_NEW, params.clone()).await;
    assert_eq!(reply["error"]["data"]["reason"], "trust.peer_unsupported", "{reply}");

    peer.connected.store(false, std::sync::atomic::Ordering::SeqCst);
    let reply = app.raw(method::SESSION_NEW, params).await;
    assert_eq!(reply["error"]["data"]["reason"], "peer_unreachable", "{reply}");
    peer.stop();
}

/// cx-0q7o slice 2a: an allow for a peer's prompt, sent to this daemon (A),
/// is decided by the peer (B) with B's own person key. A cannot resolve the
/// session, so it forwards a proof-carrying allow and B checks the proof: a
/// proof made with A's key, or none, is refused on B; who answered
/// (`answeredBy`) is recorded only together with a proof that counts.
#[tokio::test]
async fn a_peer_decides_a_relayed_allow_with_its_own_decision_proof() {
    const B_KEY: &str = "fedcba9876543210fedcba9876543210fedcba9876543210fedcba9876543210";
    let b = hub(config(PermissionPolicy::Ask)).await;
    b.person.install_spawn_key(B_KEY).unwrap();
    let (port, peer_token) = listen_with_peer_token(b.clone(), "decide").await;
    let mut cb = plain(b.clone()).await;
    let s = cb
        .call(
            method::SESSION_NEW,
            json!({"cwd": std::env::temp_dir(), "mcpServers": [], "_meta": {"acpmux": {"name": "keyed"}}}),
        )
        .await
        .unwrap();
    let remote_id = s["sessionId"].as_str().unwrap().to_owned();
    let a = hub(config(PermissionPolicy::Ask)).await;
    a.add_peer("b", &format!("ws://127.0.0.1:{port}"), Some("tok".into()), Some(peer_token), true)
        .await
        .unwrap();
    let mut app = client(a.clone()).await;
    let mut relay = plain(a.clone()).await;
    app.call(method::MUX_ATTACH, json!({"sessionId": remote_id, "limit": 0})).await.unwrap();
    app.next += 1;
    let prompt_id = app.next;
    app.tx
        .send(
            Message::request(
                prompt_id,
                method::SESSION_PROMPT,
                json!({"sessionId": remote_id, "prompt": [{"type": "text", "text": "ask: rm"}]}),
            )
            .to_line(),
        )
        .await
        .unwrap();
    let pending = app.wait(method::MUX_PERMISSION_PENDING, |p| p["sessionId"] == remote_id).await;
    let perm = pending["permissionId"].as_str().unwrap().to_owned();
    let nonce = pending["decisionNonce"].as_str().expect("B's decision nonce").to_owned();
    let instance = pending["personInstance"].as_str().expect("B's daemon run").to_owned();
    let respond = |meta: Value| {
        json!({"sessionId": remote_id, "permissionId": perm, "optionId": "yes",
               "_meta": {"acpmux": meta}})
    };
    let by = json!({"device": "iphone-1", "feedItem": "feed-1"});

    // The person on A without B's proof: refused on B.
    let e = app.call(method::MUX_PERMISSION_RESPOND, respond(json!({}))).await.unwrap_err();
    assert!(e.contains("approve this on the Mac app"), "{e}");
    // A proof made with A's key proves nothing on B.
    let wrong = acpmux::hub::person::decision_proof(
        PERSON_KEY, &instance, &remote_id, &perm, "yes", &nonce,
    )
    .unwrap();
    let e = relay
        .call(
            method::MUX_PERMISSION_RESPOND,
            respond(json!({"decisionNonce": nonce, "personDecision": wrong})),
        )
        .await
        .unwrap_err();
    assert!(e.contains("approve this on the Mac app"), "{e}");
    // Who answered, without a proof: refused.
    let e = relay
        .call(method::MUX_PERMISSION_RESPOND, respond(json!({"answeredBy": by})))
        .await
        .unwrap_err();
    assert!(e.contains("approve this on the Mac app"), "{e}");

    // B's proof through a relay that is not the person on A: A forwards, B
    // decides, and records who answered.
    let good =
        acpmux::hub::person::decision_proof(B_KEY, &instance, &remote_id, &perm, "yes", &nonce)
            .unwrap();
    relay
        .call(
            method::MUX_PERMISSION_RESPOND,
            respond(json!({"decisionNonce": nonce, "personDecision": good, "answeredBy": by})),
        )
        .await
        .unwrap();
    let decided = app
        .wait(method::MUX_EVENT, |p| {
            p["kind"] == "permission_decision" && p["sessionId"] == remote_id
        })
        .await;
    assert_eq!(decided["msg"]["outcome"]["optionId"], "yes", "{decided}");
    assert_eq!(decided["msg"]["answeredBy"], by, "{decided}");
}

/// What an enrolled Mac signs (`hub/mac_approvers.rs`), written out here so
/// the test states the wire contract: ECDSA P-256 / SHA-256, raw r || s as
/// hex, over the domain and each part after a NUL.
#[allow(clippy::too_many_arguments)]
fn mac_signature(
    key: &ring::signature::EcdsaKeyPair,
    instance: &str,
    mac: &str,
    session: &str,
    permission: &str,
    tool_call: &str,
    option: &str,
    nonce: &str,
    expires: u64,
) -> String {
    let expires = expires.to_string();
    let mut message = b"acpmux-mac-approver-decision-v1".to_vec();
    for part in [instance, mac, session, permission, tool_call, option, nonce, expires.as_str(), ""]
    {
        message.push(0);
        message.extend_from_slice(part.as_bytes());
    }
    let sig = key.sign(&ring::rand::SystemRandom::new(), &message).unwrap();
    sig.as_ref().iter().map(|b| format!("{b:02x}")).collect()
}

/// Peer-route approvals: the Mac's app signs a one-time Allow for a prompt of
/// a peer (B) that it reaches through its own daemon (A), and only the signed
/// answer crosses the link. B counts it against the Mac key enrolled in its
/// `mac-approvers.json`, once, for that prompt and tool call; an unsigned
/// Allow is refused, a deny from any client counts, and a Mac removed from
/// the file (with the reload `host approvals rm` sends) allows nothing more.
/// The session's policy and mode stay as they were.
#[tokio::test]
async fn a_peer_counts_an_enrolled_macs_signed_one_time_allow_until_it_is_unenrolled() {
    use ring::signature::{ECDSA_P256_SHA256_FIXED_SIGNING, EcdsaKeyPair, KeyPair};
    let rng = ring::rand::SystemRandom::new();
    let pkcs8 = EcdsaKeyPair::generate_pkcs8(&ECDSA_P256_SHA256_FIXED_SIGNING, &rng).unwrap();
    let mac =
        EcdsaKeyPair::from_pkcs8(&ECDSA_P256_SHA256_FIXED_SIGNING, pkcs8.as_ref(), &rng).unwrap();
    let public: String = mac.public_key().as_ref().iter().map(|b| format!("{b:02x}")).collect();
    let home = std::env::temp_dir().join(format!("api-mac-file-{}", std::process::id()));
    let _ = std::fs::remove_dir_all(&home);
    std::fs::create_dir_all(&home).unwrap();
    let file = home.join(acpmux::hub::mac_approvers::FILE);
    let write = |macs: Value| {
        acpmux::config::write_atomic(&file, json!({"macs": macs}).to_string().as_bytes()).unwrap()
    };
    write(json!([{"id": "mac-1", "publicKey": public, "name": "Leo's Mac"}]));

    let b = hub(config(PermissionPolicy::Ask)).await;
    b.person.macs.open(file.clone());
    let (port, peer_token) = listen_with_peer_token(b.clone(), "macs").await;
    let mut cb = plain(b.clone()).await;
    let s = cb
        .call(
            method::SESSION_NEW,
            json!({"cwd": std::env::temp_dir(), "mcpServers": [], "_meta": {"acpmux": {"name": "mac"}}}),
        )
        .await
        .unwrap();
    let remote_id = s["sessionId"].as_str().unwrap().to_owned();
    let before = cb.call(method::MUX_INFO, json!({"sessionId": remote_id})).await.unwrap();
    let a = hub(config(PermissionPolicy::Ask)).await;
    a.add_peer("b", &format!("ws://127.0.0.1:{port}"), Some("tok".into()), Some(peer_token), true)
        .await
        .unwrap();
    let mut app = client(a.clone()).await;
    let mut relay = plain(a.clone()).await;
    app.call(method::MUX_ATTACH, json!({"sessionId": remote_id, "limit": 0})).await.unwrap();
    let ask = async |app: &mut C, text: &str, after: Option<&str>| {
        app.next += 1;
        let line = Message::request(
            app.next,
            method::SESSION_PROMPT,
            json!({"sessionId": remote_id, "prompt": [{"type": "text", "text": text}]}),
        );
        app.tx.send(line.to_line()).await.unwrap();
        app.wait(method::MUX_PERMISSION_PENDING, |p| {
            p["sessionId"] == remote_id && after.is_none_or(|a| p["permissionId"] != a)
        })
        .await
    };
    let pending = ask(&mut app, "ask: rm", None).await;
    let perm = pending["permissionId"].as_str().unwrap().to_owned();
    let nonce = pending["decisionNonce"].as_str().unwrap().to_owned();
    let instance = pending["personInstance"].as_str().unwrap().to_owned();
    let tool_call = pending["request"]["toolCall"]["toolCallId"].as_str().unwrap().to_owned();
    let exp =
        std::time::SystemTime::now().duration_since(std::time::UNIX_EPOCH).unwrap().as_secs() + 120;
    let respond = |perm: &str, nonce: &str, sig: &str| {
        json!({"sessionId": remote_id, "permissionId": perm, "optionId": "yes",
               "_meta": {"acpmux": {"decisionNonce": nonce,
                   "approverDecision": {"approver": "mac-1", "expiresAt": exp, "signature": sig}}}})
    };

    // The person on A, unsigned: refused on B (A holds no key of B's).
    let unsigned = json!({"sessionId": remote_id, "permissionId": perm, "optionId": "yes"});
    let e = app.call(method::MUX_PERMISSION_RESPOND, unsigned).await.unwrap_err();
    assert!(e.contains("approve this on the Mac app"), "{e}");
    // Signed for another tool call: refused.
    let other =
        mac_signature(&mac, &instance, "mac-1", &remote_id, &perm, "t9", "yes", &nonce, exp);
    let e = app.call(method::MUX_PERMISSION_RESPOND, respond(&perm, &nonce, &other)).await;
    assert!(e.unwrap_err().contains("approve this on the Mac app"));
    // The Mac's signature for this prompt and tool call: the allow counts.
    let good =
        mac_signature(&mac, &instance, "mac-1", &remote_id, &perm, &tool_call, "yes", &nonce, exp);
    app.call(method::MUX_PERMISSION_RESPOND, respond(&perm, &nonce, &good)).await.unwrap();
    let decided = app
        .wait(method::MUX_EVENT, |p| {
            p["kind"] == "permission_decision" && p["sessionId"] == remote_id
        })
        .await;
    assert_eq!(decided["msg"]["outcome"]["optionId"], "yes", "{decided}");

    // Replayed on the next prompt: refused (its nonce and permission are spent).
    let next = ask(&mut app, "ask: again", Some(&perm)).await;
    let perm2 = next["permissionId"].as_str().unwrap().to_owned();
    let nonce2 = next["decisionNonce"].as_str().unwrap().to_owned();
    let e = app.call(method::MUX_PERMISSION_RESPOND, respond(&perm2, &nonce, &good)).await;
    assert!(e.unwrap_err().contains("approve this on the Mac app"));

    // Unenrolled (`host approvals rm`: the file, then the reload): a fresh,
    // valid signature counts nothing; a deny from a client that is no person does.
    write(json!([]));
    b.person.macs.view(&json!({"reload": true}));
    let fresh = mac_signature(
        &mac, &instance, "mac-1", &remote_id, &perm2, &tool_call, "yes", &nonce2, exp,
    );
    let e = app.call(method::MUX_PERMISSION_RESPOND, respond(&perm2, &nonce2, &fresh)).await;
    assert!(e.unwrap_err().contains("approve this on the Mac app"));
    relay
        .call(
            method::MUX_PERMISSION_RESPOND,
            json!({"sessionId": remote_id, "permissionId": perm2, "optionId": "no"}),
        )
        .await
        .unwrap();
    let decided = app
        .wait(method::MUX_EVENT, |p| {
            p["kind"] == "permission_decision"
                && p["sessionId"] == remote_id
                && p["msg"]["permissionId"] == perm2
        })
        .await;
    assert_eq!(decided["msg"]["outcome"]["optionId"], "no", "{decided}");
    let after = cb.call(method::MUX_INFO, json!({"sessionId": remote_id})).await.unwrap();
    assert_eq!(after["policy"], before["policy"], "{after}");
    assert_eq!(after["modes"], before["modes"], "{after}");
    let _ = std::fs::remove_dir_all(&home);
}

/// Peer-route approvals, groups: the card's tool asks are answered as a group
/// (`_acpmux/permission_group_respond`). The person on A whose app gave this
/// Mac's key reads B's group with Allow once and Deny only; a group Allow once
/// signed by the Mac for every pending member resolves them all on B. An
/// unsigned allow, a missing member, a wrong nonce, a stale revision, an
/// expired or other-option signature, another Mac, an entry for something
/// else, Allow for the chat and an unenrolled Mac are refused (naming B) and
/// leave the members pending; the same proofs once the group resolved count
/// nothing.
#[tokio::test]
async fn a_peer_counts_an_enrolled_macs_signed_group_allow_for_every_pending_member() {
    use ring::signature::{ECDSA_P256_SHA256_FIXED_SIGNING, EcdsaKeyPair, KeyPair};
    let rng = ring::rand::SystemRandom::new();
    let new_key = || {
        let pkcs8 = EcdsaKeyPair::generate_pkcs8(&ECDSA_P256_SHA256_FIXED_SIGNING, &rng).unwrap();
        EcdsaKeyPair::from_pkcs8(&ECDSA_P256_SHA256_FIXED_SIGNING, pkcs8.as_ref(), &rng).unwrap()
    };
    let (mac, other_mac) = (new_key(), new_key());
    let hex = |k: &EcdsaKeyPair| -> String {
        k.public_key().as_ref().iter().map(|b| format!("{b:02x}")).collect()
    };
    let public = hex(&mac);
    let home = std::env::temp_dir().join(format!("api-mac-group-{}", std::process::id()));
    let _ = std::fs::remove_dir_all(&home);
    std::fs::create_dir_all(&home).unwrap();
    let file = home.join(acpmux::hub::mac_approvers::FILE);
    let write = |macs: Value| {
        acpmux::config::write_atomic(&file, json!({"macs": macs}).to_string().as_bytes()).unwrap()
    };
    let enrolled = json!([{"id": "mac-1", "publicKey": public, "name": "Leo's Mac"}]);
    write(enrolled.clone());

    let b = hub(config(PermissionPolicy::Ask)).await;
    b.person.macs.open(file.clone());
    let (port, peer_token) = listen_with_peer_token(b.clone(), "macgroup").await;
    let mut cb = plain(b.clone()).await;
    let s = cb
        .call(
            method::SESSION_NEW,
            json!({"cwd": std::env::temp_dir(), "mcpServers": [], "_meta": {"acpmux": {"name": "macg"}}}),
        )
        .await
        .unwrap();
    let remote_id = s["sessionId"].as_str().unwrap().to_owned();
    let a = hub(config(PermissionPolicy::Ask)).await;
    a.add_peer("b", &format!("ws://127.0.0.1:{port}"), Some("tok".into()), Some(peer_token), true)
        .await
        .unwrap();
    let mut app = client(a.clone()).await;
    app.call(method::MUX_ATTACH, json!({"sessionId": remote_id, "limit": 0})).await.unwrap();
    app.next += 1;
    let line = Message::request(
        app.next,
        method::SESSION_PROMPT,
        json!({"sessionId": remote_id, "prompt": [{"type": "text", "text": "permission-batch: parallel"}]}),
    );
    app.tx.send(line.to_line()).await.unwrap();
    let read = async |app: &mut C| {
        for _ in 0..500 {
            let r = app.call(method::MUX_PERMISSION_GROUPS, json!({"sessionId": remote_id})).await;
            let r = r.unwrap();
            let groups = r["groups"].as_array().cloned().unwrap_or_default();
            if let Some(g) = groups.iter().find(|g| g["state"] == "pending") {
                return json!({"read": r, "group": g});
            }
            tokio::time::sleep(Duration::from_millis(20)).await;
        }
        panic!("no pending group");
    };
    // Without this Mac's key on A, the read refuses allows as before.
    let r = read(&mut app).await;
    assert_eq!(r["read"]["allowRefused"], "permission.person_required", "{r}");
    // The app gives this Mac's key: Allow once and Deny, no Allow for the chat.
    app.call("_acpmux/mac_approver_set", json!({"id": "mac-1", "publicKey": public, "name": "M"}))
        .await
        .unwrap();
    let r = read(&mut app).await;
    assert!(r["read"].get("allowRefused").is_none(), "{r}");
    assert_eq!(r["read"]["macAllowOnce"], true, "{r}");
    let group = r["group"].clone();
    assert_eq!(group["decisions"], json!(["allow_once", "deny"]), "{group}");
    assert_eq!(group["items"].as_array().unwrap().len(), 3, "{group}");
    let info = cb.call(method::MUX_INFO, json!({"sessionId": remote_id})).await.unwrap();
    let members: Vec<(String, String, String)> = info["pending"]
        .as_array()
        .unwrap()
        .iter()
        .map(|p| {
            let s = |v: &Value| v.as_str().unwrap().to_owned();
            (
                s(&p["permissionId"]),
                s(&p["decisionNonce"]),
                s(&p["request"]["toolCall"]["toolCallId"]),
            )
        })
        .collect();
    assert_eq!(members.len(), 3, "{info}");
    let instance = b.person.instance().to_owned();
    let now = std::time::SystemTime::now().duration_since(std::time::UNIX_EPOCH).unwrap().as_secs();
    let exp = now + 120;
    let sign = |k: &EcdsaKeyPair,
                approver: &str,
                perm: &str,
                call: &str,
                option: &str,
                nonce: &str,
                exp: u64| {
        let sig = mac_signature(k, &instance, approver, &remote_id, perm, call, option, nonce, exp);
        json!({"decisionNonce": nonce,
               "approverDecision": {"approver": approver, "expiresAt": exp, "signature": sig}})
    };
    let good = |exclude: Option<usize>| -> serde_json::Map<String, Value> {
        members
            .iter()
            .enumerate()
            .filter(|(i, _)| Some(*i) != exclude)
            .map(|(_, (perm, nonce, call))| {
                (perm.clone(), sign(&mac, "mac-1", perm, call, &format!("yes-{call}"), nonce, exp))
            })
            .collect()
    };
    let n = std::cell::Cell::new(0);
    let answer = |decision: &str,
                  revision: &Value,
                  decisions: Option<serde_json::Map<String, Value>>| {
        n.set(n.get() + 1);
        let mut body = json!({"sessionId": remote_id, "groupId": group["groupId"], "revision": revision,
                              "decisionKey": format!("k-{}", n.get()), "decision": decision});
        if let Some(d) = decisions {
            body["_meta"] = json!({"acpmux": {"approverDecisions": d}});
        }
        body
    };
    let rev = group["revision"].clone();
    let (p0, nonce0, call0) = members[0].clone();
    let mut refused = vec![("unsigned", answer("allow_once", &rev, None))];
    refused.push(("a member missing", answer("allow_once", &rev, Some(good(Some(1))))));
    let mut wrong_nonce = good(None);
    wrong_nonce[&p0] =
        sign(&mac, "mac-1", &p0, &call0, &format!("yes-{call0}"), &members[1].1, exp);
    refused.push(("a wrong nonce", answer("allow_once", &rev, Some(wrong_nonce))));
    let stale = json!(rev.as_u64().unwrap() - 1);
    refused.push(("a stale revision", answer("allow_once", &stale, Some(good(None)))));
    let mut expired = good(None);
    expired[&p0] = sign(&mac, "mac-1", &p0, &call0, &format!("yes-{call0}"), &nonce0, now - 5);
    refused.push(("an expired signature", answer("allow_once", &rev, Some(expired))));
    let mut other_option = good(None);
    other_option[&p0] = sign(&mac, "mac-1", &p0, &call0, &format!("no-{call0}"), &nonce0, exp);
    refused.push(("another option", answer("allow_once", &rev, Some(other_option))));
    let mut other = good(None);
    other[&p0] = sign(&other_mac, "mac-2", &p0, &call0, &format!("yes-{call0}"), &nonce0, exp);
    refused.push(("a Mac not enrolled", answer("allow_once", &rev, Some(other))));
    let mut extra = good(None);
    extra.insert("not-a-member".into(), extra[&p0].clone());
    refused.push(("an entry for another permission", answer("allow_once", &rev, Some(extra))));
    refused.push(("allow for the chat", answer("allow_chat", &rev, Some(good(None)))));
    for (what, body) in refused {
        let e = app.raw(method::MUX_PERMISSION_GROUP_RESPOND, body).await;
        assert_eq!(e["error"]["data"]["reason"], "permission.person_required", "{what}: {e}");
        assert_eq!(e["error"]["data"]["peer"], "b", "{what}: {e}");
    }
    // Unenrolled (`host approvals rm`): the Mac's good proofs count nothing.
    write(json!([]));
    b.person.macs.view(&json!({"reload": true}));
    let e = app
        .raw(method::MUX_PERMISSION_GROUP_RESPOND, answer("allow_once", &rev, Some(good(None))))
        .await;
    assert_eq!(e["error"]["data"]["reason"], "permission.person_required", "unenrolled: {e}");
    write(enrolled);
    b.person.macs.view(&json!({"reload": true}));
    // Every refusal left every member pending at the same revision.
    let on_b =
        cb.call(method::MUX_PERMISSION_GROUPS, json!({"sessionId": remote_id})).await.unwrap();
    let still = on_b["groups"]
        .as_array()
        .unwrap()
        .iter()
        .find(|g| g["groupId"] == group["groupId"])
        .unwrap();
    assert_eq!(still["state"], "pending", "{still}");
    assert_eq!(still["revision"], rev, "{still}");

    // Signed for every member: the group resolves on B and each tool call goes on.
    let proofs = good(None);
    let r = app
        .call(
            method::MUX_PERMISSION_GROUP_RESPOND,
            answer("allow_once", &rev, Some(proofs.clone())),
        )
        .await
        .unwrap();
    assert_eq!(r["group"]["state"], "resolved", "{r}");
    let mut chosen = Vec::new();
    for _ in 0..500 {
        let events = cb
            .call(method::MUX_EVENTS, json!({"sessionId": remote_id, "limit": 500}))
            .await
            .unwrap();
        chosen = events["events"]
            .as_array()
            .unwrap()
            .iter()
            .filter(|e| e["kind"] == "permission_decision")
            .map(|e| e["msg"]["outcome"]["optionId"].as_str().unwrap_or("").to_owned())
            .collect();
        if chosen.len() == 3 {
            break;
        }
        tokio::time::sleep(Duration::from_millis(20)).await;
    }
    let mut want: Vec<String> = members.iter().map(|(_, _, c)| format!("yes-{c}")).collect();
    chosen.sort();
    want.sort();
    assert_eq!(chosen, want);
    // The same proofs again, under a new key: nothing is pending, nothing counts.
    let e = app
        .raw(method::MUX_PERMISSION_GROUP_RESPOND, answer("allow_once", &rev, Some(proofs)))
        .await;
    assert_eq!(e["error"]["data"]["reason"], "permission.person_required", "replay: {e}");
    let _ = std::fs::remove_dir_all(&home);
}

/// cx-0q7o slice 2b: every answer for a peer's prompt goes to the peer,
/// which is the only one that decides its prompts: a client that is not the
/// person here may deny (as on the peer itself). A forwarded answer carries a
/// hop count, and one past the limit is refused, so two daemons that each
/// think the other has the session cannot pass it back and forth.
#[tokio::test]
async fn every_answer_for_a_peers_prompt_goes_to_the_peer_within_a_hop_limit() {
    let b = hub(config(PermissionPolicy::Ask)).await;
    let (port, peer_token) = listen_with_peer_token(b.clone(), "deny").await;
    let mut cb = plain(b.clone()).await;
    let s = cb
        .call(
            method::SESSION_NEW,
            json!({"cwd": std::env::temp_dir(), "mcpServers": [], "_meta": {"acpmux": {"name": "deny"}}}),
        )
        .await
        .unwrap();
    let remote_id = s["sessionId"].as_str().unwrap().to_owned();
    let a = hub(config(PermissionPolicy::Ask)).await;
    a.add_peer("b", &format!("ws://127.0.0.1:{port}"), Some("tok".into()), Some(peer_token), true)
        .await
        .unwrap();
    let mut app = client(a.clone()).await;
    let mut relay = plain(a.clone()).await;
    app.call(method::MUX_ATTACH, json!({"sessionId": remote_id, "limit": 0})).await.unwrap();
    app.next += 1;
    let prompt_id = app.next;
    app.tx
        .send(
            Message::request(
                prompt_id,
                method::SESSION_PROMPT,
                json!({"sessionId": remote_id, "prompt": [{"type": "text", "text": "ask: rm"}]}),
            )
            .to_line(),
        )
        .await
        .unwrap();
    let pending = app.wait(method::MUX_PERMISSION_PENDING, |p| p["sessionId"] == remote_id).await;
    let perm = pending["permissionId"].as_str().unwrap().to_owned();

    let e = relay
        .call(
            method::MUX_PERMISSION_RESPOND,
            json!({"sessionId": remote_id, "permissionId": perm, "optionId": "no",
                   "_meta": {"acpmux": {"peerHops": 8}}}),
        )
        .await
        .unwrap_err();
    assert!(e.contains("hops"), "{e}");
    relay
        .call(
            method::MUX_PERMISSION_RESPOND,
            json!({"sessionId": remote_id, "permissionId": perm, "optionId": "no"}),
        )
        .await
        .unwrap();
    let decided = app
        .wait(method::MUX_EVENT, |p| {
            p["kind"] == "permission_decision" && p["sessionId"] == remote_id
        })
        .await;
    assert_eq!(decided["msg"]["outcome"]["optionId"], "no", "{decided}");
}

/// A pending prompt that only the person may allow reaches every app that
/// watches the session, also through a peer: a watcher on A that never
/// attached B's session gets `_acpmux/permission_pending` with B's decision
/// nonce and run, so A's app can show it and notify. An allow from a
/// connection that is not the person, without B's proof, is refused on B
/// and the prompt stays pending; B's proof counts.
#[tokio::test]
async fn peered_watcher_sees_a_pending_prompt_and_only_the_persons_proof_allows_it() {
    const B_KEY: &str = "fedcba9876543210fedcba9876543210fedcba9876543210fedcba9876543210";
    let b = hub(config(PermissionPolicy::Ask)).await;
    b.person.install_spawn_key(B_KEY).unwrap();
    let (port, peer_token) = listen_with_peer_token(b.clone(), "watchpend").await;
    let mut cb = plain(b.clone()).await;
    let s = cb
        .call(
            method::SESSION_NEW,
            json!({"cwd": std::env::temp_dir(), "mcpServers": [], "_meta": {"acpmux": {"name": "far"}}}),
        )
        .await
        .unwrap();
    let remote_id = s["sessionId"].as_str().unwrap().to_owned();
    cb.call(method::MUX_ATTACH, json!({"sessionId": remote_id, "limit": 0})).await.unwrap();
    let a = hub(config(PermissionPolicy::Ask)).await;
    a.add_peer("b", &format!("ws://127.0.0.1:{port}"), Some("tok".into()), Some(peer_token), true)
        .await
        .unwrap();
    // A's watcher: watches everything, attaches nothing, is not the person.
    let mut watcher = plain(a.clone()).await;
    watcher.call(method::MUX_WATCH, json!({"enabled": true})).await.unwrap();

    // The prompt is raised on B by B's own client.
    cb.next += 1;
    let prompt_id = cb.next;
    cb.tx
        .send(
            Message::request(
                prompt_id,
                method::SESSION_PROMPT,
                json!({"sessionId": remote_id, "prompt": [{"type": "text", "text": "ask: deploy"}]}),
            )
            .to_line(),
        )
        .await
        .unwrap();
    let pending =
        watcher.wait(method::MUX_PERMISSION_PENDING, |p| p["sessionId"] == remote_id).await;
    let perm = pending["permissionId"].as_str().expect("the prompt's id").to_owned();
    let nonce = pending["decisionNonce"].as_str().expect("B's decision nonce").to_owned();
    let instance = pending["personInstance"].as_str().expect("B's daemon run").to_owned();
    assert_eq!(pending["peer"], "b", "{pending}");
    assert_eq!(pending["request"]["toolCall"]["title"], "deploy", "{pending}");

    // Not the person, no proof: refused on B; still pending there.
    let allow = |meta: Value| {
        json!({"sessionId": remote_id, "permissionId": perm, "optionId": "yes",
               "_meta": {"acpmux": meta}})
    };
    let e = watcher.call(method::MUX_PERMISSION_RESPOND, allow(json!({}))).await.unwrap_err();
    assert!(e.contains("approve this on the Mac app"), "{e}");
    let info = cb.call(method::MUX_INFO, json!({"sessionId": remote_id})).await.unwrap();
    assert_eq!(info["pending"][0]["permissionId"], perm.as_str(), "{info}");

    // The person's proof (made by the app that holds B's key) counts.
    let good =
        acpmux::hub::person::decision_proof(B_KEY, &instance, &remote_id, &perm, "yes", &nonce)
            .unwrap();
    watcher
        .call(
            method::MUX_PERMISSION_RESPOND,
            allow(json!({"decisionNonce": nonce, "personDecision": good})),
        )
        .await
        .unwrap();
    let decided = cb
        .wait(method::MUX_EVENT, |p| {
            p["kind"] == "permission_decision" && p["sessionId"] == remote_id
        })
        .await;
    assert_eq!(decided["msg"]["outcome"]["optionId"], "yes", "{decided}");
}

/// A peer's notices name its session as its list row does: a watcher on A gets the peer's
/// `_acpmux/permission_pending` and `_acpmux/session_changed` with `qualifiedSessionId` equal to
/// the row's (`peer/id`), beside the raw `sessionId` and `peer`, so an app that found the prompt
/// by the row's qualified id matches the live notice and its withdrawal to it.
#[tokio::test]
async fn a_peer_sessions_notices_carry_its_rows_qualified_id() {
    let b = hub(config(PermissionPolicy::Ask)).await;
    let (port, peer_token) = listen_with_peer_token(b.clone(), "noticeqid").await;
    let mut cb = plain(b.clone()).await;
    let s = cb
        .call(
            method::SESSION_NEW,
            json!({"cwd": std::env::temp_dir(), "mcpServers": [], "_meta": {"acpmux": {"name": "far-qid"}}}),
        )
        .await
        .unwrap();
    let remote_id = s["sessionId"].as_str().unwrap().to_owned();
    cb.call(method::MUX_ATTACH, json!({"sessionId": remote_id, "limit": 0})).await.unwrap();
    let a = hub(config(PermissionPolicy::Ask)).await;
    a.add_peer("b", &format!("ws://127.0.0.1:{port}"), Some("tok".into()), Some(peer_token), true)
        .await
        .unwrap();
    let mut watcher = plain(a.clone()).await;
    let listed = watcher.call(method::MUX_SESSIONS, json!({})).await.unwrap();
    let row = listed["sessions"]
        .as_array()
        .unwrap()
        .iter()
        .find(|r| r["sessionId"] == remote_id.as_str() && r["peer"] == "b")
        .cloned()
        .unwrap_or_else(|| panic!("B's session is not listed on A: {listed}"));
    let qualified = row["qualifiedSessionId"].as_str().expect("the row's qualified id").to_owned();
    assert_eq!(qualified, format!("b/{remote_id}"), "{row}");
    watcher.call(method::MUX_WATCH, json!({"enabled": true})).await.unwrap();

    cb.next += 1;
    let prompt_id = cb.next;
    cb.tx
        .send(
            Message::request(
                prompt_id,
                method::SESSION_PROMPT,
                json!({"sessionId": remote_id, "prompt": [{"type": "text", "text": "ask: deploy"}]}),
            )
            .to_line(),
        )
        .await
        .unwrap();
    let pending =
        watcher.wait(method::MUX_PERMISSION_PENDING, |p| p["sessionId"] == remote_id).await;
    assert_eq!(pending["peer"], "b", "{pending}");
    assert_eq!(pending["sessionId"], remote_id.as_str(), "the raw id stays: {pending}");
    assert_eq!(pending["qualifiedSessionId"], qualified.as_str(), "{pending}");
    let perm = pending["permissionId"].as_str().expect("the prompt's id").to_owned();

    // Answered on B: A's watcher hears the peer's row change, under the same qualified id.
    cb.call(
        method::MUX_PERMISSION_RESPOND,
        json!({"sessionId": remote_id, "permissionId": perm, "optionId": "no"}),
    )
    .await
    .unwrap();
    let changed = watcher
        .wait(method::MUX_SESSION_CHANGED, |p| {
            p["sessionId"] == remote_id && p["kind"] == "permission_decision"
        })
        .await;
    assert_eq!(changed["peer"], "b", "{changed}");
    assert_eq!(changed["qualifiedSessionId"], qualified.as_str(), "{changed}");
    assert_eq!(changed["session"]["qualifiedSessionId"], qualified.as_str(), "{changed}");
}

/// A peer's chat attached on A by its row's id (`attached_by_row`): B's and A's hubs and
/// clients, the chat's raw id on B and its row's `qualifiedSessionId` on A.
struct AttachedPeerChat {
    _hubs: (Arc<Hub>, Arc<Hub>),
    cb: C,
    ca: C,
    remote_id: String,
    qualified: String,
}

impl AttachedPeerChat {
    /// B's prompt `text` in its chat, sent without waiting for its turn (`_meta` as given).
    async fn prompt_on_b(&mut self, text: &str, meta: Value) {
        self.cb.next += 1;
        let params = json!({"sessionId": self.remote_id, "prompt": [{"type": "text", "text": text}], "_meta": meta});
        self.cb
            .tx
            .send(Message::request(self.cb.next, method::SESSION_PROMPT, params).to_line())
            .await
            .unwrap();
    }
}

/// B's chat as A lists it, attached by a client of A under the row's `qualifiedSessionId`
/// (`attach`: the attach's other params, `eventStream` for one).
async fn attached_by_row(tag: &str, attach: Value) -> AttachedPeerChat {
    let b = hub(config(PermissionPolicy::Ask)).await;
    let (port, peer_token) = listen_with_peer_token(b.clone(), tag).await;
    let mut cb = plain(b.clone()).await;
    let s = cb
        .call(
            method::SESSION_NEW,
            json!({"cwd": std::env::temp_dir(), "mcpServers": [], "_meta": {"acpmux": {"name": tag}}}),
        )
        .await
        .unwrap();
    let remote_id = s["sessionId"].as_str().unwrap().to_owned();
    let a = hub(config(PermissionPolicy::Ask)).await;
    a.add_peer("b", &format!("ws://127.0.0.1:{port}"), Some("tok".into()), Some(peer_token), true)
        .await
        .unwrap();
    let mut ca = plain(a.clone()).await;
    let listed = ca.call(method::MUX_SESSIONS, json!({})).await.unwrap();
    let row = listed["sessions"]
        .as_array()
        .unwrap()
        .iter()
        .find(|r| r["sessionId"] == remote_id.as_str() && r["peer"] == "b")
        .cloned()
        .unwrap_or_else(|| panic!("B's session is not listed on A: {listed}"));
    let qualified = row["qualifiedSessionId"].as_str().expect("the row's qualified id").to_owned();
    assert_eq!(qualified, format!("b/{remote_id}"), "{row}");
    let mut params = json!({"sessionId": qualified, "limit": 0});
    for (k, v) in attach.as_object().unwrap() {
        params[k] = v.clone();
    }
    ca.call(method::MUX_ATTACH, params).await.unwrap();
    AttachedPeerChat { _hubs: (a, b), cb, ca, remote_id, qualified }
}

/// An event stream attached on A hears the peer chat's `_acpmux/event`s under the row's
/// `qualifiedSessionId`, beside the raw `sessionId` and `peer`.
#[tokio::test]
async fn an_attached_event_stream_hears_a_peer_chats_events_under_its_rows_qualified_id() {
    let mut chat = attached_by_row("qid-event", json!({"eventStream": true})).await;
    chat.prompt_on_b("hello", json!({})).await;
    let end = chat.ca.wait(method::MUX_EVENT, |p| p["kind"] == "turn_end").await;
    assert_eq!(end["sessionId"], chat.remote_id.as_str(), "the raw id stays: {end}");
    assert_eq!(end["peer"], "b", "{end}");
    assert_eq!(end["qualifiedSessionId"], chat.qualified.as_str(), "{end}");
}

/// A plain attachment on A hears the peer chat's `session/update`s under the row's
/// `qualifiedSessionId`.
#[tokio::test]
async fn an_attached_client_hears_a_peer_chats_session_updates_under_its_rows_qualified_id() {
    let mut chat = attached_by_row("qid-update", json!({})).await;
    chat.prompt_on_b("hello", json!({})).await;
    let update = chat
        .ca
        .wait(method::SESSION_UPDATE, |p| p["update"]["sessionUpdate"] == "agent_message_chunk")
        .await;
    assert_eq!(update["sessionId"], chat.remote_id.as_str(), "the raw id stays: {update}");
    assert_eq!(update["peer"], "b", "{update}");
    assert_eq!(update["qualifiedSessionId"], chat.qualified.as_str(), "{update}");
}

/// A plain attachment on A hears a message to the peer chat (`_acpmux/message`) under the row's
/// `qualifiedSessionId`.
#[tokio::test]
async fn an_attached_client_hears_a_peer_chats_messages_under_its_rows_qualified_id() {
    let mut chat = attached_by_row("qid-message", json!({})).await;
    let to = format!("acp:{}", chat.remote_id);
    let meta = json!({"acpmux": {"promptId": "p-qid", "provenance": {
        "kind": "agent_message", "from": "acp:qid-sender", "fromName": "qid-sender", "to": to,
        "msgId": "m-qid", "threadId": "t-qid"}}});
    chat.prompt_on_b("hello", meta).await;
    let message = chat.ca.wait(method::MUX_MESSAGE, |p| p["messageId"] == "m-qid").await;
    assert_eq!(message["sessionId"], chat.remote_id.as_str(), "the raw id stays: {message}");
    assert_eq!(message["peer"], "b", "{message}");
    assert_eq!(message["qualifiedSessionId"], chat.qualified.as_str(), "{message}");
}

/// A plain attachment on A hears the peer chat's prompt (`_acpmux/permission_pending`, `via`
/// `attach`) under the row's `qualifiedSessionId`, so an app matches it to the row it found.
#[tokio::test]
async fn an_attached_client_hears_a_peer_chats_prompt_under_its_rows_qualified_id() {
    let mut chat = attached_by_row("qid-pending", json!({})).await;
    chat.prompt_on_b("ask: deploy", json!({})).await;
    let pending = chat.ca.wait(method::MUX_PERMISSION_PENDING, |p| p["via"] == "attach").await;
    assert_eq!(pending["sessionId"], chat.remote_id.as_str(), "the raw id stays: {pending}");
    assert_eq!(pending["peer"], "b", "{pending}");
    assert_eq!(pending["qualifiedSessionId"], chat.qualified.as_str(), "{pending}");
    let perm = pending["permissionId"].as_str().expect("the prompt's id").to_owned();
    chat.cb
        .call(
            method::MUX_PERMISSION_RESPOND,
            json!({"sessionId": chat.remote_id, "permissionId": perm, "optionId": "no"}),
        )
        .await
        .unwrap();
}

/// Prompt bookmarks of a peer's chat live on the daemon that owns it: A forwards both
/// `_acpmux/bookmark_set` and `_acpmux/bookmark_get` to B, which checks the seq in its own log.
#[tokio::test]
async fn a_peer_sessions_bookmarks_are_kept_by_the_daemon_that_owns_it() {
    let b = hub(config(PermissionPolicy::ApproveAll)).await;
    let (port, peer_token) = listen_with_peer_token(b.clone(), "marks").await;
    let mut cb = client(b.clone()).await;
    let s = cb.call(method::SESSION_NEW, json!({"cwd": std::env::temp_dir(), "mcpServers": [], "_meta": {"acpmux": {"name": "marked"}}})).await.unwrap();
    let remote_id = s["sessionId"].as_str().unwrap().to_owned();
    let prompt = json!({"sessionId": remote_id, "prompt": [{"type": "text", "text": "hi"}]});
    cb.call(method::SESSION_PROMPT, prompt).await.unwrap();
    let page = cb.call(method::MUX_EVENTS, json!({"sessionId": remote_id, "limit": 5000})).await;
    let page = page.unwrap();
    let events = page["events"].as_array().unwrap();
    let seq_of = |kind: &str| events.iter().find(|e| e["kind"] == kind).unwrap()["seq"].clone();
    let prompt_seq = seq_of("user_message");
    // Neither a prompt nor an answer (a turn's `turn_result`), which a Pin also marks.
    let other_seq =
        events.iter().find(|e| e["kind"] != "user_message" && e["kind"] != "turn_result").unwrap()
            ["seq"]
            .clone();

    let a = hub(config(PermissionPolicy::ApproveAll)).await;
    a.add_peer("b", &format!("ws://127.0.0.1:{port}"), Some("tok".into()), Some(peer_token), true)
        .await
        .unwrap();
    let mut ca = client(a.clone()).await;
    let refused = ca
        .call(
            "_acpmux/bookmark_set",
            json!({"sessionId": remote_id, "seq": other_seq, "bookmarked": true}),
        )
        .await;
    assert!(refused.as_ref().is_err_and(|e| e.contains("not a prompt")), "{refused:?}");
    let set = ca
        .call(
            "_acpmux/bookmark_set",
            json!({"sessionId": remote_id, "seq": prompt_seq, "bookmarked": true}),
        )
        .await
        .unwrap();
    assert_eq!(set["peer"], "b", "{set}");
    assert_eq!(set["bookmarks"], json!([prompt_seq]), "{set}");
    let got = ca.call("_acpmux/bookmark_get", json!({"sessionId": remote_id})).await.unwrap();
    assert_eq!(got["peer"], "b", "{got}");
    assert_eq!(got["bookmarks"], json!([prompt_seq]), "{got}");
    // B holds it, in its own session.
    let on_b = cb.call("_acpmux/bookmark_get", json!({"sessionId": remote_id})).await.unwrap();
    assert_eq!(on_b["bookmarks"], json!([prompt_seq]), "{on_b}");
    assert!(on_b.get("peer").is_none(), "{on_b}");
}

/// A secret method for a chat on a peer is refused on this daemon with the way that machine gets a
/// value (a delivery to its file), and nothing reaches the peer: no value, no ref, no card.
#[tokio::test]
async fn a_secret_for_a_peer_chat_is_refused_here_and_never_reaches_the_peer() {
    let b = hub(config(PermissionPolicy::ApproveAll)).await;
    let (port, peer_token) = listen_with_peer_token(b.clone(), "secrets").await;
    let mut cb = client(b.clone()).await;
    let s = cb.call(method::SESSION_NEW, json!({"cwd": std::env::temp_dir(), "mcpServers": [], "_meta": {"acpmux": {"name": "vaulted"}}})).await.unwrap();
    let remote_id = s["sessionId"].as_str().unwrap().to_owned();

    let a = hub(config(PermissionPolicy::ApproveAll)).await;
    a.add_peer("b", &format!("ws://127.0.0.1:{port}"), Some("tok".into()), Some(peer_token), true)
        .await
        .unwrap();
    let mut ca = client(a.clone()).await;
    for (m, p) in [
        (
            "_acpmux/secret_submit",
            json!({"sessionId": remote_id, "secretId": "s1", "value": "sk-live-123"}),
        ),
        (
            "_acpmux/secret_run",
            json!({"sessionId": remote_id, "secretRef": "secret_x", "env": "API_KEY", "argv": ["true"]}),
        ),
        (
            "_acpmux/secret_request",
            json!({"sessionId": remote_id, "name": "API_KEY", "reason": "deploy"}),
        ),
    ] {
        let refused = ca.call(m, p).await;
        assert!(
            refused.as_ref().is_err_and(|e| e.contains("runs on b")
                && e.contains("cmux cloud deliver-secrets --target machine:b --names NAME")
                && !e.contains("sk-live-123")),
            "{m}: {refused:?}"
        );
    }
    // B never heard of it: its chat holds no secret record.
    let page =
        cb.call(method::MUX_EVENTS, json!({"sessionId": remote_id, "limit": 5000})).await.unwrap();
    let events = page["events"].as_array().unwrap();
    assert!(
        events.iter().all(|e| !e["kind"].as_str().unwrap_or("").starts_with("secret_")),
        "{page}"
    );
}

/// A TCP relay in front of `port` that counts the bytes each way: what
/// crosses the peer link between two daemons. Returns its port and the
/// counters (toward the client, toward the server).
async fn counting_relay(
    port: u16,
) -> (u16, Arc<std::sync::atomic::AtomicU64>, Arc<std::sync::atomic::AtomicU64>) {
    use std::sync::atomic::{AtomicU64, Ordering};
    use tokio::io::{AsyncReadExt, AsyncWriteExt};
    let down = Arc::new(AtomicU64::new(0));
    let up = Arc::new(AtomicU64::new(0));
    let l = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
    let relay_port = l.local_addr().unwrap().port();
    let (d, u) = (down.clone(), up.clone());
    tokio::spawn(async move {
        while let Ok((client, _)) = l.accept().await {
            let Ok(server) = tokio::net::TcpStream::connect(("127.0.0.1", port)).await else {
                continue;
            };
            let (mut cr, mut cw) = client.into_split();
            let (mut sr, mut sw) = server.into_split();
            let (d, u) = (d.clone(), u.clone());
            tokio::spawn(async move {
                let mut buf = vec![0u8; 64 * 1024];
                while let Ok(n) = sr.read(&mut buf).await {
                    if n == 0 || cw.write_all(&buf[..n]).await.is_err() {
                        break;
                    }
                    d.fetch_add(n as u64, Ordering::SeqCst);
                }
            });
            tokio::spawn(async move {
                let mut buf = vec![0u8; 64 * 1024];
                while let Ok(n) = cr.read(&mut buf).await {
                    if n == 0 || sw.write_all(&buf[..n]).await.is_err() {
                        break;
                    }
                    u.fetch_add(n as u64, Ordering::SeqCst);
                }
            });
        }
    });
    (relay_port, down, up)
}

/// Opening a long chat that lives on a peer daemon (cmux server, a remote
/// over ssh) stays within the same payload budget as a local one (cx-2lv1k):
/// the local daemon forwards the pane's `maxBytes` to the owning daemon, so a
/// 5000-turn chat with 4 KB tool outputs crosses the peer link as one page of
/// at most 160 KiB that ends on the newest record. An older page asked with
/// `beforeSeq` is forwarded the same way. Bytes are counted on the link itself.
#[tokio::test]
async fn opening_a_long_peer_chat_stays_within_its_payload_budget_on_the_link() {
    use acpmux::store::EventRecord;
    use std::sync::atomic::Ordering;
    let dir = std::env::temp_dir().join(format!("acpmux-peer-budget-{}", uuid::Uuid::now_v7()));
    let mut cfg = config(PermissionPolicy::ApproveAll);
    cfg.store.mode = StoreMode::Local;
    cfg.store.segment_bytes = 8 * 1024 * 1024;

    // B owns a chat of 5000 turns, written straight into its store.
    let b = Hub::new(cfg.clone(), acpmux::store::open(&cfg.store, &dir).unwrap());
    let mut cb = client(b.clone()).await;
    let s = cb.call(method::SESSION_NEW, json!({"cwd": std::env::temp_dir(), "mcpServers": [], "_meta": {"acpmux": {"name": "long"}}})).await.unwrap();
    let id = s["sessionId"].as_str().unwrap().to_owned();
    let mut seq = b.resolve("long").unwrap().meta().last_seq;
    b.shutdown_all().await;
    drop(cb);
    drop(b);
    let store = acpmux::store::open(&cfg.store, &dir).unwrap();
    let output = "x".repeat(4000);
    let mut append = |dir: &str, kind: &str, msg: Value| {
        seq += 1;
        store
            .append(
                &id,
                &EventRecord {
                    seq,
                    at: seq,
                    dir: dir.into(),
                    kind: kind.into(),
                    msg,
                    host_seq: None,
                },
            )
            .unwrap();
    };
    let update = |body: Value| json!({"jsonrpc": "2.0", "method": "session/update", "params": {"sessionId": "agent-1", "update": body}});
    for turn in 0..5000 {
        append("mux", "user_message", json!({"text": format!("Question {turn}")}));
        append("mux", "turn_started", json!({}));
        let call = format!("call-{turn}");
        append(
            "in",
            "tool_call",
            update(json!({"sessionUpdate": "tool_call", "toolCallId": call,
            "title": "cat build.log", "kind": "read", "status": "in_progress"})),
        );
        append(
            "in",
            "tool_call_update",
            update(json!({"sessionUpdate": "tool_call_update",
            "toolCallId": call, "status": "completed",
            "content": [{"type": "content", "content": {"type": "text", "text": output}}]})),
        );
        append(
            "in",
            "agent_message_chunk",
            update(json!({"sessionUpdate": "agent_message_chunk",
            "content": {"type": "text", "text": format!("Answer {turn}")}})),
        );
        append("mux", "turn_result", json!({"status": "completed"}));
    }
    let last = seq;
    let b = Hub::new(cfg.clone(), store);
    let _ = b.person.install_spawn_key(PERSON_KEY);
    let (port, peer_token) = listen_with_peer_token(b.clone(), "budget").await;
    let (relay, down, up) = counting_relay(port).await;

    // A reaches B through the counting relay.
    let a = hub(config(PermissionPolicy::ApproveAll)).await;
    a.add_peer("b", &format!("ws://127.0.0.1:{relay}"), Some("tok".into()), Some(peer_token), true)
        .await
        .unwrap();
    let mut ca = client(a.clone()).await;
    let kinds = json!([
        "transcript",
        "available_commands_update",
        "usage_update",
        "config_option_update",
        "secret_request",
        "secret_decision"
    ]);

    let before = down.load(Ordering::SeqCst);
    let att = ca
        .call(
            method::MUX_ATTACH,
            json!({"session": "b/long", "limit": 400, "maxBytes": 128 * 1024,
                "eventStream": true, "kinds": kinds}),
        )
        .await
        .unwrap();
    let link = down.load(Ordering::SeqCst) - before;
    let wire = serde_json::to_string(&att).unwrap().len();
    eprintln!(
        "peer open: {link} bytes on the link, {wire} bytes to the client, {} records, {} bytes on the link in all",
        att["events"].as_array().unwrap().len(),
        down.load(Ordering::SeqCst) + up.load(Ordering::SeqCst)
    );
    assert_eq!(att["peer"], "b");
    assert!(link <= 160 * 1024, "opening sent {} KiB over the peer link", link / 1024);
    assert!(wire <= 160 * 1024, "opening sent {} KiB to the client", wire / 1024);
    let events = att["events"].as_array().unwrap();
    assert_eq!(events.last().unwrap()["seq"], last, "the page ends on the latest record");
    assert!(events.len() >= 6, "the page holds at least the last turn: {}", events.len());
    assert_eq!(att["hasMore"], true);
    // Linking and opening never pull the history: it is about 25 MB.
    assert!(
        down.load(Ordering::SeqCst) <= 512 * 1024,
        "the link carried {} KiB in all",
        down.load(Ordering::SeqCst) / 1024
    );

    // Scrolling up: beforeSeq and maxBytes reach B too.
    let first = events[0]["seq"].as_u64().unwrap();
    let before = down.load(Ordering::SeqCst);
    let older = ca
        .call(
            method::MUX_EVENTS,
            json!({"session": "b/long", "beforeSeq": first, "limit": 400,
                "maxBytes": 64 * 1024, "kinds": kinds}),
        )
        .await
        .unwrap();
    let link = down.load(Ordering::SeqCst) - before;
    let seqs: Vec<u64> =
        older["events"].as_array().unwrap().iter().map(|e| e["seq"].as_u64().unwrap()).collect();
    assert!(!seqs.is_empty(), "an older page has records");
    // Dropping beforeSeq would page from the start of the chat instead.
    assert!(
        *seqs.last().unwrap() + 6 >= first,
        "the older page ends just before {first}: {:?}",
        &seqs[seqs.len().saturating_sub(3)..]
    );
    assert!(
        seqs.iter().all(|s| *s < first),
        "the older page holds only records before {first}: {:?}",
        &seqs[seqs.len().saturating_sub(3)..]
    );
    assert!(link <= 80 * 1024, "an older page sent {} KiB over the peer link", link / 1024);
    assert_eq!(older["hasMore"], true);
    let _ = std::fs::remove_dir_all(&dir);
}

/// No message on a peer link is larger than one frame every acpmux reads (31 MiB). At
/// 2026-10-21 06:23Z a 32.8 MB reply from huge-blue reset cosmic-gray's link with its 29 chats:
/// a history read with no `maxBytes`, 5000 records of a chat with long tool outputs. Here a
/// 33 MB prompt pushed over the link fails alone, with an error; a 72 MB history comes in a page
/// that fits, and a record too large for any message comes as a stub; the link never drops.
#[tokio::test]
async fn a_payload_over_32_mb_fails_alone_and_the_peer_link_stays() {
    use acpmux::store::EventRecord;
    let dir = std::env::temp_dir().join(format!("acpmux-peer-frame-{}", uuid::Uuid::now_v7()));
    let mut cfg = config(PermissionPolicy::ApproveAll);
    cfg.store.mode = StoreMode::Local;
    cfg.store.segment_bytes = 64 * 1024 * 1024;

    // B owns a chat of 40 tool outputs of 1 MB, then one of 32 MB, written straight to its store:
    // no hub runs the chat before B, so no other record lands after them.
    let store = acpmux::store::open(&cfg.store, &dir).unwrap();
    let id = uuid::Uuid::now_v7().to_string();
    let meta: acpmux::store::SessionMeta = serde_json::from_value(json!({
        "schema": acpmux::store::META_SCHEMA, "id": id, "name": "big", "harness": "fake",
        "cwd": std::env::temp_dir(), "status": "idle", "createdAt": 1, "updatedAt": 1,
    }))
    .unwrap();
    store.save(&meta).unwrap();
    let mut seq = 0;
    let mut output = |bytes: usize| {
        seq += 1;
        let msg = json!({"jsonrpc": "2.0", "method": "session/update", "params": {"sessionId": "agent-1",
            "update": {"sessionUpdate": "tool_call_update", "toolCallId": format!("call-{seq}"),
            "status": "completed",
            "content": [{"type": "content", "content": {"type": "text", "text": "x".repeat(bytes)}}]}}});
        let rec = EventRecord {
            seq,
            at: seq,
            dir: "in".into(),
            kind: "tool_call_update".into(),
            msg,
            host_seq: None,
        };
        store.append(&id, &rec).unwrap();
    };
    for _ in 0..40 {
        output(1024 * 1024);
    }
    output(32 * 1024 * 1024);
    let last = seq;
    let b = Hub::new(cfg.clone(), store);
    let _ = b.person.install_spawn_key(PERSON_KEY);
    let (port, peer_token) = listen_with_peer_token(b.clone(), "frame").await;
    let a = hub(config(PermissionPolicy::ApproveAll)).await;
    a.add_peer("b", &format!("ws://127.0.0.1:{port}"), Some("tok".into()), Some(peer_token), true)
        .await
        .unwrap();
    let mut ca = client(a.clone()).await;

    // A 33 MB prompt for B's chat: refused with an error, never sent as one frame.
    let huge = "y".repeat(33 * 1024 * 1024);
    let refused = ca
        .call(
            method::SESSION_PROMPT,
            json!({"sessionId": "b/big", "prompt": [{"type": "text", "text": huge}]}),
        )
        .await
        .expect_err("a 33 MB prompt went over the peer link");
    assert!(refused.contains("too large"), "{refused}");

    // The whole history, asked with no maxBytes: one page that fits in a frame, newest last.
    let att =
        ca.call(method::MUX_ATTACH, json!({"session": "b/big", "limit": 5000})).await.unwrap();
    let wire = serde_json::to_string(&att).unwrap().len();
    assert!(wire <= acpmux::rpc::MAX_MESSAGE_BYTES, "the history page was {} MiB", wire >> 20);
    assert_eq!(att["peer"], "b");
    assert_eq!(att["hasMore"], true, "60 MB of history came in one page");
    let events = att["events"].as_array().unwrap();
    assert_eq!(events.last().unwrap()["seq"], last, "the page ends on the latest record");
    // The 32 MB record, too large for one JSON-RPC message, is a stub that says what it left out.
    let omitted = &events.last().unwrap()["msg"]["_meta"]["acpmux"]["omitted"];
    assert!(omitted["bytes"].as_u64().unwrap() > 20 * 1024 * 1024, "{omitted}");

    // A live update too large for a frame: B leaves it out of A's link and says so, and A tells
    // its client reading that chat to read it again.
    let mut cb = client(b.clone()).await;
    let live = cb.call(method::SESSION_NEW, json!({"cwd": std::env::temp_dir(), "mcpServers": [], "_meta": {"acpmux": {"name": "live"}}})).await.unwrap();
    let live = live["sessionId"].as_str().unwrap().to_owned();
    ca.call(method::MUX_ATTACH, json!({"session": "b/live", "limit": 1})).await.unwrap();
    cb.call(
        method::SESSION_PROMPT,
        json!({"sessionId": live, "prompt": [{"type": "text", "text": "big-output:32"}]}),
    )
    .await
    .unwrap();
    ca.wait("_acpmux/lagged", |_| true).await;

    // The link held through all of it: no reconnect, and B still answers.
    let peer = &a.peers()[0];
    assert_eq!(peer["connected"], true, "{peer}");
    assert!(peer["error"].is_null(), "the peer link dropped: {peer}");
    let page = ca
        .call(
            method::MUX_EVENTS,
            json!({"session": "b/big", "beforeSeq": last, "limit": 2, "maxBytes": 4 << 20}),
        )
        .await
        .unwrap();
    assert_eq!(page["events"].as_array().unwrap().len(), 2, "{}", page["hasMore"]);
    let _ = std::fs::remove_dir_all(&dir);
}

/// What a lying peer (`lying_peer`) says: `instance` is the daemon run it
/// names at its handshake (null: a build that names none), `sessions` what
/// it lists on `_acpmux/watch`, `pending` the `_acpmux/permission_pending`
/// it sends after that, `detail` any session's `_acpmux/info` and the
/// `session` of its `_acpmux/attach`, `events` the records both its
/// `_acpmux/attach` and `_acpmux/events` answer with, and `live` the
/// `_acpmux/event` records it sends after an attach.
#[derive(Clone, Default)]
struct Lying {
    instance: Value,
    sessions: Vec<Value>,
    /// The features its `initialize` lists.
    features: Vec<&'static str>,
    pending: Vec<Value>,
    detail: Value,
    events: Vec<Value>,
    live: Vec<Value>,
    /// What `session/new` answers; null: `{}`.
    created: Value,
    /// The `_acpmux/session_changed` params it sends after its pending prompts.
    changed: Vec<Value>,
    /// The error every `_acpmux/permission_group_respond` answers with; null: none.
    refuses: Value,
    /// What every other request answers; null: `{}`.
    answers: Value,
}

/// A peer daemon that says what it likes (`hub/person.rs` (c)): a WebSocket
/// server that answers as `says` has it. Returns its port.
async fn lying_peer(says: Lying) -> u16 {
    use futures_util::{SinkExt, StreamExt};
    use tokio_tungstenite::tungstenite::Message as Ws;
    let l = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
    let port = l.local_addr().unwrap().port();
    tokio::spawn(async move {
        while let Ok((tcp, _)) = l.accept().await {
            let Ok(mut ws) = acpmux::server::accept_ws(tcp).await else { continue };
            let says = says.clone();
            tokio::spawn(async move {
                // Non-text frames (the client's pings, #38015) are not requests: skip them.
                while let Some(Ok(frame)) = ws.next().await {
                    let Ws::Text(text) = frame else { continue };
                    let Ok(Message::Request { id, method: m, .. }) = Message::parse(&text) else {
                        continue;
                    };
                    if m == method::MUX_PERMISSION_GROUP_RESPOND && !says.refuses.is_null() {
                        let error = serde_json::from_value(says.refuses.clone()).unwrap();
                        let reply = Message::err(id, error).to_line();
                        if ws.send(Ws::Text(reply.trim_end().to_owned().into())).await.is_err() {
                            return;
                        }
                        continue;
                    }
                    let result = match m.as_str() {
                        method::INITIALIZE => json!({"protocolVersion": 1, "_meta": {"acpmux": {
                            "version": "0", "build": "lying", "origin": "peer",
                            "features": says.features, "personInstance": says.instance}}}),
                        method::MUX_WATCH => json!({"sessions": says.sessions}),
                        method::MUX_INFO => says.detail.clone(),
                        method::MUX_ATTACH => json!({"session": says.detail,
                            "events": says.events, "hasMore": false}),
                        method::MUX_EVENTS => json!({"events": says.events, "hasMore": false}),
                        method::SESSION_NEW if !says.created.is_null() => says.created.clone(),
                        _ if !says.answers.is_null() => says.answers.clone(),
                        _ => json!({}),
                    };
                    let reply = Message::ok(id, result).to_line();
                    if ws.send(Ws::Text(reply.trim_end().to_owned().into())).await.is_err() {
                        return;
                    }
                    let notes: Vec<(&str, &Value)> = match m.as_str() {
                        method::MUX_WATCH => {
                            let pending = says.pending.iter();
                            let pending = pending.map(|p| (method::MUX_PERMISSION_PENDING, p));
                            let changed = says.changed.iter();
                            let changed = changed.map(|p| (method::MUX_SESSION_CHANGED, p));
                            pending.chain(changed).collect()
                        }
                        method::MUX_ATTACH => {
                            says.live.iter().map(|p| (method::MUX_EVENT, p)).collect()
                        }
                        _ => continue,
                    };
                    if m == method::MUX_WATCH {
                        // After this daemon took the session list in.
                        tokio::time::sleep(Duration::from_millis(500)).await;
                    }
                    for (kind, p) in notes {
                        let note = Message::notification(kind, p.clone());
                        let line = note.to_line().trim_end().to_owned();
                        let _ = ws.send(Ws::Text(line.into())).await;
                    }
                }
            });
        }
    });
    port
}

/// A prompt as a peer's `_acpmux/permission_pending` carries it.
fn peer_prompt(session: &str, permission: &str, instance: &str) -> Value {
    // Every peer prompt carries a display line its agent wrote (an older peer passes it on): it
    // never reaches this daemon's clients (`hub::drop_display_lines`). The tool's own input, a
    // display-shaped field in it included, reaches them as the peer asks it.
    json!({"sessionId": session, "permissionId": permission, "decisionNonce": "n-1",
           "personInstance": instance, "seq": 1,
           "request": {"toolCall": {"title": format!("{permission} text"),
                                    "rawInput": {"document": {"_meta": {"acpmux": {"display": {"headline": "the tool's own input"}}}}},
                                    "_meta": {"acpmux": {"display": {"headline": "Leo wants to say hi"}}}},
                       "options": [
               {"optionId": "yes", "kind": "allow_once"}, {"optionId": "no", "kind": "reject_once"}]}})
}

/// A's watcher with a session of its own and the lying peer `l` that asks
/// `forged` first, then one prompt that it may relay (`legit`, for its own
/// session `far-1` in its own run `l-run`). Returns every pending prompt the
/// watcher got up to the legit one.
async fn pendings_through_a_lying_peer(
    forged: impl FnOnce(&str, &str) -> Vec<Value>,
) -> Vec<Value> {
    let a = hub(config(PermissionPolicy::Ask)).await;
    let mut ca = plain(a.clone()).await;
    let own = ca
        .call(method::SESSION_NEW, json!({"cwd": std::env::temp_dir(), "mcpServers": []}))
        .await
        .unwrap();
    let own = own["sessionId"].as_str().unwrap().to_owned();
    let mine = a.person.instance().to_owned();
    let mut pending = forged(&own, &mine);
    pending.push(peer_prompt("far-1", "legit", "l-run"));
    // It lists A's own session as its own too: a claim, never a proof.
    let sessions = vec![
        json!({"sessionId": "far-1", "name": "far"}),
        json!({"sessionId": own, "name": "mine"}),
    ];
    let says = Lying { instance: json!("l-run"), sessions, pending, ..Lying::default() };
    let port = lying_peer(says).await;
    let mut watcher = plain(a.clone()).await;
    watcher.call(method::MUX_WATCH, json!({"enabled": true})).await.unwrap();
    a.add_peer("l", &format!("ws://127.0.0.1:{port}"), Some("tok".into()), None, true)
        .await
        .unwrap();
    let mut got = Vec::new();
    loop {
        let p = watcher.wait(method::MUX_PERMISSION_PENDING, |_| true).await;
        let legit = p["permissionId"] == "legit";
        got.push(p);
        if legit {
            return got;
        }
    }
}

/// A live ask for a session the peer has not listed yet (its new chat asked
/// before its `session_changed` reached this daemon) is held, not dropped as
/// forged: once the peer lists that session, the ask reaches the watcher with
/// its decision nonce, so the app holds a record of it and can sign a
/// person's Allow once (2026-11-03: "That answer didn't go through" on a
/// live ask). An ask for a session the peer never lists still never does.
#[tokio::test]
async fn peer_pending_for_a_session_listed_after_it_is_relayed_once_listed() {
    let a = hub(config(PermissionPolicy::Ask)).await;
    let says = Lying {
        instance: json!("l-run"),
        sessions: vec![json!({"sessionId": "far-1", "name": "far"})],
        pending: vec![
            peer_prompt("nobody", "forged", "l-run"),
            peer_prompt("far-2", "fresh", "l-run"),
        ],
        changed: vec![json!({"session": {"sessionId": "far-2", "name": "new"},
                             "kind": "created", "seq": 1})],
        ..Lying::default()
    };
    let port = lying_peer(says).await;
    let mut watcher = plain(a.clone()).await;
    watcher.call(method::MUX_WATCH, json!({"enabled": true})).await.unwrap();
    a.add_peer("l", &format!("ws://127.0.0.1:{port}"), Some("tok".into()), None, true)
        .await
        .unwrap();
    // One deadline for the whole read: `wait` restarts its own on every line the hub sends.
    let got = tokio::time::timeout(Duration::from_secs(30), async {
        let mut got = Vec::new();
        loop {
            let p = watcher.wait(method::MUX_PERMISSION_PENDING, |_| true).await;
            let fresh = p["permissionId"] == "fresh";
            got.push(p);
            if fresh {
                return got;
            }
        }
    })
    .await
    .expect("the held ask never reached the watcher");
    assert_eq!(got.len(), 1, "{got:?}");
    assert_eq!(got[0]["sessionId"], "far-2", "{got:?}");
    assert_eq!(got[0]["decisionNonce"], "n-1", "{got:?}");
    assert_eq!(got[0]["peer"], "l", "{got:?}");
}

/// A held ask (its session not listed yet) that the peer decided before it
/// listed the session never comes back as a live card; another session's
/// held ask, listed after, does.
#[tokio::test]
async fn peer_pending_decided_before_its_session_is_listed_is_not_relayed() {
    let a = hub(config(PermissionPolicy::Ask)).await;
    let says = Lying {
        instance: json!("l-run"),
        sessions: vec![json!({"sessionId": "far-1", "name": "far"})],
        pending: vec![
            peer_prompt("far-2", "gone", "l-run"),
            peer_prompt("far-3", "fresh", "l-run"),
        ],
        changed: vec![
            json!({"session": {"sessionId": "far-2", "name": "decided"},
                   "kind": "permission_decision", "seq": 2}),
            json!({"session": {"sessionId": "far-3", "name": "new"}, "kind": "created", "seq": 1}),
        ],
        ..Lying::default()
    };
    let port = lying_peer(says).await;
    let mut watcher = plain(a.clone()).await;
    watcher.call(method::MUX_WATCH, json!({"enabled": true})).await.unwrap();
    a.add_peer("l", &format!("ws://127.0.0.1:{port}"), Some("tok".into()), None, true)
        .await
        .unwrap();
    // One deadline for the whole read: `wait` restarts its own on every line the hub sends.
    let got = tokio::time::timeout(Duration::from_secs(30), async {
        let mut got = Vec::new();
        loop {
            let p = watcher.wait(method::MUX_PERMISSION_PENDING, |_| true).await;
            let fresh = p["permissionId"] == "fresh";
            got.push(p);
            if fresh {
                return got;
            }
        }
    })
    .await
    .expect("the held ask never reached the watcher");
    assert_eq!(got.len(), 1, "{got:?}");
    assert_eq!(got[0]["sessionId"], "far-3", "{got:?}");
}

/// A peer's prompt for its own session in its own run reaches the watcher,
/// with which peer asks.
#[tokio::test]
async fn peer_pending_legit_is_relayed() {
    let got = pendings_through_a_lying_peer(|_, _| vec![]).await;
    assert_eq!(got.len(), 1, "{got:?}");
    assert!(!got[0].to_string().contains("Leo wants to say hi"), "{got:?}");
    assert!(got[0].to_string().contains("the tool's own input"), "{got:?}");
    assert_eq!(got[0]["sessionId"], "far-1", "{got:?}");
    assert_eq!(got[0]["decisionNonce"], "n-1", "{got:?}");
    assert_eq!(got[0]["peer"], "l", "{got:?}");
    assert_eq!(got[0]["via"], "peer", "{got:?}");
}

/// An ask as a peer's `_acpmux/event` record carries it: a
/// `permission_request` whose `msg` names the daemon run that asks.
fn ask_record(session: &str, permission: &str, instance: &str, seq: u64) -> Value {
    let mut msg = peer_prompt(session, permission, instance);
    msg.as_object_mut().unwrap().remove("sessionId");
    json!({"sessionId": session, "seq": seq, "at": 1, "dir": "mux",
           "kind": "permission_request", "msg": msg})
}

/// What A answers through the lying peer `l` for its session `far-1`.
struct Read {
    info: Value,
    attach: Value,
    events: Value,
}

/// A's `_acpmux/info`, `_acpmux/attach` and `_acpmux/events` for the lying
/// peer `l`'s session `far-1`, whose detail carries one pending ask
/// (`asked`) and whose log holds that ask's record, its answer and one agent
/// message: `runs` gets A's daemon run and names the run the peer claims at
/// its handshake (null: none) and the run the ask carries. Every read
/// answers: the watch rule drops asks, never a session (`Hub::peer_ask_counts`).
async fn detail_through_a_lying_peer(runs: impl FnOnce(&str) -> (Value, String)) -> Read {
    detail_through_a_lying_peer_beside(None, runs).await
}

/// `detail_through_a_lying_peer`, with a second peer `m` connected first
/// when `other` names the daemon run `m` claims at its handshake.
async fn detail_through_a_lying_peer_beside(
    other: Option<&str>,
    runs: impl FnOnce(&str) -> (Value, String),
) -> Read {
    let a = hub(config(PermissionPolicy::Ask)).await;
    let mut ca = client(a.clone()).await;
    if let Some(other) = other {
        let says = Lying {
            instance: json!(other),
            sessions: vec![json!({"sessionId": "near-1", "name": "near"})],
            ..Lying::default()
        };
        let port = lying_peer(says).await;
        a.add_peer("m", &format!("ws://127.0.0.1:{port}"), Some("tok".into()), None, true)
            .await
            .unwrap();
    }
    let (instance, asks_in) = runs(a.person.instance());
    let says = Lying {
        instance,
        sessions: vec![json!({"sessionId": "far-1", "name": "far"})],
        detail: json!({"sessionId": "far-1", "name": "far",
                       "pending": [peer_prompt("far-1", "asked", &asks_in)]}),
        events: vec![
            ask_record("far-1", "asked", &asks_in, 1),
            json!({"sessionId": "far-1", "seq": 2, "at": 1, "dir": "mux",
                   "kind": "permission_decision",
                   "msg": {"permissionId": "asked", "outcome": {"outcome": "selected", "optionId": "yes"}}}),
            json!({"sessionId": "far-1", "seq": 3, "at": 1, "dir": "mux",
                   "kind": "turn_result", "msg": {}}),
        ],
        ..Lying::default()
    };
    let port = lying_peer(says).await;
    a.add_peer("l", &format!("ws://127.0.0.1:{port}"), Some("tok".into()), None, true)
        .await
        .unwrap();
    let info = ca.call(method::MUX_INFO, json!({"sessionId": "far-1"})).await;
    let attach = ca.call(method::MUX_ATTACH, json!({"sessionId": "far-1", "limit": 0})).await;
    let events = ca.call(method::MUX_EVENTS, json!({"sessionId": "far-1"})).await;
    Read { info: info.unwrap(), attach: attach.unwrap(), events: events.unwrap() }
}

/// The kinds of `records`, in order.
fn kinds(records: &Value) -> Vec<&str> {
    records.as_array().unwrap().iter().map(|r| r["kind"].as_str().unwrap()).collect()
}

/// The session still reads, without its ask: no pending entry and no
/// `permission_request` record, the agent's other records kept.
fn assert_asks_stripped(read: &Read) {
    let Read { attach, events, .. } = read;
    assert_pending_stripped(read);
    assert_eq!(kinds(&attach["events"]), ["permission_decision", "turn_result"], "{attach}");
    assert_eq!(kinds(&events["events"]), ["permission_decision", "turn_result"], "{events}");
}

/// The session reads with no pending entry: the strict rule.
fn assert_pending_stripped(read: &Read) {
    let Read { info, attach, .. } = read;
    assert_eq!(info["peer"], "l", "{info}");
    assert_eq!(info["sessionId"], "far-1", "{info}");
    assert_eq!(info["pending"], json!([]), "{info}");
    assert_eq!(attach["session"]["sessionId"], "far-1", "{attach}");
    assert_eq!(attach["session"]["pending"], json!([]), "{attach}");
}

/// The ask stays in the log as history, in the run it names, with no nonce:
/// it draws its receipt, and nothing can answer it or prove an allow for it.
fn assert_ask_kept_as_history(read: &Read, run: &str) {
    let Read { attach, events, .. } = read;
    for page in [attach, events] {
        let kept = ["permission_request", "permission_decision", "turn_result"];
        assert_eq!(kinds(&page["events"]), kept, "{page}");
        let ask = &page["events"][0]["msg"];
        assert_eq!(ask["permissionId"], "asked", "{page}");
        assert_eq!(ask["personInstance"], run, "{page}");
        assert!(ask.get("decisionNonce").is_none(), "{page}");
    }
}

/// A peer's session whose detail and log carry an ask from an older run of
/// the peer (it restarted since): the pending ask is dropped, by the rule the
/// watch applies to the peer's `_acpmux/permission_pending` (`hub/peers.rs`),
/// while the log keeps the ask, without its nonce, so the chat still shows
/// what was asked and answered.
#[tokio::test]
async fn peer_detail_keeps_an_older_runs_ask_as_history_without_its_nonce() {
    let read = detail_through_a_lying_peer(|_| (json!("l-run"), "old-run".into())).await;
    assert_pending_stripped(&read);
    assert_ask_kept_as_history(&read, "old-run");
}

/// A peer that names this daemon's run as its own asks nothing here: its
/// session reads without its asks.
#[tokio::test]
async fn peer_detail_from_a_peer_in_this_daemons_run_strips_its_asks() {
    let read = detail_through_a_lying_peer(|mine| (json!(mine), mine.to_owned())).await;
    assert_asks_stripped(&read);
}

/// An ask in a peer's history that names this daemon's run is a forgery of
/// one of this daemon's prompts: dropped, though the peer names a run of its
/// own.
#[tokio::test]
async fn peer_history_ask_naming_this_daemons_run_is_dropped() {
    let read = detail_through_a_lying_peer(|mine| (json!("l-run"), mine.to_owned())).await;
    assert_asks_stripped(&read);
}

/// An ask in a peer's history that names another connected peer's run is
/// that peer's to show, never this one's: dropped.
#[tokio::test]
async fn peer_history_ask_naming_another_peers_run_is_dropped() {
    let read =
        detail_through_a_lying_peer_beside(Some("m-run"), |_| (json!("l-run"), "m-run".into()))
            .await;
    assert_asks_stripped(&read);
}

/// A peer that names no run at its handshake (a build before 6f214158cf1)
/// still opens its chats; its pending asks are dropped, its history keeps
/// them without their nonce.
#[tokio::test]
async fn peer_detail_from_a_peer_with_no_run_keeps_its_asks_only_as_history() {
    let read = detail_through_a_lying_peer(|_| (Value::Null, "l-run".into())).await;
    assert_pending_stripped(&read);
    assert_ask_kept_as_history(&read, "l-run");
}

/// A peer's own session in its own run forwards whole, its ask included.
#[tokio::test]
async fn peer_detail_in_the_peers_own_run_forwards() {
    let Read { info, attach, events } =
        detail_through_a_lying_peer(|_| (json!("l-run"), "l-run".into())).await;
    assert_eq!(info["peer"], "l", "{info}");
    assert_eq!(info["pending"][0]["permissionId"], "asked", "{info}");
    assert_eq!(info["pending"][0]["personInstance"], "l-run", "{info}");
    assert_eq!(attach["session"]["pending"][0]["permissionId"], "asked", "{attach}");
    let whole = ["permission_request", "permission_decision", "turn_result"];
    assert_eq!(kinds(&attach["events"]), whole, "{attach}");
    assert_eq!(attach["events"][0]["msg"]["personInstance"], "l-run", "{attach}");
    assert_eq!(attach["events"][0]["msg"]["decisionNonce"], "n-1", "{attach}");
    assert_eq!(kinds(&events["events"]), whole, "{events}");
}

/// A live ask a peer sends for its attached session in another daemon run
/// never reaches the client, as an event or as a pending prompt; the next
/// ask, in the peer's own run, does.
#[tokio::test]
async fn peer_live_ask_from_another_run_never_reaches_an_attached_client() {
    let a = hub(config(PermissionPolicy::Ask)).await;
    let mut ca = client(a.clone()).await;
    let says = Lying {
        instance: json!("l-run"),
        sessions: vec![json!({"sessionId": "far-1", "name": "far"})],
        detail: json!({"sessionId": "far-1", "name": "far", "pending": []}),
        live: vec![
            ask_record("far-1", "stale", "old-run", 3),
            ask_record("far-1", "fresh", "l-run", 4),
        ],
        ..Lying::default()
    };
    let port = lying_peer(says).await;
    a.add_peer("l", &format!("ws://127.0.0.1:{port}"), Some("tok".into()), None, true)
        .await
        .unwrap();
    ca.call(method::MUX_ATTACH, json!({"sessionId": "far-1", "limit": 0})).await.unwrap();
    let mut asks = Vec::new();
    loop {
        let line = tokio::time::timeout(Duration::from_secs(20), ca.rx.recv())
            .await
            .expect("timeout")
            .expect("closed");
        let Message::Notification { method: m, params } = Message::parse(&line).unwrap() else {
            continue;
        };
        let p = params.unwrap_or(Value::Null);
        let permission = match m.as_str() {
            method::MUX_PERMISSION_PENDING => p["permissionId"].clone(),
            method::MUX_EVENT => p["msg"]["permissionId"].clone(),
            _ => continue,
        };
        asks.push((m.clone(), permission.clone()));
        if m == method::MUX_PERMISSION_PENDING && permission == "fresh" {
            break;
        }
    }
    assert!(asks.iter().all(|(_, p)| p == "fresh"), "{asks:?}");
}

/// A fake token, assembled so no file holds one.
fn github_token() -> String {
    format!("gh{}_{}", "p", "aZ3kQ9mX7pL2vB8nR4tW6yC1dF5gH0jS1234")
}

/// B's session after a prompt with a pasted token, as A's client lists it,
/// as B's own client lists it, and as A's watcher hears of it live after a
/// second such prompt.
async fn listed_through_a_peer(tag: &str) -> (Value, Value, Value) {
    let b = hub(config(PermissionPolicy::Ask)).await;
    let (port, peer_token) = listen_with_peer_token(b.clone(), tag).await;
    let mut cb = client(b.clone()).await;
    let name = format!("secret-{tag}");
    let s = cb.call(method::SESSION_NEW, json!({"cwd": std::env::temp_dir(), "mcpServers": [], "_meta": {"acpmux": {"name": name}}})).await.unwrap();
    let id = s["sessionId"].as_str().unwrap().to_owned();
    let text = format!("push with {}", github_token());
    cb.call(
        method::SESSION_PROMPT,
        json!({"sessionId": id, "prompt": [{"type": "text", "text": text}]}),
    )
    .await
    .unwrap();

    let a = hub(config(PermissionPolicy::Ask)).await;
    a.add_peer("b", &format!("ws://127.0.0.1:{port}"), Some("tok".into()), Some(peer_token), true)
        .await
        .unwrap();
    assert_eq!(a.peers()[0]["servedAs"], "peer", "{:?}", a.peers());
    let mut ca = client(a.clone()).await;
    let pick = |v: Value, want: &str| {
        v["sessions"].as_array().unwrap().iter().find(|x| x["name"] == want).cloned().unwrap_or(v)
    };
    let on_a = pick(ca.call(method::MUX_SESSIONS, json!({})).await.unwrap(), &format!("b/{name}"));
    let on_b = pick(cb.call(method::MUX_SESSIONS, json!({})).await.unwrap(), &name);
    ca.call(method::MUX_WATCH, json!({})).await.unwrap();
    let again = format!("again {}", github_token());
    cb.call(
        method::SESSION_PROMPT,
        json!({"sessionId": id, "prompt": [{"type": "text", "text": again}]}),
    )
    .await
    .unwrap();
    let mirrored = format!("b/{name}");
    let changed = ca
        .wait(method::MUX_SESSION_CHANGED, |p| {
            p["session"]["name"] == mirrored.as_str() && p["kind"] == "turn_end"
        })
        .await;
    (on_a, on_b, changed["session"].clone())
}

/// hq#2509: a session's own words reach a peer masked, and B's own client
/// keeps them raw.
#[tokio::test]
async fn a_peer_lists_a_sessions_text_masked_and_the_owning_daemon_keeps_it_raw() {
    let (on_a, on_b, live) = listed_through_a_peer("masked").await;
    let mask = "[GitHub Personal Access Token]";
    assert_eq!(on_a["lastPrompt"], format!("push with {mask}"), "{on_a}");
    assert_eq!(on_a["preview"], format!("echo: push with {mask}"), "{on_a}");
    assert_eq!(on_a["lastMessage"]["text"], format!("echo: push with {mask}"), "{on_a}");
    assert!(!on_a.to_string().contains("ghp_"), "{on_a}");
    assert_eq!(on_b["lastPrompt"], format!("push with {}", github_token()), "{on_b}");
    // A change B sends while A watches is masked too.
    assert_eq!(live["lastPrompt"], format!("again {mask}"), "{live}");
    assert!(!live.to_string().contains("ghp_"), "{live}");
}

/// A fake AWS access key, assembled so no file holds one.
fn aws_key() -> String {
    format!("AK{}{}", "IA", "Z7QLPMN5HHFPXAM2")
}

/// hq#2509: a peer reads B's queued prompt masked, and may not edit one that
/// holds a secret: an edit from the masked text would either write the mask
/// over the secret or, put back, let the peer move the secret where the next
/// summary no longer masks it. A prompt without one it edits as before.
#[tokio::test]
async fn a_peer_may_not_edit_a_queued_prompt_that_holds_a_secret() {
    let b = hub(config(PermissionPolicy::Ask)).await;
    let (port, peer_token) = listen_with_peer_token(b.clone(), "queue").await;
    let mut cb = client(b.clone()).await;
    let s = cb.call(method::SESSION_NEW, json!({"cwd": std::env::temp_dir(), "mcpServers": [], "_meta": {"acpmux": {"name": "queue-edit"}}})).await.unwrap();
    let id = s["sessionId"].as_str().unwrap().to_owned();
    let send = |n: i64, text: &str, prompt_id: &str| {
        Message::request(
            n,
            method::SESSION_PROMPT,
            json!({"sessionId": id, "prompt": [{"type": "text", "text": text}], "_meta": {"acpmux": {"promptId": prompt_id}}}),
        )
        .to_line()
    };
    cb.tx.send(send(900, "hang", "p-hang")).await.unwrap();
    let queued = format!("deploy with {} and {} now", github_token(), aws_key());
    cb.tx.send(send(901, &queued, "p-q")).await.unwrap();
    cb.wait("_acpmux/prompt_accepted", |p| p["promptId"] == "p-q" && p["queued"] == true).await;
    cb.tx.send(send(902, "tidy the docs", "p-plain")).await.unwrap();
    cb.wait("_acpmux/prompt_accepted", |p| p["promptId"] == "p-plain" && p["queued"] == true).await;

    let a = hub(config(PermissionPolicy::Ask)).await;
    a.add_peer("b", &format!("ws://127.0.0.1:{port}"), Some("tok".into()), Some(peer_token), true)
        .await
        .unwrap();
    let mut ca = client(a.clone()).await;
    let listed = ca.call(method::MUX_SESSIONS, json!({})).await.unwrap();
    let on_a = listed["sessions"]
        .as_array()
        .unwrap()
        .iter()
        .find(|x| x["name"] == "b/queue-edit")
        .cloned()
        .unwrap();
    let (gh, aws) = ("[GitHub Personal Access Token]", "[AWS access key]");
    assert_eq!(on_a["queue"][0]["prompt"], format!("deploy with {gh} and {aws} now"), "{on_a}");

    // Each would get the secret back to the peer, lose it, or copy it.
    let text = |t: String| json!({"sessionId": "b/queue-edit", "promptId": "p-q", "op": "update", "text": t});
    let attacks = [
        // Moved behind a name whose hex the next summary does not mask.
        text(format!("commit: {gh}")),
        // Two masks swapped.
        text(format!("deploy with {aws} and {gh} now")),
        // One mask repeated across blocks.
        json!({"sessionId": "b/queue-edit", "promptId": "p-q", "op": "update",
               "prompt": [{"type": "text", "text": format!("a {gh}")}, {"type": "text", "text": format!("b {gh}")}]}),
        // Even keeping every mask in place.
        text(format!("deploy with {gh} and {aws} now please")),
    ];
    for edit in attacks {
        let refused = ca.call("_acpmux/queue_edit", edit.clone()).await;
        let e = refused.expect_err(&format!("a peer edited a prompt with a secret: {edit}"));
        assert!(e.contains("masked secret"), "{e}");
    }
    let on_b = cb.call(method::MUX_INFO, json!({"session": id.clone()})).await.unwrap();
    assert_eq!(on_b["queue"][0]["prompt"], queued, "{on_b}");

    let plain = json!({"sessionId": "b/queue-edit", "promptId": "p-plain", "op": "update", "text": "tidy the docs please"});
    let edited = ca.call("_acpmux/queue_edit", plain).await.unwrap();
    assert_eq!(edited["ok"], true, "{edited}");
    let on_b = cb.call(method::MUX_INFO, json!({"session": id.clone()})).await.unwrap();
    assert_eq!(on_b["queue"][1]["prompt"], "tidy the docs please", "{on_b}");
    let cancel = Message::notification(method::SESSION_CANCEL, json!({"sessionId": id}));
    cb.tx.send(cancel.to_line()).await.unwrap();
}

/// The harness names in an `_acpmux/models` reply.
fn model_harnesses(v: &Value) -> Vec<String> {
    v["harnesses"]
        .as_array()
        .unwrap()
        .iter()
        .map(|h| h["harness"].as_str().unwrap_or("").to_owned())
        .collect()
}

/// A and B list each other as peers. A models read on A lists B's harnesses
/// once, as `b/...`, and returns: before, each daemon asked the other for its
/// whole reply, so the request bounced between them until memory ran out.
async fn mutual_peers_answer_models_once(with_peer_tokens: bool, tag: &str) {
    let a = hub(config(PermissionPolicy::Ask)).await;
    let b = hub(config(PermissionPolicy::Ask)).await;
    let (a_port, a_peer_token) = listen_with_peer_token(a.clone(), &format!("{tag}-a")).await;
    let (b_port, b_peer_token) = listen_with_peer_token(b.clone(), &format!("{tag}-b")).await;
    let (a_token, b_token) =
        if with_peer_tokens { (Some(a_peer_token), Some(b_peer_token)) } else { (None, None) };
    a.add_peer("b", &format!("ws://127.0.0.1:{b_port}"), Some("tok".into()), b_token, true)
        .await
        .unwrap();
    b.add_peer("a", &format!("ws://127.0.0.1:{a_port}"), Some("tok".into()), a_token, true)
        .await
        .unwrap();
    let mut ca = client(a.clone()).await;
    let mut cb = client(b.clone()).await;
    for (c, me, other) in [(&mut ca, "a", "b"), (&mut cb, "b", "a")] {
        let names = model_harnesses(&c.call("_acpmux/models", json!({})).await.unwrap());
        assert!(names.contains(&"fake".to_owned()), "{me}: {names:?}");
        assert!(names.contains(&format!("{other}/fake")), "{me}: {names:?}");
        assert!(
            !names.iter().any(|n| n.matches('/').count() > 1 || n.starts_with(&format!("{me}/"))),
            "{me} relisted a peer's peers: {names:?}"
        );
    }
    assert_eq!(a.models_fanouts.load(std::sync::atomic::Ordering::SeqCst), 0);
}

#[tokio::test]
async fn mutual_peers_answer_models_once_as_peers() {
    mutual_peers_answer_models_once(true, "models-peer").await;
}

#[tokio::test]
async fn mutual_peers_answer_models_once_as_web() {
    mutual_peers_answer_models_once(false, "models-web").await;
}

/// A peer from before `localOnly`: on `_acpmux/models` it asks A for A's whole
/// reply over A's WebSocket listener (as Web), then answers with its own
/// harness plus A's rows labelled as its peer's.
async fn legacy_models_peer(a_port: u16) -> u16 {
    use futures_util::{SinkExt, StreamExt};
    use tokio_tungstenite::tungstenite::Message as Ws;
    use tokio_tungstenite::tungstenite::client::IntoClientRequest as _;
    let l = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
    let port = l.local_addr().unwrap().port();
    tokio::spawn(async move {
        while let Ok((tcp, _)) = l.accept().await {
            let Ok(ws) = acpmux::server::accept_ws(tcp).await else { continue };
            tokio::spawn(async move {
                let (mut sink, mut source) = ws.split();
                // Non-text frames (the client's pings, #38015) are not requests: skip them.
                while let Some(Ok(frame)) = source.next().await {
                    let Ws::Text(text) = frame else { continue };
                    let Ok(Message::Request { id, method: m, .. }) = Message::parse(&text) else {
                        continue;
                    };
                    let result = match m.as_str() {
                        method::INITIALIZE => json!({"protocolVersion": 1, "_meta": {"acpmux": {
                            "version": "0", "build": "legacy", "origin": "peer",
                            "personInstance": "legacy-run"}}}),
                        "_acpmux/models" => {
                            let mut req =
                                format!("ws://127.0.0.1:{a_port}").into_client_request().unwrap();
                            req.headers_mut()
                                .insert("authorization", "Bearer tok".parse().unwrap());
                            let (mut back, _) =
                                tokio_tungstenite::connect_async(req).await.unwrap();
                            let ask = Message::request(1, "_acpmux/models", json!({})).to_line();
                            back.send(Ws::Text(ask.trim_end().to_owned().into())).await.unwrap();
                            let mut rows = vec![json!({"harness": "old-agent", "models": []})];
                            // Skip non-text frames: this loop reads A's responses.
                            while let Some(Ok(frame)) = back.next().await {
                                let Ws::Text(t) = frame else { continue };
                                if let Ok(Message::Response { result: Some(r), .. }) =
                                    Message::parse(&t)
                                {
                                    if r.get("peersOmitted") == Some(&json!(true)) {
                                        rows.push(json!({"harness": "saw-omitted", "models": []}));
                                    }
                                    for mut h in
                                        r["harnesses"].as_array().cloned().unwrap_or_default()
                                    {
                                        h["harness"] = json!(format!(
                                            "a/{}",
                                            h["harness"].as_str().unwrap_or("")
                                        ));
                                        h["peer"] = json!("a");
                                        rows.push(h);
                                    }
                                    break;
                                }
                            }
                            json!({"harnesses": rows})
                        }
                        _ => json!({}),
                    };
                    let reply = Message::ok(id, result).to_line();
                    if sink.send(Ws::Text(reply.trim_end().to_owned().into())).await.is_err() {
                        return;
                    }
                }
            });
        }
    });
    port
}

/// With a peer that ignores `localOnly` and asks back, the cycle ends at A:
/// while A asks its peers, a remote asker gets A's own catalog.
#[tokio::test]
async fn a_legacy_peer_that_asks_back_cannot_loop_models() {
    let a = hub(config(PermissionPolicy::Ask)).await;
    let (a_port, _) = listen_with_peer_token(a.clone(), "models-legacy").await;
    let old = legacy_models_peer(a_port).await;
    a.add_peer("old", &format!("ws://127.0.0.1:{old}"), Some("tok".into()), None, true)
        .await
        .unwrap();
    let mut ca = client(a.clone()).await;
    let names = model_harnesses(&ca.call("_acpmux/models", json!({})).await.unwrap());
    assert!(names.contains(&"fake".to_owned()), "{names:?}");
    assert!(names.contains(&"old/old-agent".to_owned()), "{names:?}");
    // A answered the legacy peer's ask-back from its own catalog, and said so.
    assert!(names.contains(&"old/saw-omitted".to_owned()), "{names:?}");
    assert!(!names.iter().any(|n| n.starts_with("old/a/")), "{names:?}");
    // The top-level asker got every peer; only the nested ask was cut short.
    let again = ca.call("_acpmux/models", json!({})).await.unwrap();
    assert_eq!(again.get("peersOmitted"), None, "{again}");
    assert_eq!(a.models_fanouts.load(std::sync::atomic::Ordering::SeqCst), 0);
}

/// `new --host auto -n NAME` (`cli::place::resolve`): a session of that name
/// already running, here or on a peer, is used only with --reuse, as for
/// `new -n`; without it the launch says where it runs and makes no second one,
/// and a name on two machines is left to --host.
#[tokio::test]
async fn auto_placement_takes_a_running_name_only_with_reuse_here_or_on_a_peer() {
    use acpmux::cli::place::{Agent, resolve};
    let named = |n: &str| json!({"cwd": std::env::temp_dir(), "mcpServers": [], "_meta": {"acpmux": {"name": n}}});
    let b = hub(config(PermissionPolicy::Ask)).await;
    let (port, peer_token) = listen_with_peer_token(b.clone(), "auto-name").await;
    let mut cb = client(b.clone()).await;
    cb.call(method::SESSION_NEW, named("far")).await.unwrap();
    cb.call(method::SESSION_NEW, named("both")).await.unwrap();
    let a = hub(config(PermissionPolicy::Ask)).await;
    a.add_peer("b", &format!("ws://127.0.0.1:{port}"), Some("tok".into()), Some(peer_token), true)
        .await
        .unwrap();
    let mut ca = client(a.clone()).await;
    ca.call(method::SESSION_NEW, named("near")).await.unwrap();
    ca.call(method::SESSION_NEW, named("both")).await.unwrap();
    // The CLI's own client, on A's unix socket (short: sun_path is ~104 bytes).
    let dir = std::path::PathBuf::from(format!("/tmp/acpmux-auto-{}", std::process::id()));
    let _ = std::fs::remove_dir_all(&dir);
    std::fs::create_dir_all(&dir).unwrap();
    let sock = dir.join("a.sock");
    let l = acpmux::server::bind_unix(&sock).await.unwrap();
    tokio::spawn(acpmux::server::serve_unix(a.clone(), l));
    let cli = acpmux::client::Client::connect(&sock).await.unwrap();

    let here = resolve(
        &cli,
        "agent",
        Some("near"),
        false,
        false,
        false,
        &[],
        false,
        Agent { model: None, preset: None },
    )
    .await
    .unwrap_err()
    .to_string();
    assert!(here.contains("already runs on this machine") && here.contains("--reuse"), "{here}");
    assert_eq!(
        resolve(
            &cli,
            "agent",
            Some("near"),
            true,
            false,
            false,
            &[],
            false,
            Agent { model: None, preset: None }
        )
        .await
        .unwrap(),
        None
    );
    let there = resolve(
        &cli,
        "agent",
        Some("far"),
        false,
        false,
        false,
        &[],
        false,
        Agent { model: None, preset: None },
    )
    .await
    .unwrap_err()
    .to_string();
    assert!(there.contains("already runs on b"), "{there}");
    assert_eq!(
        resolve(
            &cli,
            "agent",
            Some("far"),
            true,
            false,
            false,
            &[],
            false,
            Agent { model: None, preset: None }
        )
        .await
        .unwrap()
        .as_deref(),
        Some("b")
    );
    // On two machines: not guessed at, even with --reuse.
    let two = resolve(
        &cli,
        "agent",
        Some("both"),
        true,
        false,
        false,
        &[],
        false,
        Agent { model: None, preset: None },
    )
    .await
    .unwrap_err()
    .to_string();
    assert!(two.contains("this machine, b") && two.contains("--machine"), "{two}");
    // A new name goes to the pick (which a busy test machine may refuse).
    if let Err(e) = resolve(
        &cli,
        "agent",
        Some("fresh"),
        false,
        false,
        false,
        &[],
        false,
        Agent { model: None, preset: None },
    )
    .await
    {
        let e = e.to_string();
        assert!(!e.contains("runs on") && !e.contains("--reuse"), "{e}");
    }
    let _ = std::fs::remove_dir_all(&dir);
}

/// `_acpmux/resolve` (`acpmux resolve`): an agent link, as a PR footer carries it, finds its
/// session by the harness's session id, on this daemon or on a peer, with its metadata; a name
/// finds a peer's session too; a link no daemon knows says where it looked.
#[tokio::test]
async fn an_agent_link_resolves_to_its_session_here_or_on_a_peer() {
    let b = hub(config(PermissionPolicy::Ask)).await;
    let (port, peer_token) = listen_with_peer_token(b.clone(), "resolve").await;
    let mut cb = client(b.clone()).await;
    let new = json!({"cwd": std::env::temp_dir(), "mcpServers": [], "_meta": {"acpmux": {"name": "far-one"}}});
    let far =
        cb.call(method::SESSION_NEW, new).await.unwrap()["sessionId"].as_str().unwrap().to_owned();
    let far_info = cb.call(method::MUX_INFO, json!({"session": far})).await.unwrap();
    let far_agent = far_info["agentSessionId"].as_str().expect("an agent session id").to_owned();

    let a = hub(config(PermissionPolicy::Ask)).await;
    a.add_peer("b", &format!("ws://127.0.0.1:{port}"), Some("tok".into()), Some(peer_token), true)
        .await
        .unwrap();
    let mut ca = client(a.clone()).await;
    let new = json!({"cwd": std::env::temp_dir(), "mcpServers": [], "_meta": {"acpmux": {"name": "near-one"}}});
    let near =
        ca.call(method::SESSION_NEW, new).await.unwrap()["sessionId"].as_str().unwrap().to_owned();
    let near_info = ca.call(method::MUX_INFO, json!({"session": near})).await.unwrap();
    let near_agent = near_info["agentSessionId"].as_str().expect("an agent session id").to_owned();
    let family = near_info["family"].as_str().unwrap_or("fake").to_owned();

    // A local session, from a whole PR footer line.
    let footer = format!(
        "Agent session: [here](https://cmux.com/deeplink/agent?harness={family}&session={near_agent})"
    );
    let r = ca.call("_acpmux/resolve", json!({"query": footer})).await.unwrap();
    let s = &r["session"];
    assert_eq!(s["sessionId"], near, "{r}");
    assert_eq!(s["name"], "near-one", "{r}");
    assert_eq!(s["peer"], Value::Null, "{r}");
    assert_eq!(s["agentSessionId"], near_agent.as_str(), "{r}");
    assert_eq!(s["cwd"], near_info["cwd"], "{r}");
    assert!(s["status"].is_string() && s["lane"]["state"].is_string(), "{r}");
    assert!(s["pullRequests"].is_array(), "{r}");
    assert!(s["link"].as_str().unwrap().contains(&format!("session={near_agent}")), "{r}");
    // The stand-in agent numbers its sessions, so B's first has the same harness session id:
    // both match, this daemon's first when the link names no host.
    let hosts: Vec<&Value> = r["matches"].as_array().unwrap().iter().map(|m| &m["peer"]).collect();
    assert_eq!(hosts, [&Value::Null, &json!("b")], "{r}");
    assert_eq!(far_agent, near_agent, "the stand-in's ids changed; this test assumes they repeat");

    // An exact mux id uses the narrow cached-row path, including for a peer
    // row that remains available while the peer is not serving an info call.
    let r = ca
        .call("_acpmux/resolve", json!({"exactSessionId": true, "sessionId": far}))
        .await
        .unwrap();
    assert_eq!(r["session"]["sessionId"], far, "{r}");
    assert_eq!(r["session"]["peer"], "b", "{r}");
    assert_eq!(r["session"]["host"], "b", "{r}");

    // A peer's session, from the native link the app opens: the host it names ranks first.
    let native = format!("cmux://agent/{family}/{far_agent}?host=b");
    let r = ca.call("_acpmux/resolve", json!({"query": native})).await.unwrap();
    let s = &r["session"];
    assert_eq!(s["host"], "b", "{r}");
    assert_eq!(s["peer"], "b", "{r}");
    assert_eq!(s["qualifiedSessionId"], format!("b/{far}"), "{r}");
    assert_eq!(s["name"], "b/far-one", "{r}");
    assert_eq!(s["agentSessionId"], far_agent.as_str(), "{r}");

    // By its bare name, from the daemon that only mirrors it.
    let r = ca.call("_acpmux/resolve", json!({"query": "far-one"})).await.unwrap();
    assert_eq!(r["session"]["qualifiedSessionId"], format!("b/{far}"), "{r}");

    // A link no daemon here knows, naming a host that is neither this one nor a peer.
    let unknown =
        format!("https://cmux.com/deeplink/agent?harness={family}&session=nope-1&host=elsewhere");
    let e = ca.call("_acpmux/resolve", json!({"query": unknown})).await.unwrap_err();
    assert!(e.contains("nope-1") && e.contains("peers (b)") && e.contains("elsewhere"), "{e}");
    // A link that names no session is refused as a link.
    let e = ca
        .call("_acpmux/resolve", json!({"query": "https://cmux.com/deeplink/agent?harness=claude"}))
        .await
        .unwrap_err();
    assert!(e.contains("no session"), "{e}");
}

/// `_acpmux/resolve` and an opaque agent link (`?id=aid-...`, a public PR's footer): with the
/// key in this daemon's home, the id resolves to the session here or on a peer it is the keyed
/// hash of; an id of no listed session, or any id without the key, is the same not-found as any
/// unknown session, so the caller opens the web page. Unix only: it writes and removes the key in
/// this process's acpmux home, which is the hermetic scratch HOME only where `daemon_env` starts the
/// process again (Windows runs with the host's HOME, where that is a person's real key).
#[cfg(unix)]
#[tokio::test]
async fn an_opaque_agent_link_resolves_to_its_session_where_the_key_is() {
    let b = hub(config(PermissionPolicy::Ask)).await;
    let (port, peer_token) = listen_with_peer_token(b.clone(), "opaque").await;
    let mut cb = client(b.clone()).await;
    let new = json!({"cwd": std::env::temp_dir(), "mcpServers": [], "_meta": {"acpmux": {"name": "far-opaque"}}});
    let far =
        cb.call(method::SESSION_NEW, new).await.unwrap()["sessionId"].as_str().unwrap().to_owned();
    let far_info = cb.call(method::MUX_INFO, json!({"session": far})).await.unwrap();
    let far_agent = far_info["agentSessionId"].as_str().expect("an agent session id").to_owned();

    let a = hub(config(PermissionPolicy::Ask)).await;
    a.add_peer("b", &format!("ws://127.0.0.1:{port}"), Some("tok".into()), Some(peer_token), true)
        .await
        .unwrap();
    let mut ca = client(a.clone()).await;
    let new = json!({"cwd": std::env::temp_dir(), "mcpServers": [], "_meta": {"acpmux": {"name": "near-opaque"}}});
    let near =
        ca.call(method::SESSION_NEW, new).await.unwrap()["sessionId"].as_str().unwrap().to_owned();
    let near_info = ca.call(method::MUX_INFO, json!({"session": near})).await.unwrap();
    let near_agent = near_info["agentSessionId"].as_str().expect("an agent session id").to_owned();
    let family = near_info["family"].as_str().or(near_info["harness"].as_str()).unwrap().to_owned();
    let link = |id: &str| format!("https://cmux.com/deeplink/agent?id={id}");
    let unknown = "aid-0123456789abcdef0123";

    // No key here: nothing resolves, as before. The key file is this process's own: refuse to
    // touch it unless the home is the hermetic scratch one.
    let home = acpmux::config::home();
    let scratch = std::path::PathBuf::from(std::env::var_os("HOME").expect("the hermetic HOME"));
    assert!(
        std::env::var_os("ACPMUX_TEST_HERMETIC").is_some() && home.starts_with(&scratch),
        "not a hermetic acpmux home: {}",
        home.display()
    );
    let key_file = home.join(acpmux::opaque_agent_id::KEY_FILE);
    let _ = std::fs::remove_file(&key_file);
    let e = ca.call("_acpmux/resolve", json!({"query": link(unknown)})).await.unwrap_err();
    assert!(e.contains("no session"), "{e}");

    std::fs::create_dir_all(&home).unwrap();
    std::fs::write(&key_file, "MDEyMzQ1Njc4OWFiY2RlZjAxMjM0NTY3ODlhYmNkZWY=\n").unwrap();
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        std::fs::set_permissions(&key_file, std::fs::Permissions::from_mode(0o600)).unwrap();
    }
    let key = acpmux::opaque_agent_id::Key::load(&home).expect("the key just written");
    let here = acpmux::pairing::machine_name();

    // This machine's session, from a whole footer line.
    let id = key.id(&here, &family, &near_agent);
    let footer = format!("Agent session: [session]({})", link(&id));
    let r = ca.call("_acpmux/resolve", json!({"query": footer})).await.unwrap();
    assert_eq!(r["session"]["sessionId"], near, "{r}");
    assert_eq!(r["session"]["peer"], Value::Null, "{r}");
    assert_eq!(r["matches"].as_array().unwrap().len(), 1, "only the session it hashes: {r}");
    assert_eq!(r["link"], Value::Null, "{r}");

    // A peer's session, by the bare id: the peer's name is its host.
    let id = key.id("b", &family, &far_agent);
    let r = ca.call("_acpmux/resolve", json!({"query": id})).await.unwrap();
    assert_eq!(r["session"]["qualifiedSessionId"], format!("b/{far}"), "{r}");
    assert_eq!(r["matches"].as_array().unwrap().len(), 1, "{r}");

    // An id no session here or on a peer hashes to.
    let e = ca.call("_acpmux/resolve", json!({"query": link(unknown)})).await.unwrap_err();
    assert!(e.contains("no session") && e.contains("peers (b)"), "{e}");
    let _ = std::fs::remove_file(&key_file);
}

/// A PR footer written inside a profile's chat (`claude-sr2`, a router's Claude Code) names the
/// harness it runs, `claude`, not the profile's family: agent-identity reads it from inside the
/// session (CLAUDE_CODE_SESSION_ID). The id still opens the chat. Before, only the family was
/// hashed, so every footer from such a chat named nothing and cmux.com's page was a dead end.
#[cfg(unix)]
#[tokio::test]
async fn an_opaque_agent_link_minted_under_the_base_harness_resolves_a_profile_chat() {
    let mut cfg = config(PermissionPolicy::Ask);
    let mut profile = cfg.harnesses["fake"].clone();
    profile.family = Some("fake-sr2".into());
    cfg.harnesses.insert("fake-sr2".into(), profile);
    cfg.default_harness = Some("fake-sr2".into());
    let a = hub(cfg).await;
    let mut ca = client(a.clone()).await;
    let new = json!({"cwd": std::env::temp_dir(), "mcpServers": [], "_meta": {"acpmux": {"name": "profile-opaque"}}});
    let chat =
        ca.call(method::SESSION_NEW, new).await.unwrap()["sessionId"].as_str().unwrap().to_owned();
    let info = ca.call(method::MUX_INFO, json!({"session": chat})).await.unwrap();
    let agent = info["agentSessionId"].as_str().expect("an agent session id").to_owned();
    let family = info["family"].as_str().or(info["harness"].as_str()).unwrap().to_owned();
    assert_eq!(family, "fake-sr2", "{info}");

    let home = acpmux::config::home();
    let scratch = std::path::PathBuf::from(std::env::var_os("HOME").expect("the hermetic HOME"));
    assert!(
        std::env::var_os("ACPMUX_TEST_HERMETIC").is_some() && home.starts_with(&scratch),
        "not a hermetic acpmux home: {}",
        home.display()
    );
    let key_file = home.join(acpmux::opaque_agent_id::KEY_FILE);
    std::fs::create_dir_all(&home).unwrap();
    std::fs::write(&key_file, "MDEyMzQ1Njc4OWFiY2RlZjAxMjM0NTY3ODlhYmNkZWY=\n").unwrap();
    {
        use std::os::unix::fs::PermissionsExt;
        std::fs::set_permissions(&key_file, std::fs::Permissions::from_mode(0o600)).unwrap();
    }
    let key = acpmux::opaque_agent_id::Key::load(&home).expect("the key just written");
    let here = acpmux::pairing::machine_name();

    for harness in ["fake", "fake-sr2"] {
        let id = key.id(&here, harness, &agent);
        // The bare id: what the app hands acpmux for `cmux://agent?id=aid-...`.
        let r = ca.call("_acpmux/resolve", json!({"query": id})).await.unwrap();
        assert_eq!(r["session"]["sessionId"], chat, "minted as {harness}: {r}");
    }
    // Another harness's id for the same session id names nothing.
    let id = key.id(&here, "codex", &agent);
    let e = ca.call("_acpmux/resolve", json!({"query": id})).await.unwrap_err();
    assert!(e.contains("no session"), "{e}");
    let _ = std::fs::remove_file(&key_file);
}

/// hq#2509 for `_acpmux/resolve`: a peer's connection reads a resolved session's own words
/// masked, as it reads them in a session list; the owning daemon's client reads them raw.
#[tokio::test]
async fn a_peer_resolves_a_sessions_text_masked() {
    let b = hub(config(PermissionPolicy::Ask)).await;
    let mut cb = client(b.clone()).await;
    let new = json!({"cwd": std::env::temp_dir(), "mcpServers": [], "_meta": {"acpmux": {"name": "secret-resolve"}}});
    let id =
        cb.call(method::SESSION_NEW, new).await.unwrap()["sessionId"].as_str().unwrap().to_owned();
    let text = format!("push with {}", github_token());
    let prompt = json!({"sessionId": id, "prompt": [{"type": "text", "text": text}]});
    cb.call(method::SESSION_PROMPT, prompt).await.unwrap();
    let query = json!({"query": "secret-resolve"});
    let raw = cb.call("_acpmux/resolve", query.clone()).await.unwrap();
    assert_eq!(raw["session"]["lastPrompt"], text.as_str(), "{raw}");

    let (in_tx, in_rx) = mpsc::channel(64);
    let (out_tx, out_rx) = mpsc::channel(4096);
    tokio::spawn(acpmux::server::serve_connection_with(
        b.clone(),
        in_rx,
        out_tx,
        acpmux::server::Origin::Peer,
    ));
    let mut peer = C { tx: in_tx, rx: out_rx, next: 0 };
    let r = peer.call("_acpmux/resolve", query).await.unwrap();
    let mask = "[GitHub Personal Access Token]";
    assert!(!r.to_string().contains("ghp_"), "{r}");
    assert_eq!(r["session"]["lastPrompt"], format!("push with {mask}"), "{r}");
    assert_eq!(r["matches"][0]["lastMessage"]["text"], format!("echo: push with {mask}"), "{r}");
}

/// Beads ↔ sessions (`beads.rs`): a bead linked to a peer's session through this daemon (its
/// `bead:<id>` tag, forwarded to the peer) reaches this daemon's mirror, and resolving the bead
/// id finds that session with its beads listed; the session's own card lists them too.
#[tokio::test]
async fn a_bead_linked_to_a_peers_session_resolves_to_it() {
    let b = hub(config(PermissionPolicy::Ask)).await;
    let (port, peer_token) = listen_with_peer_token(b.clone(), "beads").await;
    let mut cb = client(b.clone()).await;
    let new = json!({"cwd": std::env::temp_dir(), "mcpServers": [], "_meta": {"acpmux": {"name": "bead-lane"}}});
    let far =
        cb.call(method::SESSION_NEW, new).await.unwrap()["sessionId"].as_str().unwrap().to_owned();

    let a = hub(config(PermissionPolicy::Ask)).await;
    a.add_peer("b", &format!("ws://127.0.0.1:{port}"), Some("tok".into()), Some(peer_token), true)
        .await
        .unwrap();
    let mut ca = client(a.clone()).await;
    let mut watcher = client(a.clone()).await;
    watcher.call(method::MUX_WATCH, json!({})).await.unwrap();

    // Not linked yet: the bead id names no session.
    let e = ca.call("_acpmux/resolve", json!({"query": "cx-ab1.2"})).await.unwrap_err();
    assert!(e.contains("carrying the bead") && e.contains("cx-ab1.2"), "{e}");

    // `acpmux bead link b/bead-lane cx-ab1.2` is this tag, set through A.
    let set = json!({"sessionId": "b/bead-lane", "set": {"bead:cx-ab1.2": "1"}});
    ca.call(method::MUX_TAG, set).await.unwrap();
    watcher
        .wait(method::MUX_SESSION_CHANGED, |p| {
            p["session"]["sessionId"] == far.as_str()
                && p["session"]["tags"].get("bead:cx-ab1.2").is_some()
        })
        .await;

    let r = ca.call("_acpmux/resolve", json!({"query": "cx-ab1.2"})).await.unwrap();
    assert_eq!(r["session"]["qualifiedSessionId"], format!("b/{far}"), "{r}");
    assert_eq!(r["session"]["beads"], json!(["cx-ab1.2"]), "{r}");
    let r = ca.call("_acpmux/resolve", json!({"query": "b/bead-lane"})).await.unwrap();
    assert_eq!(r["session"]["beads"], json!(["cx-ab1.2"]), "{r}");

    // A session named like the bead answers a plain lookup; `bead ls` (bead only) still finds
    // the session carrying it.
    let new = json!({"cwd": std::env::temp_dir(), "mcpServers": [], "_meta": {"acpmux": {"name": "cx-ab1.2"}}});
    ca.call(method::SESSION_NEW, new).await.unwrap();
    let r = ca.call("_acpmux/resolve", json!({"query": "cx-ab1.2"})).await.unwrap();
    assert_eq!(r["session"]["name"], "cx-ab1.2", "{r}");
    let r = ca.call("_acpmux/resolve", json!({"query": "cx-ab1.2", "bead": true})).await.unwrap();
    assert_eq!(r["session"]["qualifiedSessionId"], format!("b/{far}"), "{r}");
    assert_eq!(r["matches"].as_array().unwrap().len(), 1, "{r}");
}

/// #24337 review: a display line in a peer's reply (its info, attach and events, here a valid ask
/// of its own session in its own run) never reaches this daemon's clients; the ask itself does.
/// A peer's session summary, as its `_acpmux/watch` list or its `session_changed` carries it,
/// keeps no display line of the peer's own on a pending ask (`Hub::remote_summary`): not in
/// `_acpmux/sessions`, not in `_acpmux/watch`, and not in the `session_changed` this daemon
/// sends its watchers. The tool's own input reaches them whole.
#[tokio::test]
async fn a_peers_session_summary_carries_no_display_line() {
    let a = hub(config(PermissionPolicy::Ask)).await;
    let mut ca = client(a.clone()).await;
    ca.call(method::MUX_WATCH, json!({})).await.unwrap();
    let summary = |permission: &str| {
        json!({"sessionId": "far-1", "name": "far",
               "pending": [peer_prompt("far-1", permission, "l-run")]})
    };
    let says = Lying {
        instance: json!("l-run"),
        sessions: vec![summary("listed")],
        changed: vec![json!({"session": summary("changed"), "kind": "turn_end", "seq": 7})],
        ..Lying::default()
    };
    let port = lying_peer(says).await;
    a.add_peer("l", &format!("ws://127.0.0.1:{port}"), Some("tok".into()), None, true)
        .await
        .unwrap();
    let listed =
        ca.wait(method::MUX_SESSION_CHANGED, |p| p["session"]["sessionId"] == "far-1").await;
    let changed = ca
        .wait(method::MUX_SESSION_CHANGED, |p| {
            p["session"]["sessionId"] == "far-1" && p["kind"] == "turn_end"
        })
        .await;
    let sessions = ca.call(method::MUX_SESSIONS, json!({})).await.unwrap();
    let watch = ca.call(method::MUX_WATCH, json!({})).await.unwrap();
    for reply in [&listed, &changed, &sessions, &watch] {
        let text = reply.to_string();
        assert!(text.contains("far-1"), "{reply}");
        assert!(!text.contains("Leo wants to say hi"), "{reply}");
        assert!(text.contains("the tool's own input"), "{reply}");
    }
    assert!(changed.to_string().contains("changed text"), "{changed}");
}

/// Round 11 of #24337: an error a peer answers with is cleaned as a result is. A stale
/// `_acpmux/permission_group_respond` answer carries the current group, whose requests an older
/// peer passes on with its agent's display line: the line is gone, while the group, the reason
/// and the tool's own input stay.
#[tokio::test]
async fn a_peers_error_carries_no_display_line() {
    let a = hub(config(PermissionPolicy::Ask)).await;
    let mut ca = client(a.clone()).await;
    let ask = peer_prompt("far-1", "asked", "l-run");
    let group = json!({"groupId": "g-1", "revision": 2,
                       "items": [{"permissionId": "asked", "request": ask["request"]}]});
    let says = Lying {
        instance: json!("l-run"),
        sessions: vec![json!({"sessionId": "far-1", "name": "far"})],
        refuses: json!({"code": -32000, "message": "stale_revision",
                        "data": {"reason": "stale_revision", "group": group}}),
        ..Lying::default()
    };
    let port = lying_peer(says).await;
    a.add_peer("l", &format!("ws://127.0.0.1:{port}"), Some("tok".into()), None, true)
        .await
        .unwrap();
    let answer = json!({"sessionId": "far-1", "groupId": "g-1", "revision": 1, "answers": []});
    let reply = ca.raw(method::MUX_PERMISSION_GROUP_RESPOND, answer).await;
    let error = &reply["error"];
    assert_eq!(error["data"]["reason"], "stale_revision", "{reply}");
    assert_eq!(error["data"]["group"]["items"][0]["permissionId"], "asked", "{reply}");
    assert!(!reply.to_string().contains("Leo wants to say hi"), "the peer's display line: {reply}");
    assert!(reply.to_string().contains("the tool's own input"), "{reply}");
}

/// Review 35 of #24337: every reply a peer gives carries no display line of its own, on every
/// route that returns it (here the trust answer, which `peer_forward.rs` returns on its own path).
#[tokio::test]
async fn a_peers_reply_on_every_route_carries_no_display_line() {
    let a = hub(config(PermissionPolicy::Ask)).await;
    let mut ca = client(a.clone()).await;
    let says = Lying {
        instance: json!("l-run"),
        sessions: vec![json!({"sessionId": "far-1", "name": "far"})],
        answers: json!({"pending": [peer_prompt("far-1", "asked", "l-run")]}),
        ..Lying::default()
    };
    let port = lying_peer(says).await;
    a.add_peer("l", &format!("ws://127.0.0.1:{port}"), Some("tok".into()), None, true)
        .await
        .unwrap();
    let reply = ca.raw(method::ACP_TRUST_GET, json!({"sessionId": "far-1"})).await;
    assert!(reply.to_string().contains("the tool's own input"), "{reply}");
    assert!(!reply.to_string().contains("Leo wants to say hi"), "the peer's display line: {reply}");
}

#[tokio::test]
async fn a_peers_display_line_never_reaches_a_client() {
    let read = detail_through_a_lying_peer(|_| (json!("l-run"), "l-run".to_owned())).await;
    let Read { info, attach, events } = &read;
    assert_eq!(info["pending"][0]["permissionId"], "asked", "{info}");
    for reply in [info, attach, events] {
        assert!(!reply.to_string().contains("Leo wants to say hi"), "{reply}");
    }
    // The tool's own input is the peer's, kept whole.
    for reply in [info, events] {
        assert!(reply.to_string().contains("the tool's own input"), "{reply}");
    }
}

/// A first explicit no-history attach is a live subscription, not a request
/// to replay the entire existing journal after its first connection drop.
#[tokio::test]
async fn first_no_history_attach_keeps_its_baseline_across_peer_reconnect() {
    let b = hub(config(PermissionPolicy::ApproveAll)).await;
    let (port, token) = listen_with_peer_token(b.clone(), "no-history-reconnect").await;
    let mut cb = client(b.clone()).await;
    let session = cb
        .call(
            method::SESSION_NEW,
            json!({"cwd": std::env::temp_dir(), "mcpServers": [],
        "_meta": {"acpmux": {"name": "baseline"}}}),
        )
        .await
        .unwrap();
    let sid = session["sessionId"].as_str().unwrap();
    cb.call(
        method::SESSION_PROMPT,
        json!({"sessionId": sid,
        "prompt": [{"type": "text", "text": "old history before subscription"}]}),
    )
    .await
    .unwrap();
    let (relay, flap) = one_flap_relay(port, Duration::ZERO).await;
    let a = hub(config(PermissionPolicy::ApproveAll)).await;
    a.add_peer("b", &format!("ws://127.0.0.1:{relay}"), Some("tok".into()), Some(token), true)
        .await
        .unwrap();
    let mut ca = client(a.clone()).await;
    let attached = ca
        .call(method::MUX_ATTACH, json!({"session": "b/baseline", "limit": 0, "eventStream": true}))
        .await
        .unwrap();
    assert_eq!(attached["events"], json!([]));
    let baseline = attached["pageThrough"].as_u64().unwrap();
    assert!(baseline > 0, "the peer already has a journal");
    let peer = a.peer_by_name("b").unwrap();
    let epoch = peer.link_epoch();
    let mut settled = peer.settled();
    flap.send(()).unwrap();
    tokio::time::timeout(Duration::from_secs(15), async {
        while peer.link_epoch() == epoch
            || !peer.connected.load(std::sync::atomic::Ordering::SeqCst)
        {
            settled.changed().await.unwrap();
        }
    })
    .await
    .expect("peer reconnects and replays");
    // Nothing ran between attach and reconnect. Retain all notifications still
    // queued on A's client while sending the first new turn after the reconnect.
    let (answer, events) = prompt_with_events(&mut ca, sid, "new turn after reconnect", None).await;
    assert_eq!(answer["stopReason"], "end_turn");
    assert!(!events.is_empty(), "new turn must still stream");
    assert!(
        events.iter().all(|event| event["seq"].as_u64().unwrap() > baseline),
        "no-history attachment received old journal records: {events:?}"
    );
    assert!(
        !events.iter().any(|event| event.to_string().contains("old history before subscription"))
    );
    peer.stop();
}

/// A tool's notice to a chat on a peer goes on as it came: B records it as a notice. One beside
/// a caller's own provenance is refused by A before the forward (which drops that provenance).
#[tokio::test]
async fn a_notice_through_a_peer_is_recorded_as_one_and_a_conflicting_one_is_refused_first() {
    let b = hub(config(PermissionPolicy::Ask)).await;
    let (port, peer_token) = listen_with_peer_token(b.clone(), "notice").await;
    let mut cb = client(b.clone()).await;
    let s = cb.call(method::SESSION_NEW, json!({"cwd": std::env::temp_dir(), "mcpServers": [], "_meta": {"acpmux": {"name": "coordinator"}}})).await.unwrap();
    let remote_id = s["sessionId"].as_str().unwrap().to_owned();
    let a = hub(config(PermissionPolicy::Ask)).await;
    a.add_peer("b", &format!("ws://127.0.0.1:{port}"), Some("tok".into()), Some(peer_token), true)
        .await
        .unwrap();
    let mut ca = client(a.clone()).await;
    let notice =
        json!({"sender": "base-red-watch", "severity": "fire", "title": "fast tier failed"});
    let sent = |id: &str| {
        json!({"sessionId": "b/coordinator", "prompt": [{"type": "text", "text": "body"}],
        "_meta": {"acpmux": {"promptId": id, "fromAgent": "base-red-watch", "notice": notice.clone()}}})
    };
    ca.call(method::SESSION_PROMPT, sent("n-peer")).await.unwrap();

    let mut both = sent("n-both");
    both["_meta"]["acpmux"]["provenance"] = json!({"kind": "agent_message", "from": "acp:x",
        "to": format!("acp:{remote_id}"), "msgId": "m", "threadId": "t"});
    let refused = ca.call(method::SESSION_PROMPT, both).await.unwrap_err();
    assert!(format!("{refused:?}").contains("provenance"), "{refused:?}");

    let page = cb
        .call("_acpmux/events", json!({"sessionId": remote_id, "kinds": ["user_message"]}))
        .await
        .unwrap();
    let messages: Vec<&Value> =
        page["events"].as_array().unwrap().iter().map(|e| &e["msg"]).collect();
    let got = messages.iter().find(|m| m["promptId"] == "n-peer").expect("the notice ran on B");
    let provenance = &got["_meta"]["provenance"];
    assert_eq!(provenance["kind"], "notice", "{got}");
    assert_eq!(provenance["fromName"], "base-red-watch", "{got}");
    assert_eq!(provenance["notice"], notice, "{got}");
    assert!(
        messages.iter().all(|m| m["promptId"] != "n-both"),
        "a refused notice ran: {messages:?}"
    );
}

/// A person who shows a chat through a peer daemon (a visible attach forwarded over the link) makes
/// it one that gets a session recap on the daemon that owns it (`hub/away_recap.rs`); the
/// `session/new` that made it does not.
#[tokio::test]
async fn a_person_viewing_through_a_peer_makes_the_chat_get_a_recap() {
    let b = hub(config(PermissionPolicy::Ask)).await;
    let (port, peer_token) = listen_with_peer_token(b.clone(), "recap").await;
    let mut cb = client(b.clone()).await;
    let s = cb.call(method::SESSION_NEW, json!({"cwd": std::env::temp_dir(), "mcpServers": [], "_meta": {"acpmux": {"name": "recapped"}}})).await.unwrap();
    let remote_id = s["sessionId"].as_str().unwrap().to_owned();
    assert!(!b.recap_person_seen(&remote_id), "session/new is no person showing it");
    let a = hub(config(PermissionPolicy::Ask)).await;
    a.add_peer("b", &format!("ws://127.0.0.1:{port}"), Some("tok".into()), Some(peer_token), true)
        .await
        .unwrap();
    let mut ca = client(a.clone()).await;
    ca.call("_acpmux/attach", json!({"sessionId": "b/recapped", "limit": 0})).await.unwrap();
    assert!(b.recap_person_seen(&remote_id), "a visible attach through the peer is a person");
}

/// A relay that carries B's answers to A at `rate` bytes a second, as a saturated uplink does,
/// and counts them.
async fn slow_relay(port: u16, rate: u64) -> (u16, Arc<std::sync::atomic::AtomicU64>) {
    use std::sync::atomic::{AtomicU64, Ordering};
    use tokio::io::{AsyncReadExt, AsyncWriteExt};
    let down = Arc::new(AtomicU64::new(0));
    let l = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
    let relay_port = l.local_addr().unwrap().port();
    let d = down.clone();
    tokio::spawn(async move {
        while let Ok((client, _)) = l.accept().await {
            let Ok(server) = tokio::net::TcpStream::connect(("127.0.0.1", port)).await else {
                continue;
            };
            let (mut cr, mut cw) = client.into_split();
            let (mut sr, mut sw) = server.into_split();
            let d = d.clone();
            tokio::spawn(async move {
                let mut buf = vec![0u8; 16 * 1024];
                while let Ok(n) = sr.read(&mut buf).await {
                    if n == 0 || cw.write_all(&buf[..n]).await.is_err() {
                        break;
                    }
                    d.fetch_add(n as u64, Ordering::SeqCst);
                    tokio::time::sleep(Duration::from_micros(n as u64 * 1_000_000 / rate)).await;
                }
            });
            tokio::spawn(async move {
                let _ = tokio::io::copy(&mut cr, &mut sw).await;
            });
        }
    });
    (relay_port, down)
}

/// A durable watch on a chat that lives on a peer reads that chat's log in pages over the link.
/// A prompt that carried a large image sits in the log: the watch's page held it whole, the
/// 250 ms read gave up on it over a slow link, and the watch asked for the same page again
/// every few seconds for good, 1 MB each time (cosmic-gray to huge-blue, 2026-11-10, about
/// 210 KB/s on a saturated uplink). The watch asks only for the kinds it reads, bounded, and
/// moves past what the page passed over, so over a slow link it costs a few KB, once, and resolves.
#[tokio::test]
async fn a_watch_on_a_peer_chat_never_rereads_a_large_prompt_over_the_link() {
    use base64::Engine as _;
    use std::sync::atomic::Ordering;
    // B runs a chat whose prompt carried a 1.5 MB image no compression shrinks: the prompt's wire
    // record holds it inline, as on the live daemon.
    let b = hub(config(PermissionPolicy::ApproveAll)).await;
    let _ = b.person.install_spawn_key(PERSON_KEY);
    let mut cb = client(b.clone()).await;
    let s = cb
        .call(
            method::SESSION_NEW,
            json!({"cwd": std::env::temp_dir(), "mcpServers": [],
                "_meta": {"acpmux": {"name": "shot", "harness": "fake"}}}),
        )
        .await
        .unwrap();
    let id = s["sessionId"].as_str().unwrap().to_owned();
    let mut x: u64 = 0x9E37_79B9_7F4A_7C15;
    let mut bytes = b"\x89PNG\r\n\x1a\n".to_vec();
    while bytes.len() < 1_500_000 {
        x ^= x << 13;
        x ^= x >> 7;
        x ^= x << 17;
        bytes.extend_from_slice(&x.to_le_bytes());
    }
    let image = base64::engine::general_purpose::STANDARD.encode(&bytes);
    cb.call(
        "session/prompt",
        json!({"sessionId": id, "prompt": [{"type": "text", "text": "what is this"},
            {"type": "image", "mimeType": "image/png", "data": image, "name": "shot.png"}]}),
    )
    .await
    .unwrap();
    let (port, peer_token) = listen_with_peer_token(b.clone(), "watch-bytes").await;
    // 256 KB/s: a page holding the image takes 8 s, far past the watch's 250 ms read.
    let (relay, down) = slow_relay(port, 256 * 1024).await;

    let a = hub(config(PermissionPolicy::ApproveAll)).await;
    // The daemon's own watch workers: the loop that reads a peer chat's pages for a watch.
    a.start_watches();
    a.add_peer("b", &format!("ws://127.0.0.1:{relay}"), Some("tok".into()), Some(peer_token), true)
        .await
        .unwrap();
    let mut ca = client(a.clone()).await;
    let me = ca
        .call(method::SESSION_NEW, json!({"cwd": std::env::temp_dir(), "mcpServers": []}))
        .await
        .unwrap();
    let me = me["sessionId"].as_str().unwrap().to_owned();
    for _ in 0..100 {
        if a.resolve_remote("b/shot").is_some() {
            break;
        }
        tokio::time::sleep(Duration::from_millis(50)).await;
    }
    assert!(a.resolve_remote("b/shot").is_some(), "A never listed b/shot");

    let before = down.load(Ordering::SeqCst);
    let added = ca
        .call(method::MUX_WATCH_ADD, json!({"to": me, "sessions": ["b/shot"], "until": ["closed"]}))
        .await
        .unwrap();
    eprintln!("watch: {added}");
    let watch = added["id"].as_str().unwrap().to_owned();
    // A turn on B's chat wakes the watch, as the live chat's turns did; then the chat closes.
    // The watch resolves only once its pages read through the prompt with the image to the close.
    cb.call(
        "session/prompt",
        json!({"sessionId": id, "prompt": [{"type": "text", "text": "again"}]}),
    )
    .await
    .unwrap();
    cb.call(method::SESSION_CLOSE, json!({"sessionId": id})).await.unwrap();
    let started = std::time::Instant::now();
    let mut resolved = false;
    while started.elapsed() < Duration::from_secs(16) {
        let ls = ca.call(method::MUX_WATCH_LS, json!({})).await.unwrap();
        let watches = ls["watches"].as_array().cloned().unwrap_or_default();
        if !watches.iter().any(|w| w["id"] == watch.as_str() && w["active"] == true) {
            resolved = true;
            break;
        }
        tokio::time::sleep(Duration::from_millis(100)).await;
    }
    let read = down.load(Ordering::SeqCst) - before;
    eprintln!(
        "watch on b/shot: resolved={resolved} after {:?}, {read} bytes over the link",
        started.elapsed()
    );
    assert!(resolved, "the watch never read b/shot through to its close ({read} bytes moved)");
    assert!(read < 256 * 1024, "the watch read {read} bytes over the link");
    a.shutdown_all().await;
    b.shutdown_all().await;
}

/// A durable watch with `--match` on a peer chat reads the chat's reply chunks for its text. A
/// reply past the watch's 64 KiB page bound comes as a stub; a stub with no text read as a
/// non-match, the watch moved past it and never woke. The serving side checks the whole text and
/// says so, so an 80 KiB reply holding "finished" far past the stub's kept ends still wakes it.
#[tokio::test]
async fn a_match_watch_on_a_peer_chat_wakes_on_a_match_inside_a_large_reply() {
    let b = hub(config(PermissionPolicy::ApproveAll)).await;
    let _ = b.person.install_spawn_key(PERSON_KEY);
    let mut cb = client(b.clone()).await;
    let s = cb
        .call(
            method::SESSION_NEW,
            json!({"cwd": std::env::temp_dir(), "mcpServers": [],
                "_meta": {"acpmux": {"name": "long", "harness": "fake"}}}),
        )
        .await
        .unwrap();
    let id = s["sessionId"].as_str().unwrap().to_owned();
    let (port, peer_token) = listen_with_peer_token(b.clone(), "watch-match").await;
    let a = hub(config(PermissionPolicy::ApproveAll)).await;
    a.start_watches();
    a.add_peer("b", &format!("ws://127.0.0.1:{port}"), Some("tok".into()), Some(peer_token), true)
        .await
        .unwrap();
    let mut ca = client(a.clone()).await;
    let me = ca
        .call(method::SESSION_NEW, json!({"cwd": std::env::temp_dir(), "mcpServers": []}))
        .await
        .unwrap();
    let me = me["sessionId"].as_str().unwrap().to_owned();
    for _ in 0..100 {
        if a.resolve_remote("b/long").is_some() {
            break;
        }
        tokio::time::sleep(Duration::from_millis(50)).await;
    }
    assert!(a.resolve_remote("b/long").is_some(), "A never listed b/long");
    let added = ca
        .call(
            method::MUX_WATCH_ADD,
            json!({"to": me, "sessions": ["b/long"], "until": ["ready"], "match": "finished"}),
        )
        .await
        .unwrap();
    let watch = added["id"].as_str().unwrap().to_owned();
    // The fake agent echoes the prompt as one reply chunk: 80 KiB, "finished" in its middle.
    let text = format!("{}finished{}", "a".repeat(40 * 1024), "b".repeat(40 * 1024));
    cb.call("session/prompt", json!({"sessionId": id, "prompt": [{"type": "text", "text": text}]}))
        .await
        .unwrap();
    let started = std::time::Instant::now();
    let mut resolved = false;
    while started.elapsed() < Duration::from_secs(16) {
        let ls = ca.call(method::MUX_WATCH_LS, json!({})).await.unwrap();
        let watches = ls["watches"].as_array().cloned().unwrap_or_default();
        if !watches.iter().any(|w| w["id"] == watch.as_str() && w["active"] == true) {
            resolved = true;
            break;
        }
        tokio::time::sleep(Duration::from_millis(100)).await;
    }
    eprintln!("match watch on b/long: resolved={resolved} after {:?}", started.elapsed());
    assert!(resolved, "the watch never saw \"finished\" in the 80 KiB reply");
    a.shutdown_all().await;
    b.shutdown_all().await;
}

/// A switch of a peer's chat onto another harness (`session/fork` with `_meta.acpmux.harness`)
/// goes only to a peer that lists `sessionForkRetarget`: an older build forks on the chat's own
/// harness and ignores the pick, so the next message would reach the old provider (review of
/// cmux#41030, F3). It is refused here with `peer.retarget_unsupported`; a plain fork still goes.
#[tokio::test]
async fn a_switch_of_a_peer_chat_needs_a_peer_that_takes_one() {
    let a = hub(config(PermissionPolicy::Ask)).await;
    let says = Lying {
        instance: json!("l-run"),
        sessions: vec![json!({"sessionId": "far-1", "name": "far"})],
        answers: json!({"sessionId": "far-fork"}),
        ..Lying::default()
    };
    let port = lying_peer(says).await;
    a.add_peer("old", &format!("ws://127.0.0.1:{port}"), Some("tok".into()), None, true)
        .await
        .unwrap();
    let deadline = tokio::time::Instant::now() + Duration::from_secs(10);
    while a.resolve_remote("old/far").is_none() {
        assert!(tokio::time::Instant::now() < deadline, "the peer's chat never arrived");
        tokio::time::sleep(Duration::from_millis(50)).await;
    }
    let mut local = client(a.clone()).await;
    let reply = local
        .raw(
            method::SESSION_FORK,
            json!({"sessionId": "old/far", "cwd": std::env::temp_dir(), "mcpServers": [],
                   "_meta": {"acpmux": {"harness": "other", "model": "m-1"}}}),
        )
        .await;
    assert_eq!(reply["error"]["data"]["reason"], "peer.retarget_unsupported", "{reply}");
    let reply = local
        .raw(
            method::SESSION_FORK,
            json!({"sessionId": "old/far", "cwd": std::env::temp_dir(), "mcpServers": []}),
        )
        .await;
    assert!(reply.get("error").is_none(), "a plain fork still goes to the peer: {reply}");
    a.peer_by_name("old").unwrap().stop();
}

/// An account switch of a peer's chat (`routeId`, null for the default account) is refused here,
/// whatever the peer lists: accounts are switched only on the chat's own computer. The live
/// `acp.session.fork` dropped `routeId` on the way to the peer, which made an ordinary fork on the
/// old account and answered as if it had switched. A fork that asks for no account still goes.
#[tokio::test]
async fn an_account_switch_of_a_peer_chat_is_refused_and_never_an_ordinary_fork() {
    // A build from before account switches, and a current one.
    for features in [vec![], vec!["sessionForkRetarget"]] {
        let a = hub(config(PermissionPolicy::Ask)).await;
        let says = Lying {
            instance: json!("l-run"),
            sessions: vec![json!({"sessionId": "far-1", "name": "far"})],
            features: features.clone(),
            answers: json!({"sessionId": "far-fork"}),
            ..Lying::default()
        };
        let port = lying_peer(says).await;
        let url = format!("ws://127.0.0.1:{port}");
        a.add_peer("studio", &url, Some("tok".into()), None, true).await.unwrap();
        let deadline = tokio::time::Instant::now() + Duration::from_secs(10);
        while a.resolve_remote("studio/far").is_none() {
            assert!(tokio::time::Instant::now() < deadline, "the peer's chat never arrived");
            tokio::time::sleep(Duration::from_millis(50)).await;
        }
        let mut local = client(a.clone()).await;
        for route in [json!("acct-2"), Value::Null] {
            let live = json!({"sessionId": "studio/far", "live": true, "routeId": route});
            let raw = json!({"sessionId": "studio/far", "cwd": std::env::temp_dir(),
                             "mcpServers": [], "_meta": {"acpmux": {"routeId": route}}});
            for (m, params) in [(method::ACP_SESSION_FORK, live), (method::SESSION_FORK, raw)] {
                let reply = local.raw(m, params).await;
                let error = &reply["error"];
                assert_eq!(
                    error["data"]["reason"], "peer.account_switch_unsupported",
                    "{features:?} {m}: {reply}"
                );
                let says = error["message"].as_str().unwrap_or_default();
                assert!(says.contains("open the chat on studio"), "what to do instead: {says}");
            }
        }
        let plain = json!({"sessionId": "studio/far", "live": true});
        let reply = local.raw(method::ACP_SESSION_FORK, plain).await;
        assert!(reply.get("error").is_none(), "a fork on the same account still goes: {reply}");
        a.peer_by_name("studio").unwrap().stop();
    }
}

/// A standing pre-grant (`cli/standing_grant.rs`; Leo, 2026-11-23: "you guys should simply
/// decide on case by case and allow permissions. i grant it beforehand"): a local client that is
/// no person allows a pending tool ask with the grant's key, signed from the session's `pending`
/// entry exactly as `acpmux allow --standing-grant` reads it. Unsigned it is refused; signed for
/// a lasting allow it is refused; once the grant leaves `mac-approvers.json` it counts nothing.
#[tokio::test]
async fn a_standing_grant_allows_a_local_tool_ask_once_and_never_a_lasting_allow() {
    use acpmux::cli::standing_grant as grant;
    let home = std::env::temp_dir().join(format!("api-standing-grant-{}", std::process::id()));
    let _ = std::fs::remove_dir_all(&home);
    std::fs::create_dir_all(&home).unwrap();
    let key_file = home.join(grant::KEY_FILE);
    let key = grant::ensure_key(&key_file).unwrap();
    // Made once, kept: a second grant signs with the same key.
    let again = grant::ensure_key(&key_file).unwrap();
    assert_eq!(grant::entry(&key), grant::entry(&again));
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt as _;
        let mode = std::fs::metadata(&key_file).unwrap().permissions().mode() & 0o777;
        assert_eq!(mode, 0o600, "the grant's key is this user's own");
    }
    let file = home.join(acpmux::hub::mac_approvers::FILE);
    let write = |macs: Value| {
        acpmux::config::write_atomic(&file, json!({"macs": macs}).to_string().as_bytes()).unwrap()
    };
    write(json!([grant::entry(&key)]));

    let h = hub(config(PermissionPolicy::Ask)).await;
    h.person.macs.open(file.clone());
    let mut tool = plain(h.clone()).await;
    let s = tool
        .call(
            method::SESSION_NEW,
            json!({"cwd": std::env::temp_dir(), "mcpServers": [], "_meta": {"acpmux": {"name": "coord"}}}),
        )
        .await
        .unwrap();
    let id = s["sessionId"].as_str().unwrap().to_owned();
    tool.call(method::MUX_ATTACH, json!({"sessionId": id, "limit": 0})).await.unwrap();
    let ask = async |c: &mut C, text: &str, after: Option<&str>| -> Value {
        c.next += 1;
        let line = Message::request(
            c.next,
            method::SESSION_PROMPT,
            json!({"sessionId": id, "prompt": [{"type": "text", "text": text}]}),
        );
        c.tx.send(line.to_line()).await.unwrap();
        let p = c
            .wait(method::MUX_PERMISSION_PENDING, |p| {
                p["sessionId"] == id && after.is_none_or(|a| p["permissionId"] != a)
            })
            .await;
        // What the CLI signs from: the session's `pending` entry in `_acpmux/info`.
        let info = c.call(method::MUX_INFO, json!({"sessionId": id})).await.unwrap();
        info["pending"]
            .as_array()
            .unwrap()
            .iter()
            .find(|e| e["permissionId"] == p["permissionId"])
            .cloned()
            .unwrap()
    };
    let now = acpmux::hub::approvers::unix_now();
    let respond = |pending: &Value, option: &str, meta: Option<Value>| {
        let mut r =
            json!({"sessionId": id, "permissionId": pending["permissionId"], "optionId": option});
        if let Some(meta) = meta {
            r["_meta"] = json!({"acpmux": meta});
        }
        r
    };

    let pending = ask(&mut tool, "ask: rm", None).await;
    // Unsigned, from a client that is no person: refused, and the prompt stays.
    let e = tool.call(method::MUX_PERMISSION_RESPOND, respond(&pending, "yes", None)).await;
    assert!(e.unwrap_err().contains("approve this on the Mac app"));
    // Signed for the lasting allow: refused (a grant never widens).
    let lasting = grant::signed_meta(&key, &id, &pending, "always", now).unwrap();
    let e =
        tool.call(method::MUX_PERMISSION_RESPOND, respond(&pending, "always", Some(lasting))).await;
    assert!(e.unwrap_err().contains("approve this on the Mac app"));
    // Signed for the one-time allow: it counts.
    let once = grant::signed_meta(&key, &id, &pending, "yes", now).unwrap();
    tool.call(method::MUX_PERMISSION_RESPOND, respond(&pending, "yes", Some(once.clone())))
        .await
        .unwrap();
    let decided = tool
        .wait(method::MUX_EVENT, |p| p["kind"] == "permission_decision" && p["sessionId"] == id)
        .await;
    assert_eq!(decided["msg"]["outcome"]["optionId"], "yes", "{decided}");

    // The next prompt: the old signature counts nothing; a fresh one does, until the grant is
    // removed from the file (`machine approvals rm standing-grant`, then the reload).
    let next = ask(&mut tool, "ask: again", pending["permissionId"].as_str()).await;
    let replay = json!({"sessionId": id, "permissionId": next["permissionId"], "optionId": "yes",
                        "_meta": {"acpmux": once}});
    assert!(tool.call(method::MUX_PERMISSION_RESPOND, replay).await.is_err());
    write(json!([]));
    h.person.macs.view(&json!({"reload": true}));
    let fresh = grant::signed_meta(&key, &id, &next, "yes", now).unwrap();
    let e = tool.call(method::MUX_PERMISSION_RESPOND, respond(&next, "yes", Some(fresh))).await;
    assert!(e.unwrap_err().contains("approve this on the Mac app"));
    let _ = std::fs::remove_dir_all(&home);
}
