//! RFD 0181 B7 step 12: the live two-daemon move of `transfer_cli/session_move_manifest_e2e.rs`
//! (#67477), over the team hub instead of ssh. Two real hubs run in this process, each with its
//! own store, a real `cmux-relay` carries the circuit between them, and the hosted control inbox
//! is a stand-in that hands op `move` to the target's real control hook (the harness of
//! `hub_carrier/move_out.rs`). The real `acpmux session move ... --send-env NAME` drives it, with
//! the namespace manifest on (`ACPMUX_SESSION_MANIFEST=1`, set before `main` for this process).
//!
//! - the chat's git checkout arrives through the hub's remote-checkout path: the CLI pushes its
//!   branch, and the target clones it under `~/Projects/checkouts/<owner>-<name>/` from the
//!   remote (`transfer_pull.rs` `named_folder`, `session_move.rs` `WORKTREE_SCRIPT`);
//! - the env ask is answered: the target names the env it lacks (`envLacking`) and, after the
//!   chat landed, asks the source over the circuit for the offered value
//!   (`hub/transfer_secrets.rs`);
//! - `--send-env`'s value is set for the chat's agent there, and it is in none of the hub's
//!   messages, no bytes the relay carried, no file of either machine, not the CLI's output and
//!   not either hub's log;
//! - the source keeps a closed row naming where the chat went;
//! - the port its dev server showed travels too (step 18): the target's `manifestPorts` counts it
//!   recorded, and its start there found it held (`takenAtStart`), counts only, never the port.
//!
//! Leo, 2026-11-25: "Ok well we can't be letting important rfds like that take breaks unless I
//! put in fleet wide pauses, esp when this is stuff that materially improves the app"
#![cfg(unix)]

#[path = "support/daemon_env.rs"]
mod daemon_env;

const SWITCH: (&str, &str) = ("ACPMUX_SESSION_MANIFEST", "1");
// This process runs stand-in agents, with the manifest on for both hubs it runs: the switch is
// read from the process env, so it is set before `main`. `git` makes the chat's checkout.
const HERMETIC: daemon_env::Process =
    daemon_env::Process::stand_in().with_env(&[SWITCH]).tools(&["git"]);

use acpmux::config::{Config, HarnessProfile, PermissionPolicy, StoreMode};
use acpmux::hub::Hub;
use acpmux::hub_carrier::{CarrierAnswer, HubCarrier, Tickets, Timings};
use acpmux::mesh::{
    Ack, Heartbeat, HeartbeatReply, HubError, InMessage, MeshHub, OutMessage, Receipt,
};
use acpmux::mesh_http::MeshControlFrom;
use acpmux::rpc::{Message, method};
use acpmux::server::mesh_relay::{ControlHook, MeshControlHook};
use acpmux::server::serve_connection;
use acpmux::transfer_service::{CarrierDial, ConfiguredTransferGate};
use base64::Engine;
use futures::future::BoxFuture;
use serde_json::{Value, json};
use std::collections::BTreeMap;
use std::net::SocketAddr;
use std::path::{Path, PathBuf};
use std::sync::{Arc, Mutex, Weak};
use std::time::Duration;
use tokio::io::{AsyncReadExt, AsyncWriteExt};
use tokio::sync::mpsc;

/// A name the source's harness profile gives the agent and the target's does not.
const NAME: &str = "MOVE_E2E_TOKEN";
/// The value the person offers from their own shell: never written, sent or logged anywhere.
const SECRET: &str = "e2e-hub-offered-value-5c81d0e4";
const PERSON_KEY: &str = "0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef";
/// The chat's checkout: an owner/name origin (`repo_slug`), which `.gitconfig` maps to a bare
/// repository in the scratch folder, so the push and the clone are real git over no network.
const ORIGIN: &str = "https://github.com/e2e-owner/e2e-repo.git";
const BRANCH: &str = "e2e-move";

/// What crosses a fixture's wire, kept to search for the value.
#[derive(Clone, Default)]
struct Tap(Arc<Mutex<Vec<u8>>>);

impl Tap {
    fn holds(&self, needle: &str) -> bool {
        let seen = self.0.lock().unwrap();
        seen.windows(needle.len()).any(|w| w == needle.as_bytes())
    }
    fn is_empty(&self) -> bool {
        self.0.lock().unwrap().is_empty()
    }
}

