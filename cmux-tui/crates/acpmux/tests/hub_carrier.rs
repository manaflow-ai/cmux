//! The hub carrier end to end (`src/hub_carrier.rs`): two hubs, B serving WebSocket on loopback
//! and A mirroring B as peer `b` whose only working route is the relay. A session's turn streams
//! over the carrier, the relay drops every connection mid-turn, the turn ends while it is down,
//! and once the relay is back A's link reconnects over the carrier and the `afterSeq` replay
//! brings the events it missed, each exactly once, with the prompt's answer.
//!
//! The relay is cmux's native one (`cmux-relay`) in process, behind a TCP proxy the test can cut
//! and that counts the bytes and connections the platform would carry.
#![cfg(unix)]

#[path = "support/daemon_env.rs"]
mod daemon_env;
// This process runs stand-in agents (the fake agents under tests/).
const HERMETIC: daemon_env::Process = daemon_env::Process::stand_in();

use acpmux::config::{Config, HarnessProfile, PermissionPolicy, StoreMode};
use acpmux::hub::Hub;
use acpmux::hub_carrier::{
    CarrierAnswer, CircuitLane, CircuitService, HubCarrier, Tickets, Timings,
};
use acpmux::rpc::{Message, method};
use acpmux::server::peer_auth::PeerAuth;
use acpmux::server::{WsAuth, bind_ws, serve_connection, serve_ws_with};
use base64::Engine;
use serde_json::{Value, json};
use std::collections::BTreeMap;
use std::net::SocketAddr;
use std::sync::Arc;
use std::sync::atomic::{AtomicBool, AtomicU64, Ordering};
use std::time::Duration;
use tokio::io::{AsyncBufReadExt, AsyncReadExt, AsyncWriteExt};
use tokio::sync::{mpsc, watch};

const PERSON_KEY: &str = "0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef";

fn config() -> Config {
    let fake = concat!(env!("CARGO_MANIFEST_DIR"), "/tests/fake_agent.py");
    let profile = HarnessProfile {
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
    };
    let mut cfg = Config {
        harnesses: BTreeMap::from([("fake".to_owned(), profile)]),
        default_harness: Some("fake".into()),
        ..Default::default()
    };
    cfg.store.mode = StoreMode::Memory;
    cfg.permission_policy = PermissionPolicy::ApproveAll;
    cfg
}

fn hub() -> Arc<Hub> {
    let cfg = config();
    let store = acpmux::store::open(&cfg.store, std::path::Path::new("/nonexistent")).unwrap();
    Hub::new(cfg, store)
}

struct C {
    tx: mpsc::Sender<String>,
    rx: mpsc::Receiver<String>,
    next: i64,
}

impl C {
    async fn call(&mut self, m: &str, p: Value) -> Value {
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
                assert!(error.is_none(), "{m}: {error:?}");
                return result.unwrap_or(Value::Null);
            }
        }
    }
}

impl C {
    /// [`C::call`] for a request that may be refused: its result, or its error.
    async fn try_call(&mut self, m: &str, p: Value) -> Result<Value, Value> {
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
                    Some(e) => Err(serde_json::to_value(e).unwrap()),
                    None => Ok(result.unwrap_or(Value::Null)),
                };
            }
        }
    }

    /// A request whose answer nobody waits for (a turn that runs until it is stopped).
    async fn send(&mut self, m: &str, p: Value) {
        self.next += 1;
        self.tx.send(Message::request(self.next, m, p).to_line()).await.unwrap();
    }

    /// Reads until a notification `m` whose params satisfy `pred`.
    async fn wait_for(&mut self, m: &str, pred: impl Fn(&Value) -> bool) {
        loop {
            let line = tokio::time::timeout(Duration::from_secs(20), self.rx.recv())
                .await
                .unwrap_or_else(|_| panic!("no {m} within 20 s"))
                .expect("closed");
            if let Ok(Message::Notification { method, params }) = Message::parse(&line)
                && method == m
                && params.as_ref().is_some_and(&pred)
            {
                return;
            }
        }
    }
}

/// Every record of a session's log, page after page.
async fn all_events(c: &mut C, id: &str) -> Vec<Value> {
    let mut out: Vec<Value> = Vec::new();
    loop {
        let after = out.last().and_then(|e| e["seq"].as_u64()).unwrap_or(0);
        let page = c
            .call(method::MUX_EVENTS, json!({"sessionId": id, "afterSeq": after, "limit": 5000}))
            .await;
        out.extend(page["events"].as_array().cloned().unwrap_or_default());
        if page["hasMore"] != true {
            return out;
        }
    }
}

/// The first 16 characters of each `user_message` of `events`.
fn user_texts(events: &[Value]) -> Vec<String> {
    events
        .iter()
        .filter(|e| e["kind"] == "user_message")
        .filter_map(|e| e["msg"]["text"].as_str().map(|t| t.chars().take(16).collect()))
        .collect()
}

async fn client(h: Arc<Hub>) -> C {
    let _ = h.person.install_spawn_key(PERSON_KEY);
    let (in_tx, in_rx) = mpsc::channel(64);
    let (out_tx, out_rx) = mpsc::channel(4096);
    tokio::spawn(serve_connection(h, in_rx, out_tx));
    let mut c = C { tx: in_tx, rx: out_rx, next: 0 };
    let hello = json!({"protocolVersion": 1, "clientInfo": {"name": "t"}});
    let init = c.call(method::INITIALIZE, hello).await;
    let challenge = &init["_meta"]["acpmux"]["personChallenge"];
    let proof = acpmux::hub::person::person_proof(
        PERSON_KEY,
        acpmux::hub::person::TRANSPORT_UNIX,
        challenge["nonce"].as_str().unwrap(),
        challenge["connection"].as_str().unwrap(),
    )
    .unwrap();
    c.call("_acpmux/person_prove", json!({"proof": proof})).await;
    c
}

/// A TCP proxy in front of the relay: it counts what crosses it and can cut every connection.
struct Proxy {
    port: u16,
    cut: watch::Sender<u64>,
    paused: Arc<AtomicBool>,
    bytes: Arc<AtomicU64>,
    connections: Arc<AtomicU64>,
}

impl Proxy {
    async fn start(target: SocketAddr) -> Self {
        let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
        let port = listener.local_addr().unwrap().port();
        let (cut, _) = watch::channel(0u64);
        let paused = Arc::new(AtomicBool::new(false));
        let bytes = Arc::new(AtomicU64::new(0));
        let connections = Arc::new(AtomicU64::new(0));
        let proxy = Self { port, cut, paused, bytes, connections };
        let (cut, paused, bytes, connections) = (
            proxy.cut.clone(),
            proxy.paused.clone(),
            proxy.bytes.clone(),
            proxy.connections.clone(),
        );
        tokio::spawn(async move {
            while let Ok((inbound, _)) = listener.accept().await {
                if paused.load(Ordering::SeqCst) {
                    drop(inbound);
                    continue;
                }
                let Ok(outbound) = tokio::net::TcpStream::connect(target).await else { continue };
                connections.fetch_add(1, Ordering::SeqCst);
                let mut cut = cut.subscribe();
                let bytes = bytes.clone();
                tokio::spawn(async move {
                    let (mut ir, mut iw) = inbound.into_split();
                    let (mut or, mut ow) = outbound.into_split();
                    let up = copy(&mut ir, &mut ow, &bytes);
                    let down = copy(&mut or, &mut iw, &bytes);
                    tokio::select! {
                        _ = up => {}
                        _ = down => {}
                        _ = cut.changed() => {}
                    }
                });
            }
        });
        proxy
    }

    /// Every connection through the relay ends, and new ones are refused until `resume`.
    fn cut_and_pause(&self) {
        self.paused.store(true, Ordering::SeqCst);
        self.cut.send_modify(|n| *n += 1);
    }

    fn resume(&self) {
        self.paused.store(false, Ordering::SeqCst);
    }
}

async fn copy(
    from: &mut tokio::net::tcp::OwnedReadHalf,
    to: &mut tokio::net::tcp::OwnedWriteHalf,
    bytes: &AtomicU64,
) {
    let mut buf = vec![0u8; 16 * 1024];
    loop {
        let n = match from.read(&mut buf).await {
            Ok(0) | Err(_) => return,
            Ok(n) => n,
        };
        if to.write_all(&buf[..n]).await.is_err() {
            return;
        }
        bytes.fetch_add(n as u64, Ordering::Relaxed);
    }
}

/// The platform's answers for one slot, as `POST /v1/mesh/carrier` gives them.
struct FixedTickets {
    relay: String,
    /// The keys B lets in (Register), or the key A pins (Connect).
    peers: Vec<String>,
    asked: AtomicU64,
}

#[async_trait::async_trait]
impl Tickets for FixedTickets {
    async fn register(&self) -> Result<CarrierAnswer, String> {
        self.asked.fetch_add(1, Ordering::Relaxed);
        Ok(serde_json::from_value(json!({
            "relay": self.relay, "slot": "own-machine-slot-b", "ticket": "open-register",
            "expires_at": 0, "peers": self.peers,
        }))
        .unwrap())
    }

    async fn connect(&self, peer: &str) -> Result<CarrierAnswer, String> {
        self.asked.fetch_add(1, Ordering::Relaxed);
        if !self.peers.iter().any(|k| k == peer) {
            return Err("machine.not_found".into());
        }
        Ok(serde_json::from_value(json!({
            "relay": self.relay, "slot": "own-machine-slot-b", "ticket": "open-connect",
            "expires_at": 0, "peer_key": peer,
        }))
        .unwrap())
    }
}

/// The platform's answers for one of several machines on one relay: each registers on a slot of
/// its own and dials a peer at that peer's slot, as the platform gives each machine its own.
/// ([`FixedTickets`] has one slot, so a third machine would take it from the others.)
struct RingTickets {
    relay: String,
    own: String,
    peers: Vec<String>,
}

#[async_trait::async_trait]
impl Tickets for RingTickets {
    async fn register(&self) -> Result<CarrierAnswer, String> {
        Ok(serde_json::from_value(json!({
            "relay": self.relay, "slot": ring_slot(&self.own), "ticket": "open-register",
            "expires_at": 0, "peers": self.peers,
        }))
        .unwrap())
    }

    async fn connect(&self, peer: &str) -> Result<CarrierAnswer, String> {
        if !self.peers.iter().any(|k| k == peer) {
            return Err("machine.not_found".into());
        }
        Ok(serde_json::from_value(json!({
            "relay": self.relay, "slot": ring_slot(peer), "ticket": "open-connect",
            "expires_at": 0, "peer_key": peer,
        }))
        .unwrap())
    }
}

/// A relay slot name for a machine's key (base64 may hold `/` and `+`).
fn ring_slot(key: &str) -> String {
    let safe: String =
        key.chars().map(|c| if c.is_ascii_alphanumeric() { c } else { '-' }).collect();
    format!("ring-slot-{safe}")
}

fn random_key() -> [u8; 32] {
    let mut key = [0u8; 32];
    getrandom::fill(&mut key).unwrap();
    key
}

fn public(key: &[u8; 32]) -> String {
    let secret = x25519_dalek::StaticSecret::from(*key);
    base64::engine::general_purpose::STANDARD
        .encode(x25519_dalek::PublicKey::from(&secret).as_bytes())
}

async fn state_of(a: &Hub) -> String {
    a.peers()
        .into_iter()
        .next()
        .map(|p| p["state"].as_str().unwrap_or("").to_owned())
        .unwrap_or_default()
}

async fn until_state(a: &Hub, want: bool, budget: Duration) {
    let deadline = tokio::time::Instant::now() + budget;
    while (state_of(a).await == "connected") != want {
        assert!(tokio::time::Instant::now() < deadline, "peer b never became connected={want}");
        tokio::time::sleep(Duration::from_millis(50)).await;
    }
}

#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn hub_carrier_a_turn_streams_over_the_relay_and_survives_a_relay_reconnect() {
    let _ = HERMETIC;
    // The relay, open (tickets are the platform's tests), behind the proxy.
    let relay_listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
    let relay_address = relay_listener.local_addr().unwrap();
    let relay = cmux_relay::Relay::new(cmux_relay::RelayConfig {
        allow_open: true,
        ..cmux_relay::RelayConfig::default()
    })
    .unwrap();
    let (relay_listener, router) = relay.server_parts(relay_listener);
    tokio::spawn(async move {
        let _ = axum::serve(relay_listener, router).await;
    });
    let proxy = Proxy::start(relay_address).await;
    let route = format!("relay+ws://127.0.0.1:{}", proxy.port);

    // B: a session `lane`, served on loopback WebSocket and on its relay slot.
    let home = tempfile::tempdir().unwrap();
    let auth = PeerAuth::create(home.path()).unwrap();
    let peer_token =
        std::fs::read_to_string(acpmux::server::peer_auth::token_path(home.path())).unwrap();
    let b = hub();
    let l = bind_ws("127.0.0.1:0").await.unwrap();
    let b_ws = l.local_addr().unwrap();
    let ws_auth = WsAuth { local_app: None, peer: Some(Arc::new(auth)) };
    tokio::spawn(serve_ws_with(b.clone(), l, "tok".into(), ws_auth));
    let mut cb = client(b.clone()).await;
    cb.call(
        method::SESSION_NEW,
        json!({"cwd": std::env::temp_dir(), "mcpServers": [], "_meta": {"acpmux": {"name": "lane"}}}),
    )
    .await;
    let (key_a, key_b) = (random_key(), random_key());
    let fast = Timings {
        control: Duration::from_secs(5),
        handshake: Duration::from_secs(5),
        ..Timings::default()
    };
    let tickets_b = Arc::new(FixedTickets {
        relay: route.clone(),
        peers: vec![public(&key_a)],
        asked: AtomicU64::new(0),
    });
    let carrier_b = HubCarrier::new(tickets_b, key_b, fast);
    let _serving = carrier_b.serve(b_ws);

    // A: peer `b` at a URL nothing listens on; the hub carrier is its only way there.
    let a = hub();
    let tickets_a = Arc::new(FixedTickets {
        relay: route.clone(),
        peers: vec![public(&key_b)],
        asked: AtomicU64::new(0),
    });
    let carrier_a = HubCarrier::new(tickets_a.clone(), key_a, fast);
    carrier_a.set_route("b", &public(&key_b));
    a.hub_carrier.set(carrier_a.clone());
    let dead = std::net::TcpListener::bind("127.0.0.1:0").unwrap().local_addr().unwrap();
    a.add_peer("b", &format!("ws://{dead}"), Some("tok".into()), Some(peer_token), false)
        .await
        .unwrap();
    until_state(&a, true, Duration::from_secs(30)).await;
    // A peer link rides the pair's kept circuit as a stream (#52580), else a plain circuit.
    let carried = |carrier: &HubCarrier| {
        carrier.stats().dials.load(Ordering::Relaxed)
            + carrier.stats().kept_opens.load(Ordering::Relaxed)
    };
    assert!(carried(&carrier_a) >= 1, "A dialed over the carrier");
    assert!(carrier_b.stats().accepted.load(Ordering::Relaxed) >= 1, "B took the circuit");
    let connected_bytes = proxy.bytes.load(Ordering::Relaxed);

    // A turn on B's session from A: it streams "before-gate", then waits on the gate.
    let gate = home.path().join("gate");
    assert!(std::process::Command::new("mkfifo").arg(&gate).status().unwrap().success());
    let mut ca = client(a.clone()).await;
    let prompt = json!({"sessionId": "b/lane",
        "prompt": [{"type": "text", "text": format!("gate: {}", gate.display())}]});
    ca.tx.send(Message::request(99, method::SESSION_PROMPT, prompt).to_line()).await.unwrap();
    let mut before = 0;
    let mut after = 0;
    let mut answer = None;
    let read = |line: &str, before: &mut i32, after: &mut i32, answer: &mut Option<Value>| {
        if line.contains("before-gate") {
            *before += 1;
        }
        if line.contains("after-gate") {
            *after += 1;
        }
        if let Ok(Message::Response { id, result, error }) = Message::parse(line)
            && id == 99i64
        {
            assert!(error.is_none(), "the prompt failed: {error:?}");
            *answer = result;
        }
    };
    tokio::time::timeout(Duration::from_secs(20), async {
        while before == 0 {
            let line = ca.rx.recv().await.expect("A's client closed");
            read(&line, &mut before, &mut after, &mut answer);
        }
    })
    .await
    .expect("the turn never streamed over the carrier");

    // The relay drops every connection mid-turn; the turn ends while it is down.
    proxy.cut_and_pause();
    until_state(&a, false, Duration::from_secs(15)).await;
    let gate_path = gate.clone();
    tokio::task::spawn_blocking(move || std::fs::write(gate_path, b"go\n")).await.unwrap().unwrap();
    // B's own client sees the turn end, so it ended before A could hear of it.
    tokio::time::timeout(Duration::from_secs(20), async {
        loop {
            let line = cb.rx.recv().await.expect("B's client closed");
            if line.contains("after-gate") {
                return;
            }
        }
    })
    .await
    .expect("B's turn never ended");
    tokio::time::sleep(Duration::from_millis(300)).await;
    let dials_before = carried(&carrier_a);
    proxy.resume();

    // A reconnects over the carrier and replays what it missed, once, with the prompt's answer.
    tokio::time::timeout(Duration::from_secs(45), async {
        while answer.is_none() || after == 0 {
            let line = ca.rx.recv().await.expect("A's client closed");
            read(&line, &mut before, &mut after, &mut answer);
        }
    })
    .await
    .expect("the missed events never arrived after the relay came back");
    assert_eq!(answer.as_ref().unwrap()["stopReason"], "end_turn");
    assert!(carried(&carrier_a) > dials_before, "redialed over the carrier");
    until_state(&a, true, Duration::from_secs(5)).await;
    // Nothing more arrives late: each event came exactly once.
    let _ = tokio::time::timeout(Duration::from_millis(500), async {
        while let Some(line) = ca.rx.recv().await {
            read(&line, &mut before, &mut after, &mut answer);
        }
    })
    .await;
    assert_eq!((before, after), (1, 1), "an event was lost or doubled across the reconnect");

    // What the platform carried, for the PR's load estimate.
    eprintln!(
        "hub carrier load: {} relay connections, {} bytes through the relay ({} to connect), \
         {} carrier records, A sent {} B received {} plaintext bytes, {} ticket asks by A",
        proxy.connections.load(Ordering::Relaxed),
        proxy.bytes.load(Ordering::Relaxed),
        connected_bytes,
        carrier_a.stats().records.load(Ordering::Relaxed),
        carrier_a.stats().sent.load(Ordering::Relaxed),
        carrier_a.stats().received.load(Ordering::Relaxed),
        tickets_a.asked.load(Ordering::Relaxed),
    );
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn hub_carrier_a_machine_the_platform_does_not_name_is_refused_in_the_handshake() {
    let _ = HERMETIC;
    let relay_listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
    let relay_address = relay_listener.local_addr().unwrap();
    let relay = cmux_relay::Relay::new(cmux_relay::RelayConfig {
        allow_open: true,
        ..cmux_relay::RelayConfig::default()
    })
    .unwrap();
    let (relay_listener, router) = relay.server_parts(relay_listener);
    tokio::spawn(async move {
        let _ = axum::serve(relay_listener, router).await;
    });
    let route = format!("relay+ws://{relay_address}");
    let target = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
    let target_address = target.local_addr().unwrap();
    let reached = Arc::new(AtomicBool::new(false));
    let seen = reached.clone();
    tokio::spawn(async move {
        while let Ok(_conn) = target.accept().await {
            seen.store(true, Ordering::SeqCst);
        }
    });
    let (key_b, key_stranger) = (random_key(), random_key());
    let fast = Timings {
        control: Duration::from_secs(5),
        handshake: Duration::from_secs(5),
        ..Timings::default()
    };
    // B lets in no one: the platform named no other machine of its person.
    let carrier_b = HubCarrier::new(
        Arc::new(FixedTickets { relay: route.clone(), peers: vec![], asked: AtomicU64::new(0) }),
        key_b,
        fast,
    );
    let _serving = carrier_b.serve(target_address);
    let stranger = HubCarrier::new(
        Arc::new(FixedTickets {
            relay: route,
            peers: vec![public(&key_b)],
            asked: AtomicU64::new(0),
        }),
        key_stranger,
        fast,
    );
    // B registers in the background: ask until its handshake answers.
    let mut refused = String::new();
    for _ in 0..40 {
        match stranger.dial(&public(&key_b)).await {
            Ok(_) => panic!("a machine B does not let in got a stream"),
            Err(e) if e.contains("not one of this person's machines") => {
                refused = e;
                break;
            }
            Err(e) => {
                refused = e;
                tokio::time::sleep(Duration::from_millis(250)).await;
            }
        }
    }
    assert!(refused.contains("not one of this person's machines"), "{refused}");
    assert!(!reached.load(Ordering::SeqCst), "a refused circuit reached B's listener");
}

/// A dial to a machine whose carrier is not serving (nothing registered its slot) fails at
/// once with a message that names that and the fix, not after the caller's own timeout.
#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn hub_carrier_a_dial_to_a_machine_whose_carrier_is_off_says_so_fast() {
    let _ = HERMETIC;
    let relay_listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
    let relay_address = relay_listener.local_addr().unwrap();
    let relay = cmux_relay::Relay::new(cmux_relay::RelayConfig {
        allow_open: true,
        ..cmux_relay::RelayConfig::default()
    })
    .unwrap();
    let (relay_listener, router) = relay.server_parts(relay_listener);
    tokio::spawn(async move {
        let _ = axum::serve(relay_listener, router).await;
    });
    let (key_a, key_b) = (random_key(), random_key());
    let dialer = HubCarrier::new(
        Arc::new(FixedTickets {
            relay: format!("relay+ws://{relay_address}"),
            peers: vec![public(&key_b)],
            asked: AtomicU64::new(0),
        }),
        key_a,
        Timings { peer_join: Duration::from_millis(800), ..Timings::default() },
    );
    // B never serves: even a failed open counts as a dial attempt.
    let links = acpmux::gauges::links();
    let kept_before = links.hub_kept_dials.load(Ordering::Relaxed);
    let started = std::time::Instant::now();
    let said =
        match dialer.dial_service(&public(&key_b), CircuitService::CmuxTui { port: 7781 }).await {
            Ok(_) => panic!("a dial reached a machine whose carrier is off"),
            Err(said) => said,
        };
    assert!(started.elapsed() < Duration::from_secs(5), "the dial waited {:?}", started.elapsed());
    assert!(said.contains("hub carrier is off"), "{said}");
    assert!(said.contains("carrier.not_serving"), "{said}");
    assert!(links.hub_kept_dials.load(Ordering::Relaxed) > kept_before);
    // The hub's own 404 (`machine.not_found`: FixedTickets knows no such machine) ends at once
    // too, on its own terminal reason: it is no relay wait at all.
    let started = std::time::Instant::now();
    let unknown = public(&random_key());
    let said = match dialer.dial_service(&unknown, CircuitService::CmuxTui { port: 7781 }).await {
        Ok(_) => panic!("a dial reached a machine the hub does not know"),
        Err(said) => said,
    };
    assert!(started.elapsed() < Duration::from_secs(2), "the dial waited {:?}", started.elapsed());
    assert!(said.ends_with("(machine.not_joined)"), "{said}");
    // The hub scopes the ticket to the caller's team: the words name it, not the far carrier.
    assert!(said.contains("another of your teams"), "{said}");

    // An acpmux dial asks for a kept circuit first (and goes plain only to a machine that keeps
    // none or takes no acpmux streams): whichever it tried, the failed attempt counts.
    let dials = || {
        links.hub_plain_dials.load(Ordering::Relaxed) + links.hub_kept_dials.load(Ordering::Relaxed)
    };
    let dials_before = dials();
    assert!(dialer.dial(&unknown).await.is_err());
    assert!(dials() > dials_before);
}

/// The node key is WireGuard's static key and the carrier's Noise static key; the acpmux owner
/// allows that only while both protocols hash with BLAKE2s (`hub_carrier.rs` condition 1).
#[test]
fn hub_carrier_noise_hash_is_wireguards_blake2s() {
    use acpmux::hub_carrier::{NOISE_PROTOCOL, WIREGUARD_NOISE_PROTOCOL};
    use blake2::Digest;
    let hash = |name: &str| name.rsplit('_').next().unwrap().to_owned();
    assert_eq!(hash(NOISE_PROTOCOL), "BLAKE2s", "{NOISE_PROTOCOL}");
    assert_eq!(hash(NOISE_PROTOCOL), hash(WIREGUARD_NOISE_PROTOCOL));
    assert!(NOISE_PROTOCOL.starts_with("Noise_XX_25519_"), "{NOISE_PROTOCOL}");
    // WireGuard's chaining key is BLAKE2s(CONSTRUCTION) (boringtun `INITIAL_CHAIN_KEY`, the
    // WireGuard paper): the name above is the one WireGuard really hashes, with BLAKE2s.
    let initial_chain_key: [u8; 32] = [
        96, 226, 109, 174, 243, 39, 239, 192, 46, 195, 53, 226, 160, 37, 210, 208, 22, 235, 66, 6,
        248, 114, 119, 245, 45, 56, 209, 152, 139, 120, 205, 54,
    ];
    let digest = blake2::Blake2s256::digest(WIREGUARD_NOISE_PROTOCOL.as_bytes());
    assert_eq!(digest.as_slice(), initial_chain_key);
}

/// A replaced node key stops the carrier: its registration ends and it dials no more
/// (`hub_carrier.rs` condition 3).
#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn hub_carrier_a_replaced_node_key_stops_the_carrier() {
    let _ = HERMETIC;
    let relay_listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
    let relay_address = relay_listener.local_addr().unwrap();
    let relay = cmux_relay::Relay::new(cmux_relay::RelayConfig {
        allow_open: true,
        ..cmux_relay::RelayConfig::default()
    })
    .unwrap();
    let (relay_listener, router) = relay.server_parts(relay_listener);
    tokio::spawn(async move {
        let _ = axum::serve(relay_listener, router).await;
    });
    let route = format!("relay+ws://{relay_address}");
    let current = Arc::new(AtomicBool::new(true));
    let check = current.clone();
    let key = random_key();
    let carrier = HubCarrier::with_key_check(
        Arc::new(FixedTickets {
            relay: route,
            peers: vec![public(&key)],
            asked: AtomicU64::new(0),
        }),
        key,
        Timings { key_check: Duration::from_millis(50), ..Timings::default() },
        Arc::new(move |_: &[u8; 32]| check.load(Ordering::SeqCst)),
    );
    let serving = carrier.serve("127.0.0.1:9".parse().unwrap());
    tokio::time::sleep(Duration::from_millis(300)).await;
    assert!(!serving.is_finished(), "the carrier serves while its key is the machine's");
    current.store(false, Ordering::SeqCst);
    tokio::time::timeout(Duration::from_secs(5), async {
        while !serving.is_finished() {
            tokio::time::sleep(Duration::from_millis(20)).await;
        }
    })
    .await
    .expect("the carrier kept serving with a replaced key");
    let refused = carrier.dial(&public(&key)).await.unwrap_err();
    assert!(refused.contains("replaced"), "{refused}");
}

