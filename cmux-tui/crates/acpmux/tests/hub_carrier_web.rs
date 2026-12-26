//! The person's own browser on a machine's hub carrier (`src/hub_carrier_web.rs`), over cmux's
//! native relay in process: what lets it in, everything it is refused, and what ends it.
//!
//! The browser here is the wire a web page speaks, written out record by record: a relay circuit,
//! cmux-remote's Noise XX client pinned to the machine's key, one service hello, then raw bytes.
#![cfg(unix)]

use std::collections::BTreeMap;
use std::path::PathBuf;
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{Arc, Mutex};
use std::time::{Duration, Instant};

use acpmux::hub_carrier::web::{WebSessionGate, WebTimings};
use acpmux::hub_carrier::{CarrierAnswer, HubCarrier, HubServe, ServiceRefusal, Tickets, Timings};
use base64::Engine;
use bytes::Bytes;
use cmux_remote::crypto::{
    ClientAuthMode, ClientHandshake, ConnectionAttemptId, SecureLink, StaticIdentity,
    initiate_secure_link,
};
use cmux_remote::link::FrameLink;
use cmux_remote::provider::{
    ConnectRequest, LinkRequest, RelayClientConfig, RelayCredentialSource, RelayProvider,
    TransportProvider,
};
use cmux_remote_protocol::{Lane, LanePolicy, SessionId};
use serde_json::{Value, json};
use tokio::io::{AsyncBufReadExt, AsyncWriteExt};

const SESSION: &[u8] = b"\0cmux-circuit/1\n{\"service\":\"cmux-tui\",\"target\":\"session\"}";
const SLOT: &str = "own-machine-slot";
const WAIT: Duration = Duration::from_secs(20);

fn key() -> [u8; 32] {
    let mut key = [0u8; 32];
    getrandom::fill(&mut key).unwrap();
    key
}

fn public(key: &[u8; 32]) -> String {
    let public = StaticIdentity::from_private(*key).public_key();
    base64::engine::general_purpose::STANDARD.encode(public)
}

/// The platform, as this machine asks it: a Register answer whose lists the test changes, and
/// which it can take down.
struct Platform {
    relay: String,
    peers: Mutex<Vec<String>>,
    /// None: a platform that says nothing of browsers.
    web_peers: Mutex<Option<Vec<String>>>,
    down: AtomicBool,
}

#[async_trait::async_trait]
impl Tickets for Platform {
    async fn register(&self) -> Result<CarrierAnswer, String> {
        if self.down.load(Ordering::SeqCst) {
            return Err("the platform is down".into());
        }
        let mut answer = json!({
            "relay": self.relay, "slot": SLOT, "ticket": "open-register",
            "peers": *self.peers.lock().unwrap(),
        });
        if let Some(browsers) = &*self.web_peers.lock().unwrap() {
            answer["web_peers"] = json!(browsers);
        }
        serde_json::from_value(answer).map_err(|e| e.to_string())
    }

    async fn connect(&self, _peer: &str) -> Result<CarrierAnswer, String> {
        Err("this machine dials nobody here".into())
    }
}

struct Gate {
    granted: AtomicBool,
    socket: PathBuf,
}

#[async_trait::async_trait]
impl WebSessionGate for Gate {
    async fn admit(&self) -> Result<PathBuf, ServiceRefusal> {
        let user = Some("user-1");
        let state = if self.granted.load(Ordering::SeqCst) { "granted" } else { "none" };
        let consent =
            json!({"consent": {"signedInBrowsers": state, "signedInBrowsersUser": "user-1"}});
        acpmux::web_session_service::decide(&consent, user).map(|()| self.socket.clone())
    }

    async fn allowed(&self) -> bool {
        self.granted.load(Ordering::SeqCst)
    }
}

/// How the stand-in session daemon answers the remote mark.
#[derive(Clone, Copy)]
enum Daemon {
    Marks,
    /// It refuses the command.
    Refuses,
    /// It answers as it answers the app.
    TreatsAsTheApp,
}

struct Mac {
    platform: Arc<Platform>,
    gate: Arc<Gate>,
    /// Every line the session daemon got.
    session: Arc<Mutex<Vec<String>>>,
    /// Connections the acpmux listener took.
    listener: Arc<Mutex<usize>>,
    key: [u8; 32],
    browser: [u8; 32],
    _serving: HubServe,
    _dir: tempfile::TempDir,
}