impl std::io::Write for Tap {
    fn write(&mut self, buf: &[u8]) -> std::io::Result<usize> {
        self.0.lock().unwrap().extend_from_slice(buf);
        Ok(buf.len())
    }
    fn flush(&mut self) -> std::io::Result<()> {
        Ok(())
    }
}

impl<'a> tracing_subscriber::fmt::MakeWriter<'a> for Tap {
    type Writer = Tap;
    fn make_writer(&'a self) -> Tap {
        self.clone()
    }
}

fn config() -> Config {
    let fake = concat!(env!("CARGO_MANIFEST_DIR"), "/tests/fake_agent.py");
    let profile = HarnessProfile {
        kind: Default::default(),
        argv: vec!["python3".into(), fake.into()],
        env: BTreeMap::from([("FAKE_SESSION_PREFIX".to_owned(), "fake-session-".to_owned())]),
        description: None,
        fallback: None,
        family: None,
        models: vec![],
        model: None,
        effort: None,
        policy: None,
    };
    let mut cfg = Config {
        // The plain stand-in, as #67477 runs it. The chat still runs as `cmux-harness`, so the
        // test seeds the journal its bundle carries (`hub_carrier/move_out.rs` does too).
        harnesses: BTreeMap::from([("fake".to_owned(), profile)]),
        default_harness: Some("fake".into()),
        ..Default::default()
    };
    cfg.store.mode = StoreMode::Local;
    cfg.permission_policy = PermissionPolicy::ApproveAll;
    cfg.web_asking_modes.insert("cmux".into(), vec!["normal".into()]);
    cfg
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
            let line = tokio::time::timeout(Duration::from_secs(30), self.rx.recv())
                .await
                .unwrap_or_else(|_| panic!("{m}: no answer in 30 s"))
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

fn prompt(id: &str, key: &str, text: &str) -> Value {
    json!({"sessionId": id, "prompt": [{"type": "text", "text": text}],
           "_meta": {"acpmux": {"promptId": key}}})
}

/// The agent's replies in a chat's log.
fn replies(events: &[Value]) -> Vec<String> {
    events
        .iter()
        .filter(|e| e["kind"] == "agent_message_chunk")
        .filter_map(|e| e["msg"].pointer("/params/update/content/text").and_then(Value::as_str))
        .map(str::to_owned)
        .collect()
}

/// The env names chat `id`'s manifest asks a move's target about (`manifestEnv.names`), once it
/// names `NAME` (the first start keeps them after its launch), waited for up to 20 s.
async fn manifest_with_env(c: &mut C, id: &str) -> Value {
    let deadline = std::time::Instant::now() + Duration::from_secs(20);
    loop {
        let info = c.call(method::MUX_INFO, json!({"sessionId": id})).await;
        let names = info["manifestEnv"]["names"].clone();
        if names.as_array().is_some_and(|n| n.iter().any(|n| n == NAME)) {
            return names;
        }
        assert!(std::time::Instant::now() < deadline, "the manifest never recorded {NAME}: {info}");
        tokio::time::sleep(Duration::from_millis(100)).await;
    }
}

/// Chat `id`'s `manifestPorts` once it records `n` ports (a preview watch finds the server
/// listening within a few seconds), waited for up to 30 s.
async fn ports_recorded(c: &mut C, id: &str, n: u64) -> Value {
    let deadline = std::time::Instant::now() + Duration::from_secs(30);
    loop {
        let ports =
            c.call(method::MUX_INFO, json!({"sessionId": id})).await["manifestPorts"].clone();
        if ports["recorded"].as_u64() == Some(n) {
            return ports;
        }
        assert!(
            std::time::Instant::now() < deadline,
            "chat {id} never recorded {n} ports: {ports}"
        );
        tokio::time::sleep(Duration::from_millis(200)).await;
    }
}

/// Every file under `root` holding `needle`.
fn files_holding(root: &Path, needle: &[u8]) -> Vec<PathBuf> {
    let mut found = Vec::new();
    let mut stack = vec![root.to_path_buf()];
    while let Some(dir) = stack.pop() {
        let Ok(entries) = std::fs::read_dir(&dir) else { continue };
        for entry in entries.flatten() {
            let path = entry.path();
            let Ok(kind) = entry.file_type() else { continue };
            if kind.is_dir() {
                stack.push(path);
            } else if kind.is_file()
                && std::fs::read(&path).is_ok_and(|b| b.windows(needle.len()).any(|w| w == needle))
            {
                found.push(path);
            }
        }
    }
    found
}

fn git(dir: &Path, args: &[&str]) -> String {
    let out = std::process::Command::new(daemon_env::tool_dir(&["git"]).join("git"))
        .arg("-C")
        .arg(dir)
        .args(args)
        .output()
        .unwrap_or_else(|e| panic!("git {args:?}: {e}"));
    assert!(out.status.success(), "git {args:?}: {}", String::from_utf8_lossy(&out.stderr));
    String::from_utf8_lossy(&out.stdout).trim().to_owned()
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

/// Copies `from` to `to`, keeping every byte in `tap`.
async fn pipe(
    mut from: impl tokio::io::AsyncRead + Unpin,
    mut to: impl tokio::io::AsyncWrite + Unpin,
    mut tap: Tap,
) {
    let mut buf = vec![0u8; 16 * 1024];
    while let Ok(n @ 1..) = from.read(&mut buf).await {
        std::io::Write::write_all(&mut tap, &buf[..n]).unwrap();
        if to.write_all(&buf[..n]).await.is_err() {
            break;
        }
    }
    let _ = to.shutdown().await;
}

/// A TCP passthrough in front of the relay that keeps every byte either way.
async fn sniffing_proxy(target: SocketAddr, tap: Tap) -> u16 {
    let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
    let port = listener.local_addr().unwrap().port();
    tokio::spawn(async move {
        while let Ok((inbound, _)) = listener.accept().await {
            let Ok(outbound) = tokio::net::TcpStream::connect(target).await else { continue };
            let (ri, wi) = inbound.into_split();
            let (ro, wo) = outbound.into_split();
            tokio::spawn(pipe(ri, wo, tap.clone()));
            tokio::spawn(pipe(ro, wi, tap.clone()));
        }
    });
    port
}

// A stand-in for the hosted control inbox (as in `hub_carrier/move_out.rs`): it stamps the
// sender, hands the message to the target's real control hook, and keeps every message and
// answer it carried.
struct Mesh {
    sender: String,
    machines: Arc<BTreeMap<String, (Weak<Hub>, MeshControlHook)>>,
    carried: Tap,
}

impl MeshHub for Mesh {
    fn send<'a>(&'a self, m: &'a OutMessage) -> BoxFuture<'a, Result<Receipt, HubError>> {
        Box::pin(async move {
            m.validate().unwrap();
            let mut carried = self.carried.clone();
            std::io::Write::write_all(&mut carried, serde_json::to_string(m).unwrap().as_bytes())
                .unwrap();
            let (hub, hook) = &self.machines[m.to.daemon_id.as_ref().unwrap()];
            let message: InMessage = serde_json::from_value(json!({
                "messageId": m.idempotency_key, "kind": m.kind, "op": m.op, "mode": m.mode,
                "to": m.to, "from": {"daemonId": self.sender, "user": "user-1"}, "body": m.body,
            }))
            .unwrap();
            let answer = hook.control(&hub.upgrade().unwrap(), &message).await.unwrap();
            let mut receipt = serde_json::to_value(answer).unwrap();
            receipt["messageId"] = json!(m.idempotency_key);
            std::io::Write::write_all(&mut carried, receipt.to_string().as_bytes()).unwrap();
            Ok(serde_json::from_value(receipt).unwrap())
        })
    }

    fn inbox(&self, _: Duration, _: usize) -> BoxFuture<'_, Result<Vec<InMessage>, HubError>> {
        unreachable!("controls are delivered in send")
    }
    fn ack<'a>(&'a self, _: &'a str, _: &'a Ack) -> BoxFuture<'a, Result<(), HubError>> {
        unreachable!("send returns the final answer")
    }
    fn receipt<'a>(&'a self, _: &'a str) -> BoxFuture<'a, Result<Receipt, HubError>> {
        unreachable!("send returns the final receipt")
    }
    fn heartbeat<'a>(
        &'a self,
        _: &'a Heartbeat,
    ) -> BoxFuture<'a, Result<HeartbeatReply, HubError>> {
        unreachable!("the fixture sets the address book")
    }
}