/// The carrier's own half of a rotation: it takes the new key with the key file in one step
/// ([`HubCarrier::rekey`]), keeps serving and registers its slot again under that key. A peer
/// is handed the new key here; peers learning a rotated key by themselves needs the platform
/// to resolve a machine by id, so `machine_tunnel.rs` refuses a rotation while this carrier's
/// registration lets any machine in (`machine.rotate_strands_peers`).
#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn hub_carrier_a_rotated_node_key_keeps_the_slot_under_the_new_key() {
    let _ = HERMETIC;
    let relay_listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
    let relay_address = relay_listener.local_addr().unwrap();
    let relay = cmux_relay::Relay::new(cmux_relay::RelayConfig {
        allow_open: true,
        ..cmux_relay::RelayConfig::default()
    })
    .unwrap();
    let (relay_listener, router) = relay.server_parts(relay_listener);
    tokio::spawn(async move {
        let _ = axum::serve(relay_listener, router).await;
    });
    let route = format!("relay+ws://{relay_address}");
    let target = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
    let target_address = target.local_addr().unwrap();
    let reached = Arc::new(AtomicU64::new(0));
    let seen = reached.clone();
    tokio::spawn(async move {
        while let Ok(_conn) = target.accept().await {
            seen.fetch_add(1, Ordering::SeqCst);
        }
    });
    let (key_a, old, new) = (random_key(), random_key(), random_key());
    let timings = Timings {
        control: Duration::from_secs(5),
        handshake: Duration::from_secs(5),
        key_check: Duration::from_millis(50),
        ..Timings::default()
    };
    // The machine's node key file, as B's key check reads it.
    let file = Arc::new(std::sync::Mutex::new(public(&old)));
    let check = file.clone();
    let tickets_b = Arc::new(FixedTickets {
        relay: route.clone(),
        peers: vec![public(&key_a)],
        asked: AtomicU64::new(0),
    });
    let carrier_b = HubCarrier::with_key_check(
        tickets_b.clone(),
        old,
        timings,
        Arc::new(move |key: &[u8; 32]| {
            *check.lock().unwrap() == base64::engine::general_purpose::STANDARD.encode(key)
        }),
    );
    let serving = carrier_b.serve(target_address);
    let carrier_a = HubCarrier::new(
        Arc::new(FixedTickets {
            relay: route,
            peers: vec![public(&old), public(&new)],
            asked: AtomicU64::new(0),
        }),
        key_a,
        timings,
    );
    async fn reach(a: &HubCarrier, daemon: &str) -> Result<(), String> {
        let mut last = String::new();
        for _ in 0..40 {
            match a.dial(daemon).await {
                Ok(_) => return Ok(()),
                Err(e) => last = e,
            }
            tokio::time::sleep(Duration::from_millis(250)).await;
        }
        Err(last)
    }
    reach(&carrier_a, &public(&old)).await.expect("A reaches B under its first key");
    // What a rekey reads to refuse stranding A: the machines B's registration lets in.
    assert_eq!(carrier_b.registered_peers(), vec![public(&key_a)]);
    let registered = tickets_b.asked.load(Ordering::SeqCst);

    // The rekey: the file and the carrier take the new key together.
    let written = file.clone();
    let rotated = carrier_b.rekey(new, || {
        *written.lock().unwrap() = public(&new);
        Ok::<_, ()>(())
    });
    assert!(rotated.is_ok());
    assert_eq!(carrier_b.public_key(), public(&new));
    assert!(carrier_b.key_current(), "the rotated key is the machine's");
    // Several key checks later B still serves, and it registered its slot again.
    tokio::time::sleep(Duration::from_millis(400)).await;
    assert!(!serving.is_finished(), "a rotation stopped the carrier");
    assert!(tickets_b.asked.load(Ordering::SeqCst) > registered, "B never registered again");
    let before = reached.load(Ordering::SeqCst);
    reach(&carrier_a, &public(&new)).await.expect("A reaches B under its new key");
    assert!(reached.load(Ordering::SeqCst) > before, "the circuit never reached B's listener");
    assert!(carrier_a.dial(&public(&old)).await.is_err(), "B still answers as its old key");

    // A failed write changes nothing: the carrier keeps the key the file has.
    let refused = carrier_b.rekey(random_key(), || Err::<(), _>("no write"));
    assert_eq!(refused, Err("no write"));
    assert_eq!(carrier_b.public_key(), public(&new));
    assert!(carrier_b.key_current());
}

/// What the tampering relay does to the next record A sends once armed.
#[derive(Clone, Copy, Debug)]
enum Tamper {
    /// Sends the record twice.
    Duplicate,
    /// Holds the record and sends it after the one that follows.
    Reorder,
}

/// A relay in the middle that replays or reorders A's ciphertext: a TCP proxy that parses the
/// WebSocket frames A's circuit sends the relay and, once armed, duplicates or swaps whole
/// binary frames verbatim (each is one Noise record on a `relay+ws` circuit).
struct TamperProxy {
    port: u16,
    armed: Arc<std::sync::Mutex<Option<Tamper>>>,
}

impl TamperProxy {
    async fn start(target: SocketAddr) -> Self {
        let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
        let port = listener.local_addr().unwrap().port();
        let armed = Arc::new(std::sync::Mutex::new(None));
        let shared = armed.clone();
        tokio::spawn(async move {
            while let Ok((inbound, _)) = listener.accept().await {
                let Ok(outbound) = tokio::net::TcpStream::connect(target).await else { continue };
                let armed = shared.clone();
                tokio::spawn(async move {
                    let (mut ir, mut iw) = inbound.into_split();
                    let (or, mut ow) = outbound.into_split();
                    let mut or = or;
                    let up = tamper_upstream(&mut ir, &mut ow, &armed);
                    let down = tokio::io::copy(&mut or, &mut iw);
                    tokio::select! {
                        _ = up => {}
                        _ = down => {}
                    }
                });
            }
        });
        Self { port, armed }
    }

    fn arm(&self, tamper: Tamper) {
        *self.armed.lock().unwrap() = Some(tamper);
    }
}

/// One whole WebSocket frame a client sent: its opcode, its unmasked payload and its bytes.
fn next_frame(buf: &[u8]) -> Option<(u8, Vec<u8>, usize)> {
    if buf.len() < 2 {
        return None;
    }
    let opcode = buf[0] & 0x0f;
    let masked = buf[1] & 0x80 != 0;
    let (len, mut at) = match buf[1] & 0x7f {
        126 if buf.len() >= 4 => (u16::from_be_bytes([buf[2], buf[3]]) as usize, 4),
        127 if buf.len() >= 10 => (u64::from_be_bytes(buf[2..10].try_into().unwrap()) as usize, 10),
        126 | 127 => return None,
        n => (n as usize, 2),
    };
    let mask = if masked {
        let key: [u8; 4] = buf.get(at..at + 4)?.try_into().unwrap();
        at += 4;
        Some(key)
    } else {
        None
    };
    let payload = buf.get(at..at + len)?;
    let payload = match mask {
        Some(key) => payload.iter().enumerate().map(|(i, b)| b ^ key[i % 4]).collect(),
        None => payload.to_vec(),
    };
    Some((opcode, payload, at + len))
}

async fn tamper_upstream(
    from: &mut tokio::net::tcp::OwnedReadHalf,
    to: &mut tokio::net::tcp::OwnedWriteHalf,
    armed: &std::sync::Mutex<Option<Tamper>>,
) {
    let mut buf = Vec::new();
    let mut chunk = vec![0u8; 16 * 1024];
    // Before the HTTP upgrade completes the bytes pass as they are.
    let mut upgraded = false;
    // Only A's circuit (the connection that joins a circuit as its client) is tampered.
    let mut dialer = None;
    let mut held: Option<Vec<u8>> = None;
    loop {
        let n = match from.read(&mut chunk).await {
            Ok(0) | Err(_) => return,
            Ok(n) => n,
        };
        buf.extend_from_slice(&chunk[..n]);
        if !upgraded {
            let Some(end) = buf.windows(4).position(|w| w == b"\r\n\r\n") else { continue };
            if to.write_all(&buf[..end + 4]).await.is_err() {
                return;
            }
            buf.drain(..end + 4);
            upgraded = true;
        }
        while let Some((opcode, payload, size)) = next_frame(&buf) {
            let frame: Vec<u8> = buf.drain(..size).collect();
            if opcode == 1 && dialer.is_none() {
                let control = String::from_utf8_lossy(&payload);
                dialer = Some(control.contains("\"join\"") && control.contains("\"client\""));
            }
            let mut out = vec![frame.clone()];
            if opcode == 2 && dialer == Some(true) {
                if let Some(first) = held.take() {
                    out = vec![frame.clone(), first];
                } else {
                    match armed.lock().unwrap().take() {
                        Some(Tamper::Duplicate) => out = vec![frame.clone(), frame.clone()],
                        Some(Tamper::Reorder) => {
                            held = Some(frame.clone());
                            out = vec![];
                        }
                        None => {}
                    }
                }
            }
            for frame in out {
                if to.write_all(&frame).await.is_err() {
                    return;
                }
            }
        }
    }
}

/// A relay replaying or reordering A's records ends the stream at B's first check, and what A
/// sent reaches B's service at most once (the stateless Noise transport's receive nonce must
/// be the next one, `SecureLink::receive`).
#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn hub_carrier_a_replayed_or_reordered_record_closes_the_stream() {
    let _ = HERMETIC;
    let relay_listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
    let relay_address = relay_listener.local_addr().unwrap();
    let relay = cmux_relay::Relay::new(cmux_relay::RelayConfig {
        allow_open: true,
        ..cmux_relay::RelayConfig::default()
    })
    .unwrap();
    let (relay_listener, router) = relay.server_parts(relay_listener);
    tokio::spawn(async move {
        let _ = axum::serve(relay_listener, router).await;
    });
    let proxy = TamperProxy::start(relay_address).await;
    let route = format!("relay+ws://127.0.0.1:{}", proxy.port);

    // B's service: answers an `upgrade` line, then counts every request line it runs.
    let service = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
    let service_address = service.local_addr().unwrap();
    let ran: Arc<std::sync::Mutex<Vec<String>>> = Arc::default();
    let log = ran.clone();
    tokio::spawn(async move {
        while let Ok((conn, _)) = service.accept().await {
            let log = log.clone();
            tokio::spawn(async move {
                let (read, mut write) = conn.into_split();
                let mut lines = tokio::io::BufReader::new(read).lines();
                while let Ok(Some(line)) = lines.next_line().await {
                    if line == "upgrade" {
                        let _ = write.write_all(b"switched\n").await;
                    } else {
                        log.lock().unwrap().push(line);
                    }
                }
            });
        }
    });

    let (key_a, key_b) = (random_key(), random_key());
    let fast = Timings {
        control: Duration::from_secs(5),
        handshake: Duration::from_secs(5),
        ..Timings::default()
    };
    let carrier_b = HubCarrier::new(
        Arc::new(FixedTickets {
            relay: route.clone(),
            peers: vec![public(&key_a)],
            asked: AtomicU64::new(0),
        }),
        key_b,
        fast,
    );
    let _serving = carrier_b.serve(service_address);
    let carrier_a = HubCarrier::new(
        Arc::new(FixedTickets {
            relay: route,
            peers: vec![public(&key_b)],
            asked: AtomicU64::new(0),
        }),
        key_a,
        fast,
    );
    // A plain circuit, one Noise record per line: on a kept circuit (where acpmux dials go since
    // #52580) the next record A sends may be a PING or WINDOW record, not the request.
    carrier_a.acpmux_streams(false);

    for (tamper, sent) in [(Tamper::Duplicate, 1), (Tamper::Reorder, 2)] {
        ran.lock().unwrap().clear();
        // B registers in the background: dial until it answers.
        let mut stream = None;
        for _ in 0..40 {
            if let Ok(s) = carrier_a.dial(&public(&key_b)).await {
                stream = Some(s);
                break;
            }
            tokio::time::sleep(Duration::from_millis(250)).await;
        }
        let stream = stream.expect("A never reached B over the relay");
        let (read, mut write) = tokio::io::split(stream);
        let mut lines = tokio::io::BufReader::new(read).lines();
        write.write_all(b"upgrade\n").await.unwrap();
        let switched = tokio::time::timeout(Duration::from_secs(10), lines.next_line()).await;
        assert_eq!(switched.unwrap().unwrap().as_deref(), Some("switched"), "{tamper:?}");

        proxy.arm(tamper);
        for n in 0..sent {
            // Separate writes, apart in time, so each line is its own record.
            let _ = write.write_all(format!("request {n}\n").as_bytes()).await;
            tokio::time::sleep(Duration::from_millis(150)).await;
        }
        // The stream ends: B closed the link at the bad record.
        let end = tokio::time::timeout(Duration::from_secs(10), lines.next_line())
            .await
            .unwrap_or_else(|_| panic!("{tamper:?}: the stream stayed open"));
        assert!(!matches!(end, Ok(Some(_))), "{tamper:?}: {end:?}");
        tokio::time::sleep(Duration::from_millis(200)).await;
        let ran = ran.lock().unwrap().clone();
        match tamper {
            Tamper::Duplicate => assert_eq!(ran, vec!["request 0"], "the request ran twice"),
            // B refuses the record that arrived first, `request 1`: nothing ran out of order.
            Tamper::Reorder => assert!(ran.is_empty(), "a reordered request ran: {ran:?}"),
        }
    }
}

/// What machine B lets a circuit reach of its cmux-tui remote daemon, as its owner's
/// `remoteDaemon` and consent decide (`cmux_tui_service::ConfiguredGate` in a daemon).
struct TestGate {
    daemon: std::sync::Mutex<SocketAddr>,
    granted: AtomicBool,
}

#[async_trait::async_trait]
impl acpmux::hub_carrier::CmuxTuiGate for TestGate {
    async fn admit(&self, port: u16) -> Result<SocketAddr, acpmux::hub_carrier::ServiceRefusal> {
        let control = if self.granted.load(Ordering::SeqCst) { "granted" } else { "none" };
        let consent = json!({"consentRequired": true, "consent": {"control": control}});
        let daemon = self.daemon.lock().unwrap().to_string();
        acpmux::cmux_tui_service::admit(Some(daemon.as_str()), &consent, port)
    }
}

/// B: a cmux remote daemon on loopback behind its hub carrier; A: an acpmux daemon whose unix
/// socket pipes to B (`_acpmux/remote.pipe`), the relay between them in process.
struct PipeFixture {
    auth: Arc<cmux_remote::identity::AuthDatabase>,
    accepted: tokio::sync::mpsc::Receiver<Arc<cmux_remote::daemon::ServerConnection>>,
    daemon: SocketAddr,
    dialer: Arc<cmux_remote::provider::MachinePipeDialer>,
    socket: std::path::PathBuf,
    gate: Arc<TestGate>,
    carrier_a: Arc<HubCarrier>,
    carrier_b: Arc<HubCarrier>,
    _serving: acpmux::hub_carrier::HubServe,
    _dirs: (tempfile::TempDir, tempfile::TempDir),
}

async fn pipe_fixture() -> PipeFixture {
    use cmux_remote::daemon::{RemoteDaemon, serve_direct_websocket};
    use cmux_remote::identity::AuthDatabase;
    use cmux_remote::session::SessionLimits;

    let relay_listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
    let relay_address = relay_listener.local_addr().unwrap();
    let relay = cmux_relay::Relay::new(cmux_relay::RelayConfig {
        allow_open: true,
        // Each remote connection opens a circuit a lane (4); the numbers test connects 20 times.
        max_allocations_per_second_per_slot: 1_000,
        ..cmux_relay::RelayConfig::default()
    })
    .unwrap();
    let (relay_listener, router) = relay.server_parts(relay_listener);
    tokio::spawn(async move {
        let _ = axum::serve(relay_listener, router).await;
    });
    let route = format!("relay+ws://{relay_address}");

    let state = tempfile::tempdir().unwrap();
    let auth = AuthDatabase::load_or_create(state.path(), "machine-b", false).unwrap();
    let (daemon, accepted) = RemoteDaemon::new(auth.clone(), SessionLimits::default());
    let server = serve_direct_websocket(daemon, "127.0.0.1:0".parse().unwrap(), 65_535, false)
        .await
        .unwrap();
    let daemon_address = server.local_addr();
    // The listener lives as long as the test's runtime.
    std::mem::forget(server);
    let (key_a, key_b) = (random_key(), random_key());
    let fast = Timings {
        control: Duration::from_secs(5),
        handshake: Duration::from_secs(5),
        ..Timings::default()
    };
    let carrier_b = HubCarrier::new(
        Arc::new(FixedTickets {
            relay: route.clone(),
            peers: vec![public(&key_a)],
            asked: AtomicU64::new(0),
        }),
        key_b,
        fast,
    );
    let gate = Arc::new(TestGate {
        daemon: std::sync::Mutex::new(daemon_address),
        granted: AtomicBool::new(false),
    });
    carrier_b.set_cmux_tui_gate(gate.clone());
    // B's acpmux listener: a circuit reaches it first, and one naming cmux-tui leaves it unused.
    let acpmux_b = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
    let acpmux_b_address = acpmux_b.local_addr().unwrap();
    tokio::spawn(async move { while acpmux_b.accept().await.is_ok() {} });
    let serving = carrier_b.serve(acpmux_b_address);

    let a = hub();
    let carrier_a = HubCarrier::new(
        Arc::new(FixedTickets {
            relay: route,
            peers: vec![public(&key_b)],
            asked: AtomicU64::new(0),
        }),
        key_a,
        fast,
    );
    carrier_a.set_route("mac", &public(&key_b));
    a.hub_carrier.set(carrier_a.clone());
    let home = tempfile::tempdir().unwrap();
    let socket = home.path().join("acpmux.sock");
    let listener = acpmux::server::bind_unix(&socket).await.unwrap();
    tokio::spawn(acpmux::server::serve_unix(a, listener));
    // B serves once its slot is registered; until then a dial finds no one. Its gate's first
    // answer (no consent yet) is the sign that it serves.
    let mut last = String::new();
    let mut serves = false;
    for _ in 0..80 {
        let service = CircuitService::CmuxTui { port: daemon_address.port() };
        match carrier_a.dial_service(&public(&key_b), service).await {
            Err(e) if e.contains("consent_required") => {
                serves = true;
                break;
            }
            Err(e) => last = e,
            Ok(_) => panic!("a circuit reached B before its owner granted control"),
        }
        tokio::time::sleep(Duration::from_millis(250)).await;
    }
    assert!(serves, "B never served: {last}");
    let dialer =
        Arc::new(cmux_remote::provider::MachinePipeDialer::new(socket.clone(), "mac".into()));
    PipeFixture {
        auth,
        accepted,
        daemon: daemon_address,
        dialer,
        socket,
        gate,
        carrier_a,
        carrier_b,
        _serving: serving,
        _dirs: (state, home),
    }
}

/// The `_acpmux/remote.pipe` reply line says where the open's time went, so NOW's weft probe
/// splits first byte by step: a dial after the kept circuit is open is one stream (`kept`), and
/// a new circuit names its ticket, relay, join, Noise and answer steps.
#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn hub_carrier_the_pipe_reply_reports_where_the_dial_went() {
    use tokio::io::{AsyncBufReadExt, AsyncWriteExt};

    let _ = HERMETIC;
    let fixture = pipe_fixture().await;
    fixture.gate.granted.store(true, Ordering::SeqCst);
    let port = fixture.daemon.port();
    let mut dials = Vec::new();
    for _ in 0..2 {
        let stream = tokio::net::UnixStream::connect(&fixture.socket).await.unwrap();
        let (read, mut write) = stream.into_split();
        let line = json!({"jsonrpc": "2.0", "id": 1, "method": "_acpmux/remote.pipe",
                          "params": {"machine": "mac", "port": port}});
        write.write_all(format!("{line}\n").as_bytes()).await.unwrap();
        let mut reply = String::new();
        tokio::time::timeout(
            Duration::from_secs(20),
            tokio::io::BufReader::new(read).read_line(&mut reply),
        )
        .await
        .unwrap()
        .unwrap();
        let reply: serde_json::Value = serde_json::from_str(&reply).unwrap();
        assert_eq!(reply["result"]["via"], "hub", "{reply}");
        dials.push(reply["result"]["dial"].clone());
    }
    let first = &dials[0];
    match first["circuit"].as_str() {
        Some("new") => {
            for step in ["ticket", "relay", "peer_join", "noise", "answer", "total"] {
                assert!(first["ms"][step].is_number(), "{step} missing: {first}");
            }
        }
        Some("kept") => assert!(first["ms"]["stream"].is_number(), "{first}"),
        _ => panic!("the reply names no dial: {first}"),
    }
    assert_eq!(dials[1]["circuit"], "kept", "the second dial rode the kept circuit: {dials:?}");
    assert!(dials[1]["ms"]["stream"].is_number(), "{dials:?}");
    assert_eq!(fixture.carrier_a.kept_circuits(&fixture.carrier_b.public_key()), 1);
}

/// One `_acpmux/remote.pipe` open through the fixture's socket: the reply line's `result`.
async fn pipe_reply(fixture: &PipeFixture) -> serde_json::Value {
    use tokio::io::{AsyncBufReadExt, AsyncWriteExt};

    let stream = tokio::net::UnixStream::connect(&fixture.socket).await.unwrap();
    let (read, mut write) = stream.into_split();
    let line = json!({"jsonrpc": "2.0", "id": 1, "method": "_acpmux/remote.pipe",
                      "params": {"machine": "mac", "port": fixture.daemon.port()}});
    write.write_all(format!("{line}\n").as_bytes()).await.unwrap();
    let mut reply = String::new();
    tokio::time::timeout(
        Duration::from_secs(20),
        tokio::io::BufReader::new(read).read_line(&mut reply),
    )
    .await
    .unwrap()
    .unwrap();
    let reply: serde_json::Value = serde_json::from_str(&reply).unwrap();
    reply["result"].clone()
}

/// Weft move 2: with B listening for direct circuits and A knowing B's private address, a pipe
/// dial skips the relay (`via: direct`) and the next one rides the kept direct circuit.
#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn hub_carrier_a_pipe_between_private_machines_goes_direct() {
    let _ = HERMETIC;
    let fixture = pipe_fixture().await;
    fixture.gate.granted.store(true, Ordering::SeqCst);
    let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
    let direct = listener.local_addr().unwrap();
    let _serving = fixture.carrier_b.serve_direct(listener);
    let b = fixture.carrier_b.public_key();
    fixture.carrier_a.set_direct_route(&b, direct);
    let first = pipe_reply(&fixture).await;
    assert_eq!(first["via"], "direct", "{first}");
    assert_eq!(first["dial"]["path"], "direct", "{first}");
    let second = pipe_reply(&fixture).await;
    assert_eq!(second["via"], "direct", "{second}");
    assert_eq!(second["dial"]["circuit"], "kept", "{second}");
    assert_eq!(fixture.carrier_a.kept_direct_circuits(&b), 1);
}

/// Mac-side accept (Leo, 2026-11-25: "why don't we do mac side connect + measure more numbers
/// and do more stuff"): with no private route between them, A's first dial rides the relay while
/// A and B trade candidates through it and both open toward each other; the next dial takes the
/// punched connection (`via: direct`) and the one after rides its kept direct circuit.
#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn hub_carrier_machines_with_no_private_route_punch_a_direct_path() {
    let _ = HERMETIC;
    let fixture = pipe_fixture().await;
    fixture.gate.granted.store(true, Ordering::SeqCst);
    let mut serving = Vec::new();
    for carrier in [&fixture.carrier_a, &fixture.carrier_b] {
        let listener = acpmux::hub_carrier::punch::punch_listener(0).unwrap();
        carrier.set_punch_port(listener.local_addr().unwrap().port());
        carrier.set_punch_addresses(vec!["127.0.0.1".parse().unwrap()]);
        serving.push(carrier.serve_direct(listener));
    }
    let b = fixture.carrier_b.public_key();
    let first = pipe_reply(&fixture).await;
    assert_eq!(first["via"], "hub", "the first dial never waits on a punch: {first}");
    let mut ready = false;
    for _ in 0..100 {
        if fixture.carrier_a.punch_ready(&b, acpmux::hub_carrier::CircuitLane::Bulk) {
            ready = true;
            break;
        }
        tokio::time::sleep(Duration::from_millis(50)).await;
    }
    assert!(ready, "no punched connection: {:?}", fixture.carrier_a.punch_counts());
    let second = pipe_reply(&fixture).await;
    assert_eq!(second["via"], "direct", "{second}");
    let third = pipe_reply(&fixture).await;
    assert_eq!(third["via"], "direct", "{third}");
    assert_eq!(third["dial"]["circuit"], "kept", "{third}");
    assert_eq!(fixture.carrier_a.kept_direct_circuits(&b), 1);
    let (tried, punched, failed, _) = fixture.carrier_a.punch_counts();
    assert_eq!((tried, punched, failed), (1, 1, 0));
    assert_eq!(fixture.carrier_b.punch_counts().3, 1, "B answered the one offer");
}

/// A machine from before punches refuses the offer `service.unknown`: the dial stays on the
/// relay, the machine is held there, and nothing retries per dial.
#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn hub_carrier_a_machine_that_does_not_punch_keeps_the_relay() {
    let _ = HERMETIC;
    let fixture = pipe_fixture().await;
    fixture.gate.granted.store(true, Ordering::SeqCst);
    // Only A listens for punches; B answers offers as a daemon from before them.
    let listener = acpmux::hub_carrier::punch::punch_listener(0).unwrap();
    fixture.carrier_a.set_punch_port(listener.local_addr().unwrap().port());
    fixture.carrier_a.set_punch_addresses(vec!["127.0.0.1".parse().unwrap()]);
    let _serving = fixture.carrier_a.serve_direct(listener);
    let b = fixture.carrier_b.public_key();
    for _ in 0..3 {
        let reply = pipe_reply(&fixture).await;
        assert_eq!(reply["via"], "hub", "{reply}");
        tokio::time::sleep(Duration::from_millis(200)).await;
    }
    let (tried, punched, failed, _) = fixture.carrier_a.punch_counts();
    assert_eq!((tried, punched, failed), (1, 0, 1), "one offer, refused, then held");
    assert_eq!(fixture.carrier_a.kept_direct_circuits(&b), 0);
}

/// A direct address nobody listens on costs one refused connect: the dial takes the relay
/// (`via: hub`) and holds B off the direct path, so the next dial goes straight to the relay.
#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn hub_carrier_a_closed_direct_port_falls_back_to_the_relay() {
    let _ = HERMETIC;
    let fixture = pipe_fixture().await;
    fixture.gate.granted.store(true, Ordering::SeqCst);
    let closed = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
    let address = closed.local_addr().unwrap();
    drop(closed);
    let b = fixture.carrier_b.public_key();
    fixture.carrier_a.set_direct_route(&b, address);
    for _ in 0..2 {
        let reply = pipe_reply(&fixture).await;
        assert_eq!(reply["via"], "hub", "{reply}");
        assert_eq!(reply["dial"]["path"], "hub", "{reply}");
    }
    assert_eq!(fixture.carrier_a.kept_direct_circuits(&b), 0);
}

/// Both carriers on iroh with its relay off, bound to loopback: the iroh path is a direct one.
fn loopback_iroh() -> acpmux::hub_carrier::iroh_path::IrohConfig {
    acpmux::hub_carrier::iroh_path::IrohConfig {
        secret: None,
        relay: false,
        bind: Some("127.0.0.1:0".parse().unwrap()),
    }
}

/// Dial until A holds a kept iroh circuit to B (the upgrade runs beside the relay dial), bounded.
async fn until_iroh_kept(fixture: &PipeFixture) {
    let b = fixture.carrier_b.public_key();
    for _ in 0..100 {
        if fixture.carrier_a.kept_iroh_circuits(&b) == 1 {
            return;
        }
        tokio::time::sleep(Duration::from_millis(100)).await;
    }
    panic!("A never held a kept iroh circuit to B");
}

/// Leo: "small, chatty calls stay on whichever machine holds the files, batched over one
/// always-open connection, never a new connection per call." With `irohDirect` on both ends, the
/// first pipe dial rides the relay (`via: hub`) while the iroh circuit opens beside it; once that
/// circuit is Noise-confirmed and kept, the next dial is one stream on it (`via: iroh-direct`),
/// and a stream echoes through it.
#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn hub_carrier_irohdirect_upgrades_a_pipe_off_the_relay() {
    let _ = HERMETIC;
    let fixture = pipe_fixture().await;
    fixture.gate.granted.store(true, Ordering::SeqCst);
    let _iroh_b = fixture.carrier_b.start_iroh(loopback_iroh()).await.unwrap();
    let _iroh_a = fixture.carrier_a.start_iroh(loopback_iroh()).await.unwrap();
    let b = fixture.carrier_b.public_key();
    fixture.carrier_a.set_iroh_route(&b, fixture.carrier_b.iroh_addr().unwrap());
    let first = pipe_reply(&fixture).await;
    assert_eq!(first["via"], "hub", "the first dial takes the relay: {first}");
    until_iroh_kept(&fixture).await;
    let second = pipe_reply(&fixture).await;
    assert_eq!(second["via"], "iroh-direct", "{second}");
    assert_eq!(second["dial"]["circuit"], "kept", "{second}");
    let third = pipe_reply(&fixture).await;
    assert_eq!(third["via"], "iroh-direct", "{third}");
    assert_eq!(fixture.carrier_a.kept_iroh_circuits(&b), 1, "one always-open connection");
    // A stream through the iroh circuit reaches B's daemon and its answer comes back.
    let (mut stream, report) = fixture
        .carrier_a
        .dial_service_reported(&b, CircuitService::CmuxTui { port: fixture.daemon.port() })
        .await
        .unwrap();
    assert_eq!(report.via.name(), "iroh-direct");
    stream.write_all(b"GET / HTTP/1.1\r\nHost: b\r\nConnection: close\r\n\r\n").await.unwrap();
    let mut answer = vec![0u8; 12];
    tokio::time::timeout(Duration::from_secs(10), stream.read_exact(&mut answer))
        .await
        .expect("B's daemon answered over iroh")
        .unwrap();
    assert!(answer.starts_with(b"HTTP/1."), "{:?}", String::from_utf8_lossy(&answer));
}