async fn mac(daemon: Daemon, timings: WebTimings) -> Mac {
    let relay_listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
    let relay = format!("relay+ws://{}", relay_listener.local_addr().unwrap());
    let config = cmux_relay::RelayConfig { allow_open: true, ..Default::default() };
    let (relay_listener, router) =
        cmux_relay::Relay::new(config).unwrap().server_parts(relay_listener);
    tokio::spawn(async move {
        let _ = axum::serve(relay_listener, router).await;
    });

    let dir = tempfile::tempdir().unwrap();
    let socket = dir.path().join("tui.sock");
    let unix = tokio::net::UnixListener::bind(&socket).unwrap();
    let session: Arc<Mutex<Vec<String>>> = Arc::default();
    let heard = session.clone();
    tokio::spawn(async move {
        while let Ok((stream, _)) = unix.accept().await {
            tokio::spawn(session_daemon(stream, heard.clone(), daemon));
        }
    });

    let web = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
    let websocket = web.local_addr().unwrap();
    let listener: Arc<Mutex<usize>> = Arc::default();
    let taken = listener.clone();
    tokio::spawn(async move {
        while web.accept().await.is_ok() {
            *taken.lock().unwrap() += 1;
        }
    });

    let (own, browser) = (key(), key());
    let platform = Arc::new(Platform {
        relay,
        peers: Mutex::default(),
        web_peers: Mutex::new(Some(vec![public(&browser)])),
        down: AtomicBool::new(false),
    });
    let fast = Timings { handshake: Duration::from_secs(5), ..Timings::default() };
    let carrier = HubCarrier::new(platform.clone(), own, fast);
    let gate = Arc::new(Gate { granted: AtomicBool::new(true), socket });
    carrier.set_web_session_gate(gate.clone(), timings);
    let serving = carrier.serve(websocket);
    Mac { platform, gate, session, listener, key: own, browser, _serving: serving, _dir: dir }
}

async fn session_daemon(
    stream: tokio::net::UnixStream,
    heard: Arc<Mutex<Vec<String>>>,
    daemon: Daemon,
) {
    let (read, mut write) = stream.into_split();
    let mut lines = tokio::io::BufReader::new(read).lines();
    while let Ok(Some(line)) = lines.next_line().await {
        heard.lock().unwrap().push(line.clone());
        let id = serde_json::from_str::<Value>(&line).ok().map(|v| v["id"].clone());
        let answer = match (id, daemon) {
            (Some(id), Daemon::Marks) => json!({"id": id, "ok": true, "data": {}}).to_string(),
            (Some(id), Daemon::Refuses) => json!({"id": id, "ok": false}).to_string(),
            (Some(id), Daemon::TreatsAsTheApp) => {
                json!({"id": id, "ok": true, "data": {"acpmux_socket": null}}).to_string()
            }
            (None, _) => format!("tui: {line}"),
        };
        if write.write_all(format!("{answer}\n").as_bytes()).await.is_err() {
            return;
        }
    }
}

impl Mac {
    /// A circuit from `browser` with the handshake done, or the machine's refusal of its key.
    /// The machine may still be registering its slot, so a relay's refusal is tried again.
    async fn open(&self, browser: &[u8; 32]) -> Result<SecureLink, String> {
        let deadline = Instant::now() + WAIT;
        loop {
            match self.circuit().await {
                Ok(link) => {
                    let handshake = ClientHandshake {
                        identity: StaticIdentity::from_private(*browser),
                        expected_daemon: Some(StaticIdentity::from_private(self.key).public_key()),
                        auth: ClientAuthMode::Enrolled,
                        device_name: "Browser".into(),
                        session: SessionId([1; 16]),
                        lane: Lane::Control,
                        lanes: vec![Lane::Control],
                        generation: 0,
                        connection_attempt: ConnectionAttemptId([2; 16]),
                        resume: BTreeMap::new(),
                        daemon_takes_ik: false,
                        early: Vec::new(),
                        handshake_timeout: Duration::from_secs(5),
                    };
                    return initiate_secure_link(link, handshake).await.map_err(|e| e.to_string());
                }
                Err(e) => assert!(Instant::now() < deadline, "the machine never served: {e}"),
            }
            tokio::time::sleep(Duration::from_millis(100)).await;
        }
    }