// Each daemon serves on its own relay slot; a connect ticket pins the target's key and names its
// slot, as the platform's carrier endpoint does.
struct MachineTickets {
    relay: String,
    slot: String,
    peers: BTreeMap<String, String>,
}

#[async_trait::async_trait]
impl Tickets for MachineTickets {
    async fn register(&self) -> Result<CarrierAnswer, String> {
        Ok(CarrierAnswer {
            relay: self.relay.clone(),
            slot: self.slot.clone(),
            ticket: "open-register".into(),
            expires_at: 0,
            peer_key: None,
            peers: self.peers.keys().cloned().collect(),
            unread_peers: Vec::new(),
            target_peers: Vec::new(),
            peers_age_s: None,
            peer_name: None,
            peer_host: None,
            peer_services: Default::default(),
            relays: Vec::new(),
            placed: Vec::new(),
            stun: Vec::new(),
        })
    }

    async fn connect(&self, peer: &str) -> Result<CarrierAnswer, String> {
        let slot = self.peers.get(peer).ok_or("machine.not_found")?;
        Ok(CarrierAnswer {
            relay: self.relay.clone(),
            slot: slot.clone(),
            ticket: "open-connect".into(),
            expires_at: 0,
            peer_key: Some(peer.to_owned()),
            peers: Vec::new(),
            unread_peers: Vec::new(),
            target_peers: Vec::new(),
            peers_age_s: None,
            peer_name: None,
            peer_host: None,
            peer_services: Default::default(),
            relays: Vec::new(),
            placed: Vec::new(),
            stun: Vec::new(),
        })
    }
}