/// With no route set, A learns B's iroh address over the relay circuit it already holds
/// (`acpmux-iroh-addr`), then upgrades the same way.
#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn hub_carrier_irohdirect_learns_the_address_over_the_relay() {
    let _ = HERMETIC;
    let fixture = pipe_fixture().await;
    fixture.gate.granted.store(true, Ordering::SeqCst);
    let _iroh_b = fixture.carrier_b.start_iroh(loopback_iroh()).await.unwrap();
    let _iroh_a = fixture.carrier_a.start_iroh(loopback_iroh()).await.unwrap();
    let first = pipe_reply(&fixture).await;
    assert_eq!(first["via"], "hub", "{first}");
    until_iroh_kept(&fixture).await;
    let next = pipe_reply(&fixture).await;
    assert_eq!(next["via"], "iroh-direct", "{next}");
}

/// With `irohDirect` off (the default) nothing changes: every dial rides the relay and no iroh
/// circuit opens, even when B serves iroh.
#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn hub_carrier_irohdirect_off_changes_nothing() {
    let _ = HERMETIC;
    let fixture = pipe_fixture().await;
    fixture.gate.granted.store(true, Ordering::SeqCst);
    let _iroh_b = fixture.carrier_b.start_iroh(loopback_iroh()).await.unwrap();
    let b = fixture.carrier_b.public_key();
    for _ in 0..3 {
        let reply = pipe_reply(&fixture).await;
        assert_eq!(reply["via"], "hub", "{reply}");
        tokio::time::sleep(Duration::from_millis(200)).await;
    }
    assert_eq!(fixture.carrier_a.kept_iroh_circuits(&b), 0);
}

/// One remote-protocol connection to B's daemon through the pipe: with `invitation`, a new
/// device the owner approves; without, `identity` as an enrolled device.
async fn connect_through_pipe(
    fixture: &PipeFixture,
    identity: &cmux_remote::crypto::StaticIdentity,
    invitation: bool,
) -> Arc<cmux_remote::connection::ClientConnection> {
    connect_over(fixture, identity, invitation, fixture.dialer.clone()).await
}

/// [`connect_through_pipe`] over `dialer`: the pipe, or plain TCP to compare against.
async fn connect_over(
    fixture: &PipeFixture,
    identity: &cmux_remote::crypto::StaticIdentity,
    invitation: bool,
    dialer: Arc<dyn cmux_remote::provider::Dialer>,
) -> Arc<cmux_remote::connection::ClientConnection> {
    use cmux_remote::connection::{ClientConnection, ClientConnectionConfig, ReconnectPolicy};
    use cmux_remote::crypto::ClientAuthMode;
    use cmux_remote::provider::{ConnectRequest, DirectWebSocketProvider, TransportProvider};
    use cmux_remote::session::SessionLimits;
    use cmux_remote_protocol::{LanePolicy, SessionId};

    let endpoint = url::Url::parse(&format!("ws://{}/v1/link", fixture.daemon)).unwrap();
    let auth = if invitation {
        let invitation =
            fixture.auth.create_invitation(Duration::from_secs(60), vec![]).await.unwrap();
        let auth = fixture.auth.clone();
        tokio::spawn(async move {
            let pending = auth.wait_for_pending(Duration::from_secs(20)).await.unwrap();
            auth.approve(&pending[0].invitation_id).await.unwrap();
        });
        ClientAuthMode::Invitation {
            id: invitation.id.clone(),
            secret: zeroize::Zeroizing::new(invitation.secret_bytes().unwrap()),
        }
    } else {
        ClientAuthMode::Enrolled
    };
    let mut session = [0u8; 16];
    getrandom::fill(&mut session).unwrap();
    let session = SessionId(session);
    let group = DirectWebSocketProvider::with_dialer(65_535, dialer)
        .connect(ConnectRequest {
            endpoint,
            session,
            lane_policy: LanePolicy::Isolated,
            routing: Default::default(),
        })
        .await
        .unwrap();
    tokio::time::timeout(
        Duration::from_secs(30),
        ClientConnection::connect(
            group,
            ClientConnectionConfig {
                identity: identity.clone(),
                expected_daemon: Some(fixture.auth.identity().public_key()),
                auth,
                device_name: "lane-vm".into(),
                session,
                lane_policy: LanePolicy::Isolated,
                limits: SessionLimits::default(),
                reconnect: ReconnectPolicy::default(),
            },
        ),
    )
    .await
    .expect("connect through the pipe timed out")
    .unwrap()
}

/// `cmux remote exec|cp|connect --via-machine` end to end: a cmux remote daemon on B's
/// loopback, reached from A only through A's acpmux socket and the hub carrier's relay, with the
/// remote protocol's own enrollment and Noise inside. B refuses until its owner grants control,
/// and never reaches a port it did not name.
#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn hub_carrier_a_machine_reaches_another_machines_remote_daemon_through_the_pipe() {
    use cmux_remote::provider::Dialer;
    use cmux_remote_protocol::{FrameFlags, Lane};

    let _ = HERMETIC;
    let mut fixture = pipe_fixture().await;
    let port = fixture.daemon.port();
    let refused =
        tokio::time::timeout(Duration::from_secs(20), fixture.dialer.dial("127.0.0.1", port))
            .await
            .unwrap()
            .err()
            .expect("no consent, no daemon");
    assert!(refused.to_string().contains("consent_required"), "{refused}");
    fixture.gate.granted.store(true, Ordering::SeqCst);
    let refused = fixture.dialer.dial("127.0.0.1", 22).await.err().expect("not the named port");
    assert!(refused.to_string().contains("service.port"), "{refused}");

    let identity = cmux_remote::crypto::StaticIdentity::generate().unwrap();
    let client = connect_through_pipe(&fixture, &identity, true).await;
    let daemon_client = tokio::time::timeout(Duration::from_secs(10), fixture.accepted.recv())
        .await
        .unwrap()
        .unwrap();
    client
        .send(Lane::Interactive, 1, bytes::Bytes::from_static(b"keys"), FrameFlags::empty())
        .await
        .unwrap();
    assert_eq!(daemon_client.receive().await.unwrap().unwrap().payload, b"keys".as_slice());
    let screen = vec![0x5a; 16_000];
    daemon_client
        .send(Lane::Bulk, 2, bytes::Bytes::from(screen.clone()), FrameFlags::empty())
        .await
        .unwrap();
    assert_eq!(client.receive().await.unwrap().unwrap().payload, screen.as_slice());
    // One pipe carries every lane (`MachinePipeDialer::parallel_links`), and it is a stream on
    // the kept circuit to B: the refusals before it rode that circuit too, so no plain circuit.
    let a = fixture.carrier_a.stats();
    assert!(fixture.carrier_b.stats().accepted.load(Ordering::Relaxed) >= 1);
    assert!(a.kept_opens.load(Ordering::Relaxed) >= 1);
    assert_eq!(a.kept_circuits.load(Ordering::Relaxed), 1);
    assert_eq!(a.dials.load(Ordering::Relaxed), 0);
}

/// `future`'s output, or a panic naming `what` after 30 s: a stalled numbers run fails, not hangs.
async fn within<T>(what: &str, future: impl std::future::Future<Output = T>) -> T {
    tokio::time::timeout(Duration::from_secs(30), future)
        .await
        .unwrap_or_else(|_| panic!("{what} stalled for 30 s"))
}

fn percentile(samples: &mut [Duration], p: f64) -> Duration {
    samples.sort();
    samples[((samples.len() - 1) as f64 * p).round() as usize]
}

/// Connect and throughput numbers of the relayed pipe on loopback (run on demand:
/// `cargo test -p acpmux --features hub-carrier --test hub_carrier pipe_numbers -- --ignored
/// --nocapture`). The relay is in process, so they measure the carrier's own cost, not a network.
#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
#[ignore = "numbers on demand"]
async fn hub_carrier_pipe_numbers() {
    use cmux_remote_protocol::{FrameFlags, Lane};

    let _ = HERMETIC;
    let mut fixture = pipe_fixture().await;
    fixture.gate.granted.store(true, Ordering::SeqCst);
    let identity = cmux_remote::crypto::StaticIdentity::generate().unwrap();
    let enrolled = connect_through_pipe(&fixture, &identity, true).await;
    let _ = within("the enrolling connect", fixture.accepted.recv()).await.unwrap();
    let _ = enrolled.close().await;
    let mut connects = Vec::new();
    for _ in 0..20 {
        let started = std::time::Instant::now();
        let client = connect_through_pipe(&fixture, &identity, false).await;
        connects.push(started.elapsed());
        let _ = within("a connect", fixture.accepted.recv()).await.unwrap();
        let _ = client.close().await;
    }
    let client = connect_through_pipe(&fixture, &identity, false).await;
    let daemon_client = within("the echo connect", fixture.accepted.recv()).await.unwrap();
    let mut echoes = Vec::new();
    for i in 0..20u64 {
        let started = std::time::Instant::now();
        client
            .send(Lane::Interactive, i, bytes::Bytes::from_static(b"k"), FrameFlags::empty())
            .await
            .unwrap();
        let frame = within("an echo", daemon_client.receive()).await.unwrap().unwrap();
        daemon_client.send(Lane::Interactive, i, frame.payload, FrameFlags::empty()).await.unwrap();
        let _ = within("an echo back", client.receive()).await.unwrap().unwrap();
        echoes.push(started.elapsed());
    }
    eprintln!(
        "PIPE-NUMBERS relayed connect_ms p50={:.1} p95={:.1} n=20; echo_ms p50={:.2} p95={:.2} n=20",
        percentile(&mut connects, 0.5).as_secs_f64() * 1e3,
        percentile(&mut connects, 0.95).as_secs_f64() * 1e3,
        percentile(&mut echoes, 0.5).as_secs_f64() * 1e3,
        percentile(&mut echoes, 0.95).as_secs_f64() * 1e3,
    );
    let total: usize = 64 << 20;
    let elapsed = bulk_down(&client, &daemon_client, total, true).await.unwrap();
    eprintln!(
        "PIPE-NUMBERS relayed down_mibs={:.1} ({} MiB, every frame checked)",
        (total as f64 / (1 << 20) as f64) / elapsed.as_secs_f64(),
        total >> 20,
    );
}

/// What machine B lets a session circuit reach: its consent, decided as a daemon decides it
/// (`session_service::decide`), and its own cmux-tui session socket. Counts the asks it records.
struct TestSessionGate {
    consent: std::sync::Mutex<Value>,
    socket: std::path::PathBuf,
    asks: std::sync::Mutex<Vec<String>>,
}

#[async_trait::async_trait]
impl acpmux::hub_carrier::SessionGate for TestSessionGate {
    async fn admit(
        &self,
        from: &str,
    ) -> Result<std::path::PathBuf, acpmux::hub_carrier::ServiceRefusal> {
        use acpmux::session_service::{Decision, decide, session_socket};
        let consent = self.consent.lock().unwrap().clone();
        match decide(&consent, Some("user-1"), false) {
            Decision::Admit => session_socket(Some(&self.socket)),
            Decision::Refuse { refusal, ask } => {
                if ask {
                    self.asks.lock().unwrap().push(from.to_owned());
                }
                Err(refusal)
            }
        }
    }
}

fn session_consent(signed_in: &str, answered: bool) -> Value {
    let mut consent = json!({"screen": "none", "control": "none", "signedInMachines": signed_in});
    if answered {
        consent["signedInMachinesAnsweredAt"] = json!("1");
        consent["signedInMachinesUser"] = json!("user-1");
    }
    json!({"consentRequired": true, "consent": consent})
}

/// New Workspace on a joined Mac, at the carrier: A dials B naming the cmux-tui session service.
/// With nothing granted B refuses with the reason and records its one ask (naming A's key); after
/// Not now it refuses with no new ask; after the one-click grant A's bytes reach B's own
/// cmux-tui session socket and its answers come back. An acpmux circuit to B is not changed.
#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn hub_carrier_a_cmux_tui_session_circuit_needs_the_signed_in_machines_grant() {
    use acpmux::hub_carrier::CircuitService;

    let _ = HERMETIC;
    let relay_listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
    let relay_address = relay_listener.local_addr().unwrap();
    let relay = cmux_relay::Relay::new(cmux_relay::RelayConfig {
        allow_open: true,
        ..cmux_relay::RelayConfig::default()
    })
    .unwrap();
    let (relay_listener, router) = relay.server_parts(relay_listener);
    tokio::spawn(async move {
        let _ = axum::serve(relay_listener, router).await;
    });
    let route = format!("relay+ws://{relay_address}");

    // B's own cmux-tui session socket: it answers each line with "tui: LINE".
    let dir = tempfile::tempdir().unwrap();
    let socket = dir.path().join("tui.sock");
    let listener = tokio::net::UnixListener::bind(&socket).unwrap();
    tokio::spawn(async move {
        while let Ok((stream, _)) = listener.accept().await {
            tokio::spawn(async move {
                let (read, mut write) = stream.into_split();
                let mut lines = tokio::io::BufReader::new(read).lines();
                while let Ok(Some(line)) = lines.next_line().await {
                    if write.write_all(format!("tui: {line}\n").as_bytes()).await.is_err() {
                        return;
                    }
                }
            });
        }
    });

    let (key_a, key_b) = (random_key(), random_key());
    let fast = Timings {
        control: Duration::from_secs(5),
        handshake: Duration::from_secs(5),
        ..Timings::default()
    };
    let carrier_b = HubCarrier::new(
        Arc::new(FixedTickets {
            relay: route.clone(),
            peers: vec![public(&key_a)],
            asked: AtomicU64::new(0),
        }),
        key_b,
        fast,
    );
    let gate = Arc::new(TestSessionGate {
        consent: std::sync::Mutex::new(session_consent("none", false)),
        socket: socket.clone(),
        asks: Default::default(),
    });
    carrier_b.set_session_gate(gate.clone());
    let nothing = std::net::TcpListener::bind("127.0.0.1:0").unwrap().local_addr().unwrap();
    let _serving = carrier_b.serve(nothing);
    let carrier_a = HubCarrier::new(
        Arc::new(FixedTickets {
            relay: route,
            peers: vec![public(&key_b)],
            asked: AtomicU64::new(0),
        }),
        key_a,
        fast,
    );
    let b = public(&key_b);

    // Nothing granted: refused with the reason, and the one ask names A. B's registration may
    // still be on its way, so the first dial goes again until B answers.
    let deadline = tokio::time::Instant::now() + Duration::from_secs(20);
    let refused = loop {
        match carrier_a.dial_service(&b, CircuitService::CmuxTuiSession).await {
            Ok(_) => panic!("a session circuit was admitted with nothing granted"),
            Err(e) if e.contains("consent_required") => break e,
            Err(e) => {
                assert!(tokio::time::Instant::now() < deadline, "B never answered: {e}");
                tokio::time::sleep(Duration::from_millis(100)).await;
            }
        }
    };
    assert!(refused.contains("allow workspaces"), "{refused}");
    assert_eq!(*gate.asks.lock().unwrap(), vec![public(&key_a)], "one ask, naming A");

    // Not now: refused, and no new ask.
    *gate.consent.lock().unwrap() = session_consent("none", true);
    let refused = carrier_a.dial_service(&b, CircuitService::CmuxTuiSession).await.unwrap_err();
    assert!(refused.contains("consent_declined"), "{refused}");
    assert_eq!(gate.asks.lock().unwrap().len(), 1, "asked once");

    // Control from elsewhere alone admits no workspace.
    *gate.consent.lock().unwrap() =
        json!({"consentRequired": true, "consent": {"control": "granted"}});
    assert!(carrier_a.dial_service(&b, CircuitService::CmuxTuiSession).await.is_err());

    // The one-click grant: A reaches B's session socket.
    *gate.consent.lock().unwrap() = session_consent("granted", true);
    let mut circuit = carrier_a.dial_service(&b, CircuitService::CmuxTuiSession).await.unwrap();
    circuit.write_all(b"workspace.create\n").await.unwrap();
    let mut answer = vec![0u8; "tui: workspace.create\n".len()];
    tokio::time::timeout(Duration::from_secs(10), circuit.read_exact(&mut answer))
        .await
        .unwrap()
        .unwrap();
    assert_eq!(answer, b"tui: workspace.create\n");

    // Revoked on B: the next circuit is refused again.
    *gate.consent.lock().unwrap() = session_consent("none", true);
    assert!(carrier_a.dial_service(&b, CircuitService::CmuxTuiSession).await.is_err());

    // B with its socket gone: refused by name, never a hang.
    *gate.consent.lock().unwrap() = session_consent("granted", true);
    drop(dir);
    let refused = carrier_a.dial_service(&b, CircuitService::CmuxTuiSession).await.unwrap_err();
    assert!(refused.contains("service.unreachable"), "{refused}");
}

struct TestCallGate {
    consent: std::sync::Mutex<Value>,
    asks: std::sync::Mutex<Vec<String>>,
}

#[async_trait::async_trait]
impl acpmux::hub_carrier::MachineCallGate for TestCallGate {
    async fn open(
        &self,
        from: &str,
    ) -> Result<acpmux::hub_carrier::HubStream, acpmux::hub_carrier::ServiceRefusal> {
        use acpmux::machine_call_service::{decide, serve};
        let consent = self.consent.lock().unwrap().clone();
        if let Err((refusal, ask)) = decide(&consent, Some("user-1")) {
            if ask {
                self.asks.lock().unwrap().push(from.to_owned());
            }
            return Err(refusal);
        }
        let (near, far) = tokio::io::duplex(64 * 1024);
        let from = from.to_owned();
        tokio::spawn(serve(far, move |method, params| {
            let from = from.clone();
            async move { Ok(json!({"ran": method, "for": from, "params": params})) }
        }));
        Ok(near)
    }
}

/// An agent on one machine using Computer Use on another, at the carrier: A dials B naming the
/// machine-call service. With nothing granted B refuses with the reason and records its one ask
/// (naming A's key); after the person's grant B's daemon answers A's call in process, told which
/// machine asked by the handshake, not by the request; a method the service does not list is
/// refused; revoked, the next circuit is refused again. A machine with no gate serves none.
#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn hub_carrier_a_machine_call_circuit_needs_the_signed_in_machines_grant() {
    use acpmux::hub_carrier::CircuitService;
    use acpmux::machine_call_service::{COMPUTER_USE_CALL, ask};

    let _ = HERMETIC;
    let relay_listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
    let relay_address = relay_listener.local_addr().unwrap();
    let relay = cmux_relay::Relay::new(cmux_relay::RelayConfig {
        allow_open: true,
        ..cmux_relay::RelayConfig::default()
    })
    .unwrap();
    let (relay_listener, router) = relay.server_parts(relay_listener);
    tokio::spawn(async move {
        let _ = axum::serve(relay_listener, router).await;
    });
    let route = format!("relay+ws://{relay_address}");

    let (key_a, key_b) = (random_key(), random_key());
    let fast = Timings {
        control: Duration::from_secs(5),
        handshake: Duration::from_secs(5),
        ..Timings::default()
    };
    let carrier_b = HubCarrier::new(
        Arc::new(FixedTickets {
            relay: route.clone(),
            peers: vec![public(&key_a)],
            asked: AtomicU64::new(0),
        }),
        key_b,
        fast,
    );
    let nothing = std::net::TcpListener::bind("127.0.0.1:0").unwrap().local_addr().unwrap();
    let _serving = carrier_b.serve(nothing);
    let carrier_a = HubCarrier::new(
        Arc::new(FixedTickets {
            relay: route,
            peers: vec![public(&key_b)],
            asked: AtomicU64::new(0),
        }),
        key_a,
        fast,
    );
    let b = public(&key_b);

    // No gate on B yet: refused by name. B's registration may still be on its way, so the
    // first dial goes again until B answers.
    let deadline = tokio::time::Instant::now() + Duration::from_secs(20);
    loop {
        match carrier_a.dial_service(&b, CircuitService::MachineCall).await {
            Ok(_) => panic!("a machine-call circuit was admitted with no gate"),
            Err(e) if e.contains("service.off") => break,
            Err(e) => {
                assert!(tokio::time::Instant::now() < deadline, "B never answered: {e}");
                tokio::time::sleep(Duration::from_millis(100)).await;
            }
        }
    }

    // Nothing granted: refused with the reason, and the one ask names A.
    let gate = Arc::new(TestCallGate {
        consent: std::sync::Mutex::new(session_consent("none", false)),
        asks: Default::default(),
    });
    carrier_b.set_machine_call_gate(gate.clone());
    let refused = carrier_a.dial_service(&b, CircuitService::MachineCall).await.unwrap_err();
    assert!(refused.contains("consent_required"), "{refused}");
    assert!(refused.contains("allow control"), "{refused}");
    assert_eq!(*gate.asks.lock().unwrap(), vec![public(&key_a)], "one ask, naming A");

    // Not now: refused, and no new ask. Control from elsewhere alone admits nothing.
    *gate.consent.lock().unwrap() = session_consent("none", true);
    let refused = carrier_a.dial_service(&b, CircuitService::MachineCall).await.unwrap_err();
    assert!(refused.contains("consent_declined"), "{refused}");
    assert_eq!(gate.asks.lock().unwrap().len(), 1, "asked once");
    *gate.consent.lock().unwrap() =
        json!({"consentRequired": true, "consent": {"control": "granted"}});
    assert!(carrier_a.dial_service(&b, CircuitService::MachineCall).await.is_err());

    // The grant: B's daemon answers A's call, and knows A by its proven key.
    *gate.consent.lock().unwrap() = session_consent("granted", true);
    let circuit = carrier_a.dial_service(&b, CircuitService::MachineCall).await.unwrap();
    let answer = ask(
        circuit,
        COMPUTER_USE_CALL,
        json!({"name": "screenshot", "for": "someone else"}),
        Duration::from_secs(10),
    )
    .await
    .unwrap();
    assert_eq!(answer["ran"], COMPUTER_USE_CALL);
    assert_eq!(answer["for"], public(&key_a));
    assert_eq!(answer["params"]["name"], "screenshot");

    // A method the service does not list is refused, whatever it carries.
    let circuit = carrier_a.dial_service(&b, CircuitService::MachineCall).await.unwrap();
    let error = ask(circuit, "exec", json!({"argv": ["sh"]}), Duration::from_secs(10))
        .await
        .unwrap_err()
        .expect("a refusal");
    assert_eq!(error.code, -32601);

    // Revoked on B: the next circuit is refused again.
    *gate.consent.lock().unwrap() = session_consent("none", true);
    assert!(carrier_a.dial_service(&b, CircuitService::MachineCall).await.is_err());
}

/// A carrier with no session gate (an older daemon's, or a machine that serves none) refuses a
/// session circuit by name.
#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn hub_carrier_a_session_circuit_to_a_machine_with_no_session_gate_is_refused() {
    use acpmux::hub_carrier::CircuitService;

    let _ = HERMETIC;
    let relay_listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
    let relay_address = relay_listener.local_addr().unwrap();
    let relay = cmux_relay::Relay::new(cmux_relay::RelayConfig {
        allow_open: true,
        ..cmux_relay::RelayConfig::default()
    })
    .unwrap();
    let (relay_listener, router) = relay.server_parts(relay_listener);
    tokio::spawn(async move {
        let _ = axum::serve(relay_listener, router).await;
    });
    let route = format!("relay+ws://{relay_address}");
    let (key_a, key_b) = (random_key(), random_key());
    let fast = Timings {
        control: Duration::from_secs(5),
        handshake: Duration::from_secs(5),
        ..Timings::default()
    };
    let carrier_b = HubCarrier::new(
        Arc::new(FixedTickets {
            relay: route.clone(),
            peers: vec![public(&key_a)],
            asked: AtomicU64::new(0),
        }),
        key_b,
        fast,
    );
    let nothing = std::net::TcpListener::bind("127.0.0.1:0").unwrap().local_addr().unwrap();
    let _serving = carrier_b.serve(nothing);
    let carrier_a = HubCarrier::new(
        Arc::new(FixedTickets {
            relay: route,
            peers: vec![public(&key_b)],
            asked: AtomicU64::new(0),
        }),
        key_a,
        fast,
    );
    let deadline = tokio::time::Instant::now() + Duration::from_secs(20);
    loop {
        match carrier_a.dial_service(&public(&key_b), CircuitService::CmuxTuiSession).await {
            Ok(_) => panic!("admitted with no gate"),
            Err(e) if e.contains("service.off") => break,
            Err(e) => {
                assert!(tokio::time::Instant::now() < deadline, "B never answered: {e}");
                tokio::time::sleep(Duration::from_millis(100)).await;
            }
        }
    }
}

/// [`C::call`], answering the error instead of failing on one.
async fn call_result(c: &mut C, m: &str, p: Value) -> Result<Value, Value> {
    c.next += 1;
    let id = c.next;
    c.tx.send(Message::request(id, m, p).to_line()).await.unwrap();
    loop {
        let line = tokio::time::timeout(Duration::from_secs(30), c.rx.recv())
            .await
            .expect("timeout")
            .expect("closed");
        if let Message::Response { id: rid, result, error } = Message::parse(&line).unwrap()
            && rid == id
        {
            return match error {
                Some(error) => Err(serde_json::to_value(error).unwrap()),
                None => Ok(result.unwrap_or(Value::Null)),
            };
        }
    }
}

