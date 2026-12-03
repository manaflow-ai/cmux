#![cfg(acpmux_tests_server)]
// The running turn waits on a FIFO (libc::mkfifo), which Windows has no form of.
#![cfg(unix)]
//! A connection the daemon's own restart closes leaves its ephemeral sessions, turn and all, to
//! the next daemon (`ephemeral.rs` `kept_for_next_daemon`); a client that leaves still purges
//! them. A lane host, 2026-12-01: a self-update restart closed the connections of two `acpmux run
//! --ephemeral` clients mid-turn, the purge recorded a Stop of each turn and ended its agent, and
//! the next daemon neither adopted nor continued them.

use crate::config::{Config, StoreMode};
use crate::rpc::{Message, method};
use crate::server::{Origin, serve_connection_with};
use serde_json::{Value, json};
use std::path::Path;
use std::sync::Arc;
use std::time::{Duration, Instant};
use tokio::sync::mpsc;

fn hub(home: &Path) -> Arc<crate::hub::Hub> {
    let fake = concat!(env!("CARGO_MANIFEST_DIR"), "/tests/fake_agent.py");
    let cfg = json!({"harnesses": {"fake": {"argv": ["python3", fake]}}, "defaultHarness": "fake"});
    let mut cfg: Config = serde_json::from_value(cfg).unwrap();
    cfg.store.mode = StoreMode::Local;
    // The home is the test's own: under a umask that leaves the tempdir group- or world-writable,
    // the store refuses it as a writable ancestor.
    use std::os::unix::fs::PermissionsExt;
    std::fs::set_permissions(home, std::fs::Permissions::from_mode(0o700)).unwrap();
    let store = crate::store::open(&cfg.store, home).unwrap();
    crate::hub::Hub::new(cfg, store)
}

struct Client {
    input: mpsc::Sender<String>,
    outgoing: mpsc::Receiver<String>,
    next: u64,
}

impl Client {
    async fn connect(hub: &Arc<crate::hub::Hub>) -> Self {
        let (input, incoming) = mpsc::channel(64);
        let (output, outgoing) = mpsc::channel(1024);
        tokio::spawn(serve_connection_with(hub.clone(), incoming, output, Origin::Local));
        let mut client = Client { input, outgoing, next: 1 };
        let hello = json!({"protocolVersion": 1, "clientCapabilities": {},
            "clientInfo": {"name": "test", "version": "0"}});
        client.ok(method::INITIALIZE, hello).await;
        client
    }

    async fn send(&mut self, m: &str, params: Value) -> u64 {
        let id = self.next;
        self.next += 1;
        self.input.send(Message::request(id, m, params).to_line()).await.unwrap();
        id
    }

    async fn ok(&mut self, m: &str, params: Value) -> Value {
        let id = self.send(m, params).await;
        let reply = tokio::time::timeout(Duration::from_secs(20), async {
            loop {
                let line = self.outgoing.recv().await.expect("the connection ended");
                let line: Value = serde_json::from_str(&line).unwrap();
                if line["id"] == json!(id) {
                    return line;
                }
            }
        })
        .await
        .expect("the reply within 20 s");
        assert!(reply.get("error").is_none(), "{m}: {reply}");
        reply["result"].clone()
    }
}

async fn until(what: &str, done: impl Fn() -> bool) {
    let deadline = Instant::now() + Duration::from_secs(20);
    while !done() {
        assert!(Instant::now() < deadline, "{what} within 20 s");
        tokio::time::sleep(Duration::from_millis(10)).await;
    }
}

/// An ephemeral session of a new connection, its turn running behind a gate; the gate's writer.
async fn ephemeral_mid_turn(
    hub: &Arc<crate::hub::Hub>,
    work: &Path,
) -> (Client, Arc<crate::hub::Session>, std::fs::File) {
    let gate = work.join("gate");
    let path = std::ffi::CString::new(gate.as_os_str().as_encoded_bytes()).unwrap();
    // SAFETY: the C string is valid and this test owns the new path.
    assert_eq!(unsafe { libc::mkfifo(path.as_ptr(), 0o600) }, 0);
    let writer = std::fs::OpenOptions::new().read(true).write(true).open(&gate).unwrap();
    let mut client = Client::connect(hub).await;
    let made = client
        .ok(
            method::SESSION_NEW,
            json!({"cwd": work, "mcpServers": [], "_meta": {"acpmux": {"ephemeral": true}}}),
        )
        .await;
    let id = made["sessionId"].as_str().unwrap().to_owned();
    let session = hub.resolve(&id).unwrap();
    let prompt = format!("gate: {}", gate.display());
    client
        .send(
            method::SESSION_PROMPT,
            json!({"sessionId": id, "prompt": [{"type": "text", "text": prompt}]}),
        )
        .await;
    until("the turn runs", || session.turn().is_some()).await;
    (client, session, writer)
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn a_restart_that_closes_its_connection_leaves_an_ephemeral_turn_running() {
    let (home, work) = (tempfile::tempdir().unwrap(), tempfile::tempdir().unwrap());
    let hub = hub(home.path());
    let (client, session, gate) = ephemeral_mid_turn(&hub, work.path()).await;
    // The restart begins (agents handed on), then closes the client's connection.
    hub.begin_shutdown();
    drop(client);
    tokio::time::sleep(Duration::from_millis(500)).await;
    assert!(hub.resolve(&session.id).is_ok(), "the restart purged the ephemeral session");
    // A purge would have recorded a Stop of the turn and ended it: no continuation follows that.
    assert!(session.turn().is_some(), "the restart stopped the ephemeral session's turn");
    drop(gate);
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn a_client_that_leaves_still_purges_its_ephemeral_session() {
    let (home, work) = (tempfile::tempdir().unwrap(), tempfile::tempdir().unwrap());
    let hub = hub(home.path());
    let (client, session, gate) = ephemeral_mid_turn(&hub, work.path()).await;
    drop(client);
    until("the purge", || hub.resolve(&session.id).is_err()).await;
    drop(gate);
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn a_shutdown_that_ends_agents_still_purges_its_ephemeral_session() {
    let (home, work) = (tempfile::tempdir().unwrap(), tempfile::tempdir().unwrap());
    let hub = hub(home.path());
    let (client, session, gate) = ephemeral_mid_turn(&hub, work.path()).await;
    hub.end_agents_at_shutdown(Default::default()).unwrap();
    hub.begin_shutdown();
    drop(client);
    until("the purge", || hub.resolve(&session.id).is_err()).await;
    drop(gate);
}