struct Machine {
    name: &'static str,
    hub: Arc<Hub>,
    _serving: acpmux::hub_carrier::HubServe,
}

/// The source (`machine-a`, whose harness profile gives the agent `NAME`) and the target
/// (`machine-b`, whose does not), both with `root` as their Web root.
fn machines(relay: &str, root: &Path, state: &Path, carried: &Tap) -> [Machine; 2] {
    let names = ["machine-a", "machine-b"];
    let keys = names.map(|_| random_key());
    let public_keys = keys.each_ref().map(public);
    let unused = std::net::TcpListener::bind("127.0.0.1:0").unwrap().local_addr().unwrap();
    let mut hooks = BTreeMap::new();
    let mut made = Vec::new();
    for (i, name) in names.into_iter().enumerate() {
        let mut cfg = config();
        if i == 0 {
            let profile = cfg.harnesses.get_mut("fake").unwrap();
            profile.env.insert(NAME.into(), "the-sources-own-value".into());
        }
        cfg.web_roots = vec![root.display().to_string()];
        let store = acpmux::store::open(&cfg.store, &state.join(name).join("store")).unwrap();
        let hub = Hub::new(cfg, store);
        let peers: BTreeMap<_, _> = public_keys
            .iter()
            .zip(names)
            .enumerate()
            .filter(|(j, _)| *j != i)
            .map(|(_, (key, name))| (key.clone(), name.to_owned()))
            .collect();
        let tickets =
            MachineTickets { relay: relay.into(), slot: name.into(), peers: peers.clone() };
        let carrier = HubCarrier::new(Arc::new(tickets), keys[i], Timings::default());
        hub.set_mesh_book_machines(peers);
        carrier.set_transfer_gate(Arc::new(ConfiguredTransferGate::new(&hub)));
        hub.hub_carrier.set(carrier.clone());
        hub.set_transfer_dial(Arc::new(CarrierDial::new(&hub)));
        let hook = MeshControlHook::new(
            vec![MeshControlFrom {
                daemon_id: String::new(),
                max_policy: None,
                same_user: true,
                ops: vec!["move".into()],
            }],
            Some(state.join(name).join("ledger")),
        )
        .with_own_user(Arc::new(|| Some("user-1".into())));
        hooks.insert(public_keys[i].clone(), (Arc::downgrade(&hub), hook));
        made.push((public_keys[i].clone(), Machine { name, hub, _serving: carrier.serve(unused) }));
    }
    let hooks = Arc::new(hooks);
    for (key, m) in &made {
        m.hub.mesh.set(Arc::new(Mesh {
            sender: key.clone(),
            machines: hooks.clone(),
            carried: carried.clone(),
        }));
    }
    let mut made = made.into_iter().map(|(_, m)| m);
    [made.next().unwrap(), made.next().unwrap()]
}