/// The boundary of cut 1: a machine the hub lists for this person (what signing in, a pair code
/// or a join line makes) is offered to the app as a workspace target over the hub path, with a
/// local unix route. New Workspace's first ask (the probe) is refused while the person there has
/// not allowed it, which records that machine's one ask; a connection to the route then reaches
/// nothing. After the one-click grant there, the probe passes and the route carries the app's
/// bytes to that machine's own cmux-tui session socket and back.
#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn hub_carrier_a_signed_in_machine_is_a_workspace_target_after_its_one_click_grant() {
    let _ = HERMETIC;
    let relay_listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
    let relay_address = relay_listener.local_addr().unwrap();
    let relay = cmux_relay::Relay::new(cmux_relay::RelayConfig {
        allow_open: true,
        ..cmux_relay::RelayConfig::default()
    })
    .unwrap();
    let (relay_listener, router) = relay.server_parts(relay_listener);
    tokio::spawn(async move {
        let _ = axum::serve(relay_listener, router).await;
    });
    let route = format!("relay+ws://{relay_address}");

    // Machine B: its own cmux-tui session socket answers each line with "tui: LINE".
    let dir = tempfile::tempdir().unwrap();
    let tui = dir.path().join("tui.sock");
    let listener = tokio::net::UnixListener::bind(&tui).unwrap();
    tokio::spawn(async move {
        while let Ok((stream, _)) = listener.accept().await {
            tokio::spawn(async move {
                let (read, mut write) = stream.into_split();
                let mut lines = tokio::io::BufReader::new(read).lines();
                while let Ok(Some(line)) = lines.next_line().await {
                    if write.write_all(format!("tui: {line}\n").as_bytes()).await.is_err() {
                        return;
                    }
                }
            });
        }
    });
    let (key_a, key_b) = (random_key(), random_key());
    let fast = Timings {
        control: Duration::from_secs(5),
        handshake: Duration::from_secs(5),
        ..Timings::default()
    };
    let carrier_b = HubCarrier::new(
        Arc::new(FixedTickets {
            relay: route.clone(),
            peers: vec![public(&key_a)],
            asked: AtomicU64::new(0),
        }),
        key_b,
        fast,
    );
    let gate = Arc::new(TestSessionGate {
        consent: std::sync::Mutex::new(session_consent("none", false)),
        socket: tui.clone(),
        asks: Default::default(),
    });
    carrier_b.set_session_gate(gate.clone());
    let nothing = std::net::TcpListener::bind("127.0.0.1:0").unwrap().local_addr().unwrap();
    let _serving = carrier_b.serve(nothing);

    // Machine A: the app's acpmux, its carrier, and the hub's book listing B for this person.
    let a = hub();
    let carrier_a = HubCarrier::new(
        Arc::new(FixedTickets {
            relay: route,
            peers: vec![public(&key_b)],
            asked: AtomicU64::new(0),
        }),
        key_a,
        fast,
    );
    a.hub_carrier.set(carrier_a);
    let b = public(&key_b);
    a.set_mesh_book_machines(BTreeMap::from([(b.clone(), "machine-b".to_owned())]));
    let mut app = client(a.clone()).await;

    // Offered as a workspace target over the hub path, with a local route.
    let routes = app.call(method::MUX_MACHINE_ROUTES, json!({})).await;
    let machines = routes["machines"].as_array().unwrap();
    assert_eq!(machines.len(), 1, "{routes}");
    let target = &machines[0];
    assert_eq!(target["host"], "machine-b");
    assert_eq!(target["daemonId"], b.as_str());
    assert_eq!(target["via"], "hub");
    assert_eq!(target["route"], "unix", "{target}");
    let socket = std::path::PathBuf::from(target["socket"].as_str().unwrap());
    {
        use std::os::unix::fs::PermissionsExt;
        let mode = std::fs::metadata(&socket).unwrap().permissions().mode() & 0o777;
        assert_eq!(mode, 0o600, "the route is the user's own");
    }

    // New Workspace's first ask: refused with the reason, and B records its one ask, naming A.
    let deadline = tokio::time::Instant::now() + Duration::from_secs(20);
    let refused = loop {
        let refused =
            call_result(&mut app, method::MUX_MACHINE_ROUTE_PROBE, json!({"daemonId": b}))
                .await
                .expect_err("no grant, no workspace");
        if refused["data"]["reason"] == "consent_required" {
            break refused;
        }
        assert!(tokio::time::Instant::now() < deadline, "B never answered: {refused}");
        tokio::time::sleep(Duration::from_millis(100)).await;
    };
    assert!(refused["message"].as_str().unwrap().contains("allow workspaces"), "{refused}");
    assert_eq!(*gate.asks.lock().unwrap(), vec![public(&key_a)]);
    let routes = app.call(method::MUX_MACHINE_ROUTES, json!({})).await;
    assert_eq!(routes["machines"][0]["state"], "refused");
    assert_eq!(routes["machines"][0]["refusal"]["reason"], "consent_required");
    // A connection to the route reaches nothing while refused: it is closed.
    let mut stream = tokio::net::UnixStream::connect(&socket).await.unwrap();
    let _ = stream.write_all(b"workspace.create\n").await;
    let mut buf = [0u8; 16];
    let read = tokio::time::timeout(Duration::from_secs(20), stream.read(&mut buf)).await.unwrap();
    assert!(matches!(read, Ok(0) | Err(_)), "the refused route carried bytes");

    // The one-click grant on B: the probe passes and the route reaches B's session socket.
    *gate.consent.lock().unwrap() = session_consent("granted", true);
    let ok = app.call(method::MUX_MACHINE_ROUTE_PROBE, json!({"daemonId": b})).await;
    assert_eq!(ok["ok"], true);
    let routes = app.call(method::MUX_MACHINE_ROUTES, json!({})).await;
    assert_eq!(routes["machines"][0]["state"], "ready");
    let mut stream = tokio::net::UnixStream::connect(&socket).await.unwrap();
    stream.write_all(b"workspace.create\n").await.unwrap();
    let mut answer = vec![0u8; "tui: workspace.create\n".len()];
    tokio::time::timeout(Duration::from_secs(20), stream.read_exact(&mut answer))
        .await
        .unwrap()
        .unwrap();
    assert_eq!(answer, b"tui: workspace.create\n");

    // B leaves the book: its route goes, and a probe is refused by name.
    a.set_mesh_book_machines(BTreeMap::new());
    let routes = app.call(method::MUX_MACHINE_ROUTES, json!({})).await;
    assert!(routes["machines"].as_array().unwrap().is_empty());
    assert!(!socket.exists(), "the route's socket is removed");
    let refused = call_result(&mut app, method::MUX_MACHINE_ROUTE_PROBE, json!({"daemonId": b}))
        .await
        .unwrap_err();
    assert_eq!(refused["data"]["reason"], "machine.unlisted");
}

/// Frame `i` of a bulk transfer: its index in every byte, so a lost, repeated or reordered frame
/// shows.
fn bulk_frame(i: u64, len: usize) -> bytes::Bytes {
    bytes::Bytes::from(vec![(i % 251) as u8; len])
}

/// Send `total` bytes in 32 KiB bulk frames from `daemon_client` to `client` on one stream and
/// check each arrives whole and in order. Ok with the time it took; Err with where it stalled.
async fn bulk_down(
    client: &Arc<cmux_remote::connection::ClientConnection>,
    daemon_client: &Arc<cmux_remote::daemon::ServerConnection>,
    total: usize,
    daemon_reads: bool,
) -> Result<Duration, String> {
    use cmux_remote_protocol::{FrameFlags, Lane};
    const FRAME: usize = 32 * 1024;
    let frames = (total / FRAME) as u64;
    // The daemon reads while it sends, as a served connection always does (its service
    // multiplexer): acknowledgements are applied as it reads, and only they open its delivery
    // window. A sender that never reads stalls at each full window until a reconnect.
    let reader = {
        let daemon_client = daemon_client.clone();
        tokio::spawn(async move {
            while daemon_reads && matches!(daemon_client.receive().await, Ok(Some(_))) {}
        })
    };
    let started = std::time::Instant::now();
    let sender = {
        let daemon_client = daemon_client.clone();
        tokio::spawn(async move {
            for i in 0..frames {
                daemon_client
                    .send(Lane::Bulk, 2, bulk_frame(i, FRAME), FrameFlags::empty())
                    .await
                    .map_err(|e| format!("send {i}: {e}"))?;
            }
            Ok::<_, String>(())
        })
    };
    for i in 0..frames {
        let frame = match tokio::time::timeout(Duration::from_secs(20), client.receive()).await {
            Ok(Ok(Some(frame))) => frame,
            Ok(other) => return Err(format!("frame {i} of {frames}: {other:?}")),
            Err(_) => {
                return Err(format!(
                    "frame {i} of {frames} stalled for 20 s ({:?} in)",
                    started.elapsed()
                ));
            }
        };
        if frame.payload != bulk_frame(i, FRAME) {
            return Err(format!(
                "frame {i} of {frames} is not the one sent: lane {:?} stream {} sequence {} \
                 generation {} len {} first byte {:?} (expected {})",
                frame.lane,
                frame.stream,
                frame.sequence,
                frame.generation,
                frame.payload.len(),
                frame.payload.first(),
                i % 251,
            ));
        }
    }
    let elapsed = started.elapsed();
    sender.await.map_err(|e| e.to_string())??;
    reader.abort();
    Ok(elapsed)
}

/// A `cp` through the pipe: 16 MiB from the far machine's daemon arrives byte for byte, and in
/// bounded time (loopback with the relay in process: seconds, not minutes).
#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn hub_carrier_the_pipe_carries_16_mib_whole_and_in_time() {
    let _ = HERMETIC;
    let mut fixture = pipe_fixture().await;
    fixture.gate.granted.store(true, Ordering::SeqCst);
    let identity = cmux_remote::crypto::StaticIdentity::generate().unwrap();
    let client = connect_through_pipe(&fixture, &identity, true).await;
    let daemon_client = within("the connect", fixture.accepted.recv()).await.unwrap();
    let elapsed = bulk_down(&client, &daemon_client, 16 << 20, true).await.unwrap();
    assert!(elapsed < Duration::from_secs(60), "16 MiB took {elapsed:?}");
}

/// Where a bulk transfer's time goes, layer by layer (run on demand, `--ignored --nocapture`):
/// the remote protocol over plain TCP, raw bytes through the carrier, raw bytes through the
/// pipe, and the remote protocol through the pipe.
#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
#[ignore = "diagnosis on demand"]
async fn hub_carrier_pipe_bulk_layers() {
    use tokio::io::{AsyncReadExt as _, AsyncWriteExt as _};
    let _ = HERMETIC;
    const TOTAL: usize = 16 << 20;
    let mut fixture = pipe_fixture().await;
    fixture.gate.granted.store(true, Ordering::SeqCst);
    let identity = cmux_remote::crypto::StaticIdentity::generate().unwrap();

    let tcp = Arc::new(cmux_remote::provider::OsTcpDialer);
    let client = connect_over(&fixture, &identity, true, tcp.clone()).await;
    let daemon_client = within("the tcp connect", fixture.accepted.recv()).await.unwrap();
    let result = bulk_down(&client, &daemon_client, TOTAL, true).await;
    eprintln!("LAYER remote-over-tcp {result:?} generation {}", client.snapshot().await.generation);
    let _ = client.close().await;

    // A server that sends TOTAL bytes and closes.
    let blast = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
    let blast_address = blast.local_addr().unwrap();
    tokio::spawn(async move {
        while let Ok((mut stream, _)) = blast.accept().await {
            tokio::spawn(async move {
                let chunk = vec![0x5au8; 64 * 1024];
                for _ in 0..TOTAL / chunk.len() {
                    if stream.write_all(&chunk).await.is_err() {
                        return;
                    }
                }
                let _ = stream.shutdown().await;
            });
        }
    });
    *fixture.gate.daemon.lock().unwrap() = blast_address;
    async fn drain(mut stream: impl tokio::io::AsyncRead + Unpin) -> Result<Duration, String> {
        let started = std::time::Instant::now();
        let mut buf = vec![0u8; 64 * 1024];
        let mut got = 0usize;
        loop {
            match tokio::time::timeout(Duration::from_secs(20), stream.read(&mut buf)).await {
                Ok(Ok(0)) => break,
                Ok(Ok(n)) => got += n,
                Ok(Err(e)) => return Err(format!("{e} after {got}")),
                Err(_) => return Err(format!("stalled after {got} bytes")),
            }
        }
        if got != TOTAL {
            return Err(format!("{got} bytes of {TOTAL}"));
        }
        Ok(started.elapsed())
    }
    let mac = fixture.carrier_a.route("mac").unwrap();
    let service = CircuitService::CmuxTui { port: blast_address.port() };
    let circuit = fixture.carrier_a.dial_service(&mac, service).await.unwrap();
    eprintln!("LAYER raw-carrier {:?}", drain(circuit).await);
    {
        use cmux_remote::provider::Dialer;
        let piped = fixture.dialer.dial("127.0.0.1", blast_address.port()).await.unwrap();
        eprintln!("LAYER raw-pipe {:?}", drain(piped).await);
    }
    *fixture.gate.daemon.lock().unwrap() = fixture.daemon;

    let client = connect_through_pipe(&fixture, &identity, false).await;
    let daemon_client = within("the pipe connect", fixture.accepted.recv()).await.unwrap();
    let result = bulk_down(&client, &daemon_client, TOTAL, true).await;
    eprintln!(
        "LAYER remote-over-pipe {result:?} generation {}",
        client.snapshot().await.generation
    );
}

/// A frame sent while the session reconnects is sent, not dropped. A daemon that sends without
/// reading never applies its acknowledgements, so each full delivery window ends in a liveness
/// reconnect; the frame a send held across one went missing and the next took its sequence
/// (frame 7 of 32 arrived as 8 before the fix), here over plain TCP and through the pipe alike.
/// The transfer is 16 MiB: past two of the 7 MiB windows a lane has had since #49037 (1 MiB
/// fit in one and never reconnected).
#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn hub_carrier_no_bulk_frame_is_lost_across_a_reconnect() {
    let _ = HERMETIC;
    let mut fixture = pipe_fixture().await;
    fixture.gate.granted.store(true, Ordering::SeqCst);
    let identity = cmux_remote::crypto::StaticIdentity::generate().unwrap();
    let tcp = Arc::new(cmux_remote::provider::OsTcpDialer);
    let client = connect_over(&fixture, &identity, true, tcp).await;
    let daemon_client = within("the connect", fixture.accepted.recv()).await.unwrap();
    bulk_down(&client, &daemon_client, 16 << 20, false).await.unwrap();
    assert!(client.snapshot().await.generation > 1, "the transfer never crossed a reconnect");
}

/// A joined machine whose config.json has no `websocket` (a Mac's plain `acpmux daemon start`
/// under launchd) still runs its hub carrier, bridged to the daemon's own loopback listener, and
/// its start says so in the log. A Mac's daemon.log said "mesh relay: on" and nothing at all
/// about the carrier, so nobody could tell whether it ran.
#[test]
fn hub_carrier_a_joined_daemon_with_no_websocket_config_runs_it_on_loopback_and_logs_it() {
    use std::io::BufRead;
    use std::time::Instant;
    // Short: the socket path must stay under the macOS limit.
    let dir = std::env::temp_dir().join(format!("amx-hc-{}", std::process::id()));
    let _ = std::fs::remove_dir_all(&dir);
    std::fs::create_dir_all(&dir).unwrap();
    {
        use std::os::unix::fs::PermissionsExt;
        std::fs::set_permissions(&dir, std::fs::Permissions::from_mode(0o700)).unwrap();
    }
    // Joined with the machine credential, and no `websocket` key at all. The hub is a closed
    // port: the carrier's ticket requests fail and it keeps retrying, as with the platform down.
    let config = json!({"meshRelay": {"url": "http://127.0.0.1:9", "credential": "join"}});
    std::fs::write(dir.join("config.json"), config.to_string()).unwrap();
    let mut child = daemon_env::command(&dir, daemon_env::Agents::Deny, &[])
        .args(["daemon", "run", "--memory", "--log", "info"])
        .env("ACPMUX_HOME", &dir)
        .env("ACPMUX_SOCKET", dir.join("s.sock"))
        .stdin(std::process::Stdio::null())
        .stdout(std::process::Stdio::piped())
        .stderr(std::process::Stdio::null())
        .spawn()
        .unwrap();
    let (tx, rx) = std::sync::mpsc::channel::<String>();
    let stdout = child.stdout.take().unwrap();
    std::thread::spawn(move || {
        for line in std::io::BufReader::new(stdout).lines().map_while(Result::ok) {
            if tx.send(line).is_err() {
                break;
            }
        }
    });
    let deadline = Instant::now() + Duration::from_secs(60);
    let mut seen = Vec::new();
    let carrier = loop {
        let left = deadline.saturating_duration_since(Instant::now());
        match rx.recv_timeout(left) {
            Ok(line) if line.contains("hub carrier") => break Some(line),
            Ok(line) => seen.push(line),
            Err(_) => break None,
        }
    };
    let _ = child.kill();
    let _ = child.wait();
    let _ = std::fs::remove_dir_all(&dir);
    let line = carrier.unwrap_or_else(|| {
        panic!("the start logged nothing about the hub carrier:\n{}", seen.join("\n"))
    });
    assert!(line.contains("hub carrier: on"), "the carrier is off: {line}");
    assert!(line.contains("127.0.0.1:"), "the carrier is not on the loopback listener: {line}");
}

/// The consent service end to end: machine B serves it with a consent authority that pinned the
/// owner Mac's key. A machine B's hub book does not list is refused by name; once listed, A reads
/// B's switches, a grant the pinned key signed turns Control and Screen on through the carrier,
/// and the same grant again is refused as a replay.
#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn hub_carrier_consent_service_applies_a_pinned_grant_and_refuses_an_unlisted_machine() {
    use acpmux::cli::consent_grant::{Target, grantor_id, message};
    use acpmux::consent_grant_service::{ConfiguredConsentGate, ask};
    use ring::signature::{ECDSA_P256_SHA256_FIXED_SIGNING, EcdsaKeyPair, KeyPair};
    use std::os::unix::fs::{DirBuilderExt, OpenOptionsExt};

    let _ = HERMETIC;
    let relay_listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
    let relay_address = relay_listener.local_addr().unwrap();
    let relay = cmux_relay::Relay::new(cmux_relay::RelayConfig {
        allow_open: true,
        ..cmux_relay::RelayConfig::default()
    })
    .unwrap();
    let (relay_listener, router) = relay.server_parts(relay_listener);
    tokio::spawn(async move {
        let _ = axum::serve(relay_listener, router).await;
    });
    let route = format!("relay+ws://{relay_address}");

    // The owner Mac's key, pinned on B for the account both are joined as.
    let rng = ring::rand::SystemRandom::new();
    let pkcs8 = EcdsaKeyPair::generate_pkcs8(&ECDSA_P256_SHA256_FIXED_SIGNING, &rng).unwrap();
    let owner =
        EcdsaKeyPair::from_pkcs8(&ECDSA_P256_SHA256_FIXED_SIGNING, pkcs8.as_ref(), &rng).unwrap();
    let owner_key = owner.public_key().as_ref().to_vec();
    let owner_id = grantor_id(&owner_key);
    let dir = tempfile::tempdir().unwrap();
    let root = dir.path().join("os-account/.acpmux/machine-consent");
    std::fs::DirBuilder::new().recursive(true).mode(0o700).create(&root).unwrap();
    let pins = json!({"grantors": [{"id": owner_id, "publicKey": acpmux::hub::approvers::hex(&owner_key),
        "name": "owner mac", "account": "user-1", "pinnedAt": 1}], "seq": {}});
    std::fs::OpenOptions::new()
        .write(true)
        .create_new(true)
        .mode(0o600)
        .open(root.join("grantors.json"))
        .and_then(|mut file| std::io::Write::write_all(&mut file, pins.to_string().as_bytes()))
        .unwrap();

    let (key_a, key_b) = (random_key(), random_key());
    let fast = Timings {
        control: Duration::from_secs(5),
        handshake: Duration::from_secs(5),
        ..Timings::default()
    };
    let carrier_b = HubCarrier::new(
        Arc::new(FixedTickets {
            relay: route.clone(),
            peers: vec![public(&key_a)],
            asked: AtomicU64::new(0),
        }),
        key_b,
        fast,
    );
    let hub_b = hub();
    hub_b.hub_carrier.set(carrier_b.clone());
    let target = Target {
        account: Some("user-1".into()),
        machine_id: Some("machine_b".into()),
        node_key: None,
        name: Some("mini-b".into()),
        own_grantor: None,
    };
    carrier_b.set_consent_gate(Arc::new(ConfiguredConsentGate::at(&hub_b, root.clone(), target)));
    let nothing = std::net::TcpListener::bind("127.0.0.1:0").unwrap().local_addr().unwrap();
    let _serving = carrier_b.serve(nothing);
    let carrier_a = HubCarrier::new(
        Arc::new(FixedTickets {
            relay: route,
            peers: vec![public(&key_b)],
            asked: AtomicU64::new(0),
        }),
        key_a,
        fast,
    );
    let b = public(&key_b);
    let wait = Duration::from_secs(10);

    // B's book does not list A yet: refused by name, nothing read. B's registration may still be
    // on its way, so the first ask goes again until B answers.
    let deadline = tokio::time::Instant::now() + Duration::from_secs(20);
    loop {
        let answer = ask(&carrier_a, &b, &json!({"op": "status"}), wait).await;
        assert_ne!(answer["ok"], true, "an unlisted machine read the consent: {answer}");
        if answer["reason"] == "machine.unlisted" {
            break;
        }
        assert!(tokio::time::Instant::now() < deadline, "B never answered: {answer}");
        tokio::time::sleep(Duration::from_millis(100)).await;
    }

    hub_b.set_mesh_book_machines(BTreeMap::from([(public(&key_a), "mbp-a".to_owned())]));
    let status = ask(&carrier_a, &b, &json!({"op": "status", "grantor": owner_id}), wait).await;
    assert_eq!(status["ok"], true, "{status}");
    assert_eq!(status["machineId"], "machine_b");
    assert_eq!(status["nodeKey"], json!(b), "the node key is the carrier's");
    assert_eq!(status["control"], false);
    assert_eq!(status["grantor"]["pinned"], true);

    let now =
        std::time::SystemTime::now().duration_since(std::time::UNIX_EPOCH).unwrap().as_millis()
            as u64;
    let (issued, expires) = (now - 1_000, now + 60_000);
    let signed = message(&owner_id, "user-1", "machine_b", &b, "on", "on", issued, expires);
    let signature = owner.sign(&rng, &signed).unwrap();
    let grant = json!({"v": 1, "grantor": owner_id, "account": "user-1", "machineId": "machine_b",
        "nodeKey": b, "control": "on", "screen": "on", "issuedAt": issued, "expiresAt": expires,
        "signature": acpmux::hub::approvers::hex(signature.as_ref())});
    let set = ask(&carrier_a, &b, &json!({"op": "set", "grant": grant}), wait).await;
    assert_eq!(set["ok"], true, "{set}");
    assert_eq!(set["control"], true);
    assert_eq!(set["screen"], true);
    assert_eq!(set["controlGrantedBy"]["grantor"], json!(owner_id));
    let consent: Value =
        serde_json::from_slice(&std::fs::read(root.join("consent.json")).unwrap()).unwrap();
    assert_eq!(consent["control"], "granted");
    let line = set["grantLog"].as_array().and_then(|log| log.last()).cloned().unwrap();
    assert_eq!(line["from"], "mbp-a", "the log names the machine that carried it");

    let replayed = ask(&carrier_a, &b, &json!({"op": "set", "grant": grant}), wait).await;
    assert_eq!(replayed["ok"], false);
    assert_eq!(replayed["reason"], "grant.replayed");
}

/// How long A takes from adding peer `b` to its link being connected, with `url` as b's
/// configured URL and the hub carrier's relay as the other path; the relay is fresh each run.
async fn time_to_connected(url: &str) -> Duration {
    let relay_listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
    let relay_address = relay_listener.local_addr().unwrap();
    let relay = cmux_relay::Relay::new(cmux_relay::RelayConfig {
        allow_open: true,
        ..cmux_relay::RelayConfig::default()
    })
    .unwrap();
    let (relay_listener, router) = relay.server_parts(relay_listener);
    tokio::spawn(async move {
        let _ = axum::serve(relay_listener, router).await;
    });
    let route = format!("relay+ws://{relay_address}");
    let home = tempfile::tempdir().unwrap();
    let auth = PeerAuth::create(home.path()).unwrap();
    let peer_token =
        std::fs::read_to_string(acpmux::server::peer_auth::token_path(home.path())).unwrap();
    let b = hub();
    let l = bind_ws("127.0.0.1:0").await.unwrap();
    let b_ws = l.local_addr().unwrap();
    let ws_auth = WsAuth { local_app: None, peer: Some(Arc::new(auth)) };
    tokio::spawn(serve_ws_with(b.clone(), l, "tok".into(), ws_auth));
    let (key_a, key_b) = (random_key(), random_key());
    let fast = Timings {
        control: Duration::from_secs(5),
        handshake: Duration::from_secs(5),
        ..Timings::default()
    };
    let tickets_b = Arc::new(FixedTickets {
        relay: route.clone(),
        peers: vec![public(&key_a)],
        asked: AtomicU64::new(0),
    });
    let carrier_b = HubCarrier::new(tickets_b, key_b, fast);
    let _serving = carrier_b.serve(b_ws);
    // B's slot is registered before A dials, as for a machine that has been up a while.
    tokio::time::sleep(Duration::from_millis(300)).await;
    let a = hub();
    let tickets_a = Arc::new(FixedTickets {
        relay: route.clone(),
        peers: vec![public(&key_b)],
        asked: AtomicU64::new(0),
    });
    let carrier_a = HubCarrier::new(tickets_a, key_a, fast);
    carrier_a.set_route("b", &public(&key_b));
    a.hub_carrier.set(carrier_a);
    let started = tokio::time::Instant::now();
    a.add_peer("b", url, Some("tok".into()), Some(peer_token), false).await.unwrap();
    while state_of(&a).await != "connected" {
        assert!(started.elapsed() < Duration::from_secs(30), "peer b never connected over {url}");
        tokio::time::sleep(Duration::from_millis(2)).await;
    }
    let took = started.elapsed();
    let _ = a.remove_peer("b").await;
    took
}

/// Relay first: a peer with a hub route dials the relay at once, beside its configured path,
/// so a black-holed direct endpoint (TCP accepted, nothing answers: a punch that failed, a
/// WireGuard endpoint behind a firewall that drops) costs no more first-byte time than the
/// relay open itself. Before, the relay was dialed one stagger (250 ms) after the dead path.
#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn hub_carrier_a_black_holed_direct_path_costs_no_more_than_the_relay_open() {
    let _ = HERMETIC;
    // Accepts nothing: a connect lands in the backlog and the WebSocket upgrade never answers.
    let hole = std::net::TcpListener::bind("127.0.0.1:0").unwrap();
    let holed = format!("ws://{}", hole.local_addr().unwrap());
    // Refuses at once: the relay is the only path from the first moment.
    let refused = std::net::TcpListener::bind("127.0.0.1:0").unwrap().local_addr().unwrap();
    let refused = format!("ws://{refused}");
    let mut relay_only = Vec::new();
    let mut black_holed = Vec::new();
    for _ in 0..3 {
        relay_only.push(time_to_connected(&refused).await);
        black_holed.push(time_to_connected(&holed).await);
    }
    relay_only.sort();
    black_holed.sort();
    let (relay_only, black_holed) = (relay_only[1], black_holed[1]);
    eprintln!(
        "relay first: median time to connected {} ms relay only (direct refused), {} ms with \
         a black-holed direct path",
        relay_only.as_millis(),
        black_holed.as_millis()
    );
    // Before relay first the black hole added the 250 ms stagger; within noise of nothing now.
    assert!(
        black_holed < relay_only + Duration::from_millis(150),
        "a black-holed direct path delayed the relay: {black_holed:?} vs {relay_only:?}"
    );
    drop(hole);
}

