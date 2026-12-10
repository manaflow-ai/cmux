//! D13 across a peer link: the owner's own paired phone controls a Claude chat started on
//! another of the owner's machines, through the Mac it is paired with (Leo, 2026-11-15: "im still
//! hitting the \"Only the cmux app on this Mac can control a Claude chat started on this
//! mac...\" when i try to type from iphone").
//!
//! Daemon A (the Mac the phone pairs with) mirrors daemon B (another machine of the owner, its
//! coordinator's host) as peer `b`. A Claude chat B started itself runs with the owner's Claude
//! rules there. While the phone's Full access is on, A forwards its request as its app pane's
//! (`via: app`), which B serves as the owner's daemon, and cancels it there once that setting goes
//! off or the phone is removed (T45). While it is off, A forwards it with `via: web`, so B holds
//! it to the Web's rules, and B has no record of A's phone: before this, B refused it as any
//! remote device. Now A says on the request that it is the owner's own phone
//! (`_meta.acpmux.ownerPhone`, by A's own pairing store, as it says `personVerified`), and B takes
//! that word from a link that presented its peer token only: that link already controls every
//! chat of B as the owner's daemon. A's other Web clients, a forged claim from one of them, and a
//! paired machine's claim stay refused.

// Unix only until the Windows port runs the daemon (cmux::local_socket).
#![cfg(unix)]

#[path = "support/daemon_env.rs"]
mod daemon_env;
// This process runs stand-in agents (the fake agents under tests/).
const HERMETIC: daemon_env::Process = daemon_env::Process::stand_in();

use acpmux::config::{Config, StoreMode};
use acpmux::hub::Hub;
use acpmux::pairing::Role;
use acpmux::rpc::{Message, method};
use acpmux::server::peer_auth::PeerAuth;
use acpmux::server::{
    ConnAuth, Origin, WsAuth, bind_ws, serve_connection_authed, serve_connection_device,
    serve_ws_with,
};
use serde_json::{Value, json};
use std::path::{Path, PathBuf};
use std::sync::Arc;
use std::time::Duration;
use tokio::sync::mpsc;

const FAKE_CLAUDE: &str = concat!(env!("CARGO_MANIFEST_DIR"), "/tests/fake_claude.py");

fn dir(tag: &str) -> PathBuf {
    let d = std::env::temp_dir().join(format!("arlcp-{tag}-{}", std::process::id()));
    let _ = std::fs::remove_dir_all(&d);
    std::fs::create_dir_all(d.join("work")).unwrap();
    std::fs::canonicalize(&d).unwrap()
}

fn hub(d: &Path) -> Arc<Hub> {
    let _ = HERMETIC;
    let mut cfg: Config = serde_json::from_value(json!({
        "harnesses": {"fakeclaude": {"argv": ["python3", FAKE_CLAUDE], "kind": "claude-stdio"}},
        "defaultHarness": "fakeclaude",
        "permissionPolicy": "ask",
        "webRoots": [d.join("work")],
    }))
    .unwrap();
    cfg.store.mode = StoreMode::Memory;
    let store = acpmux::store::open(&cfg.store, Path::new("/nonexistent")).unwrap();
    Hub::new(cfg, store)
}

struct Client(mpsc::Sender<String>, mpsc::Receiver<String>, i64);

impl Client {
    fn new(hub: &Arc<Hub>, origin: Origin, auth: ConnAuth) -> Self {
        let (in_tx, in_rx) = mpsc::channel(64);
        let (out_tx, out_rx) = mpsc::channel(4096);
        tokio::spawn(serve_connection_authed(hub.clone(), in_rx, out_tx, origin, auth));
        Client(in_tx, out_rx, 0)
    }

    /// A connection that presented the paired credential `token`, served as its role says (a
    /// phone as Web under its own id, as the Mac's mobile host connects for it).
    fn device(hub: &Arc<Hub>, token: &str) -> Self {
        let proof = hub.pairing.device_for(token).expect("a live credential");
        let (in_tx, in_rx) = mpsc::channel(64);
        let (out_tx, out_rx) = mpsc::channel(4096);
        tokio::spawn(serve_connection_device(hub.clone(), in_rx, out_tx, proof));
        Client(in_tx, out_rx, 0)
    }

    async fn call(&mut self, m: &str, params: Value) -> Value {
        let id = self.send(m, params).await;
        self.reply(id).await
    }

    async fn send(&mut self, m: &str, params: Value) -> i64 {
        self.2 += 1;
        self.0.send(Message::request(self.2, m, params).to_line()).await.unwrap();
        self.2
    }