    async fn circuit(&self) -> Result<Box<dyn FrameLink>, String> {
        let config = RelayClientConfig {
            slot: SLOT.into(),
            ticket: String::new(),
            maximum_frame_bytes: 65_535,
            control_timeout: Duration::from_secs(5),
        };
        let credentials =
            RelayCredentialSource::callback(|| async { Ok::<_, String>("open-connect".into()) });
        let provider =
            RelayProvider::with_credentials(config, credentials).map_err(|e| e.to_string())?;
        let group = provider
            .connect(ConnectRequest {
                endpoint: self.platform.relay.parse().unwrap(),
                session: SessionId([1; 16]),
                lane_policy: LanePolicy::Single,
                routing: BTreeMap::new(),
            })
            .await
            .map_err(|e| e.to_string())?;
        let link = group
            .open(LinkRequest { lane: Lane::Control, generation: 0 })
            .await
            .map_err(|e| e.to_string());
        let _ = group.close().await;
        link
    }

    /// The machine's answer to `first` as the browser's first record, and the circuit.
    async fn ask(&self, first: &'static [u8]) -> (Value, SecureLink) {
        let link = self.open(&self.browser).await.expect("the browser's key was refused");
        link.send(Bytes::from_static(first)).await.unwrap();
        let answer = tokio::time::timeout(WAIT, link.receive()).await.unwrap().unwrap().unwrap();
        (serde_json::from_slice(&answer).unwrap(), link)
    }

    /// A live session circuit that has carried a line each way.
    async fn live(&self) -> SecureLink {
        let (answer, link) = self.ask(SESSION).await;
        assert_eq!(answer, json!({"ok": true}));
        link.send(Bytes::from_static(b"ls\n")).await.unwrap();
        let mut got = Vec::new();
        while !got.ends_with(b"\n") {
            let record = tokio::time::timeout(WAIT, link.receive()).await.unwrap().unwrap();
            got.extend_from_slice(&record.expect("the circuit ended"));
        }
        assert_eq!(got, b"tui: ls\n");
        link
    }
}

fn refused(got: Result<SecureLink, String>) {
    let Err(why) = got else { panic!("an unlisted key was let in") };
    assert!(why.contains("not one of this person's machines"), "{why}");
}

/// How long until the far end closed `link`.
async fn ended(link: &SecureLink) -> Duration {
    let started = Instant::now();
    let closed = async { while let Ok(Some(_)) = link.receive().await {} };
    tokio::time::timeout(WAIT, closed).await.expect("the circuit is still live");
    started.elapsed()
}

fn quick() -> WebTimings {
    let ms = Duration::from_millis;
    WebTimings { gate_check: ms(50), ask_every: ms(200), ..WebTimings::default() }
}

#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn an_allowed_browser_reaches_the_session_as_a_remote_device() {
    let mac = mac(Daemon::Marks, quick()).await;
    let _link = mac.live().await;
    let heard = mac.session.lock().unwrap().clone();
    let mark: Value = serde_json::from_str(&heard[0]).unwrap();
    assert_eq!((&mark["cmd"], &mark["remote"]), (&json!("set-client-info"), &json!(true)));
    assert_eq!(heard[1], "ls", "the browser's bytes came first");
    assert_eq!(*mac.listener.lock().unwrap(), 0, "a browser touched the acpmux listener");
}

#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn with_browsers_off_the_session_is_never_reached() {
    let mac = mac(Daemon::Marks, quick()).await;
    mac.gate.granted.store(false, Ordering::SeqCst);
    let (answer, link) = mac.ask(SESSION).await;
    assert_eq!((&answer["ok"], &answer["reason"]), (&json!(false), &json!("consent_required")));
    ended(&link).await;
    assert!(mac.session.lock().unwrap().is_empty());
}

#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn a_browser_reaches_no_other_service() {
    let mac = mac(Daemon::Marks, quick()).await;
    for first in [
        &b"\0cmux-circuit/1\n{\"service\":\"acpmux\"}"[..],
        b"\0cmux-circuit/1\n{\"service\":\"cmux-tui\",\"port\":7681}",
        b"\0cmux-circuit/1\n{\"service\":\"cmux-tui\",\"port\":7681,\"target\":\"resume\"}",
        b"\0cmux-circuit/1\n{\"service\":\"consent\"}",
        b"\0cmux-circuit/1\n{\"service\":\"machine-call\"}",
        b"\0cmux-circuit/1\n{\"service\":\"acpmux-transfer\"}",
        b"\0cmux-circuit/1\n{\"service\":\"lane-gh-broker\"}",
        b"\0cmux-circuit/1\n{\"service\":\"acpmux-iroh-addr\"}",
        b"\0cmux-circuit/1\n{\"service\":\"direct-offer\"}",
        b"\0cmux-circuit/1\n{\"service\":\"echo\"}",
        b"\0cmux-circuit/1\n{\"service\":\"mux\"}",
        b"GET / HTTP/1.1\r\nUpgrade: websocket\r\n\r\n",
    ] {
        let (answer, link) = mac.ask(first).await;
        let shown = String::from_utf8_lossy(first);
        assert_eq!(answer["reason"], "service.unknown", "{shown}");
        ended(&link).await;
    }
    assert!(mac.session.lock().unwrap().is_empty());
    assert_eq!(*mac.listener.lock().unwrap(), 0);
}