/// A hub move's pages over the carrier (`transfer_service.rs`, `hub/transfer_pull.rs`): machine A
/// moves a chat to B (`to.hub` is B's key). B dials A naming the transfer service and reads the
/// bundle; C, another of the person's machines, is refused while A's hub book does not list it,
/// and reads no page of B's move once it does; a machine with no transfer gate refuses by name.
#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn hub_carrier_a_moves_pages_reach_only_the_machine_it_moves_to() {
    use acpmux::hub::transfer_pull::PageSource;
    use acpmux::transfer_service::{CircuitPages, ConfiguredTransferGate};

    let _ = HERMETIC;
    let relay_listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
    let relay_address = relay_listener.local_addr().unwrap();
    let relay = cmux_relay::Relay::new(cmux_relay::RelayConfig {
        allow_open: true,
        ..cmux_relay::RelayConfig::default()
    })
    .unwrap();
    let (relay_listener, router) = relay.server_parts(relay_listener);
    tokio::spawn(async move {
        let _ = axum::serve(relay_listener, router).await;
    });
    let route = format!("relay+ws://{relay_address}");
    let (key_a, key_b, key_c, key_d) = (random_key(), random_key(), random_key(), random_key());
    let (a_key, b_key, c_key, d_key) =
        (public(&key_a), public(&key_b), public(&key_c), public(&key_d));
    let fast = Timings {
        control: Duration::from_secs(5),
        handshake: Duration::from_secs(5),
        ..Timings::default()
    };
    let carrier = |key: [u8; 32], peers: Vec<String>| {
        HubCarrier::new(
            Arc::new(FixedTickets { relay: route.clone(), peers, asked: AtomicU64::new(0) }),
            key,
            fast,
        )
    };

    // A, with a chat moving to B.
    let a = hub();
    let mut ca = client(a.clone()).await;
    let dir = tempfile::tempdir().unwrap();
    let s = ca.call(method::SESSION_NEW, json!({"cwd": dir.path(), "mcpServers": []})).await;
    let id = s["sessionId"].as_str().unwrap().to_owned();
    let hi = json!({"sessionId": id, "prompt": [{"type": "text", "text": "hi"}]});
    ca.call(method::SESSION_PROMPT, hi).await;
    let begin = ca
        .call(
            "_acpmux/transfer_begin",
            json!({"sessionId": id, "gatesQueueApproval": true,
                   "to": {"hub": b_key, "host": "machine-b"}}),
        )
        .await;
    let read = json!({"transferId": begin["transferId"], "path": "session.json", "offset": 0,
                      "limit": 4096, "epoch": begin["epoch"]});

    let carrier_a = carrier(key_a, vec![b_key.clone(), c_key.clone()]);
    carrier_a.set_transfer_gate(Arc::new(ConfiguredTransferGate::new(&a)));
    a.set_mesh_book_machines(BTreeMap::from([(b_key.clone(), "machine-b".to_owned())]));
    let nothing = std::net::TcpListener::bind("127.0.0.1:0").unwrap().local_addr().unwrap();
    let _serving = carrier_a.serve(nothing);
    let carrier_b = carrier(key_b, vec![a_key.clone(), d_key.clone()]);
    let carrier_c = carrier(key_c, vec![a_key.clone()]);

    // B reads its move's pages, A's registration perhaps still on its way.
    let deadline = tokio::time::Instant::now() + Duration::from_secs(20);
    let stream = loop {
        match carrier_b.dial_service(&a_key, CircuitService::TransferSource).await {
            Ok(stream) => break stream,
            Err(e) => {
                assert!(tokio::time::Instant::now() < deadline, "A never answered: {e}");
                tokio::time::sleep(Duration::from_millis(100)).await;
            }
        }
    };
    let mut pages = CircuitPages::new(stream);
    let page = pages.call("read", read.clone()).await.unwrap();
    assert!(page["data"].as_str().is_some_and(|d| !d.is_empty()), "{page}");
    assert!(page["next"].as_u64().is_some_and(|n| n > 0), "{page}");
    let renewed = pages
        .call("renew", json!({"transferId": begin["transferId"], "epoch": begin["epoch"]}))
        .await;
    assert!(renewed.is_ok(), "{renewed:?}");
    // Nothing else runs on the circuit.
    let commit = json!({"sessionId": id, "transferId": begin["transferId"]});
    assert!(pages.call("commit", commit).await.is_err());

    // C: not in A's book, refused at the hello; in it, refused each page of B's move.
    let refused = carrier_c.dial_service(&a_key, CircuitService::TransferSource).await.unwrap_err();
    assert!(refused.contains("machine.unlisted"), "{refused}");
    a.set_mesh_book_machines(BTreeMap::from([
        (b_key.clone(), "machine-b".to_owned()),
        (c_key.clone(), "machine-c".to_owned()),
    ]));
    let stream = carrier_c.dial_service(&a_key, CircuitService::TransferSource).await.unwrap();
    let refused = CircuitPages::new(stream).call("read", read.clone()).await.unwrap_err();
    assert!(refused.message.contains("not_yours"), "{}", refused.message);

    // A machine that serves no move pages refuses by name.
    let carrier_d = carrier(key_d, vec![b_key.clone()]);
    let _serving_d = carrier_d.serve(nothing);
    let deadline = tokio::time::Instant::now() + Duration::from_secs(20);
    loop {
        match carrier_b.dial_service(&d_key, CircuitService::TransferSource).await {
            Ok(_) => panic!("admitted with no transfer gate"),
            Err(e) if e.contains("service.off") => break,
            Err(e) => {
                assert!(tokio::time::Instant::now() < deadline, "D never answered: {e}");
                tokio::time::sleep(Duration::from_millis(100)).await;
            }
        }
    }
}

/// A whole hub move over the relay (`hub/transfer_pull.rs`, `transfer_service.rs`): A begins the
/// move of a chat with a few MiB of history to B (`to.hub` is B's key); B takes op `move` through
/// its control hook as the hub delivers it, dials A through the relay with its own
/// [`CarrierDial`] (the daemon's, not a stand-in), pulls every page, imports the chat under its
/// own guard and answers; A commits. The chat then runs on B with its whole history once: the
/// cut turn's continuation, then the prompt queued on A before the move. A ran nothing after
/// the move began. No connection between A and B but the relay's.
#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn hub_carrier_a_chat_moves_whole_over_the_relay_and_runs_on_the_target() {
    let whole = move_over_relay(Way::Whole).await;
    assert!(whole.pages >= 3, "{whole:?}");
    assert_eq!(whole.via, "hub", "{whole:?}");
}

/// A pre-copied move whose control goes as op `move` (the hub's way): the target's stage
/// circuit may be parked (`hub/transfer_park.rs`), and the move lands all the same. Before it,
/// `_acpmux/transfer_hub` for a stage no circuit is parked for falls back to the hub (here, no
/// hub joined: `transfer.no_hub`), never failing on the circuit.
#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn hub_carrier_a_pre_copied_move_with_no_parked_circuit_goes_through_the_hub() {
    let copied = move_over_relay(Way::PreCopiedHub).await;
    assert_eq!(copied.via, "hub", "{copied:?}");
    assert!(copied.dial_ms.is_some(), "{copied:?}");
}

/// The same move, pre-copied (`hub/transfer_hub_precopy.rs`): B stages the history over the
/// relay before the freeze, and only the log's tail crosses it inside the freeze. The harness
/// is [`move_over_relay`]'s, run both ways. The chat's history lands once and the queued prompt
/// runs once, as in the whole move. The move's control goes from A's `_acpmux/transfer_hub` over
/// the circuit B opened for the stage and parked (`hub/transfer_park.rs`): no dial inside the
/// freeze and no hub trip.
#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn hub_carrier_a_pre_copied_chat_moves_only_its_tail_inside_the_freeze() {
    let whole = move_over_relay(Way::Whole).await;
    let copied = move_over_relay(Way::PreCopiedCircuit).await;
    assert_eq!(copied.via, "circuit", "{copied:?}");
    assert_eq!(copied.dial_ms, Some(0), "{copied:?}");
    eprintln!(
        "hub move freeze, whole vs pre-copied: bundle {} B vs {} B, pages paged inside the freeze \
         {} ({} B, {} ms) vs {} ({} B, {} ms), freeze {} ms vs {} ms (pre-copy before it: {} ms)",
        whole.bundle,
        copied.bundle,
        whole.pages,
        whole.page_bytes,
        whole.pages_ms,
        copied.pages,
        copied.page_bytes,
        copied.pages_ms,
        whole.freeze_ms,
        copied.freeze_ms,
        copied.staging_ms
    );
    assert!(whole.bundle > 1 << 20, "{whole:?}");
    // Measured about 200x smaller; 5x leaves room for a busy runner without hiding a regression
    // to a whole move.
    assert!(copied.bundle * 5 < whole.bundle, "the freeze's bundle is the tail: {copied:?}");
    assert!(copied.page_bytes * 5 < whole.page_bytes, "{copied:?} vs {whole:?}");
    assert!(copied.pages < whole.pages, "{copied:?} vs {whole:?}");
    // The freeze's pages ride in the `move` body over the parked circuit
    // (`hub/transfer_inline.rs`): zero page round trips inside it (before: one per file, 1 to 3
    // between clouds, 105 ms each). The whole move, over the hub, still pages every one.
    assert!(copied.pages >= 1, "{copied:?}");
    assert_eq!(copied.page_reads, 0, "a page round trip inside the freeze: {copied:?}");
    assert_eq!(copied.inline_pages, copied.pages, "{copied:?}");
    assert_eq!(whole.page_reads, whole.pages, "{whole:?}");
    assert_eq!(whole.inline_pages, 0, "{whole:?}");
    assert!(copied.carried_in_freeze * 5 < whole.carried_in_freeze, "{copied:?} vs {whole:?}");
    // A loose wall-clock bound (measured 132 ms): a freeze that waits on a timeout fails here.
    assert!(copied.freeze_ms < 5_000, "the pre-copied freeze took {} ms", copied.freeze_ms);
    // The history crossed the relay once, before the freeze.
    assert!(copied.staged_carried >= whole.bundle / 2, "{copied:?} vs {whole:?}");
}

#[path = "hub_carrier/move_run.rs"]
mod move_run;
use move_run::{MoveRun, Way};

async fn move_over_relay(way: Way) -> MoveRun {
    let precopy = way != Way::Whole;
    use acpmux::mesh::InMessage;
    use acpmux::mesh_http::MeshControlFrom;
    use acpmux::server::mesh_relay::{ControlHook as _, MeshControlHook};
    use acpmux::transfer_service::{CarrierDial, ConfiguredTransferGate};

    let _ = HERMETIC;
    let relay_listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
    let relay_address = relay_listener.local_addr().unwrap();
    let relay = cmux_relay::Relay::new(cmux_relay::RelayConfig {
        allow_open: true,
        ..cmux_relay::RelayConfig::default()
    })
    .unwrap();
    let (relay_listener, router) = relay.server_parts(relay_listener);
    tokio::spawn(async move {
        let _ = axum::serve(relay_listener, router).await;
    });
    let proxy = Proxy::start(relay_address).await;
    let route = format!("relay+ws://127.0.0.1:{}", proxy.port);
    let (key_a, key_b) = (random_key(), random_key());
    let (a_key, b_key) = (public(&key_a), public(&key_b));
    let fast = Timings {
        control: Duration::from_secs(5),
        handshake: Duration::from_secs(5),
        ..Timings::default()
    };
    let carrier = |key: [u8; 32], peers: Vec<String>| {
        HubCarrier::new(
            Arc::new(FixedTickets { relay: route.clone(), peers, asked: AtomicU64::new(0) }),
            key,
            fast,
        )
    };
    // A guarded receive takes only a plain agent session id (`transfer_guard.rs`).
    let plain_ids = || {
        let mut cfg = config();
        for profile in cfg.harnesses.values_mut() {
            profile.env.insert("FAKE_SESSION_PREFIX".into(), "fake-session-".into());
        }
        let store = acpmux::store::open(&cfg.store, std::path::Path::new("/nonexistent")).unwrap();
        Hub::new(cfg, store)
    };

    // A serves its moves' pages on its relay slot, to the machines its hub book lists.
    let a = plain_ids();
    let carrier_a = carrier(key_a, vec![b_key.clone()]);
    carrier_a.set_transfer_gate(Arc::new(ConfiguredTransferGate::new(&a)));
    a.set_mesh_book_machines(BTreeMap::from([(b_key.clone(), "machine-b".to_owned())]));
    let nothing = std::net::TcpListener::bind("127.0.0.1:0").unwrap().local_addr().unwrap();
    let _serving = carrier_a.serve(nothing);
    // B: its carrier and dial as `hub_carrier::start_configured` sets them, one webRoot.
    let b = plain_ids();
    let home = dirs::home_dir().expect("a home directory");
    let root = home.join(format!("acpmux-hub-relay-move-{}", uuid::Uuid::now_v7()));
    std::fs::create_dir_all(&root).unwrap();
    let root = std::fs::canonicalize(&root).unwrap();
    let root_text = root.to_string_lossy().into_owned();
    {
        let mut cfg = b.config.write().await;
        cfg.web_roots = vec![root_text.clone()];
        // A chat under the guard's `peer` control runs only in a mode that asks (`resolve.rs`).
        cfg.web_asking_modes.insert("fake".into(), vec!["normal".into()]);
    }
    b.hub_carrier.set(carrier(key_b, vec![a_key.clone()]));
    b.set_transfer_dial(Arc::new(CarrierDial::new(&b)));
    let ledger = tempfile::tempdir().unwrap();
    let hook = MeshControlHook::new(
        vec![MeshControlFrom {
            daemon_id: String::new(),
            max_policy: None,
            same_user: true,
            ops: vec!["move".into()],
        }],
        Some(ledger.path().join("mesh-controls.json")),
    )
    .with_own_user(Arc::new(|| Some("user-1".to_owned())));

    // A chat on A with history past one page (1 MiB) of the pull.
    let mut ca = client(a.clone()).await;
    let s =
        ca.call(method::SESSION_NEW, json!({"cwd": std::env::temp_dir(), "mcpServers": []})).await;
    let id = s["sessionId"].as_str().unwrap().to_owned();
    let filler = "x".repeat(32 << 10);
    for n in 0..40 {
        let text = format!("turn {n} {filler}");
        ca.call(
            method::SESSION_PROMPT,
            json!({"sessionId": id, "prompt": [{"type": "text", "text": text}]}),
        )
        .await;
    }
    // A turn running and a prompt queued behind it: the move stops the turn and carries the queue.
    let prompt = |prompt_id: &str, text: &str| {
        json!({"sessionId": id, "prompt": [{"type": "text", "text": text}],
               "_meta": {"acpmux": {"promptId": prompt_id}}})
    };
    ca.send(method::SESSION_PROMPT, prompt("p-turn", "until-cancel")).await;
    ca.wait_for(method::SESSION_UPDATE, |p| p["update"]["content"]["text"] == "running").await;
    ca.send(method::SESSION_PROMPT, prompt("p-after", "after the move")).await;
    ca.wait_for(method::MUX_PROMPT_ACCEPTED, |p| p["promptId"] == "p-after" && p["queued"] == true)
        .await;

    let control = |message_id: &str, body: &Value| -> InMessage {
        serde_json::from_value(json!({
            "messageId": message_id, "kind": "control", "op": "move", "mode": "now",
            "to": {"daemonId": b_key},
            "from": {"daemonId": a_key, "user": "user-1", "host": "machine-a"},
            "body": body.to_string(),
        }))
        .unwrap()
    };
    // Pre-copy: A prepares the history for B and B stages it over the relay, the chat running.
    let (mut begin_params, mut stage_id) = (Value::Null, None);
    let (staging_started, staged_before) =
        (tokio::time::Instant::now(), proxy.bytes.load(Ordering::SeqCst));
    if precopy {
        let prepared = ca
            .call("_acpmux/transfer_hub", json!({"sessionId": id, "prepare": {"daemon": b_key}}))
            .await;
        let body = json!({"version": 1, "sessionId": id, "stage": {"manifest": prepared}});
        let stage = control("m-relay-stage", &body);
        let ack = within("B's stage over the relay", hook.control(&b, &stage)).await;
        let ack = serde_json::to_value(ack.expect("an answer within the hook's wait")).unwrap();
        assert_eq!(ack["state"], "delivered", "{ack}");
        let staged: Value = serde_json::from_str(ack["result"].as_str().unwrap()).unwrap();
        stage_id = staged["stageId"].as_str().map(str::to_owned);
        assert!(stage_id.is_some(), "{staged}");
        begin_params =
            json!({"prepareId": prepared["prepareId"], "afterSeq": prepared["afterSeq"]});
    }
    let staging_ms = if precopy { staging_started.elapsed().as_millis() } else { 0 };
    let staged_carried =
        if precopy { proxy.bytes.load(Ordering::SeqCst) - staged_before } else { 0 };
    let started = tokio::time::Instant::now();
    let mut begin_request = json!({"sessionId": id, "interrupt": true, "gatesQueueApproval": true,
                                   "to": {"hub": b_key, "host": "machine-b"}});
    if let Some(extra) = begin_params.as_object() {
        begin_request.as_object_mut().unwrap().extend(extra.clone());
    }
    let begin = ca.call("_acpmux/transfer_begin", begin_request).await;
    assert_eq!(begin.get("prefix").is_some(), precopy, "{begin}");
    let began = started.elapsed();
    let bundle: u64 = begin["files"]
        .as_array()
        .map(|files| files.iter().filter_map(|f| f["size"].as_u64()).sum())
        .unwrap_or(0);
    assert!(precopy || bundle > 1 << 20, "the history spans more than one page: {begin}");
    let mut body = json!({"version": 1, "transferId": begin["transferId"], "sessionId": id,
                          "manifest": begin, "folder": {"cwd": root_text}});
    if let Some(stage_id) = &stage_id {
        body["stageId"] = json!(stage_id);
    }
    let message = control("m-relay-1", &body);
    let mut asked = json!({"sessionId": id, "transferId": begin["transferId"], "manifest": begin,
                           "folder": {"cwd": root_text}, "host": "machine-b"});
    if way == Way::PreCopiedHub {
        // No circuit parked for this stage: the hub's way, and this A joined no hub.
        asked["stageId"] = json!("no-circuit-parked");
        let refused = ca.try_call("_acpmux/transfer_hub", asked.clone()).await.unwrap_err();
        assert!(refused.to_string().contains("transfer.no_hub"), "{refused}");
    }
    if way == Way::PreCopiedCircuit {
        let stage_id = stage_id.as_deref().unwrap();
        let parked = tokio::time::Instant::now() + Duration::from_secs(10);
        while !a.has_parked_move(stage_id) {
            assert!(tokio::time::Instant::now() < parked, "B never parked its stage's circuit");
            tokio::time::sleep(Duration::from_millis(5)).await;
        }
        asked["stageId"] = json!(stage_id);
    }
    let carried_before = proxy.bytes.load(Ordering::SeqCst);
    let pull_started = tokio::time::Instant::now();
    let moved: Value = if way == Way::PreCopiedCircuit {
        let answer =
            within("A's move over B's parked circuit", ca.try_call("_acpmux/transfer_hub", asked))
                .await
                .unwrap_or_else(|e| panic!("the circuit move failed: {e}"));
        assert_eq!(answer["daemonId"], b_key.as_str(), "{answer}");
        answer["moved"].clone()
    } else {
        let ack = within("B's pull over the relay", hook.control(&b, &message)).await;
        let ack = serde_json::to_value(ack.expect("an answer within the hook's wait")).unwrap();
        assert_eq!(ack["state"], "delivered", "{ack}");
        serde_json::from_str(ack["result"].as_str().unwrap()).unwrap()
    };
    let pulled = pull_started.elapsed();
    let carried = proxy.bytes.load(Ordering::SeqCst) - carried_before;
    assert_eq!(moved["sessionId"], id.as_str(), "{moved}");
    assert_eq!(moved["cwd"], root_text.as_str(), "{moved}");
    // Every page crossed the relay: what it carried is at least the bundle.
    assert!(carried >= bundle, "the relay carried {carried} B of a {bundle} B bundle");
    let moved_timings = moved["timings"].clone();
    let commit_started = tokio::time::Instant::now();
    let to = json!({"host": "machine-b", "via": "hub", "sessionId": id, "cwd": moved["cwd"]});
    let committed = ca
        .call(
            "_acpmux/transfer_commit",
            json!({"sessionId": id, "transferId": begin["transferId"], "to": to, "epoch": begin["epoch"]}),
        )
        .await;
    let commit = commit_started.elapsed();
    assert_eq!(committed["committed"], true, "{committed}");
    let split = &moved["timings"];
    let freeze = started.elapsed();
    // Loose (measured 319 ms whole, 132 ms pre-copied): a stalled page or timeout fails here.
    assert!(freeze < Duration::from_secs(10), "the freeze took {freeze:?}");
    eprintln!(
        "hub move over the relay{}: bundle {bundle} B, relay carried {carried} B, begin {} ms, \
         pull+import {} ms (circuit open {} ms, {} pages {} ms, import {} ms), commit {} ms, \
         freeze {} ms",
        if precopy { " (pre-copied)" } else { "" },
        began.as_millis(),
        pulled.as_millis(),
        split["dialMs"],
        split["pages"],
        split["pagesMs"],
        split["finishMs"],
        commit.as_millis(),
        started.elapsed().as_millis()
    );

    // The chat runs on B, with its history: the queued prompt runs there, once.
    let mut cb = client(b.clone()).await;
    let deadline = tokio::time::Instant::now() + Duration::from_secs(20);
    let events = loop {
        let events = all_events(&mut cb, &id).await;
        let users = user_texts(&events);
        if users.last().is_some_and(|t| t == "after the move") {
            break events;
        }
        assert!(
            tokio::time::Instant::now() < deadline,
            "the moved queue never ran on B: {users:?}"
        );
        tokio::time::sleep(Duration::from_millis(100)).await;
    };
    let users = user_texts(&events);
    // The history once, the cut turn, its continuation (acpmux's, ahead of the queue), then
    // the person's queued prompt, once.
    assert!(users[0].starts_with("turn 0 "), "{users:?}");
    assert_eq!(users[40], "until-cancel", "{users:?}");
    assert_eq!(users.len(), 43, "{users:?}");
    assert_eq!(users[41], "This chat moved ", "{users:?}");
    assert_eq!(users[42], "after the move", "{users:?}");
    let landed = events
        .iter()
        .filter(|e| e["kind"] == "transferred_in")
        .map(|e| e["msg"].clone())
        .collect::<Vec<_>>();
    assert_eq!(landed.len(), 1, "{landed:?}");
    assert_eq!(landed[0]["from"]["via"], "hub", "{landed:?}");
    assert_eq!(landed[0]["from"]["daemonId"], a_key.as_str(), "{landed:?}");
    let left = ca.call(method::MUX_INFO, json!({"sessionId": id})).await;
    assert_eq!(left["status"], "closed", "{left}");
    let _ = std::fs::remove_dir_all(&root);
    MoveRun {
        via: moved_timings["via"].as_str().unwrap_or_default().to_owned(),
        dial_ms: moved_timings["dialMs"].as_u64(),
        bundle,
        pages: moved_timings["pages"].as_u64().unwrap_or(0),
        page_reads: moved_timings["pageReads"].as_u64().unwrap_or(u64::MAX),
        inline_pages: moved_timings["inlinePages"].as_u64().unwrap_or(0),
        page_bytes: moved_timings["pageBytes"].as_u64().unwrap_or(0),
        pages_ms: moved_timings["pagesMs"].as_u64().unwrap_or(0),
        freeze_ms: freeze.as_millis(),
        carried_in_freeze: carried,
        staged_carried,
        staging_ms,
    }
}

// ---- One kept, multiplexed circuit per machine pair (`src/hub_carrier_mux.rs`). ----

/// A TCP proxy that holds every chunk `delay` in each direction (latency, not a rate limit), as
/// a relay a continent away would, and can cut every connection through it.
struct DelayProxy {
    port: u16,
    cut: watch::Sender<u64>,
}

impl DelayProxy {
    async fn start(target: SocketAddr, delay: Duration) -> Self {
        Self::start_with(target, delay, None).await
    }

    /// [`Self::start`], each connection carrying at most `rate` bytes a second each way (one
    /// TCP's share of a thin link: what queues in it waits its turn).
    async fn start_with(target: SocketAddr, delay: Duration, rate: Option<u64>) -> Self {
        let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
        let port = listener.local_addr().unwrap().port();
        let (cut, _) = watch::channel(0u64);
        let cuts = cut.clone();
        tokio::spawn(async move {
            while let Ok((inbound, _)) = listener.accept().await {
                let Ok(outbound) = tokio::net::TcpStream::connect(target).await else { continue };
                let _ = inbound.set_nodelay(true);
                let _ = outbound.set_nodelay(true);
                let mut cut = cuts.subscribe();
                tokio::spawn(async move {
                    let (ir, iw) = inbound.into_split();
                    let (or, ow) = outbound.into_split();
                    tokio::select! {
                        _ = delayed(ir, ow, delay, rate) => {}
                        _ = delayed(or, iw, delay, rate) => {}
                        _ = cut.changed() => {}
                    }
                });
            }
        });
        Self { port, cut }
    }

    fn cut(&self) {
        self.cut.send_modify(|n| *n += 1);
    }
}

async fn delayed(
    mut from: tokio::net::tcp::OwnedReadHalf,
    mut to: tokio::net::tcp::OwnedWriteHalf,
    delay: Duration,
    rate: Option<u64>,
) {
    let (tx, mut rx) = mpsc::unbounded_channel::<(tokio::time::Instant, Vec<u8>)>();
    let read = async move {
        let mut buf = vec![0u8; 64 * 1024];
        loop {
            match from.read(&mut buf).await {
                Ok(0) | Err(_) => return,
                Ok(n) => {
                    if tx.send((tokio::time::Instant::now() + delay, buf[..n].to_vec())).is_err() {
                        return;
                    }
                }
            }
        }
    };
    let write = async move {
        while let Some((at, bytes)) = rx.recv().await {
            tokio::time::sleep_until(at).await;
            if to.write_all(&bytes).await.is_err() {
                return;
            }
            if let Some(rate) = rate {
                tokio::time::sleep(Duration::from_secs_f64(bytes.len() as f64 / rate as f64)).await;
            }
        }
    };
    tokio::join!(read, write);
}

const BANNER: &[u8] = b"SSH-2.0-standin\r\n";

/// A stand-in for the far machine's sshd: a banner first, then it echoes what it reads until the
/// dialer closes its side, then closes. A first line `bulk N` gets N bytes instead of echoes.
async fn standin_sshd() -> SocketAddr {
    let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
    let address = listener.local_addr().unwrap();
    tokio::spawn(async move {
        while let Ok((socket, _)) = listener.accept().await {
            tokio::spawn(async move {
                let (mut read, mut write) = socket.into_split();
                if write.write_all(BANNER).await.is_err() {
                    return;
                }
                let mut buf = vec![0u8; 16 * 1024];
                let mut first = true;
                loop {
                    let n = match read.read(&mut buf).await {
                        Ok(0) | Err(_) => break,
                        Ok(n) => n,
                    };
                    if first && buf[..n].starts_with(b"bulk ") {
                        let text = String::from_utf8_lossy(&buf[5..n]).trim().to_owned();
                        let total: usize = text.parse().unwrap();
                        let block = vec![0x42u8; 64 * 1024];
                        let mut left = total;
                        while left > 0 {
                            let take = left.min(block.len());
                            if write.write_all(&block[..take]).await.is_err() {
                                return;
                            }
                            left -= take;
                        }
                        break;
                    }
                    first = false;
                    if write.write_all(&buf[..n]).await.is_err() {
                        return;
                    }
                }
                let _ = write.shutdown().await;
            });
        }
    });
    address
}

struct KeptFixture {
    a: Arc<HubCarrier>,
    /// A's node key and relay route, for an A started again with the same key (a restart).
    a_key: [u8; 32],
    a_route: String,
    timings: Timings,
    b: Arc<HubCarrier>,
    b_key: String,
    sshd_port: u16,
    gate: Arc<TestGate>,
    proxy: DelayProxy,
    _serving: acpmux::hub_carrier::HubServe,
}

impl KeptFixture {
    fn service(&self) -> CircuitService {
        CircuitService::CmuxTui { port: self.sshd_port }
    }

    async fn dial(&self) -> Result<acpmux::hub_carrier::HubStream, String> {
        self.a.dial_service(&self.b_key, self.service()).await
    }

    /// A dial, its banner read: the time `carrier-pipe health` measures.
    async fn dial_to_banner(&self) -> acpmux::hub_carrier::HubStream {
        let mut stream = within("a dial", self.dial()).await.unwrap();
        let mut banner = vec![0u8; BANNER.len()];
        within("the banner", stream.read_exact(&mut banner)).await.unwrap();
        assert_eq!(banner, BANNER);
        stream
    }

    /// A new carrier on A's key and route: A's acpmux after a restart.
    fn restarted_a(&self) -> Arc<HubCarrier> {
        HubCarrier::new(
            Arc::new(FixedTickets {
                relay: self.a_route.clone(),
                peers: vec![self.b_key.clone()],
                asked: AtomicU64::new(0),
            }),
            self.a_key,
            self.timings,
        )
    }

    fn kept_circuits(&self) -> u64 {
        self.a.stats().kept_circuits.load(Ordering::Relaxed)
    }

    fn kept_opens(&self) -> u64 {
        self.a.stats().kept_opens.load(Ordering::Relaxed)
    }

    fn plain_dials(&self) -> u64 {
        self.a.stats().dials.load(Ordering::Relaxed)
    }
}

/// A dials B's stand-in sshd over the in-process relay, A's leg `delay` away each way. Returns once B
/// serves (its gate's refusal came back), with control not granted yet unless `granted`.
async fn kept_fixture(delay: Duration, b_keeps_circuits: bool, granted: bool) -> KeptFixture {
    kept_fixture_with(delay, None, b_keeps_circuits, granted).await
}

/// [`kept_fixture`], A's leg carrying at most `rate` bytes a second per connection.
async fn kept_fixture_with(
    delay: Duration,
    rate: Option<u64>,
    b_keeps_circuits: bool,
    granted: bool,
) -> KeptFixture {
    let fast = Timings {
        control: Duration::from_secs(5),
        handshake: Duration::from_secs(5),
        ..Timings::default()
    };
    kept_fixture_timed(delay, rate, b_keeps_circuits, granted, fast).await
}