    async fn reply(&mut self, id: i64) -> Value {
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

    async fn prompt(&mut self, s: &str, text: &str, meta: Value) -> Value {
        let p = json!({"sessionId": s, "prompt": [{"type": "text", "text": text}], "_meta": {"acpmux": meta}});
        self.call("session/prompt", p).await
    }
}

fn reason(v: &Value) -> &str {
    v["error"]["data"]["reason"].as_str().unwrap_or_default()
}

async fn until_connected(a: &Hub, name: &str) {
    let peer = a.peer_by_name(name).expect("the peer");
    let mut settled = peer.settled();
    let wait = async {
        while a.peers().into_iter().find(|p| p["name"] == name).expect("listed")["state"]
            != "connected"
        {
            settled.changed().await.expect("peer gone");
        }
    };
    tokio::time::timeout(Duration::from_secs(60), wait).await.expect("the peer never connected");
}

/// B serves WebSocket with its peer token and runs a Claude chat it started itself (named
/// `coord`); A mirrors B as peer `b`. Returns A, B, B's chat id and the homes to remove.
async fn two_daemons(tag: &str) -> (Arc<Hub>, Arc<Hub>, String, Vec<PathBuf>) {
    let db = dir(&format!("{tag}-b"));
    let b = hub(&db);
    let home = std::env::temp_dir().join(format!("arlcp-{tag}-home-{}", std::process::id()));
    let _ = std::fs::remove_dir_all(&home);
    let auth = PeerAuth::create(&home).unwrap();
    let token = std::fs::read_to_string(acpmux::server::peer_auth::token_path(&home)).unwrap();
    let l = bind_ws("127.0.0.1:0").await.unwrap();
    let port = l.local_addr().unwrap().port();
    tokio::spawn(serve_ws_with(
        b.clone(),
        l,
        "tok".into(),
        WsAuth { local_app: None, peer: Some(Arc::new(auth)) },
    ));
    let mut local = Client::new(&b, Origin::Local, ConnAuth::LocalSocket);
    let p =
        json!({"cwd": db.join("work"), "mcpServers": [], "_meta": {"acpmux": {"name": "coord"}}});
    let r = local.call("session/new", p).await;
    let id = r["result"]["sessionId"].as_str().unwrap_or_else(|| panic!("{r}")).to_owned();
    let r = local.prompt(&id, "hello", json!({})).await;
    assert!(r.get("error").is_none(), "{r}");
    let da = dir(&format!("{tag}-a"));
    let a = hub(&da);
    a.add_peer("b", &format!("ws://127.0.0.1:{port}"), Some("tok".into()), Some(token), true)
        .await
        .unwrap();
    until_connected(&a, "b").await;
    (a, b, id, vec![db, da, home])
}

async fn end(a: Arc<Hub>, b: Arc<Hub>, dirs: Vec<PathBuf>) {
    b.shutdown_all().await;
    a.shutdown_all().await;
    for d in dirs {
        let _ = std::fs::remove_dir_all(d);
    }
}

/// The owner's phone, paired with A, sends to B's Claude chat through A, and it runs; it stops
/// it too. The chat runs in the mode B gave it (the stand-in Claude starts in
/// `bypassPermissions`), which the phone's Full-access setting (on by default) covers, as it
/// does for a chat on A itself.
#[tokio::test]
async fn the_owners_phone_controls_a_claude_chat_a_peer_started_through_its_mac() {
    let (a, b, _id, dirs) = two_daemons("phone").await;
    let (_, token) = a.pairing.issue_phone("phone-iphone").unwrap();
    let mut phone = Client::device(&a, &token);
    let r = phone.prompt("b/coord", "hello from the phone", json!({})).await;
    assert_eq!(r["result"]["stopReason"], "end_turn", "{r}");
    let r = phone.call("session/cancel", json!({"sessionId": "b/coord"})).await;
    assert_ne!(reason(&r), "remote.local_claude_session", "{r}");
    end(a, b, dirs).await;
}

/// With the phone's Full-access setting off, B is still told it is the owner's phone (no D13
/// refusal) but holds it to the Web's asking-mode rule, as A does for its own chats.
#[tokio::test]
async fn the_phones_full_access_off_on_its_mac_puts_the_asking_rule_back_on_the_peer() {
    let (a, b, _id, dirs) = two_daemons("phone-off").await;
    let (device, token) = a.pairing.issue_phone("phone-iphone").unwrap();
    a.pairing.set_full_access(&device.id, false).unwrap();
    let mut phone = Client::device(&a, &token);
    let r = phone.prompt("b/coord", "off", json!({})).await;
    assert_eq!(reason(&r), "remote.mode_not_asking", "{r}");
    end(a, b, dirs).await;
}

/// Everyone else A forwards for stays refused on B: A's dashboard client, the same client naming
/// itself the owner's phone, and a paired `client` machine forwarding for its Web client.
#[tokio::test]
async fn others_through_the_mac_and_forged_phone_claims_stay_refused() {
    let (a, b, _id, dirs) = two_daemons("others").await;
    let forged = json!({"ownerPhone": {"device": "dv_forged", "fullAccess": true, "epoch": 1}});
    let laptop = a.pairing.issue("laptop", Role::Client).unwrap().1;
    for (who, mut c, meta) in [
        ("dashboard", Client::new(&a, Origin::Web, ConnAuth::ListenerToken), json!({})),
        ("forged dashboard", Client::new(&a, Origin::Web, ConnAuth::ListenerToken), forged.clone()),
        (
            "client machine",
            Client::device(&a, &laptop),
            json!({"via": "web", "ownerPhone": {"device": "dv_forged", "fullAccess": true, "epoch": 1}}),
        ),
    ] {
        let r = c.prompt("b/coord", "hi", meta).await;
        assert_eq!(reason(&r), "remote.local_claude_session", "{who}: {r}");
    }
    // On B itself, the claim from anything but a peer daemon's own link counts for nothing.
    let mut web = Client::new(&b, Origin::Web, ConnAuth::ListenerToken);
    let r = web.prompt("coord", "hi", forged).await;
    assert_eq!(reason(&r), "remote.local_claude_session", "B's own Web client: {r}");
    end(a, b, dirs).await;
}

/// B takes the claim from its owner's peer daemon only when that daemon forwards for a Web
/// client of its own (`via: web`); the owner's daemon asking for itself is the owner already.
#[tokio::test]
async fn a_peer_daemons_claim_counts_only_on_its_own_link() {
    let d = dir("direct");
    let b = hub(&d);
    let mut local = Client::new(&b, Origin::Local, ConnAuth::LocalSocket);
    let p =
        json!({"cwd": d.join("work"), "mcpServers": [], "_meta": {"acpmux": {"name": "coord"}}});
    let id = local.call("session/new", p).await["result"]["sessionId"].as_str().unwrap().to_owned();
    let claim = json!({"via": "web", "ownerPhone": {"device": "dv_forged", "fullAccess": true, "epoch": 1}});
    let mut peer = Client::new(&b, Origin::Peer, ConnAuth::PeerToken);
    let r = peer.prompt(&id, "from the owner's phone", claim.clone()).await;
    assert_eq!(r["result"]["stopReason"], "end_turn", "{r}");
    let mut unclaimed = Client::new(&b, Origin::Peer, ConnAuth::PeerToken);
    let r = unclaimed.prompt(&id, "a web client", json!({"via": "web"})).await;
    assert_eq!(reason(&r), "remote.local_claude_session", "{r}");
    let laptop = b.pairing.issue("laptop", Role::Client).unwrap().1;
    let r = Client::device(&b, &laptop).prompt(&id, "a paired machine", claim).await;
    assert_eq!(reason(&r), "remote.local_claude_session", "{r}");
    b.shutdown_all().await;
    let _ = std::fs::remove_dir_all(&d);
}

/// Review F1, for the phone served as the app's pane (T45): what the phone started on B through
/// A ends with the phone's own setting, and B is told nothing of the phone but its claim's key.
/// A's person turns the phone's Full access off or removes it: A cancels the phone's prompt on B
/// (`$/cancel_request`, `owner_phone_app::wait_on_turn`), and B stops exactly that turn.
#[tokio::test]
async fn turning_the_phone_off_or_removing_it_on_its_mac_takes_it_back_on_the_peer() {
    let (a, b, id, dirs) = two_daemons("revoke").await;
    let mut mac = Client::new(&a, Origin::Local, ConnAuth::LocalSocket);
    let mut on_b = Client::new(&b, Origin::Local, ConnAuth::LocalSocket);
    for step in ["turn-off", "remove"] {
        // A phone of its own each time: a new credential keeps the setting of the one it replaces.
        let name = format!("phone-{step}");
        let (device, token) = a.pairing.issue_phone(&name).unwrap();
        let mut phone = Client::device(&a, &token);
        let p = json!({"sessionId": "b/coord", "prompt": [{"type": "text", "text": "long-step"}]});
        let turn = phone.send("session/prompt", p).await;
        let deadline = tokio::time::Instant::now() + Duration::from_secs(20);
        while on_b.call("_acpmux/info", json!({"sessionId": id})).await["result"]["turn"].is_null()
        {
            assert!(tokio::time::Instant::now() < deadline, "{step}: the phone's turn never ran");
            tokio::time::sleep(Duration::from_millis(20)).await;
        }
        match step {
            "turn-off" => {
                let p = json!({"id": device.id, "fullAccess": false});
                let r = mac.call("_acpmux/pair_set", p).await;
                assert!(r.get("error").is_none(), "{r}");
            }
            _ => {
                let r = mac.call("_acpmux/pair_revoke", json!({"id": device.id})).await;
                assert!(r.get("error").is_none(), "{r}");
            }
        }
        // Well inside the stand-in's 20 s step, which also ends as cancelled when nothing stops it.
        let deadline = tokio::time::Instant::now() + Duration::from_secs(10);
        while !on_b.call("_acpmux/info", json!({"sessionId": id})).await["result"]["turn"].is_null()
        {
            assert!(tokio::time::Instant::now() < deadline, "{step}: the phone's turn runs on B");
            tokio::time::sleep(Duration::from_millis(20)).await;
        }
        // Its result is written after the turn shows none.
        last_cancelled(&b, &id).await.unwrap_or_else(|e| panic!("{step}: {e}"));
        let r = phone.reply(turn).await;
        assert!(r.get("error").is_some(), "{step}: {r}");
        assert!(b.pairing.vouched_for_tests().is_empty(), "{step}: B holds a record of the phone");
    }
    end(a, b, dirs).await;
}

/// The cancel stops only the phone's own prompt (`Hub::stop_cancelled_prompt`): a turn the owner
/// started on B runs on when the phone's prompt waits behind it and the phone is removed, and the
/// phone's prompt leaves B's queue unrun.
#[tokio::test]
async fn removing_the_phone_on_its_mac_stops_only_its_own_prompt_on_the_peer() {
    let (a, b, id, dirs) = two_daemons("only-its-own").await;
    let mut on_b = Client::new(&b, Origin::Local, ConnAuth::LocalSocket);
    let p = json!({"sessionId": id, "prompt": [{"type": "text", "text": "long-step"}]});
    let owners = on_b.send("session/prompt", p).await;
    let deadline = tokio::time::Instant::now() + Duration::from_secs(20);
    while on_b.call("_acpmux/info", json!({"sessionId": id})).await["result"]["turn"].is_null() {
        assert!(tokio::time::Instant::now() < deadline, "the owner's turn never ran");
        tokio::time::sleep(Duration::from_millis(20)).await;
    }
    let (device, token) = a.pairing.issue_phone("phone-iphone").unwrap();
    let mut phone = Client::device(&a, &token);
    let p = json!({"sessionId": "b/coord", "prompt": [{"type": "text", "text": "hello"}]});
    let queued = phone.send("session/prompt", p).await;
    let deadline = tokio::time::Instant::now() + Duration::from_secs(20);
    while b.resolve(&id).unwrap().queued() == 0 {
        assert!(tokio::time::Instant::now() < deadline, "the phone's prompt never queued on B");
        tokio::time::sleep(Duration::from_millis(20)).await;
    }
    let mut mac = Client::new(&a, Origin::Local, ConnAuth::LocalSocket);
    let r = mac.call("_acpmux/pair_revoke", json!({"id": device.id})).await;
    assert!(r.get("error").is_none(), "{r}");
    let r = phone.reply(queued).await;
    assert!(r.get("error").is_some(), "{r}");
    let deadline = tokio::time::Instant::now() + Duration::from_secs(20);
    while b.resolve(&id).unwrap().queued() != 0 {
        assert!(tokio::time::Instant::now() < deadline, "the phone's prompt stayed queued on B");
        tokio::time::sleep(Duration::from_millis(20)).await;
    }
    let info = on_b.call("_acpmux/info", json!({"sessionId": id})).await;
    assert!(!info["result"]["turn"].is_null(), "the owner's turn was stopped: {info}");
    let r = on_b.call("session/cancel", json!({"sessionId": id})).await;
    assert!(r.get("error").is_none(), "{r}");
    let r = on_b.reply(owners).await;
    assert_eq!(r["result"]["stopReason"], "cancelled", "{r}");
    end(a, b, dirs).await;
}

/// A notice from anything but a peer-token link changes nothing; the end of the link takes back
/// every phone vouched for on it (fail closed).
#[tokio::test]
async fn only_the_peer_daemon_takes_a_phone_back_and_its_link_end_takes_back_all() {
    let d = dir("unvouch");
    let b = hub(&d);
    let mut local = Client::new(&b, Origin::Local, ConnAuth::LocalSocket);
    let p =
        json!({"cwd": d.join("work"), "mcpServers": [], "_meta": {"acpmux": {"name": "coord"}}});
    let id = local.call("session/new", p).await["result"]["sessionId"].as_str().unwrap().to_owned();
    let claim = |epoch: u64| json!({"via": "web", "ownerPhone": {"device": "dv_phone", "fullAccess": true, "epoch": epoch}});
    let mut peer = Client::new(&b, Origin::Peer, ConnAuth::PeerToken);
    let r = peer.prompt(&id, "from the owner's phone", claim(100)).await;
    assert_eq!(r["result"]["stopReason"], "end_turn", "{r}");
    let changed = json!({"device": "dv_phone", "fullAccess": null, "epoch": 200});
    let mut web = Client::new(&b, Origin::Web, ConnAuth::ListenerToken);
    let r = web.call("_acpmux/owner_phone_changed", changed.clone()).await;
    assert!(r.get("error").is_some(), "{r}");
    assert_eq!(b.pairing.vouched_for_tests().len(), 1);
    let off = json!({"device": "dv_phone", "fullAccess": false, "epoch": 200});
    let r = peer.call("_acpmux/owner_phone_changed", off).await;
    assert!(r.get("error").is_none(), "{r}");
    assert!(!b.pairing.vouched_for_tests()[0].1);
    // Review F1 (follow-up): a claim the Mac read before it turned the phone off, arriving after
    // the notice, does not put Full access back; one it read after (the person turned it on
    // again) does.
    peer.prompt(&id, "a late claim", claim(150)).await;
    assert!(!b.pairing.vouched_for_tests()[0].1, "a stale claim restored Full access");
    peer.prompt(&id, "on again", claim(300)).await;
    assert!(b.pairing.vouched_for_tests()[0].1);
    // After a removal, a late claim vouches for nothing.
    let removed = json!({"device": "dv_phone", "fullAccess": null, "epoch": 400});
    let r = peer.call("_acpmux/owner_phone_changed", removed).await;
    assert!(r.get("error").is_none(), "{r}");
    assert!(b.pairing.vouched_for_tests().is_empty());
    let r = peer.prompt(&id, "a late claim", claim(350)).await;
    assert_eq!(reason(&r), "remote.local_claude_session", "{r}");
    assert!(b.pairing.vouched_for_tests().is_empty());
    peer.prompt(&id, "a new phone record", claim(500)).await;
    assert_eq!(b.pairing.vouched_for_tests().len(), 1);
    drop(peer);
    let gone = async {
        while !b.pairing.vouched_for_tests().is_empty() {
            tokio::time::sleep(Duration::from_millis(20)).await;
        }
    };
    tokio::time::timeout(Duration::from_secs(10), gone)
        .await
        .expect("the link's end kept the phone");
    b.shutdown_all().await;
    let _ = std::fs::remove_dir_all(&d);
}

/// A stand-in peer serving one chat, `lane`, that sends on each request and notification it gets
/// as `(method, params)`: what A tells a peer, as the peer reads it.
async fn recording_peer() -> (u16, mpsc::UnboundedReceiver<(String, Value)>) {
    recording_peer_with(false).await
}

async fn recording_peer_with(holds: bool) -> (u16, mpsc::UnboundedReceiver<(String, Value)>) {
    use futures_util::{SinkExt, StreamExt};
    use tokio_tungstenite::tungstenite::Message as Ws;
    let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
    let port = listener.local_addr().unwrap().port();
    let (got, received) = mpsc::unbounded_channel();
    tokio::spawn(async move {
        while let Ok((tcp, _)) = listener.accept().await {
            let Ok(mut ws) = acpmux::server::accept_ws(tcp).await else { continue };
            let got = got.clone();
            tokio::spawn(async move {
                // Non-text frames (the client's pings) are not requests: skip them.
                while let Some(Ok(frame)) = ws.next().await {
                    let Ws::Text(text) = frame else { continue };
                    let (id, m, params) = match Message::parse(&text) {
                        Ok(Message::Request { id, method, params }) => (Some(id), method, params),
                        Ok(Message::Notification { method, params }) => (None, method, params),
                        _ => continue,
                    };
                    let params = params.unwrap_or(Value::Null);
                    let long = params.to_string().contains("long-step");
                    let _ = got.send((m.clone(), params));
                    let Some(id) = id else { continue };
                    if holds && long && m == method::SESSION_PROMPT {
                        continue;
                    }
                    let lane = json!({"sessionId": "remote-lane", "name": "lane", "harness": "fake", "status": "idle"});
                    // One that holds a turn hears cancels, as an acpmux from before the claim.
                    let features =
                        if holds { json!(["cancelRequest", "cancelRequestV2"]) } else { json!([]) };
                    let result = match m.as_str() {
                        method::INITIALIZE => json!({"protocolVersion": 1, "_meta": {"acpmux": {
                            "version": "0", "build": "fake", "origin": "peer", "features": features,
                            "trustGate": true}}}),
                        method::MUX_WATCH => json!({"sessions": [lane]}),
                        method::SESSION_PROMPT => json!({"stopReason": "end_turn"}),
                        _ => json!({}),
                    };
                    let line = Message::ok(id, result).to_line();
                    if ws.send(Ws::Text(line.trim_end().to_owned().into())).await.is_err() {
                        return;
                    }
                }
            });
        }
    });
    (port, received)
}

/// T45: a request of the phone served as the app's pane (`server/pairing.rs` `origin_of`) goes
/// to a peer `via: app`, as the app's own does, without the phone's identity (`ownerPhone`): a
/// peer learns of the phone only its claim's opaque key (`appPhone`), never its name.
#[tokio::test]
async fn the_phone_as_the_apps_pane_reaches_a_peer_without_its_identity() {
    let d = dir("app-forward");
    let a = hub(&d);
    let (port, mut got) = recording_peer().await;
    let url = format!("ws://127.0.0.1:{port}");
    a.add_peer("rec", &url, Some("tok".into()), None, true).await.unwrap();
    until_connected(&a, "rec").await;
    let deadline = tokio::time::Instant::now() + Duration::from_secs(20);
    while a.resolve_remote("rec/lane").is_none() {
        assert!(tokio::time::Instant::now() < deadline, "rec/lane was never mirrored");
        tokio::time::sleep(Duration::from_millis(20)).await;
    }
    let (_device, token) = a.pairing.issue_phone("phone-iphone").unwrap();
    let mut phone = Client::device(&a, &token);
    let r = phone.prompt("rec/lane", "hello", json!({})).await;
    assert!(r.get("error").is_none(), "{r}");
    let r = phone.call("session/cancel", json!({"sessionId": "rec/lane"})).await;
    assert!(r.get("error").is_none(), "{r}");
    for m in [method::SESSION_PROMPT, method::SESSION_CANCEL] {
        let p = loop {
            let (seen, p) = tokio::time::timeout(Duration::from_secs(20), got.recv())
                .await
                .unwrap_or_else(|_| panic!("no {m} reached the peer"))
                .expect("the stand-in peer ended");
            if seen == m {
                break p;
            }
        };
        assert_eq!(p.pointer("/_meta/acpmux/via"), Some(&json!("app")), "{m}: {p}");
        assert!(p.pointer("/_meta/acpmux/ownerPhone").is_none(), "{m} named the phone: {p}");
    }
    a.shutdown_all().await;
    let _ = std::fs::remove_dir_all(&d);
}

/// The unix socket, proven as the person at A's app (`hub/person.rs`), as the Mac app is.
async fn person(hub: &Arc<Hub>) -> Client {
    const KEY: &str = "0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef";
    let _ = hub.person.install_spawn_key(KEY);
    let mut c = Client::new(hub, Origin::Local, ConnAuth::LocalSocket);
    let init = c.call("initialize", json!({"protocolVersion": 1})).await;
    let challenge = &init["result"]["_meta"]["acpmux"]["personChallenge"];
    let proof = acpmux::hub::person::person_proof(
        KEY,
        acpmux::hub::person::TRANSPORT_UNIX,
        challenge["nonce"].as_str().unwrap(),
        challenge["connection"].as_str().unwrap(),
    )
    .unwrap();
    let r = c.call("_acpmux/person_prove", json!({"proof": proof})).await;
    assert!(r.get("error").is_none(), "{r}");
    c
}

/// Whether B's chat `id` runs a turn now.
async fn runs(on_b: &mut Client, id: &str) -> bool {
    !on_b.call("_acpmux/info", json!({"sessionId": id})).await["result"]["turn"].is_null()
}

/// Waits up to `secs` for B's chat `id` to run a turn (`running`) or none.
async fn until_runs(on_b: &mut Client, id: &str, running: bool, secs: u64, why: &str) {
    let deadline = tokio::time::Instant::now() + Duration::from_secs(secs);
    while runs(on_b, id).await != running {
        assert!(tokio::time::Instant::now() < deadline, "{why}");
        tokio::time::sleep(Duration::from_millis(20)).await;
    }
}

/// The newest turn result of B's chat `id` is a cancel within ten seconds (it is written after
/// the turn shows none); else that result, and B's newest records.
async fn last_cancelled(b: &Hub, id: &str) -> Result<(), String> {
    let deadline = tokio::time::Instant::now() + Duration::from_secs(10);
    loop {
        let ended = b.events(id, 0, 10_000).unwrap();
        let last = ended.iter().rev().find(|e| e.kind == "turn_result").expect("a turn result");
        if last.msg["stopReason"] == "cancelled" {
            return Ok(());
        }
        if tokio::time::Instant::now() >= deadline {
            let kinds: Vec<_> = ended.iter().rev().take(30).map(|e| (&e.kind, &e.msg)).collect();
            return Err(format!("{}\n{kinds:?}", last.msg));
        }
        tokio::time::sleep(Duration::from_millis(20)).await;
    }
}

/// The phone's prompt starts on B through A (a stand-in step of 20 s, which ends as cancelled
/// too when nothing stops it, so each check here comes well inside it).
async fn phones_long_turn(a: &Arc<Hub>, on_b: &mut Client, id: &str) -> (String, Client) {
    let (device, token) = a.pairing.issue_phone("phone-iphone").unwrap();
    let mut phone = Client::device(a, &token);
    let p = json!({"sessionId": "b/coord", "prompt": [{"type": "text", "text": "long-step"}]});
    phone.send("session/prompt", p).await;
    until_runs(on_b, id, true, 20, "the phone's turn never ran on B").await;
    (device.id, phone)
}

/// #77642 gap (a): A no longer waits on the phone's prompt on B (the phone hung up, or A's daemon
/// restarted), and then A's person turns the phone's Full access off or removes it. B ends the
/// prompt by the phone's claim (`_meta.acpmux.appPhone`), which the change notice names.
#[tokio::test]
async fn a_prompt_the_mac_no_longer_waits_on_ends_on_the_peer_with_the_phones_access() {
    for case in ["hang-up-off", "hang-up-remove", "restart-off"] {
        let (mut a, b, id, dirs) = two_daemons(case).await;
        let path = dirs[1].join("pairing.json");
        a.pairing.persist_at(path.clone());
        let mut on_b = Client::new(&b, Origin::Local, ConnAuth::LocalSocket);
        let (device, phone) = phones_long_turn(&a, &mut on_b, &id).await;
        drop(phone);
        if case == "restart-off" {
            let url = a.peer_by_name("b").expect("the peer").url.clone();
            a.shutdown_all().await;
            // A's daemon starts again on its pairing.json and mirrors B again.
            a = hub(&dirs[1]);
            a.pairing.persist_at(path);
            let token = acpmux::server::peer_auth::token_path(&dirs[2]);
            let token = std::fs::read_to_string(token).unwrap();
            a.add_peer("b", &url, Some("tok".into()), Some(token), true).await.unwrap();
            until_connected(&a, "b").await;
        }
        tokio::time::sleep(Duration::from_secs(1)).await;
        assert!(runs(&mut on_b, &id).await, "{case}: B stopped the turn on its own");
        let mut mac = Client::new(&a, Origin::Local, ConnAuth::LocalSocket);
        let r = if case.ends_with("remove") {
            mac.call("_acpmux/pair_revoke", json!({"id": device})).await
        } else {
            mac.call("_acpmux/pair_set", json!({"id": device, "fullAccess": false})).await
        };
        assert!(r.get("error").is_none(), "{case}: {r}");
        until_runs(&mut on_b, &id, false, 10, &format!("{case}: the phone's turn runs on B")).await;
        last_cancelled(&b, &id).await.unwrap_or_else(|e| panic!("{case}: {e}"));
        end(a, b, dirs).await;
    }
}

/// #77642 gap (b): the Mac app issues the phone a new credential mid-turn (each launch, each
/// reconnect): the same phone, so its prompt on B runs on, and A's later turn-off still ends it.
#[tokio::test]
async fn a_new_credential_for_the_phone_cancels_nothing_on_the_peer() {
    let (a, b, id, dirs) = two_daemons("reissue").await;
    let mut on_b = Client::new(&b, Origin::Local, ConnAuth::LocalSocket);
    let (_, phone) = phones_long_turn(&a, &mut on_b, &id).await;
    // As the Mac app reissues it (the person, proven), which also tells B the old one ended.
    let mut mac = person(&a).await;
    let r = mac.call("_acpmux/pair_issue", json!({"name": "phone-iphone", "role": "phone"})).await;
    let renewed = r["result"]["deviceId"].as_str().unwrap_or_else(|| panic!("{r}")).to_owned();
    tokio::time::sleep(Duration::from_secs(2)).await;
    assert!(runs(&mut on_b, &id).await, "a new credential stopped the phone's turn on B");
    let r = mac.call("_acpmux/pair_set", json!({"id": renewed, "fullAccess": false})).await;
    assert!(r.get("error").is_none(), "{r}");
    until_runs(&mut on_b, &id, false, 10, "the phone's turn runs on B after the turn-off").await;
    last_cancelled(&b, &id).await.unwrap_or_else(|e| panic!("{e}"));
    drop(phone);
    end(a, b, dirs).await;
}

/// The claim goes only with the phone served as the app, by its key: a Web client's or a phone's
/// held to the Web's rules (`via: web`) forged `appPhone` never reaches the peer. A peer that
/// ignores the claim (an older acpmux) is told as before: A's own cancel on the turn-off, and the
/// change notice, which now also names the key.
#[tokio::test]
async fn only_the_phone_as_the_app_sends_its_claim_and_an_older_peer_still_gets_the_cancel() {
    let d = dir("app-claim");
    let a = hub(&d);
    let (port, mut got) = recording_peer_holding().await;
    let url = format!("ws://127.0.0.1:{port}");
    a.add_peer("rec", &url, Some("tok".into()), None, true).await.unwrap();
    until_connected(&a, "rec").await;
    let deadline = tokio::time::Instant::now() + Duration::from_secs(20);
    while a.resolve_remote("rec/lane").is_none() {
        assert!(tokio::time::Instant::now() < deadline, "rec/lane was never mirrored");
        tokio::time::sleep(Duration::from_millis(20)).await;
    }
    let forged = json!({"appPhone": {"key": "forged", "at": 1}});
    // A phone held to the Web's rules (its Full access off): its forged claim never goes on.
    let (held, held_token) = a.pairing.issue_phone("phone-held").unwrap();
    drop(a.pairing.set_full_access(&held.id, false).unwrap());
    let mut web = Client::device(&a, &held_token);
    let p = json!({"sessionId": "rec/lane", "prompt": [{"type": "text", "text": "hi"}],
        "_meta": {"acpmux": forged}});
    let r = web.call("session/prompt", p).await;
    assert!(r.get("error").is_none(), "the held phone's prompt never went on: {r}");
    let p = &seen(&mut got, &[method::SESSION_PROMPT]).await[0];
    assert_eq!(p.pointer("/_meta/acpmux/via"), Some(&json!("web")), "{p}");
    assert!(p.pointer("/_meta/acpmux/appPhone").is_none(), "a forged claim went on: {p}");
    // The phone served as the app: its own claim, whatever it says itself.
    let (device, token) = a.pairing.issue_phone("phone-iphone").unwrap();
    let mut phone = Client::device(&a, &token);
    let p = json!({"sessionId": "rec/lane", "prompt": [{"type": "text", "text": "long-step"}],
        "_meta": {"acpmux": forged}});
    phone.send("session/prompt", p).await;
    let p = &seen(&mut got, &[method::SESSION_PROMPT]).await[0];
    assert_eq!(p.pointer("/_meta/acpmux/via"), Some(&json!("app")), "{p}");
    let key = a.pairing.app_phone_key("phone-iphone");
    assert_eq!(p.pointer("/_meta/acpmux/appPhone/key"), Some(&json!(key)), "{p}");
    assert!(!p.to_string().contains("phone-iphone"), "the peer learned the phone's name: {p}");
    let mut mac = Client::new(&a, Origin::Local, ConnAuth::LocalSocket);
    let r = mac.call("_acpmux/pair_set", json!({"id": device.id, "fullAccess": false})).await;
    assert!(r.get("error").is_none(), "{r}");
    let told = seen(&mut got, &[method::MUX_OWNER_PHONE_CHANGED, "$/cancel_request"]).await;
    assert_eq!(told[0]["appPhone"], json!(key), "{}", told[0]);
    drop(phone);
    a.shutdown_all().await;
    let _ = std::fs::remove_dir_all(&d);
}

/// B reads a claim only from its peer's link: a prompt B's own local client sends with the
/// phone's very key (`appPhone`) is not ended when A's person turns that phone off.
#[tokio::test]
async fn a_claim_sent_to_the_peer_by_anyone_but_its_peer_daemon_ends_nothing() {
    let (a, b, id, dirs) = two_daemons("claim-gate").await;
    let (device, _) = a.pairing.issue_phone("phone-iphone").unwrap();
    let key = a.pairing.app_phone_key("phone-iphone");
    let mut on_b = Client::new(&b, Origin::Local, ConnAuth::LocalSocket);
    let mut local = Client::new(&b, Origin::Local, ConnAuth::LocalSocket);
    let p = json!({"sessionId": id, "prompt": [{"type": "text", "text": "long-step"}],
        "_meta": {"acpmux": {"appPhone": {"key": key, "at": 1}}}});
    local.send("session/prompt", p).await;
    until_runs(&mut on_b, &id, true, 20, "B's own turn never ran").await;
    let mut mac = Client::new(&a, Origin::Local, ConnAuth::LocalSocket);
    let r = mac.call("_acpmux/pair_set", json!({"id": device.id, "fullAccess": false})).await;
    assert!(r.get("error").is_none(), "{r}");
    tokio::time::sleep(Duration::from_secs(2)).await;
    assert!(runs(&mut on_b, &id).await, "a claim from B's own client ended its turn");
    assert!(b.pairing.app_claims.for_tests().is_empty(), "B kept a claim no peer sent");
    drop(local);
    end(a, b, dirs).await;
}

/// What the stand-in peer got of each of `methods`, in that order, whatever came between.
async fn seen(got: &mut mpsc::UnboundedReceiver<(String, Value)>, methods: &[&str]) -> Vec<Value> {
    let mut found: Vec<Option<Value>> = vec![None; methods.len()];
    let mut other = vec![];
    while found.iter().any(Option::is_none) {
        let (m, p) = tokio::time::timeout(Duration::from_secs(20), got.recv())
            .await
            .unwrap_or_else(|_| {
                panic!("the peer never got all of {methods:?}: {found:?} {other:?}")
            })
            .expect("the stand-in peer ended");
        other.push(m.clone());
        if let Some(at) = methods.iter().position(|w| *w == m) {
            found[at].get_or_insert(p);
        }
    }
    found.into_iter().flatten().collect()
}

/// [`recording_peer`] that never answers a prompt saying `long-step`: it holds it, as a turn
/// that runs. It hears cancels (`cancelRequest`) and knows no claim, as an older acpmux.
async fn recording_peer_holding() -> (u16, mpsc::UnboundedReceiver<(String, Value)>) {
    recording_peer_with(true).await
}