/// The chat's folder: a clean checkout of branch `BRANCH` whose origin is `ORIGIN`, which git
/// maps to a bare repository under `bare_root`. Nothing pushed yet: the move's own push makes the
/// branch there. Returns the checkout, its HEAD and the source CLI's global git config.
///
/// The target's clone fetches through this HOME's `.gitconfig` (`insteadOf`). The source's CLI
/// gets a config of its own that rewrites only its push (`pushInsteadOf`): `git remote get-url`
/// applies `insteadOf`, and the CLI must read the origin as the owner/name remote it is
/// (`repo_slug`), as on a person's machine, not as the stand-in's `file://` path.
fn checkout(home: &Path, root: &Path, bare_root: &Path) -> (PathBuf, String, PathBuf) {
    let bare = bare_root.join("e2e-repo.git");
    std::fs::create_dir_all(&bare).unwrap();
    git(&bare, &["init", "-q", "--bare"]);
    let config = |rewrite: &str| {
        format!(
            "[user]\n\tname = e2e\n\temail = e2e@example.invalid\n\
             [url \"file://{}\"]\n\t{rewrite} = {ORIGIN}\n",
            bare.display()
        )
    };
    std::fs::write(home.join(".gitconfig"), config("insteadOf")).unwrap();
    let pushing = bare_root.join("cli.gitconfig");
    std::fs::write(&pushing, config("pushInsteadOf")).unwrap();
    let top = root.join("src").join("e2e-repo");
    std::fs::create_dir_all(&top).unwrap();
    git(&top, &["init", "-q"]);
    git(&top, &["checkout", "-q", "-b", BRANCH]);
    std::fs::write(top.join("notes.txt"), "the chat's own file\n").unwrap();
    git(&top, &["add", "notes.txt"]);
    git(&top, &["commit", "-q", "-m", "the chat's work"]);
    git(&top, &["remote", "add", "origin", ORIGIN]);
    let head = git(&top, &["rev-parse", "HEAD"]);
    (top.canonicalize().unwrap(), head, pushing)
}