/// [`kept_fixture_with`] on both carriers' `fast` timings.
async fn kept_fixture_timed(
    delay: Duration,
    rate: Option<u64>,
    b_keeps_circuits: bool,
    granted: bool,
    fast: Timings,
) -> KeptFixture {
    let relay_listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
    let relay_address = relay_listener.local_addr().unwrap();
    let relay = cmux_relay::Relay::new(cmux_relay::RelayConfig {
        allow_open: true,
        max_allocations_per_second_per_slot: 1_000,
        ..cmux_relay::RelayConfig::default()
    })
    .unwrap();
    let (relay_listener, router) = relay.server_parts(relay_listener);
    tokio::spawn(async move {
        let _ = axum::serve(relay_listener, router).await;
    });
    // Only A's leg runs through the proxy: a cut drops A's circuits, not B's registration.
    let proxy = DelayProxy::start_with(relay_address, delay, rate).await;
    let route = format!("relay+ws://127.0.0.1:{}", proxy.port);
    let direct = format!("relay+ws://{relay_address}");
    let sshd = standin_sshd().await;
    let (key_a, key_b) = (random_key(), random_key());
    let b = HubCarrier::new(
        Arc::new(FixedTickets {
            relay: direct,
            peers: vec![public(&key_a)],
            asked: AtomicU64::new(0),
        }),
        key_b,
        fast,
    );
    b.serve_kept_circuits(b_keeps_circuits);
    let gate =
        Arc::new(TestGate { daemon: std::sync::Mutex::new(sshd), granted: AtomicBool::new(false) });
    b.set_cmux_tui_gate(gate.clone());
    let acpmux_b = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
    let acpmux_b_address = acpmux_b.local_addr().unwrap();
    // B's acpmux listener echoes, so a test can carry bytes over an acpmux link.
    tokio::spawn(async move {
        while let Ok((socket, _)) = acpmux_b.accept().await {
            tokio::spawn(async move {
                let (mut read, mut write) = socket.into_split();
                let _ = tokio::io::copy(&mut read, &mut write).await;
            });
        }
    });
    let serving = b.serve(acpmux_b_address);
    let a = HubCarrier::new(
        Arc::new(FixedTickets {
            relay: route.clone(),
            peers: vec![public(&key_b)],
            asked: AtomicU64::new(0),
        }),
        key_a,
        fast,
    );
    let fixture = KeptFixture {
        a,
        a_key: key_a,
        a_route: route,
        timings: fast,
        b,
        b_key: public(&key_b),
        sshd_port: sshd.port(),
        gate,
        proxy,
        _serving: serving,
    };
    let mut last = String::new();
    let mut serves = false;
    for _ in 0..80 {
        match fixture.dial().await {
            Err(e) if e.contains("consent_required") => {
                serves = true;
                break;
            }
            Err(e) => last = e,
            Ok(_) => panic!("a stream reached B before its owner granted control"),
        }
        tokio::time::sleep(Duration::from_millis(250)).await;
    }
    assert!(serves, "B never served: {last}");
    fixture.gate.granted.store(granted, Ordering::SeqCst);
    fixture
}

/// RFD 0039 cut 5 (H13): a pair keeps two circuits, so a cheap read never waits behind bulk in one
/// circuit's TCP. A's leg carries 2 MiB/s per connection; 4 bulk transfers of 8 MiB each run on
/// the bulk circuit, read as they come, while a cheap echo on the cheap circuit answers in under
/// 200 ms (durability F18's bound). The same echo on the bulk circuit, behind the bulk streams'
/// windows, is printed beside it.
#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn hub_carrier_a_cheap_read_never_waits_behind_four_bulk_transfers() {
    let _ = HERMETIC;
    let fixture = kept_fixture_with(Duration::ZERO, Some(2 << 20), true, true).await;
    let mut bulks = Vec::new();
    for _ in 0..4 {
        let mut bulk = fixture.dial_to_banner().await;
        bulk.write_all(b"bulk 8388608\n").await.unwrap();
        bulks.push(tokio::spawn(async move {
            let mut got = Vec::new();
            let _ = bulk.read_to_end(&mut got).await;
            got.len()
        }));
    }
    let open_cheap = || async {
        let mut stream = within(
            "a cheap dial",
            fixture.a.dial_service_on(&fixture.b_key, fixture.service(), CircuitLane::Cheap),
        )
        .await
        .unwrap();
        let mut banner = vec![0u8; BANNER.len()];
        within("the cheap banner", stream.read_exact(&mut banner)).await.unwrap();
        stream
    };
    let mut cheap = open_cheap().await;
    assert_eq!(fixture.a.kept_circuits(&fixture.b_key), 2, "one cheap circuit, one bulk");
    // Let the bulk streams fill their windows first.
    tokio::time::sleep(Duration::from_millis(500)).await;
    let mut worst = Duration::ZERO;
    for n in 0..10 {
        let started = std::time::Instant::now();
        echo(&mut cheap, format!("cheap {n}\n").as_bytes()).await;
        worst = worst.max(started.elapsed());
        tokio::time::sleep(Duration::from_millis(50)).await;
    }
    let mut behind = fixture.dial_to_banner().await;
    let started = std::time::Instant::now();
    echo(&mut behind, b"behind bulk\n").await;
    let behind = started.elapsed();
    eprintln!(
        "H13: cheap read during 4 bulk transfers: worst {worst:?} on the cheap circuit, {behind:?} on the bulk one"
    );
    assert!(worst < Duration::from_millis(200), "a cheap read took {worst:?}");
    for bulk in bulks {
        assert_eq!(within("a bulk transfer", bulk).await.unwrap(), 8 << 20);
    }
}

/// Echo `text` through `stream` and read it back.
async fn echo(stream: &mut acpmux::hub_carrier::HubStream, text: &[u8]) {
    stream.write_all(text).await.unwrap();
    let mut back = vec![0u8; text.len()];
    within("an echo", stream.read_exact(&mut back)).await.unwrap();
    assert_eq!(back, text);
}

/// The first named-service dial opens one kept circuit; every later dial to that machine is a
/// stream on it, refusals included. Streams carry bytes on their own: one closing its side ends
/// only itself, and one whose reader stalls on 4 MiB does not hold up another.
#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn hub_carrier_later_dials_to_a_machine_ride_its_kept_circuit_as_streams() {
    let _ = HERMETIC;
    let fixture = kept_fixture(Duration::ZERO, true, true).await;
    // The readiness refusals rode it already: one circuit, no plain ones.
    assert_eq!(fixture.kept_circuits(), 1);
    assert_eq!(fixture.plain_dials(), 0);
    let opens = fixture.kept_opens();

    let mut first = fixture.dial_to_banner().await;
    let mut second = fixture.dial_to_banner().await;
    echo(&mut first, b"one\n").await;
    echo(&mut second, b"two\n").await;
    assert_eq!(fixture.a.kept_streams(&fixture.b_key), Some(2));
    // `gauges.links` counts them, both ends of each (other tests in this process add theirs).
    let links = acpmux::gauges::links().status();
    assert!(links["keptStreamsOpen"].as_u64().unwrap() >= 4, "{links}");
    assert!(links["hubKeptOpen"].as_u64().unwrap() >= 2, "{links}");
    assert!(links["hubKeptDials"].as_u64().unwrap() >= 1, "{links}");
    assert!(links["keptStreamOpens"].as_u64().unwrap() >= opens + 2, "{links}");

    // A half close: the far side reads the end, closes, and the stream ends; the other lives on.
    first.shutdown().await.unwrap();
    let mut rest = Vec::new();
    within("the first stream's end", first.read_to_end(&mut rest)).await.unwrap();
    assert!(rest.is_empty(), "{rest:?}");
    echo(&mut second, b"still\n").await;

    // A stalled reader: 4 MiB the dialer does not read yet, while another stream echoes.
    let mut bulk = fixture.dial_to_banner().await;
    bulk.write_all(b"bulk 4194304\n").await.unwrap();
    tokio::time::sleep(Duration::from_millis(300)).await;
    let started = std::time::Instant::now();
    echo(&mut second, b"not held up\n").await;
    assert!(started.elapsed() < Duration::from_secs(2), "{:?}", started.elapsed());
    let mut got = Vec::new();
    within("the bulk stream", bulk.read_to_end(&mut got)).await.unwrap();
    assert_eq!(got.len(), 4 << 20);
    assert!(got.iter().all(|b| *b == 0x42));

    // A refusal comes back over the kept circuit too, and the circuit stays.
    fixture.gate.granted.store(false, Ordering::SeqCst);
    let refused = fixture.dial().await.err().expect("no consent, no stream");
    assert!(refused.contains("consent_required"), "{refused}");
    fixture.gate.granted.store(true, Ordering::SeqCst);
    let _again = fixture.dial_to_banner().await;

    assert_eq!(fixture.kept_circuits(), 1, "every dial rode the one circuit");
    assert_eq!(fixture.plain_dials(), 0);
    assert_eq!(fixture.kept_opens() - opens, 4);
}

/// RFD 0056 part 4, RFD 0061 G5 ("0 for a held circuit"): a held circuit is open before the
/// first dial to the machine and outlives `kept_idle` with no stream, so the first acpmux dial,
/// long after the last one, is a stream on it: no new circuit, no plain dial. A kept circuit that
/// is not held idles out beside it, as before.
#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn hub_carrier_a_held_circuit_is_open_before_the_first_dial_and_never_idles_out() {
    let _ = HERMETIC;
    let idle = Duration::from_millis(600);
    let timings = Timings {
        control: Duration::from_secs(5),
        handshake: Duration::from_secs(5),
        keepalive: Duration::from_millis(150),
        kept_idle: idle,
        ..Timings::default()
    };
    // The fixture's own cmux-tui dials (until B served) opened the bulk circuit, not held.
    let fixture = kept_fixture_timed(Duration::ZERO, None, true, true, timings).await;
    assert!(!fixture.a.holds_circuit(&fixture.b_key, CircuitLane::Cheap));
    let opened = fixture.kept_circuits();

    let stages = within("the hold", fixture.a.hold_circuit(&fixture.b_key, CircuitLane::Cheap))
        .await
        .unwrap()
        .expect("the hold opened the cheap circuit");
    assert!(stages.total() > Duration::ZERO);
    assert!(fixture.a.holds_circuit(&fixture.b_key, CircuitLane::Cheap));
    assert_eq!(fixture.kept_circuits(), opened + 1);
    // A second hold finds it open.
    let again = within("a second hold", fixture.a.hold_circuit(&fixture.b_key, CircuitLane::Cheap))
        .await
        .unwrap();
    assert!(again.is_none(), "{again:?}");
    assert_eq!(fixture.kept_circuits(), opened + 1);

    // Three idle periods with no stream: the bulk circuit idles out, the held one stays.
    tokio::time::sleep(idle * 3).await;
    assert!(fixture.a.holds_circuit(&fixture.b_key, CircuitLane::Cheap));
    assert_eq!(fixture.a.kept_circuits(&fixture.b_key), 1, "only the held circuit is open");

    let opens = fixture.kept_opens();
    let mut link = within("the peer link", fixture.a.dial(&fixture.b_key)).await.unwrap();
    echo(&mut link, b"held\n").await;
    assert_eq!(fixture.kept_circuits(), opened + 1, "the dial rode the held circuit");
    assert_eq!(fixture.kept_opens(), opens + 1);
    assert_eq!(fixture.plain_dials(), 0);
}

/// A warmed circuit (`warm_circuit`, a move's source warming its way back to the machine that
/// pulled its pages, `transfer_service.rs` `warm_return`) is open before the first dial, so that
/// dial is a stream on it and no new circuit's set-up; unlike a held one it idles out.
#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn hub_carrier_a_warmed_circuit_carries_the_first_dial_and_idles_out() {
    let _ = HERMETIC;
    let idle = Duration::from_millis(600);
    let timings = Timings {
        control: Duration::from_secs(5),
        handshake: Duration::from_secs(5),
        keepalive: Duration::from_millis(150),
        kept_idle: idle,
        ..Timings::default()
    };
    let fixture = kept_fixture_timed(Duration::ZERO, None, true, true, timings).await;
    let opened = fixture.kept_circuits();

    let stages = within("the warm", fixture.a.warm_circuit(&fixture.b_key, CircuitLane::Cheap))
        .await
        .unwrap()
        .expect("the warm opened the cheap circuit");
    assert!(stages.total() > Duration::ZERO);
    assert!(!fixture.a.holds_circuit(&fixture.b_key, CircuitLane::Cheap), "warmed, not held");
    assert_eq!(fixture.kept_circuits(), opened + 1);
    let again = within("a second warm", fixture.a.warm_circuit(&fixture.b_key, CircuitLane::Cheap))
        .await
        .unwrap();
    assert!(again.is_none(), "{again:?}");
    assert_eq!(fixture.kept_circuits(), opened + 1);

    let opens = fixture.kept_opens();
    let dialed = std::time::Instant::now();
    let mut link = within("the peer link", fixture.a.dial(&fixture.b_key)).await.unwrap();
    echo(&mut link, b"warm\n").await;
    eprintln!(
        "warmed circuit: set-up {:?} before the dial, the dial and echo {:?}",
        stages.total(),
        dialed.elapsed()
    );
    assert_eq!(fixture.kept_circuits(), opened + 1, "the dial rode the warmed circuit");
    assert_eq!(fixture.kept_opens(), opens + 1);
    assert_eq!(fixture.plain_dials(), 0);
    drop(link);

    // Not held: with no stream it idles out as a dialed circuit does.
    tokio::time::sleep(idle * 4).await;
    assert_eq!(fixture.a.kept_circuits(&fixture.b_key), 0, "the warmed circuit idled out");
}

/// `ACPMUX_HUB_HOLD_CIRCUITS` names machines once each; unset or empty holds none.
#[test]
fn hub_carrier_held_machines_reads_a_list_once_each_and_nothing_by_default() {
    use acpmux::hub_carrier::held_machines;
    assert_eq!(acpmux::hub_carrier::HOLD_CIRCUITS_ENV, "ACPMUX_HUB_HOLD_CIRCUITS");
    assert!(held_machines(None).is_empty());
    assert!(held_machines(Some("  , ")).is_empty());
    assert_eq!(held_machines(Some("a, b c,a\nd")), vec!["a", "b", "c", "d"]);
}

/// A held machine is named by its `daemonId` or its host: a host resolves through the address
/// book to every key it lists for that host, each key once, and a name the book lacks is left out.
#[test]
fn hub_carrier_held_machines_resolve_host_names_through_the_address_book() {
    use acpmux::hub_carrier::{is_daemon_id, resolve_held};
    let key_a = "AQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQE=".to_owned();
    let key_b = "AgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgI=".to_owned();
    let key_c = "AwMDAwMDAwMDAwMDAwMDAwMDAwMDAwMDAwMDAwMDAwM=".to_owned();
    assert!(is_daemon_id(&key_a));
    assert!(!is_daemon_id("build-box"));
    let book = vec![
        (key_a.clone(), "build-box".to_owned()),
        (key_b.clone(), "work-mac".to_owned()),
        (key_c.clone(), "work-mac".to_owned()),
    ];
    let entries: Vec<String> =
        ["build-box", "work-mac", "gone-host", &key_a].iter().map(|s| s.to_string()).collect();
    let (keys, unlisted) = resolve_held(&entries, &book);
    assert_eq!(keys, vec![key_a.clone(), key_b, key_c]);
    assert_eq!(unlisted, vec!["gone-host".to_owned()]);
    // A key the book does not list is still held: the book can lag a machine that just joined.
    let (keys, unlisted) = resolve_held(&[key_a.clone()], &[]);
    assert_eq!((keys, unlisted), (vec![key_a], Vec::<String>::new()));
}

/// `*` holds every machine the address book lists, each once, beside any named one.
#[test]
fn hub_carrier_held_star_is_every_machine_the_book_lists() {
    use acpmux::hub_carrier::{held_machines, resolve_held};
    let key_a = "AQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQE=".to_owned();
    let key_b = "AgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgI=".to_owned();
    let book = vec![(key_a.clone(), "lane-1".to_owned()), (key_b.clone(), "lane-2".to_owned())];
    let entries = held_machines(Some("lane-1, *"));
    assert!(entries.iter().any(|e| e == "*"));
    let (keys, unlisted) = resolve_held(&entries, &book);
    assert_eq!((keys, unlisted), (vec![key_a, key_b], Vec::<String>::new()));
}

/// RFD 0127 cut 3: health is link liveness plus a 1-RTT echo. With a kept circuit open, the link's
/// age is a local read, and an echo is one stream open and one round trip through the real path;
/// a machine that keeps no circuits answers it on a plain one.
#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn hub_carrier_health_is_link_age_and_a_one_round_trip_echo() {
    let _ = HERMETIC;
    let fixture = kept_fixture(Duration::ZERO, true, true).await;
    let age = fixture.a.link_age(&fixture.b_key).expect("the readiness dials left a kept circuit");
    assert!(age < Duration::from_secs(30), "{age:?}");
    let started = std::time::Instant::now();
    assert!(fixture.a.link_age(&fixture.b_key).is_some());
    assert!(started.elapsed() < Duration::from_millis(5), "a local read: {:?}", started.elapsed());

    // The fixture's readiness dials opened the bulk circuit; an echo is cheap, so the first one
    // opens the cheap circuit beside it, and every echo after rides that.
    let first = within("the first echo", fixture.a.echo(&fixture.b_key)).await.unwrap();
    eprintln!(
        "echo opening the cheap circuit: open {:?}, round trip {:?}",
        first.open, first.round_trip
    );
    let circuits = fixture.kept_circuits();
    let report = within("an echo", fixture.a.echo(&fixture.b_key)).await.unwrap();
    eprintln!("echo on a kept circuit: open {:?}, round trip {:?}", report.open, report.round_trip);
    assert_eq!(fixture.kept_circuits(), circuits, "the echo rode the open circuit");
    assert_eq!(fixture.plain_dials(), 0);

    let plain = kept_fixture(Duration::ZERO, false, true).await;
    let report = within("a plain echo", plain.a.echo(&plain.b_key)).await.unwrap();
    eprintln!(
        "echo on a plain circuit: open {:?}, round trip {:?}",
        report.open, report.round_trip
    );
}

/// RFD 0060 move 4's reading: N echoes on one stream ride the one kept circuit, each its own
/// round trip in order, and the path the circuit runs on is named.
#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn hub_carrier_echo_rounds_run_on_one_stream_of_the_kept_circuit() {
    let _ = HERMETIC;
    let fixture = kept_fixture(Duration::ZERO, true, true).await;
    // The first echo opens the cheap circuit beside the fixture's bulk one.
    within("the first echo", fixture.a.echo(&fixture.b_key)).await.unwrap();
    let circuits = fixture.kept_circuits();
    let rounds = within("50 echoes", fixture.a.echo_rounds(&fixture.b_key, 50)).await.unwrap();
    assert_eq!(rounds.round_trips.len(), 50);
    assert_eq!(fixture.kept_circuits(), circuits, "every echo rode the open circuit");
    assert_eq!(fixture.plain_dials(), 0);
    assert_eq!(rounds.paths, vec!["relay".to_owned()], "{rounds:?}");
    let zero = within("a clamped echo", fixture.a.echo_rounds(&fixture.b_key, 0)).await.unwrap();
    assert_eq!(zero.round_trips.len(), 1, "a count of 0 still runs one");
}

/// One cheap circuit per host pair: the acpmux peer link and its hub probe (two acpmux dials)
/// ride the cheap kept circuit as streams, cmux-tui rides the bulk one, and no plain circuit
/// opens.
#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn hub_carrier_acpmux_links_ride_the_kept_circuit_as_streams() {
    let _ = HERMETIC;
    // The fixture's own cmux-tui dials (until B served) opened the bulk circuit.
    let fixture = kept_fixture(Duration::ZERO, true, true).await;
    let bulk = fixture.kept_circuits();
    let mut link = within("the peer link", fixture.a.dial(&fixture.b_key)).await.unwrap();
    let mut probe = within("the hub probe", fixture.a.dial(&fixture.b_key)).await.unwrap();
    echo(&mut link, b"link\n").await;
    echo(&mut probe, b"probe\n").await;
    assert_eq!(fixture.kept_circuits(), bulk + 1, "the links rode the one cheap circuit");
    assert_eq!(fixture.a.kept_streams(&fixture.b_key), Some(2));
    let _tui = fixture.dial_to_banner().await;
    assert_eq!(fixture.kept_circuits(), bulk + 1, "cmux-tui rode the bulk circuit");
    assert_eq!(fixture.plain_dials(), 0, "no plain circuit beside them");
    assert_eq!(fixture.a.kept_circuits(&fixture.b_key), 2);
    assert_eq!(fixture.a.kept_streams(&fixture.b_key), Some(3));
}

/// A new dialer and an old machine: B refuses acpmux streams `service.unknown` as a daemon from
/// before them does, so A's acpmux dial goes plain (and keeps going plain without asking again),
/// while its cmux-tui dials still ride the kept circuit.
#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn hub_carrier_an_acpmux_dial_to_an_old_machine_goes_plain() {
    let _ = HERMETIC;
    let fixture = kept_fixture(Duration::ZERO, true, true).await;
    fixture.b.acpmux_streams(false);
    let mut link = within("the peer link", fixture.a.dial(&fixture.b_key)).await.unwrap();
    echo(&mut link, b"old b\n").await;
    assert_eq!(fixture.plain_dials(), 1);
    let opens = fixture.kept_opens();
    let mut again = within("a redial", fixture.a.dial(&fixture.b_key)).await.unwrap();
    echo(&mut again, b"again\n").await;
    assert_eq!(fixture.plain_dials(), 2);
    assert_eq!(fixture.kept_opens(), opens, "an old machine is not asked again");
    let _tui = fixture.dial_to_banner().await;
    assert_eq!(fixture.plain_dials(), 2, "cmux-tui still rides the kept circuit");
}

/// A new dialer and a machine that keeps no circuits at all: the acpmux dial goes plain.
#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn hub_carrier_an_acpmux_dial_to_a_machine_with_no_kept_circuits_goes_plain() {
    let _ = HERMETIC;
    let fixture = kept_fixture(Duration::ZERO, false, true).await;
    let plain = fixture.plain_dials();
    let mut link = within("the peer link", fixture.a.dial(&fixture.b_key)).await.unwrap();
    echo(&mut link, b"no kept\n").await;
    assert_eq!(fixture.plain_dials(), plain + 1);
    assert_eq!(fixture.a.kept_circuits(&fixture.b_key), 0);
}

/// An old dialer and a new machine: A dials acpmux plain with no hello, as before acpmux
/// streams, and B's listener still answers it.
#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn hub_carrier_an_old_dialer_still_reaches_a_new_machines_acpmux() {
    let _ = HERMETIC;
    let fixture = kept_fixture(Duration::ZERO, true, true).await;
    fixture.a.acpmux_streams(false);
    let mut link = within("the peer link", fixture.a.dial(&fixture.b_key)).await.unwrap();
    echo(&mut link, b"old a\n").await;
    assert_eq!(fixture.plain_dials(), 1);
}

/// Twenty dials at once to a machine with no kept circuit open one circuit between them, not
/// twenty, and each gets its own stream.
#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn hub_carrier_twenty_dials_at_once_share_one_new_kept_circuit() {
    let _ = HERMETIC;
    let fixture = Arc::new(kept_fixture(Duration::from_millis(5), true, true).await);
    assert!(fixture.a.cut_kept(&fixture.b_key).await);
    let before = fixture.kept_circuits();
    let dials: Vec<_> = (0..20)
        .map(|i| {
            let fixture = fixture.clone();
            tokio::spawn(async move {
                let mut stream = fixture.dial_to_banner().await;
                echo(&mut stream, format!("dial {i}\n").as_bytes()).await;
                stream
            })
        })
        .collect();
    let mut streams = Vec::new();
    for dial in dials {
        streams.push(dial.await.unwrap());
    }
    assert_eq!(fixture.kept_circuits() - before, 1);
    assert_eq!(fixture.a.kept_streams(&fixture.b_key), Some(20));
    assert_eq!(fixture.plain_dials(), 0);
}

/// A kept circuit cut under its streams (the relay drops every connection) ends them, and the
/// next dial opens a new kept circuit at once and works: no error reaches the dialer.
#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn hub_carrier_a_kept_circuit_cut_under_its_streams_is_opened_again_by_the_next_dial() {
    let _ = HERMETIC;
    let fixture = kept_fixture(Duration::ZERO, true, true).await;
    let mut live = fixture.dial_to_banner().await;
    echo(&mut live, b"before\n").await;
    let before = fixture.kept_circuits();

    fixture.proxy.cut();
    // The stream ends (its read sees the end or an error), soon, by the cut itself.
    let mut buf = [0u8; 16];
    let ended = within("the cut stream's end", live.read(&mut buf)).await;
    assert!(matches!(ended, Ok(0) | Err(_)), "{ended:?}");

    let started = std::time::Instant::now();
    let mut next = fixture.dial_to_banner().await;
    echo(&mut next, b"after\n").await;
    assert!(started.elapsed() < Duration::from_secs(5), "{:?}", started.elapsed());
    assert_eq!(fixture.kept_circuits() - before, 1, "one new kept circuit");

    // Cut by this side (`cut_kept`) the same way.
    assert!(fixture.a.cut_kept(&fixture.b_key).await);
    let ended = within("the cut stream's end", next.read(&mut buf)).await;
    assert!(matches!(ended, Ok(0) | Err(_)), "{ended:?}");
    let _third = fixture.dial_to_banner().await;
    assert_eq!(fixture.kept_circuits() - before, 2);
    assert_eq!(fixture.plain_dials(), 0);
}

/// A kept circuit the relay drops (or the far machine's restart ends) is opened again by the
/// carrier's reopen pass, before any dial asks for it: the next dial is a stream on it (one OPEN,
/// 0.07 s), not a whole new circuit (0.5 to 0.9 s). Leo, 2026-11-25: "batched over one
/// always-open connection, never a new connection per call".
#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn hub_carrier_a_kept_circuit_dropped_under_it_is_opened_again_before_the_next_dial() {
    let _ = HERMETIC;
    let fixture = kept_fixture(Duration::ZERO, true, true).await;
    let mut live = fixture.dial_to_banner().await;
    echo(&mut live, b"before\n").await;
    let before = fixture.kept_circuits();

    fixture.proxy.cut();
    let mut buf = [0u8; 16];
    let ended = within("the cut stream's end", live.read(&mut buf)).await;
    assert!(matches!(ended, Ok(0) | Err(_)), "{ended:?}");
    assert_eq!(fixture.a.kept_circuits(&fixture.b_key), 0, "the cut closed it");

    let reopened = within("the reopen pass", async {
        loop {
            if fixture.a.reopen_closed().await == 1 {
                return;
            }
            tokio::time::sleep(Duration::from_millis(20)).await;
        }
    })
    .await;
    let () = reopened;
    assert_eq!(fixture.a.kept_circuits(&fixture.b_key), 1, "open again with no dial");
    assert_eq!(fixture.kept_circuits() - before, 1);
    assert_eq!(fixture.a.stats().kept_reopens.load(std::sync::atomic::Ordering::Relaxed), 1);

    // The next dial rides it: no new circuit.
    let mut next = fixture.dial_to_banner().await;
    echo(&mut next, b"after\n").await;
    assert_eq!(fixture.kept_circuits() - before, 1);
    assert_eq!(fixture.plain_dials(), 0);
    // Nothing left to reopen.
    assert_eq!(fixture.a.reopen_closed().await, 0);
}

/// A machine whose acpmux keeps no circuits (it answers the `mux` hello `service.unknown`, as
/// one that predates them does) gets a plain circuit per dial, as before, with no error.
#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn hub_carrier_a_machine_that_keeps_no_circuits_gets_a_plain_circuit_per_dial() {
    let _ = HERMETIC;
    let fixture = kept_fixture(Duration::ZERO, false, true).await;
    let plain = fixture.plain_dials();
    let mut one = fixture.dial_to_banner().await;
    let mut two = fixture.dial_to_banner().await;
    echo(&mut one, b"one\n").await;
    echo(&mut two, b"two\n").await;
    assert_eq!(fixture.kept_circuits(), 0);
    assert_eq!(fixture.plain_dials() - plain, 2);
    assert_eq!(fixture.a.kept_streams(&fixture.b_key), None);
    let _ = &fixture.b;
}