/// A teammate, another person, a revoked browser and a made-up key are one thing to the machine:
/// a key its platform answer does not name.
#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn a_key_the_platform_does_not_name_fails_the_handshake() {
    let mac = mac(Daemon::Marks, quick()).await;
    refused(mac.open(&key()).await);
    // The platform's setting is off: its answer has no list, and today's behaviour is unchanged.
    *mac.platform.web_peers.lock().unwrap() = None;
    let mac = Mac { browser: key(), ..mac };
    refused(mac.open(&mac.browser).await);
    assert!(mac.session.lock().unwrap().is_empty());
}

#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn turning_browsers_off_ends_a_live_circuit() {
    let mac = mac(Daemon::Marks, quick()).await;
    let link = mac.live().await;
    mac.gate.granted.store(false, Ordering::SeqCst);
    assert!(ended(&link).await < Duration::from_secs(5));
}

#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn revoking_the_browser_ends_a_live_circuit() {
    let mac = mac(Daemon::Marks, quick()).await;
    let link = mac.live().await;
    *mac.platform.web_peers.lock().unwrap() = Some(Vec::new());
    ended(&link).await;
}

#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn a_circuit_outlives_a_short_platform_outage_and_not_a_long_one() {
    let lapse = Duration::from_secs(3);
    let mac = mac(Daemon::Marks, WebTimings { lapse, ..quick() }).await;
    let link = mac.live().await;
    mac.platform.down.store(true, Ordering::SeqCst);
    let lived = ended(&link).await;
    assert!(lived > Duration::from_secs(1), "ended after {lived:?}");
}

#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn a_session_that_does_not_take_the_remote_mark_is_refused() {
    for daemon in [Daemon::Refuses, Daemon::TreatsAsTheApp] {
        let mac = mac(daemon, quick()).await;
        let (answer, _link) = mac.ask(SESSION).await;
        assert_eq!(answer["reason"], "service.unreachable");
        assert_eq!(mac.session.lock().unwrap().len(), 1, "a browser's byte went through");
    }
}

/// The platform revoked the browser while it had no circuit; the shipped timings.
#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn a_revoked_browser_gets_no_new_circuit() {
    let mac = mac(Daemon::Marks, WebTimings::default()).await;
    drop(mac.live().await);
    *mac.platform.web_peers.lock().unwrap() = Some(Vec::new());
    refused(mac.open(&mac.browser).await);
    // Nor once the last answer is old.
    tokio::time::sleep(Duration::from_secs(6)).await;
    refused(mac.open(&mac.browser).await);
}

/// The platform cannot say whether the browser is still the person's, whatever it said before.
#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn no_answer_from_the_platform_lets_no_browser_in() {
    let mac = mac(Daemon::Marks, WebTimings::default()).await;
    drop(mac.live().await);
    let served = mac.session.lock().unwrap().len();
    mac.platform.down.store(true, Ordering::SeqCst);
    refused(mac.open(&mac.browser).await);
    assert_eq!(mac.session.lock().unwrap().len(), served, "a browser reached the session");
    mac.platform.down.store(false, Ordering::SeqCst);
    drop(mac.live().await);
}

/// One browser holds so many circuits and no more; another is not held up by it.
#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn a_browser_holds_a_few_circuits_at_most() {
    let mac = mac(Daemon::Marks, quick()).await;
    let other = key();
    let browsers = vec![public(&mac.browser), public(&other)];
    *mac.platform.web_peers.lock().unwrap() = Some(browsers);
    let mut held = Vec::new();
    for _ in 0..8 {
        held.push(mac.live().await);
    }
    let (answer, _link) = mac.ask(SESSION).await;
    assert_eq!(answer["reason"], "service.busy", "{answer}");
    let mac = Mac { browser: other, ..mac };
    held.push(mac.live().await);
}