#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn a_manifest_chat_moves_over_the_hub_with_its_checkout_env_ask_and_offered_value() {
    // Both hubs' logs, at debug, kept to search for the value.
    let log = Tap::default();
    tracing_subscriber::fmt()
        .with_env_filter(tracing_subscriber::EnvFilter::new(
            "debug,hyper=info,hyper_util=info,h2=info,tungstenite=info,tokio_tungstenite=info",
        ))
        .with_ansi(false)
        .with_writer(log.clone())
        .try_init()
        .expect("this binary's only subscriber");
    let scratch = daemon_env::Scratch::new("hmm");
    let home = dirs::home_dir().unwrap();
    let root = home.join("Projects");
    std::fs::create_dir_all(&root).unwrap();
    let root = root.canonicalize().unwrap();
    let (top, head, pushing) = checkout(&home, &root, &scratch.join("bare"));

    let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
    let address = listener.local_addr().unwrap();
    let relay =
        cmux_relay::Relay::new(cmux_relay::RelayConfig { allow_open: true, ..Default::default() })
            .unwrap();
    let (listener, router) = relay.server_parts(listener);
    tokio::spawn(async move { axum::serve(listener, router).await.unwrap() });
    let wire = Tap::default();
    let port = sniffing_proxy(address, wire.clone()).await;
    let carried = Tap::default();
    let state = scratch.join("state");
    let [a, b] = machines(&format!("relay+ws://127.0.0.1:{port}"), &root, &state, &carried);

    let mut ca = client(a.hub.clone()).await;
    let made = ca.call(method::SESSION_NEW, json!({"cwd": top, "mcpServers": []})).await;
    let id = made["sessionId"].as_str().unwrap().to_owned();
    ca.call(method::SESSION_PROMPT, prompt(&id, "p-hi", "hi")).await;
    // A `cmux-harness` chat's bundle carries its durable journal, which the ACP stand-in never
    // writes: seed it on A, as `hub_carrier/move_out.rs` does.
    let agent = "fake-session-1";
    let sessions = state.join(a.name).join("store").join("sessions");
    std::fs::create_dir_all(sessions.join(agent)).unwrap();
    std::fs::write(sessions.join(agent).join("journal.ndjson"), b"{\"turn\":1}\n").unwrap();
    let header = json!({"type": "session", "id": agent, "cwd": top});
    std::fs::write(sessions.join("e2e.jsonl"), format!("{header}\n")).unwrap();
    let recorded = manifest_with_env(&mut ca, &id).await;
    // The tool settings its manifest holds (`manifestTools`), read on the source before the move.
    let tools = ca.call(method::MUX_INFO, json!({"sessionId": id})).await["manifestTools"].clone();
    assert!(tools.is_object(), "the manifest shows its tool settings: {tools}");
    // Both hubs run in this process, so their derive counts are one (step 14): the first start
    // derived (the before number), and the move and the turn there must add nothing.
    let first =
        ca.call(method::MUX_INFO, json!({"sessionId": id})).await["manifestDerives"].clone();
    assert!(first["toolListing"].as_u64() >= Some(1), "the first start derived: {first}");
    assert!(first["folderRecorded"].as_u64() >= Some(1), "the first start recorded: {first}");
    // Its dev server (step 18): a loopback listener this test holds through the move, as a server
    // the chat started would go on running; the preview records its port in the manifest. Both
    // hubs share this process's count of starts that found a port held, read here as the before.
    let dev = std::net::TcpListener::bind("127.0.0.1:0").unwrap();
    let dev_port = dev.local_addr().unwrap().port();
    let said = format!("dev-server: {} {dev_port}", scratch.join("dev-server.output").display());
    ca.call(method::SESSION_PROMPT, prompt(&id, "p-dev", &said)).await;
    let shown = ports_recorded(&mut ca, &id, 1).await;
    assert!(!shown.to_string().contains(&dev_port.to_string()), "no port number shown: {shown}");
    let held_before = shown["takenAtStart"].as_u64().expect("a count");

    // The person's own shell: no session env, the value in it, this process's HOME, a git config
    // that pushes to the origin's bare repository, and no `wt` on PATH.
    let cli = scratch.join("cli");
    std::fs::create_dir_all(&cli).unwrap();
    let socket = cli.join("a.sock");
    let listener = acpmux::server::bind_unix(&socket).await.unwrap();
    let server = tokio::spawn(acpmux::server::serve_unix(a.hub.clone(), listener));
    let mut command = daemon_env::tokio_command(&cli, daemon_env::Agents::Deny);
    command
        .args(["--json", "session", "move", &id, "--machine", b.name, "--send-env", NAME])
        .env("PATH", daemon_env::bare_path(&["git"]))
        .env("HOME", &home)
        .env("GIT_CONFIG_GLOBAL", &pushing)
        .env("ACPMUX_HOME", &cli)
        .env("ACPMUX_SOCKET", &socket)
        .env(SWITCH.0, SWITCH.1)
        .env(NAME, SECRET)
        .kill_on_drop(true);
    let out = tokio::time::timeout(Duration::from_secs(90), command.output())
        .await
        .expect("session move ended")
        .expect("run session move");
    server.abort();
    let (stdout, stderr) =
        (String::from_utf8_lossy(&out.stdout), String::from_utf8_lossy(&out.stderr));
    assert!(out.status.success(), "stdout={stdout} stderr={stderr}");
    assert!(!stdout.contains(SECRET) && !stderr.contains(SECRET), "the CLI never prints it");
    let receipt: Value = serde_json::from_str(stdout.trim()).expect("a receipt");
    let row = &receipt["moves"][0];
    assert_eq!(row["moved"], true, "{receipt}");
    assert_eq!(row["via"], "hub", "{receipt}");
    // The env ask: the target named what a start there lacks.
    assert_eq!(row["envLacking"], json!([NAME]), "{receipt}");

    // The folder came by the remote-checkout path: the move pushed the branch to origin and the
    // target cloned it (no `wt` here) into a checkout of its own under the Web root.
    let bare = scratch.join("bare").join("e2e-repo.git");
    assert_eq!(git(&bare, &["rev-parse", &format!("refs/heads/{BRANCH}")]), head, "pushed");
    let mut cb = client(b.hub.clone()).await;
    let info = cb.call(method::MUX_INFO, json!({"sessionId": id})).await;
    let there = PathBuf::from(info["cwd"].as_str().unwrap_or_else(|| panic!("{info}")));
    let checkouts = root.join("checkouts").join("e2e-owner-e2e-repo");
    assert!(
        there.parent() == Some(checkouts.as_path())
            && there.file_name().is_some_and(|n| n.to_string_lossy().starts_with(BRANCH)),
        "the target's own clone under {}: {info}",
        checkouts.display()
    );
    assert_ne!(there, top);
    assert_eq!(row["cwd"], there.to_string_lossy().as_ref(), "{receipt}");
    assert_eq!(git(&there, &["rev-parse", "HEAD"]), head);
    assert_eq!(git(&there, &["symbolic-ref", "--short", "HEAD"]), BRANCH);
    assert_eq!(
        std::fs::read_to_string(there.join("notes.txt")).ok().as_deref(),
        Some("the chat's own file\n")
    );
    // The manifest travelled and holds for the folder there (`rebind`): the same env names.
    assert_eq!(info["manifestEnv"]["names"], recorded, "{info}");
    // The same tool settings arrived, for the folder there (step 13).
    let mut expected = tools.clone();
    expected["folder"] = json!(there);
    assert_eq!(info["manifestTools"], expected, "the tool settings came with the chat: {info}");

    // The move put the value nowhere but the agent's env: not the hub's messages, not the
    // relay's bytes, no file of either machine (both homes are this process's HOME; the stores
    // and the CLI's home are in the scratch), and not either hub's log. Checked before the echo
    // below, whose reply is the chat's own words and so lands in its transcript like any other.
    assert!(!carried.is_empty() && !carried.holds(SECRET), "a hub message carried the value");
    assert!(!wire.is_empty() && !wire.holds(SECRET), "the relay carried the value in the clear");
    for dir in [home.as_path(), scratch.path()] {
        let held = files_holding(dir, SECRET.as_bytes());
        assert!(held.is_empty(), "the offered value reached disk: {held:?}");
    }
    assert!(!log.is_empty() && !log.holds(SECRET), "a hub logged the value");

    // The answer came after the chat landed: its agent there has the offered value, not the
    // source's own.
    cb.call(method::SESSION_PROMPT, prompt(&id, "p-env", &format!("env: {NAME}"))).await;
    let said = replies(&all_events(&mut cb, &id).await);
    assert_eq!(said.last().map(String::as_str), Some(&*format!("{NAME}={SECRET}")), "{said:?}");

    // B7's measure: over the move and the turn there, no tool listing derived, no Codex ask and
    // no folder recorded anew, on either hub.
    let after =
        cb.call(method::MUX_INFO, json!({"sessionId": id})).await["manifestDerives"].clone();
    assert_eq!(after, first, "the move or the turn there re-derived setup");

    // The port travelled (step 18): the target counts it recorded, and its start there found it
    // held by the server this test still runs.
    let ports = ports_recorded(&mut cb, &id, 1).await;
    assert_eq!(
        ports["takenAtStart"].as_u64(),
        Some(held_before + 1),
        "the target's start found the port held (before: {held_before}): {ports}"
    );
    assert!(!ports.to_string().contains(&dev_port.to_string()), "no port number shown: {ports}");
    drop(dev);

    // The source keeps a closed row naming where it went.
    let kept = ca.call(method::MUX_INFO, json!({"sessionIds": [id], "row": true})).await;
    let left = &kept["rows"][0];
    assert_eq!(left["status"], "closed", "{kept}");
    assert_eq!(left["movedTo"]["via"], "hub", "{kept}");
    assert_eq!(left["movedTo"]["host"], b.name, "{kept}");
    assert_eq!(left["movedTo"]["cwd"], there.to_string_lossy().as_ref(), "{kept}");

    for m in [&a, &b] {
        eprintln!("{} done", m.name);
    }
}