/// Cold, warm and twenty-at-once dial numbers with the dialer 25 ms from the relay each way (run on demand:
/// `cargo test -p acpmux --features hub-carrier --test hub_carrier kept_circuit_numbers --
/// --ignored --nocapture`). A dial is timed to the far sshd's banner, as `carrier-pipe health`.
#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
#[ignore = "numbers on demand"]
async fn hub_carrier_kept_circuit_numbers() {
    let _ = HERMETIC;
    let delay = Duration::from_millis(25);
    let fixture = Arc::new(kept_fixture(delay, true, true).await);
    let ms = |d: Duration| d.as_secs_f64() * 1e3;
    let mut cold = Vec::new();
    for _ in 0..10 {
        fixture.a.cut_kept(&fixture.b_key).await;
        let started = std::time::Instant::now();
        let _stream = fixture.dial_to_banner().await;
        cold.push(started.elapsed());
    }
    let mut warm = Vec::new();
    for _ in 0..20 {
        let started = std::time::Instant::now();
        let _stream = fixture.dial_to_banner().await;
        warm.push(started.elapsed());
    }
    let parallel = |fixture: Arc<KeptFixture>| async move {
        let started = std::time::Instant::now();
        let dials: Vec<_> = (0..20)
            .map(|_| {
                let fixture = fixture.clone();
                tokio::spawn(async move {
                    let started = std::time::Instant::now();
                    let stream = fixture.dial_to_banner().await;
                    (started.elapsed(), stream)
                })
            })
            .collect();
        let mut each = Vec::new();
        let mut keep = Vec::new();
        for dial in dials {
            let (took, stream) = dial.await.unwrap();
            each.push(took);
            keep.push(stream);
        }
        (started.elapsed(), each)
    };
    let (warm_wall, mut warm_each) = parallel(fixture.clone()).await;
    fixture.a.cut_kept(&fixture.b_key).await;
    let (cold_wall, mut cold_each) = parallel(fixture.clone()).await;
    // The plain path, for the same harness: B keeps no circuits.
    let plain_fixture = Arc::new(kept_fixture(delay, false, true).await);
    let mut plain = Vec::new();
    for _ in 0..10 {
        let started = std::time::Instant::now();
        let _stream = plain_fixture.dial_to_banner().await;
        plain.push(started.elapsed());
    }
    let (plain_wall, mut plain_each) = parallel(plain_fixture.clone()).await;
    eprintln!(
        "KEPT-NUMBERS rtt=50ms plain p50={:.1} p95={:.1} n=10; kept cold p50={:.1} p95={:.1} n=10; \
         kept warm p50={:.1} p95={:.1} n=20",
        ms(percentile(&mut plain, 0.5)),
        ms(percentile(&mut plain, 0.95)),
        ms(percentile(&mut cold, 0.5)),
        ms(percentile(&mut cold, 0.95)),
        ms(percentile(&mut warm, 0.5)),
        ms(percentile(&mut warm, 0.95)),
    );
    eprintln!(
        "KEPT-NUMBERS Duress: 20 parallel plain wall={:.1} p95={:.1}; kept from cold wall={:.1} \
         p95={:.1}; kept warm wall={:.1} p95={:.1}",
        ms(plain_wall),
        ms(percentile(&mut plain_each, 0.95)),
        ms(cold_wall),
        ms(percentile(&mut cold_each, 0.95)),
        ms(warm_wall),
        ms(percentile(&mut warm_each, 0.95)),
    );
}

// ---- The session-move matrix over the hub relay (RFD 0138). ----

#[path = "hub_carrier/move_matrix_relay.rs"]
mod move_matrix_relay;

/// The lane-gh broker as a carrier service (RFD 0127 cut 2): B's gate names its broker socket
/// for A's proven key only, so a broker stream from A reaches that socket on B's kept circuit.
/// B with no gate (no `laneGhBroker`) refuses `service.off`, and a stranger's key is refused.
struct TestBrokerGate {
    admits: String,
    socket: std::path::PathBuf,
}

#[async_trait::async_trait]
impl acpmux::hub_carrier::broker::LaneGhBrokerGate for TestBrokerGate {
    async fn admit(
        &self,
        from: &str,
    ) -> Result<std::path::PathBuf, acpmux::hub_carrier::ServiceRefusal> {
        if from != self.admits {
            return Err(acpmux::hub_carrier::ServiceRefusal::new(
                "service.unknown_machine",
                "not this test's machine",
            ));
        }
        Ok(self.socket.clone())
    }
}

#[cfg(unix)]
#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn hub_carrier_a_lane_gh_broker_stream_reaches_the_owners_broker_socket() {
    let _ = HERMETIC;
    let fixture = kept_fixture(Duration::ZERO, true, true).await;
    let broker = CircuitService::LaneGhBroker;
    assert_eq!(CircuitLane::of(broker), CircuitLane::Cheap);
    let refused = within("an ungated dial", fixture.a.dial_service(&fixture.b_key, broker))
        .await
        .unwrap_err();
    assert!(refused.contains("service.off"), "{refused}");

    // B's broker: a line in, `broker:` and the line back, as a stand-in for lane-gh-broker.
    let dir = tempfile::tempdir().unwrap();
    let socket = dir.path().join("client-a.sock");
    let listener = tokio::net::UnixListener::bind(&socket).unwrap();
    tokio::spawn(async move {
        while let Ok((conn, _)) = listener.accept().await {
            tokio::spawn(async move {
                let (read, mut write) = conn.into_split();
                let mut lines = tokio::io::BufReader::new(read).lines();
                while let Ok(Some(line)) = lines.next_line().await {
                    if write.write_all(format!("broker:{line}\n").as_bytes()).await.is_err() {
                        return;
                    }
                }
            });
        }
    });
    fixture.b.set_lane_gh_broker_gate(Arc::new(TestBrokerGate {
        admits: fixture.a.public_key(),
        socket: socket.clone(),
    }));
    let mut stream =
        within("a broker dial", fixture.a.dial_service(&fixture.b_key, broker)).await.unwrap();
    stream.write_all(b"{\"tool\":\"get\"}\n").await.unwrap();
    let mut back = vec![0u8; "broker:{\"tool\":\"get\"}\n".len()];
    within("the broker's answer", stream.read_exact(&mut back)).await.unwrap();
    assert_eq!(back, b"broker:{\"tool\":\"get\"}\n");
    assert_eq!(fixture.plain_dials(), 0, "the broker stream rode the kept circuit");

    // A gate that admits another key refuses A.
    fixture.b.set_lane_gh_broker_gate(Arc::new(TestBrokerGate {
        admits: "someone else".to_owned(),
        socket,
    }));
    let refused = within("a stranger's dial", fixture.a.dial_service(&fixture.b_key, broker))
        .await
        .unwrap_err();
    assert!(refused.contains("service.unknown_machine"), "{refused}");
}

/// A stand-in lane-gh broker at a fresh socket: each line in comes back as `broker:<line>`, and
/// `seen` counts the lines it read.
#[cfg(unix)]
fn standin_broker(socket: &std::path::Path) -> Arc<AtomicU64> {
    let listener = tokio::net::UnixListener::bind(socket).unwrap();
    let seen = Arc::new(AtomicU64::new(0));
    let counted = seen.clone();
    tokio::spawn(async move {
        while let Ok((conn, _)) = listener.accept().await {
            let seen = counted.clone();
            tokio::spawn(async move {
                let (read, mut write) = conn.into_split();
                let mut lines = tokio::io::BufReader::new(read).lines();
                while let Ok(Some(line)) = lines.next_line().await {
                    seen.fetch_add(1, Ordering::SeqCst);
                    if write.write_all(format!("broker:{line}\n").as_bytes()).await.is_err() {
                        return;
                    }
                }
            });
        }
    });
    seen
}

/// A lane-gh call over the carrier costs one relay round trip on a kept circuit, not two: its
/// request rides behind the stream's OPEN (`dial_service_early`) instead of waiting for the
/// OPEN's ANSWER. Measured on a lane VM before this, a broker ping over the carrier took two hub
/// round trips (the stream open, about 100-200 ms, then the request and reply) where `ssh -R`
/// took one direct round trip. Here A's leg is 60 ms away each way (a 120 ms round trip): the
/// call with its request sent early answers in about one round trip, the one that waits for the
/// answer first in about two, and the broker reads every request exactly once. A refused
/// stream's early bytes never reach the broker.
#[cfg(unix)]
#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn hub_carrier_a_broker_call_with_early_bytes_costs_one_round_trip() {
    let _ = HERMETIC;
    let delay = Duration::from_millis(60);
    let rtt = delay * 2;
    let fixture = kept_fixture(delay, true, true).await;
    let broker = CircuitService::LaneGhBroker;
    let dir = tempfile::tempdir().unwrap();
    let socket = dir.path().join("client-a.sock");
    let seen = standin_broker(&socket);
    fixture.b.set_lane_gh_broker_gate(Arc::new(TestBrokerGate {
        admits: fixture.a.public_key(),
        socket: socket.clone(),
    }));
    let request = b"{\"op\":\"ping\"}\n";
    let reply = b"broker:{\"op\":\"ping\"}\n";
    let read_reply = |mut stream: acpmux::hub_carrier::HubStream| async move {
        let mut back = vec![0u8; reply.len()];
        within("the broker's answer", stream.read_exact(&mut back)).await.unwrap();
        assert_eq!(back, reply);
    };
    // The kept circuit is open (the fixture's dials opened it); one call warms the broker path.
    let (stream, _) =
        within("a warm-up call", fixture.a.dial_service_early(&fixture.b_key, broker, request))
            .await
            .unwrap();
    read_reply(stream).await;

    let (mut answer_first, mut early) = (Vec::new(), Vec::new());
    for _ in 0..5 {
        let started = std::time::Instant::now();
        let (mut stream, report) =
            within("a call", fixture.a.dial_service_reported(&fixture.b_key, broker))
                .await
                .unwrap();
        assert!(report.kept && report.early == 0);
        stream.write_all(request).await.unwrap();
        read_reply(stream).await;
        answer_first.push(started.elapsed());

        let started = std::time::Instant::now();
        let (stream, report) =
            within("an early call", fixture.a.dial_service_early(&fixture.b_key, broker, request))
                .await
                .unwrap();
        assert!(report.kept, "the call rode the kept circuit");
        assert_eq!(report.early, request.len());
        assert_eq!(report.to_json()["early"], request.len());
        read_reply(stream).await;
        early.push(started.elapsed());
    }
    let (answer_first, early) = (percentile(&mut answer_first, 0.5), percentile(&mut early, 0.5));
    eprintln!(
        "BROKER-EARLY rtt={}ms answer-first p50={:.1}ms early p50={:.1}ms n=5",
        rtt.as_millis(),
        answer_first.as_secs_f64() * 1e3,
        early.as_secs_f64() * 1e3
    );
    assert!(answer_first >= rtt * 2, "the answer-first call took {answer_first:?}");
    assert!(early < rtt * 3 / 2, "the early call took {early:?}, over one round trip ({rtt:?})");
    assert_eq!(seen.load(Ordering::SeqCst), 11, "every request reached the broker once");
    assert_eq!(fixture.plain_dials(), 0, "every call rode the kept circuit");

    // Refused: the early bytes are dropped unread, and the refusal is the dial's answer.
    fixture.b.set_lane_gh_broker_gate(Arc::new(TestBrokerGate {
        admits: "someone else".to_owned(),
        socket,
    }));
    let refused =
        within("a refused call", fixture.a.dial_service_early(&fixture.b_key, broker, request))
            .await
            .unwrap_err();
    assert!(refused.contains("service.unknown_machine"), "{refused}");
    tokio::time::sleep(rtt).await;
    assert_eq!(seen.load(Ordering::SeqCst), 11, "a refused stream's bytes reached the broker");
}

#[path = "hub_carrier_cases/held_ssh.rs"]
mod held_ssh;

#[path = "hub_carrier/move_out.rs"]
mod move_out;

/// Right after a hub move lands (`hub/transfer_pull.rs`), the target machine's own prompts to the
/// chat are taken and run, never refused: the ring run of 2026-11-24 saw `acpmux send --no-wait`
/// on the target refused "this harness has no reviewed asking mode for a remote WebSocket
/// connection" for about a second after the move reported the chat landed, each refusal a lost
/// message: the hub move landed the chat as a remote one. A hub move is between two daemons of
/// the same person (op `move` only comes from a `sameUser` daemon), so it lands as the owner's
/// own chat and the asking-mode rule for remote chats does not apply. `asking`: whether the
/// target names a reviewed asking mode for the chat's harness (a bench harness names none); the
/// move lands and runs either way. With none, a guarded receive that really lands remote is
/// still refused before a page is sent, and the chat stays on the source. Each send goes
/// the CLI's way (`_acpmux/send_queue` on the local socket) as soon as the target answered the
/// move, before and after the source commits it.
#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn hub_carrier_a_prompt_sent_on_the_target_as_a_move_lands_is_taken_and_runs() {
    for asking in [true, false] {
        send_as_a_move_lands(asking).await;
    }
}

async fn send_as_a_move_lands(asking: bool) {
    use acpmux::mesh::InMessage;
    use acpmux::mesh_http::MeshControlFrom;
    use acpmux::server::mesh_relay::{ControlHook as _, MeshControlHook};
    use acpmux::transfer_service::{CarrierDial, ConfiguredTransferGate};

    let _ = HERMETIC;
    let relay_listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
    let relay_address = relay_listener.local_addr().unwrap();
    let relay = cmux_relay::Relay::new(cmux_relay::RelayConfig {
        allow_open: true,
        ..cmux_relay::RelayConfig::default()
    })
    .unwrap();
    let (relay_listener, router) = relay.server_parts(relay_listener);
    tokio::spawn(async move {
        let _ = axum::serve(relay_listener, router).await;
    });
    let proxy = Proxy::start(relay_address).await;
    let route = format!("relay+ws://127.0.0.1:{}", proxy.port);
    let (key_a, key_b) = (random_key(), random_key());
    let (a_key, b_key) = (public(&key_a), public(&key_b));
    let fast = Timings {
        control: Duration::from_secs(5),
        handshake: Duration::from_secs(5),
        ..Timings::default()
    };
    let carrier = |key: [u8; 32], peers: Vec<String>| {
        HubCarrier::new(
            Arc::new(FixedTickets { relay: route.clone(), peers, asked: AtomicU64::new(0) }),
            key,
            fast,
        )
    };
    let plain_ids = || {
        let mut cfg = config();
        for profile in cfg.harnesses.values_mut() {
            profile.env.insert("FAKE_SESSION_PREFIX".into(), "fake-session-".into());
        }
        let store = acpmux::store::open(&cfg.store, std::path::Path::new("/nonexistent")).unwrap();
        Hub::new(cfg, store)
    };
    let a = plain_ids();
    let carrier_a = carrier(key_a, vec![b_key.clone()]);
    carrier_a.set_transfer_gate(Arc::new(ConfiguredTransferGate::new(&a)));
    a.set_mesh_book_machines(BTreeMap::from([(b_key.clone(), "machine-b".to_owned())]));
    let nothing = std::net::TcpListener::bind("127.0.0.1:0").unwrap().local_addr().unwrap();
    let _serving = carrier_a.serve(nothing);
    let b = plain_ids();
    let home = dirs::home_dir().expect("a home directory");
    let root = home.join(format!("acpmux-hub-move-send-{}", uuid::Uuid::now_v7()));
    std::fs::create_dir_all(&root).unwrap();
    let root = std::fs::canonicalize(&root).unwrap();
    let root_text = root.to_string_lossy().into_owned();
    {
        let mut cfg = b.config.write().await;
        cfg.web_roots = vec![root_text.clone()];
        if asking {
            cfg.web_asking_modes.insert("fake".into(), vec!["normal".into()]);
        }
    }
    b.hub_carrier.set(carrier(key_b, vec![a_key.clone()]));
    b.set_transfer_dial(Arc::new(CarrierDial::new(&b)));
    let ledger = tempfile::tempdir().unwrap();
    let hook = MeshControlHook::new(
        vec![MeshControlFrom {
            daemon_id: String::new(),
            max_policy: None,
            same_user: true,
            ops: vec!["move".into()],
        }],
        Some(ledger.path().join("mesh-controls.json")),
    )
    .with_own_user(Arc::new(|| Some("user-1".to_owned())));

    let mut ca = client(a.clone()).await;
    let s =
        ca.call(method::SESSION_NEW, json!({"cwd": std::env::temp_dir(), "mcpServers": []})).await;
    let id = s["sessionId"].as_str().unwrap().to_owned();
    ca.call(
        method::SESSION_PROMPT,
        json!({"sessionId": id, "prompt": [{"type": "text", "text": "before the move"}]}),
    )
    .await;
    if !asking {
        // A move that really lands remote (another person's daemon, Move to Cloud: a guarded
        // receive no same-person pull made) still needs the asking mode, and with none it is
        // refused before a page is sent; the chat stays on the source.
        let mut cb = client(b.clone()).await;
        let begin = ca.call("_acpmux/transfer_begin", json!({"sessionId": id})).await;
        let guard = json!({"control": "peer", "roots": [root_text]});
        let refused = cb
            .try_call("_acpmux/transfer_receive", json!({"manifest": begin, "guard": guard}))
            .await;
        let refused = refused.expect_err("a remote landing with no asking mode is refused");
        assert!(refused.to_string().contains("cannot start here for a moved chat"), "{refused}");
        assert!(refused.to_string().contains("webAskingModes"), "{refused}");
        ca.call(
            "_acpmux/transfer_abort",
            json!({"sessionId": id, "transferId": begin["transferId"], "epoch": begin["epoch"]}),
        )
        .await;
    }
    let begin = ca
        .call(
            "_acpmux/transfer_begin",
            json!({"sessionId": id, "gatesQueueApproval": true,
                   "to": {"hub": b_key, "host": "machine-b"}}),
        )
        .await;
    let body = json!({"version": 1, "transferId": begin["transferId"], "sessionId": id,
                      "manifest": begin, "folder": {"cwd": root_text}});
    let message: InMessage = serde_json::from_value(json!({
        "messageId": "m-move-send", "kind": "control", "op": "move", "mode": "now",
        "to": {"daemonId": b_key},
        "from": {"daemonId": a_key, "user": "user-1", "host": "machine-b-source"},
        "body": body.to_string(),
    }))
    .unwrap();
    let ack = within("B's pull over the relay", hook.control(&b, &message)).await;
    let ack = serde_json::to_value(ack.expect("an answer within the hook's wait")).unwrap();
    assert_eq!(ack["state"], "delivered", "{ack}");
    // A move between the same person's daemons lands the chat as the owner's own, not remote.
    let landed = b.resolve(&id).expect("the chat is on B");
    assert!(!landed.meta().remote_origin, "asking {asking}: landed as a remote chat");

    // The move answered: the chat is on B. B's own sends, at once, then after the commit.
    let mut cb = client(b.clone()).await;
    let send = |text: &str| json!({"request": {"sessionId": id, "prompt": [{"type": "text", "text": text}]}});
    let landed = cb.call(method::MUX_SEND_QUEUE, send("sent as it landed")).await;
    let to = json!({"host": "machine-b", "via": "hub", "sessionId": id, "cwd": root_text});
    let committed = ca
        .call(
            "_acpmux/transfer_commit",
            json!({"sessionId": id, "transferId": begin["transferId"], "to": to, "epoch": begin["epoch"]}),
        )
        .await;
    assert_eq!(committed["committed"], true, "{committed}");
    let after = cb.call(method::MUX_SEND_QUEUE, send("sent after the commit")).await;
    for queued in [&landed, &after] {
        let delivery = queued["deliveryId"].as_str().expect("a delivery id").to_owned();
        let deadline = tokio::time::Instant::now() + Duration::from_secs(30);
        loop {
            let status = cb
                .call(method::MUX_SEND_STATUS, json!({"deliveryId": delivery, "waitMs": 2000}))
                .await;
            assert_ne!(status["status"], "failed", "asking {asking}: refused: {status}");
            if status["status"] == "delivered" {
                break;
            }
            assert!(tokio::time::Instant::now() < deadline, "asking {asking}: {status}");
        }
    }
    let deadline = tokio::time::Instant::now() + Duration::from_secs(20);
    loop {
        let users = user_texts(&all_events(&mut cb, &id).await);
        if users.iter().any(|t| t == "sent after the c")
            && users.iter().any(|t| t == "sent as it lande")
        {
            assert_eq!(users.iter().filter(|t| *t == "sent as it lande").count(), 1, "{users:?}");
            break;
        }
        assert!(tokio::time::Instant::now() < deadline, "asking {asking}: never ran: {users:?}");
        tokio::time::sleep(Duration::from_millis(100)).await;
    }
    let _ = std::fs::remove_dir_all(&root);
}

/// A chat moved around a ring of three of the person's machines over the hub (A to B, a turn on
/// B, B to C, a turn on C, C back to A) comes back to A with every turn: the bench's ring lost
/// each turn run away from A once the chat came home to A's older copy. Each machine it left
/// keeps only a closed record that names where the chat went, never a live copy.
/// Three machines A, B and C on one native relay, each a hub with its carrier and the mesh
/// book naming the other two, and the control hook that runs a move's pull (`op: move`).
struct Ring {
    hubs: Vec<Arc<Hub>>,
    ids: Vec<String>,
    names: [&'static str; 3],
    root: std::path::PathBuf,
    root_text: String,
    hook: acpmux::server::mesh_relay::MeshControlHook,
    _serving: Vec<acpmux::hub_carrier::HubServe>,
    _stores: tempfile::TempDir,
    _ledger: tempfile::TempDir,
}

async fn ring_of_three() -> Ring {
    use acpmux::mesh_http::MeshControlFrom;
    use acpmux::server::mesh_relay::MeshControlHook;
    use acpmux::transfer_service::{CarrierDial, ConfiguredTransferGate};

    let relay_listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
    let relay_address = relay_listener.local_addr().unwrap();
    let relay = cmux_relay::Relay::new(cmux_relay::RelayConfig {
        allow_open: true,
        ..cmux_relay::RelayConfig::default()
    })
    .unwrap();
    let (relay_listener, router) = relay.server_parts(relay_listener);
    tokio::spawn(async move {
        let _ = axum::serve(relay_listener, router).await;
    });
    let route = format!("relay+ws://{relay_address}");
    let fast = Timings {
        control: Duration::from_secs(5),
        handshake: Duration::from_secs(5),
        ..Timings::default()
    };
    let home = dirs::home_dir().expect("a home directory");
    let root = home.join(format!("acpmux-hub-move-ring-{}", uuid::Uuid::now_v7()));
    std::fs::create_dir_all(&root).unwrap();
    let root = std::fs::canonicalize(&root).unwrap();
    let root_text = root.to_string_lossy().into_owned();
    let keys = [random_key(), random_key(), random_key()];
    let ids: Vec<String> = keys.iter().map(public).collect();
    let names = ["machine-a", "machine-b", "machine-c"];
    let stores = tempfile::tempdir().unwrap();
    let mut hubs = Vec::new();
    let mut serving = Vec::new();
    for (i, key) in keys.iter().enumerate() {
        let mut cfg = config();
        for profile in cfg.harnesses.values_mut() {
            profile.env.insert("FAKE_SESSION_PREFIX".into(), "fake-session-".into());
        }
        cfg.web_roots = vec![root_text.clone()];
        // On disk, as a daemon's store is: the chat coming home replaces its moved-away copy's
        // folder (`transfer_in.rs` `folder_to_replace`), which a memory store has none of.
        cfg.store.mode = StoreMode::Local;
        let store_dir = stores.path().join(names[i]);
        std::fs::create_dir_all(&store_dir).unwrap();
        let store = acpmux::store::open(&cfg.store, &store_dir).unwrap();
        let h = Hub::new(cfg, store);
        let others: Vec<String> = (0..3).filter(|j| *j != i).map(|j| ids[j].clone()).collect();
        let carrier = HubCarrier::new(
            Arc::new(RingTickets { relay: route.clone(), own: ids[i].clone(), peers: others }),
            *key,
            fast,
        );
        carrier.set_transfer_gate(Arc::new(ConfiguredTransferGate::new(&h)));
        h.set_mesh_book_machines(
            (0..3).filter(|j| *j != i).map(|j| (ids[j].clone(), names[j].to_owned())).collect(),
        );
        let nothing = std::net::TcpListener::bind("127.0.0.1:0").unwrap().local_addr().unwrap();
        serving.push(carrier.serve(nothing));
        h.hub_carrier.set(carrier);
        h.set_transfer_dial(Arc::new(CarrierDial::new(&h)));
        hubs.push(h);
    }
    let ledger = tempfile::tempdir().unwrap();
    let hook = MeshControlHook::new(
        vec![MeshControlFrom {
            daemon_id: String::new(),
            max_policy: None,
            same_user: true,
            ops: vec!["move".into()],
        }],
        Some(ledger.path().join("mesh-controls.json")),
    )
    .with_own_user(Arc::new(|| Some("user-1".to_owned())));
    Ring {
        hubs,
        ids,
        names,
        root,
        root_text,
        hook,
        _serving: serving,
        _stores: stores,
        _ledger: ledger,
    }
}

/// Begins moving chat `id` from machine `from` to `to` (waiting for a running turn when
/// `after_turn`): the connection that began it, and its answer.
async fn ring_begin(ring: &Ring, id: &str, from: usize, to: usize, after_turn: bool) -> (C, Value) {
    let mut cs = client(ring.hubs[from].clone()).await;
    let mut params = json!({"sessionId": id, "to": {"hub": ring.ids[to], "host": ring.names[to]}});
    if after_turn {
        params["afterTurn"] = json!(true);
    }
    let begin = cs.call("_acpmux/transfer_begin", params).await;
    (cs, begin)
}

/// Finishes the move [`ring_begin`] began: `to` pulls it over the relay (the hub's `op: move`
/// control) and `from` commits it, its copy a tombstone naming `to`.
async fn ring_finish(
    ring: &Ring,
    cs: &mut C,
    begin: &Value,
    id: &str,
    n: usize,
    from: usize,
    to: usize,
) {
    use acpmux::mesh::InMessage;
    use acpmux::server::mesh_relay::ControlHook as _;
    let (hubs, ids, names, root_text, hook) =
        (&ring.hubs, &ring.ids, ring.names, &ring.root_text, &ring.hook);
    let body = json!({"version": 1, "transferId": begin["transferId"], "sessionId": id,
                          "manifest": begin, "folder": {"cwd": root_text}});
    let message: InMessage = serde_json::from_value(json!({
        "messageId": format!("m-ring-{n}"), "kind": "control", "op": "move", "mode": "now",
        "to": {"daemonId": ids[to]},
        "from": {"daemonId": ids[from], "user": "user-1", "host": names[from]},
        "body": body.to_string(),
    }))
    .unwrap();
    let ack = within("the pull over the relay", hook.control(&hubs[to], &message)).await;
    let ack = serde_json::to_value(ack.expect("an answer within the hook's wait")).unwrap();
    assert_eq!(ack["state"], "delivered", "hop {n}: {ack}");
    let moved_to = json!({"host": names[to], "via": "hub", "sessionId": id, "cwd": root_text});
    let committed = cs
        .call(
            "_acpmux/transfer_commit",
            json!({"sessionId": id, "transferId": begin["transferId"], "to": moved_to,
                       "epoch": begin["epoch"]}),
        )
        .await;
    assert_eq!(committed["committed"], true, "hop {n}: {committed}");
}

#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn hub_carrier_a_chat_moved_around_a_ring_comes_home_with_every_turn() {
    let _ = HERMETIC;
    let ring = ring_of_three().await;
    let (hubs, names, root_text) = (&ring.hubs, ring.names, &ring.root_text);

    let mut ca = client(hubs[0].clone()).await;
    let s = ca.call(method::SESSION_NEW, json!({"cwd": root_text, "mcpServers": []})).await;
    let id = s["sessionId"].as_str().unwrap().to_owned();
    let turn = |text: &str| json!({"sessionId": id, "prompt": [{"type": "text", "text": text}]});
    ca.call(method::SESSION_PROMPT, turn("turn on machine A")).await;
    drop(ca);

    // (from, to, the turn run on `to` once the chat is there)
    let hops = [(0, 1, Some("turn on machine B")), (1, 2, Some("turn on machine C")), (2, 0, None)];
    for (n, (from, to, then)) in hops.into_iter().enumerate() {
        let (mut cs, begin) = ring_begin(&ring, &id, from, to, false).await;
        ring_finish(&ring, &mut cs, &begin, &id, n, from, to).await;
        if let Some(text) = then {
            let mut ct = client(hubs[to].clone()).await;
            ct.call(method::SESSION_PROMPT, turn(text)).await;
        }
    }

    let mut ca = client(hubs[0].clone()).await;
    let users = user_texts(&all_events(&mut ca, &id).await);
    let want: Vec<String> = ["turn on machine A", "turn on machine B", "turn on machine C"]
        .iter()
        .map(|t| t.chars().take(16).collect())
        .collect();
    assert_eq!(users, want, "the chat came home to A without the turns run away from it");
    let home_copy = hubs[0].resolve(&id).expect("the chat is on A");
    assert!(home_copy.meta().moved_to.is_none(), "A's copy still names a move away");
    for (i, h) in hubs.iter().enumerate().skip(1) {
        let left = h.resolve(&id).expect("a closed record of the move");
        assert!(left.meta().moved_to.is_some(), "{}: still holds the chat as its own", names[i]);
        assert_eq!(
            left.meta().status,
            acpmux::store::SessionStatus::Closed,
            "{}: copy open",
            names[i]
        );
        // What the hub lists for this machine: its heartbeat rows.
        let rows = h.mesh_rows().await;
        assert!(!rows.iter().any(|r| r.session_id == id), "{} still lists the chat", names[i]);
    }
    let rows = hubs[0].mesh_rows().await;
    assert!(rows.iter().any(|r| r.session_id == id), "A does not list the chat it holds");
    let root = ring.root.clone();
    drop(ring);
    let _ = std::fs::remove_dir_all(&root);
}

/// The mesh hub of [`Ring`]'s three machines, as cmux-platform's is to them: a post for
/// `HOST/SESSION` waits in that host's inbox; a lease not acked within [`RING_LEASE`] comes
/// back; one idempotency key is one message. It keeps every ack.
struct RingMesh {
    names: [&'static str; 3],
    state: std::sync::Mutex<RingState>,
}

#[derive(Default)]
struct RingState {
    waiting: [std::collections::VecDeque<acpmux::mesh::InMessage>; 3],
    leased: Vec<(usize, acpmux::mesh::InMessage, tokio::time::Instant)>,
    keys: BTreeMap<String, String>,
    acks: Vec<(String, acpmux::mesh::Ack)>,
    posts: u64,
}

/// How long [`RingMesh`] waits for an ack before it leases a message again.
const RING_LEASE: Duration = Duration::from_millis(400);

impl RingMesh {
    fn put(&self, at: usize, message: acpmux::mesh::InMessage) {
        self.state.lock().unwrap().waiting[at].push_back(message);
    }
}

/// One machine's connection to [`RingMesh`].
struct RingPort {
    mesh: Arc<RingMesh>,
    me: usize,
}

impl acpmux::mesh::MeshHub for RingPort {
    fn inbox(
        &self,
        wait: Duration,
        max: usize,
    ) -> futures::future::BoxFuture<'_, Result<Vec<acpmux::mesh::InMessage>, acpmux::mesh::HubError>>
    {
        Box::pin(async move {
            let deadline = tokio::time::Instant::now() + wait;
            loop {
                let leased: Vec<_> = {
                    let mut s = self.mesh.state.lock().unwrap();
                    let now = tokio::time::Instant::now();
                    let (back, kept): (Vec<_>, Vec<_>) = std::mem::take(&mut s.leased)
                        .into_iter()
                        .partition(|(at, _, until)| *at == self.me && *until <= now);
                    s.leased = kept;
                    for (_, mut m, _) in back {
                        m.attempt += 1;
                        s.waiting[self.me].push_back(m);
                    }
                    let n = max.min(s.waiting[self.me].len());
                    let out: Vec<_> = s.waiting[self.me].drain(..n).collect();
                    for m in &out {
                        s.leased.push((self.me, m.clone(), now + RING_LEASE));
                    }
                    out
                };
                if !leased.is_empty() || tokio::time::Instant::now() >= deadline {
                    return Ok(leased);
                }
                tokio::time::sleep(Duration::from_millis(50)).await;
            }
        })
    }

    fn ack<'a>(
        &'a self,
        id: &'a str,
        ack: &'a acpmux::mesh::Ack,
    ) -> futures::future::BoxFuture<'a, Result<(), acpmux::mesh::HubError>> {
        Box::pin(async move {
            let mut s = self.mesh.state.lock().unwrap();
            s.leased.retain(|(_, m, _)| m.message_id != id);
            s.acks.push((id.to_owned(), ack.clone()));
            Ok(())
        })
    }

    fn heartbeat<'a>(
        &'a self,
        _beat: &'a acpmux::mesh::Heartbeat,
    ) -> futures::future::BoxFuture<'a, Result<acpmux::mesh::HeartbeatReply, acpmux::mesh::HubError>>
    {
        Box::pin(async move {
            Ok(acpmux::mesh::HeartbeatReply {
                daemon_id: self.mesh.names[self.me].to_owned(),
                ttl_seconds: 90,
                ..Default::default()
            })
        })
    }

    /// Routes by the host the post names (a relay's forward names `HOST/SESSION`).
    fn send<'a>(
        &'a self,
        m: &'a acpmux::mesh::OutMessage,
    ) -> futures::future::BoxFuture<'a, Result<acpmux::mesh::Receipt, acpmux::mesh::HubError>> {
        Box::pin(async move {
            let mut s = self.mesh.state.lock().unwrap();
            let receipt = |id: &str| {
                serde_json::from_value(json!({"messageId": id, "state": "queued"})).unwrap()
            };
            if let Some(id) = s.keys.get(&m.idempotency_key) {
                return Ok(receipt(id));
            }
            let Some(at) = self.mesh.names.iter().position(|n| Some(*n) == m.to.host.as_deref())
            else {
                let mut e = acpmux::mesh::HubError::refused("no such recipient");
                e.code = Some("mesh.unknown_recipient".into());
                return Err(e);
            };
            s.posts += 1;
            let id = format!("msg_fwd_{}", s.posts);
            s.keys.insert(m.idempotency_key.clone(), id.clone());
            let mut from = m.from.clone();
            from.host = Some(self.mesh.names[self.me].to_owned());
            s.waiting[at].push_back(acpmux::mesh::InMessage {
                message_id: id.clone(),
                kind: m.kind,
                op: m.op.clone(),
                mode: m.mode,
                to: acpmux::mesh::Target {
                    session_id: m.to.session_id.clone(),
                    ..Default::default()
                },
                from,
                body: m.body.clone(),
                attempt: 1,
                start_work: None,
                state: Some("queued".into()),
                subject: None,
            });
            Ok(receipt(&id))
        })
    }

    fn receipt<'a>(
        &'a self,
        _id: &'a str,
    ) -> futures::future::BoxFuture<'a, Result<acpmux::mesh::Receipt, acpmux::mesh::HubError>> {
        Box::pin(async { Err(acpmux::mesh::HubError::refused("no receipts here")) })
    }
}

/// Super-highway, Leo's goal "0 lost messages": a chat moved A -> B -> C -> A while another
/// machine's sends to it are in flight gets each of them exactly once. Each hop takes a send
/// queued before its move (`afterTurn`), one that reached the old machine mid-move (its lease
/// brings it back until the move commits), one sent to the old machine after the move (a sender
/// that still read the old row), and one sent to the new machine; and one send the hub leases
/// again after the chat moved on (a lost ack). Before the fix the old machine's relay refused
/// every send for a chat that moved away ("the chat moved to ...") after the hub had taken it,
/// and the text was gone: 191 of the bench ring's 576 sends on 2026-11-28.
#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn hub_carrier_sends_to_a_chat_moving_around_a_ring_arrive_exactly_once() {
    use acpmux::mesh::{InMessage, Kind, Mode, Sender, Target};
    use acpmux::server::mesh_relay::{MeshRelay, RefuseControl, RelayOptions};

    let _ = HERMETIC;
    let ring = ring_of_three().await;
    let mesh = Arc::new(RingMesh { names: ring.names, state: Default::default() });
    let quick = || RelayOptions {
        heartbeat_every: Duration::from_millis(200),
        inbox_wait: Duration::from_millis(300),
        min_poll_gap: Duration::from_millis(50),
        backoff_first: Duration::from_millis(100),
        backoff_cap: Duration::from_millis(400),
        refused_retry: Duration::from_millis(300),
        max_in_flight: 4,
        on_reconnect: None,
        capacity_every: None,
        ..RelayOptions::default()
    };
    let _relays: Vec<_> = (0..3)
        .map(|me| {
            let port = Arc::new(RingPort { mesh: mesh.clone(), me });
            // As the daemon's own start does (`start_configured`): the hub a forward posts to.
            ring.hubs[me].mesh.set(port.clone());
            MeshRelay::start(&ring.hubs[me], port, Arc::new(RefuseControl), quick())
        })
        .collect();

    let mut ca = client(ring.hubs[0].clone()).await;
    let s = ca.call(method::SESSION_NEW, json!({"cwd": ring.root_text, "mcpServers": []})).await;
    let id = s["sessionId"].as_str().unwrap().to_owned();
    drop(ca);

    // Every send: its hub message id and its text, which says where it was sent and when.
    let mut sent: Vec<(String, String)> = Vec::new();
    let send = |sent: &mut Vec<(String, String)>, at: usize, text: String| {
        let message_id = format!("msg_sender_{}", sent.len());
        mesh.put(
            at,
            InMessage {
                message_id: message_id.clone(),
                kind: Kind::Prompt,
                op: None,
                mode: Mode::TurnEnd,
                to: Target { session_id: Some(id.clone()), ..Target::default() },
                // A shell's send (no session, no name): it runs as a prompt, waking the chat.
                from: Sender {
                    host: Some("machine-s".into()),
                    daemon_id: Some("inst_s".into()),
                    ..Sender::default()
                },
                body: text.clone(),
                attempt: 1,
                start_work: None,
                state: Some("queued".into()),
                subject: None,
            },
        );
        sent.push((message_id, text));
    };
    let acked =
        |message_id: &str| mesh.state.lock().unwrap().acks.iter().any(|(m, _)| m == message_id);

    let hops = [(0, 1), (1, 2), (2, 0)];
    for (n, (from, to)) in hops.into_iter().enumerate() {
        let name = |i: usize| ring.names[i].trim_start_matches("machine-").to_uppercase();
        let (old, new) = (name(from), name(to));
        send(&mut sent, from, format!("ringmsg h{n} queued on {old} before the move"));
        let (mut cs, begin) = ring_begin(&ring, &id, from, to, true).await;
        assert!(begin["transferId"].is_string(), "hop {n}: {begin}");
        send(&mut sent, from, format!("ringmsg h{n} reached {old} mid-move"));
        tokio::time::sleep(Duration::from_millis(600)).await;
        ring_finish(&ring, &mut cs, &begin, &id, n, from, to).await;
        send(&mut sent, from, format!("ringmsg h{n} sent to {old} after it left"));
        send(&mut sent, to, format!("ringmsg h{n} sent to {new} where it is"));
        // Every send so far settled before the next move, as a sender's send does.
        let deadline = tokio::time::Instant::now() + Duration::from_secs(30);
        while !sent.iter().all(|(m, _)| acked(m)) {
            assert!(tokio::time::Instant::now() < deadline, "hop {n}: sends never acked");
            tokio::time::sleep(Duration::from_millis(100)).await;
        }
    }
    // The hub leases a send to B again after the chat left it (its first ack was lost).
    let again = mesh.state.lock().unwrap().acks.len();
    let (first_to_b, _) = sent[4].clone();
    let original = InMessage {
        message_id: first_to_b.clone(),
        kind: Kind::Prompt,
        op: None,
        mode: Mode::TurnEnd,
        to: Target { session_id: Some(id.clone()), ..Target::default() },
        from: Sender {
            host: Some("machine-s".into()),
            daemon_id: Some("inst_s".into()),
            ..Sender::default()
        },
        body: sent[4].1.clone(),
        attempt: 2,
        start_work: None,
        state: Some("queued".into()),
        subject: None,
    };
    mesh.put(1, original);
    let deadline = tokio::time::Instant::now() + Duration::from_secs(30);
    loop {
        let s = mesh.state.lock().unwrap();
        let settled =
            s.acks.len() > again && s.waiting.iter().all(|w| w.is_empty()) && s.leased.is_empty();
        drop(s);
        if settled {
            break;
        }
        assert!(tokio::time::Instant::now() < deadline, "the re-lease never settled");
        tokio::time::sleep(Duration::from_millis(100)).await;
    }

    // Every send's text once in the chat, now home on A; none twice.
    let mut ca = client(ring.hubs[0].clone()).await;
    let deadline = tokio::time::Instant::now() + Duration::from_secs(60);
    let (counts, events) = loop {
        let events = all_events(&mut ca, &id).await;
        let users: Vec<String> = events
            .iter()
            .filter(|e| e["kind"] == "user_message")
            .filter_map(|e| e["msg"]["text"].as_str().map(str::to_owned))
            .collect();
        let counts: Vec<(String, usize)> = sent
            .iter()
            .map(|(_, text)| (text.clone(), users.iter().filter(|u| u.contains(text)).count()))
            .collect();
        if counts.iter().all(|(_, c)| *c == 1) || tokio::time::Instant::now() >= deadline {
            break (counts, events);
        }
        tokio::time::sleep(Duration::from_millis(250)).await;
    };
    let acks = mesh.state.lock().unwrap().acks.clone();
    let lost: Vec<_> = counts.iter().filter(|(_, c)| *c == 0).collect();
    let twice: Vec<_> = counts.iter().filter(|(_, c)| *c > 1).collect();
    // Where each lost one is in the chat's log, if anywhere: the records that name its text.
    let found: Vec<_> = lost
        .iter()
        .map(|(text, _)| {
            let kinds: Vec<String> = events
                .iter()
                .filter(|e| e.to_string().contains(text.as_str()))
                .map(|e| e["kind"].as_str().unwrap_or("?").to_owned())
                .collect();
            (text.clone(), kinds)
        })
        .collect();
    assert!(
        lost.is_empty() && twice.is_empty(),
        "lost {lost:?} (in the log as {found:?}), more than once {twice:?}; acks {acks:#?}"
    );
    let refused: Vec<_> = acks
        .iter()
        .filter(|(_, a)| serde_json::to_value(a.state).unwrap() != "delivered")
        .collect();
    assert!(refused.is_empty(), "a send was refused: {refused:#?}");
    let root = ring.root.clone();
    drop(ring);
    let _ = std::fs::remove_dir_all(&root);
}

// ---------------------------------------------------------------------------------------------
// The home-machine model relay (`src/model_relay.rs`, `src/model_relay_forward.rs`): in these
// tests B is the person's home machine (it holds the sign-in) and A is their other machine.
// The provider is a stand-in on loopback; no real sign-in or key is used anywhere.
// ---------------------------------------------------------------------------------------------

/// A stand-in Gemini API on loopback: every request is answered as a streamed turn of `events`
/// server-sent events, `gap` apart, and its head is recorded.
struct StandInGemini {
    address: SocketAddr,
    heads: Arc<std::sync::Mutex<Vec<String>>>,
}

impl StandInGemini {
    async fn start(events: usize, gap: Duration) -> Self {
        let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
        let address = listener.local_addr().unwrap();
        let heads = Arc::new(std::sync::Mutex::new(Vec::new()));
        let seen = heads.clone();
        tokio::spawn(async move {
            while let Ok((mut socket, _)) = listener.accept().await {
                let seen = seen.clone();
                tokio::spawn(async move {
                    let _ = socket.set_nodelay(true);
                    let mut read = Vec::new();
                    let mut chunk = [0u8; 4096];
                    while !read.windows(4).any(|w| w == b"\r\n\r\n") {
                        match socket.read(&mut chunk).await {
                            Ok(n) if n > 0 => read.extend_from_slice(&chunk[..n]),
                            _ => return,
                        }
                    }
                    seen.lock().unwrap().push(String::from_utf8_lossy(&read).to_ascii_lowercase());
                    let head = "HTTP/1.1 200 OK\r\ncontent-type: text/event-stream\r\n\
                                transfer-encoding: chunked\r\nconnection: close\r\n\r\n";
                    if socket.write_all(head.as_bytes()).await.is_err() {
                        return;
                    }
                    for i in 0..events {
                        if i > 0 {
                            tokio::time::sleep(gap).await;
                        }
                        let event = format!(
                            "data: {{\"candidates\":[{{\"content\":{{\"parts\":[{{\"text\":\"word{i} \"}}]}}}}]}}\r\n\r\n"
                        );
                        let framed = format!("{:x}\r\n{event}\r\n", event.len());
                        if socket.write_all(framed.as_bytes()).await.is_err() {
                            return;
                        }
                    }
                    let _ = socket.write_all(b"0\r\n\r\n").await;
                    let _ = socket.shutdown().await;
                });
            }
        });
        Self { address, heads }
    }

    fn heads(&self) -> Vec<String> {
        self.heads.lock().unwrap().clone()
    }
}

/// One streamed Gemini turn as a harness makes it, to `base` (`host:port/prefix`).
struct RelayTurn {
    answer: String,
    first_byte: Duration,
    total: Duration,
}

async fn gemini_turn(address: SocketAddr, prefix: &str) -> RelayTurn {
    let body = r#"{"contents":[{"role":"user","parts":[{"text":"hello"}]}]}"#;
    let request = format!(
        "POST {prefix}/v1beta/models/gemini-stand-in:streamGenerateContent?alt=sse HTTP/1.1\r\n\
         host: {address}\r\nx-goog-api-key: {}\r\ncontent-type: application/json\r\n\
         content-length: {}\r\n\r\n{body}",
        acpmux::model_relay::PLACEHOLDER_KEY,
        body.len()
    );
    let began = std::time::Instant::now();
    let mut socket = tokio::net::TcpStream::connect(address).await.unwrap();
    socket.set_nodelay(true).unwrap();
    socket.write_all(request.as_bytes()).await.unwrap();
    let mut answer = Vec::new();
    let mut first_byte = None;
    let mut chunk = [0u8; 8192];
    loop {
        let n = within("a relayed answer", socket.read(&mut chunk)).await.unwrap();
        if n == 0 {
            break;
        }
        answer.extend_from_slice(&chunk[..n]);
        if first_byte.is_none() && answer.windows(5).any(|w| w == b"data:") {
            first_byte = Some(began.elapsed());
        }
    }
    let total = began.elapsed();
    RelayTurn {
        answer: String::from_utf8_lossy(&answer).into_owned(),
        first_byte: first_byte.unwrap_or(total),
        total,
    }
}

/// B's relay gate: the real same-person rule (`hub_carrier::model_relay::admit`) over `book`, the
/// rows the hub's address book lists as this person's machines, serving from the stand-in home
/// folder `home` to the stand-in provider `upstream`.
struct TestRelayGate {
    book: Vec<(String, String)>,
    home: std::path::PathBuf,
    upstream: String,
}

#[async_trait::async_trait]
impl acpmux::hub_carrier::model_relay::ModelRelayGate for TestRelayGate {
    async fn admit(
        &self,
        from: &str,
    ) -> Result<acpmux::hub_carrier::model_relay::Serving, acpmux::hub_carrier::ServiceRefusal>
    {
        acpmux::hub_carrier::model_relay::admit(true, false, &self.book, from)?;
        let _ = rustls::crypto::ring::default_provider().install_default();
        let upstream = self.upstream.clone();
        Ok(acpmux::hub_carrier::model_relay::Serving {
            home: self.home.clone(),
            var: Arc::new(move |name| (name == "GOOGLE_GEMINI_BASE_URL").then(|| upstream.clone())),
            client: reqwest::Client::builder().no_proxy().build().unwrap(),
        })
    }
}

/// A's way to its home machine B: the real carrier dial, behind a switch that stands for B asleep.
struct FixtureHome {
    a: Arc<HubCarrier>,
    b_key: String,
    asleep: Arc<AtomicBool>,
    wakes: AtomicU64,
}

#[async_trait::async_trait]
impl acpmux::model_relay_forward::HomeDial for FixtureHome {
    fn home(&self) -> String {
        "home-1".to_owned()
    }

    async fn dial(
        &self,
    ) -> Result<Box<dyn acpmux::model_relay_forward::Io>, acpmux::model_relay_forward::DialFailure>
    {
        let fail = |last: bool, reason: &str| acpmux::model_relay_forward::DialFailure {
            last,
            reason: reason.to_owned(),
        };
        if self.asleep.load(Ordering::SeqCst) {
            return Err(fail(false, "machine.unreachable"));
        }
        match self.a.dial_service(&self.b_key, CircuitService::ModelRelay).await {
            Ok(stream) => Ok(Box::new(stream)),
            Err(e) if e.contains("relay.not_same_person") => Err(fail(true, "relay.not_same_person")),
            Err(e) if e.contains("relay.off") => Err(fail(true, "relay.off")),
            Err(_) => Err(fail(false, "machine.unreachable")),
        }
    }

    async fn wake(&self) {
        self.wakes.fetch_add(1, Ordering::SeqCst);
        let asleep = self.asleep.clone();
        tokio::spawn(async move {
            tokio::time::sleep(Duration::from_millis(400)).await;
            asleep.store(false, Ordering::SeqCst);
        });
    }
}

struct RelayFixture {
    kept: KeptFixture,
    gemini: StandInGemini,
    /// A's loopback forward, which its Gemini's base URL points at.
    forward: SocketAddr,
    home: Arc<FixtureHome>,
    _folder: tempfile::TempDir,
}

/// A and B over the in-process relay (A's leg `delay` away each way), B a home machine whose
/// address book lists `book_key` as the person's other machine, with a stand-in sign-in.
async fn relay_fixture(delay: Duration, same_person: bool, gap: Duration) -> RelayFixture {
    let kept = kept_fixture(delay, true, true).await;
    let gemini = StandInGemini::start(5, gap).await;
    let folder = tempfile::tempdir().unwrap();
    std::fs::create_dir_all(folder.path().join(".gemini")).unwrap();
    std::fs::write(
        folder.path().join(".gemini/oauth_creds.json"),
        r#"{"access_token":"stand-in-home-sign-in","expiry_date":99999999999999}"#,
    )
    .unwrap();
    let listed = if same_person { public(&kept.a_key) } else { public(&random_key()) };
    kept.b.set_model_relay_gate(Arc::new(TestRelayGate {
        book: vec![(listed, "work".to_owned())],
        home: folder.path().to_path_buf(),
        upstream: format!("http://{}", gemini.address),
    }));
    let home = Arc::new(FixtureHome {
        a: kept.a.clone(),
        b_key: kept.b_key.clone(),
        asleep: Arc::new(AtomicBool::new(false)),
        wakes: AtomicU64::new(0),
    });
    let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
    let forward = listener.local_addr().unwrap();
    let bounds = acpmux::model_relay_forward::Bounds {
        wait: Duration::from_secs(10),
        step: Duration::from_millis(100),
    };
    tokio::spawn(acpmux::model_relay_forward::serve(listener, home.clone(), bounds));
    RelayFixture { kept, gemini, forward, home, _folder: folder }
}

/// A streamed Gemini turn on A reaches the provider only from B, with B's sign-in: the
/// placeholder A's harness sent never arrives, and the events come back as they were sent.
#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn model_relay_a_streamed_gemini_turn_goes_out_only_from_the_home_machine() {
    let _ = HERMETIC;
    let fixture = relay_fixture(Duration::ZERO, true, Duration::from_millis(60)).await;
    let turn = gemini_turn(fixture.forward, "/gemini").await;
    assert!(turn.answer.starts_with("HTTP/1.1 200 "), "{}", turn.answer);
    for i in 0..5 {
        assert!(turn.answer.contains(&format!("word{i} ")), "{}", turn.answer);
    }
    // Streamed: the first event came well before the last (4 gaps of 60 ms after it).
    assert!(turn.total - turn.first_byte >= Duration::from_millis(180), "{:?} {:?}", turn.first_byte, turn.total);
    let heads = fixture.gemini.heads();
    assert_eq!(heads.len(), 1, "{heads:?}");
    assert!(heads[0].contains("authorization: bearer stand-in-home-sign-in"), "{heads:?}");
    assert!(heads[0].contains("/v1beta/models/gemini-stand-in:streamgeneratecontent?alt=sse"), "{heads:?}");
    assert!(!heads[0].contains(acpmux::model_relay::PLACEHOLDER_KEY), "{heads:?}");
    assert!(!heads[0].contains("x-goog-api-key"), "{heads:?}");
    assert_eq!(fixture.home.wakes.load(Ordering::SeqCst), 0);
    // It rode the pair's kept circuit as a stream: no circuit of its own.
    assert_eq!(fixture.kept.plain_dials(), 0);
}

/// A machine the home's address book does not list as the same person's is refused by the home
/// itself, on the key the handshake proved: no call reaches the provider, and the harness gets
/// one 503 that says so.
#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn model_relay_another_persons_machine_is_refused_and_nothing_reaches_the_provider() {
    let _ = HERMETIC;
    let fixture = relay_fixture(Duration::ZERO, false, Duration::ZERO).await;
    let direct = fixture.kept.a.dial_service(&fixture.kept.b_key, CircuitService::ModelRelay).await;
    let refusal = direct.err().expect("the home machine admitted another person's machine");
    assert!(refusal.contains("relay.not_same_person"), "{refusal}");
    let turn = gemini_turn(fixture.forward, "/gemini").await;
    assert!(turn.answer.starts_with("HTTP/1.1 503 "), "{}", turn.answer);
    assert!(turn.answer.contains("not one of your own machines"), "{}", turn.answer);
    assert!(fixture.gemini.heads().is_empty());
    assert_eq!(fixture.home.wakes.load(Ordering::SeqCst), 0);
}

/// A home machine that sleeps is woken once and the turn is answered, with no error to the harness.
#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn model_relay_a_sleeping_home_machine_is_woken_and_answers() {
    let _ = HERMETIC;
    let fixture = relay_fixture(Duration::ZERO, true, Duration::ZERO).await;
    fixture.home.asleep.store(true, Ordering::SeqCst);
    let turn = gemini_turn(fixture.forward, "/gemini").await;
    assert!(turn.answer.starts_with("HTTP/1.1 200 "), "{}", turn.answer);
    assert!(turn.answer.contains("word4 "), "{}", turn.answer);
    assert_eq!(fixture.home.wakes.load(Ordering::SeqCst), 1);
    assert!(turn.total >= Duration::from_millis(400), "{:?}", turn.total);
    assert_eq!(fixture.gemini.heads().len(), 1);
}

/// The relay's added latency, printed: the same streamed turn straight to the stand-in provider
/// and through the forward, the carrier and the home machine, with A's leg 0 and 20 ms away.
/// `cargo test -p acpmux --features hub-carrier --test hub_carrier model_relay_numbers -- --ignored --nocapture`
#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
#[ignore = "prints numbers"]
async fn model_relay_numbers() {
    let _ = HERMETIC;
    for delay in [Duration::ZERO, Duration::from_millis(20)] {
        let fixture = relay_fixture(delay, true, Duration::from_millis(10)).await;
        let (mut direct_first, mut direct_total) = (Vec::new(), Vec::new());
        let (mut relay_first, mut relay_total) = (Vec::new(), Vec::new());
        for _ in 0..3 {
            gemini_turn(fixture.forward, "/gemini").await;
        }
        for _ in 0..40 {
            let direct = gemini_turn(fixture.gemini.address, "").await;
            direct_first.push(direct.first_byte);
            direct_total.push(direct.total);
            let relayed = gemini_turn(fixture.forward, "/gemini").await;
            assert!(relayed.answer.contains("word4 "), "{}", relayed.answer);
            relay_first.push(relayed.first_byte);
            relay_total.push(relayed.total);
        }
        println!(
            "model relay, link {delay:?} each way, 40 streamed turns (5 events, 10 ms apart): \
             first byte direct p50 {:?} p95 {:?}, relayed p50 {:?} p95 {:?}; \
             total direct p50 {:?} p95 {:?}, relayed p50 {:?} p95 {:?}",
            percentile(&mut direct_first, 0.5),
            percentile(&mut direct_first, 0.95),
            percentile(&mut relay_first, 0.5),
            percentile(&mut relay_first, 0.95),
            percentile(&mut direct_total, 0.5),
            percentile(&mut direct_total, 0.95),
            percentile(&mut relay_total, 0.5),
            percentile(&mut relay_total, 0.95),
        );
    }
}
