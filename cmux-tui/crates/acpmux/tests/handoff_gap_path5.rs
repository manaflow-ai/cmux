//! `handoff-gap-path5` (RFD 0082 path 5, cmuxterm-hq docs/rfd/0082-make-before-break-handoffs.md): how
//! long a client on another machine goes without an answer while a new daemon takes the home over
//! (`daemon run --take-over`, as every cmux NIGHTLY install and daemon update starts one), when it
//! reaches the daemon through the hub carrier (`hub_carrier.rs`) rather than the local socket.
//!
//! Today the carrier is not part of the take-over: the old daemon unregisters its relay slot last in
//! its shutdown (`machine_enroll::stop_carrier`), and the new daemon's carrier registers only after
//! the new daemon is up. A client's circuit through the relay ends with the old daemon, and its
//! redials are refused until the new carrier holds the slot again. The phone link rides the same
//! carrier, so this is the Mac half of the phone's reconnect (the phone's own heartbeat and backoff
//! come on top).
//!
//! The setup is a real daemon process joined to an in-process relay (`cmux_relay`, open tickets)
//! through a fake platform that answers `POST /v1/mesh/carrier` as the real one does. A dialer
//! carrier in the test process plays the other machine: it dials the daemon's slot, speaks the
//! acpmux WebSocket over the circuit, says `initialize`, attaches a chat with a live turn
//! (`eventStream`, `afterSeq` after a redial, as the chat pane and the phone do) and asks the cheap
//! `_acpmux/status` read every 10 ms. On a refused dial, a closed circuit or an unanswered read it
//! counts a failure and dials again at once. The daemon carries load meanwhile (agents inside a tool
//! call, idle chats, the watched chat's ticking turn), as on a working Mac.
//!
//! Per take-over: the gap from the last answer of the old daemon to the first of the new one; over
//! the run: failed requests, refused dials, and the watched chat's events lost (in the log, never
//! delivered) or delivered twice. Prints `handoff-gap-path5: ...` and one `HANDOFF_GAP_PATH5 {json}`
//! line, and with `ACPMUX_HANDOFF_GAP_OUT=DIR` writes DIR/handoff-gap-path5.json (schema
//! `acpmux.handoff-gap-path5.v1`), which cmuxterm-hq's duress bench publishes to NOW. It asserts
//! nothing: it is the baseline the path-5 handover (carrier and resume leases in the take-over's
//! snapshot, dial-prove-move) is measured against.
//!
//! `cargo test -p acpmux --release --features hub-carrier --test handoff_gap_path5 -- --nocapture`
#![cfg(unix)]

#[path = "support/daemon_env.rs"]
mod daemon_env;
// Stand-in agents only. The take-over count and the result folder are test-runner knobs.
const HERMETIC: daemon_env::Process = daemon_env::Process::stand_in()
    .keep(&["ACPMUX_HANDOFF_GAP_OUT", "ACPMUX_HANDOFF_GAP_PATH5_TAKE_OVERS"]);

use acpmux::hub_carrier::{CarrierAnswer, HubCarrier, Tickets, Timings};
use futures::{SinkExt, StreamExt};
use serde_json::{Value, json};
use std::io::{BufRead, BufReader};
use std::os::unix::fs::OpenOptionsExt;
use std::path::{Path, PathBuf};
use std::process::{Child, Stdio};
use std::sync::Arc;
use std::sync::atomic::{AtomicBool, AtomicU64, Ordering};
use std::time::{Duration, Instant};
use tokio::io::{AsyncBufReadExt, AsyncWriteExt};
use tokio_tungstenite::tungstenite::Message;
use tokio_tungstenite::tungstenite::client::IntoClientRequest;

const FAKE: &str = concat!(env!("CARGO_MANIFEST_DIR"), "/tests/fake_agent.py");
/// The bearer token of the daemon's WebSocket listener, which the carrier bridges circuits to.
const TOKEN: &str = "handoff-gap-path5";
/// The daemon's relay slot, as the platform names it in both tickets.
const SLOT: &str = "handoff-gap-path5-slot";

const RUNNING: usize = 2;
const IDLE: usize = 8;
const TAKE_OVERS: usize = 20;
const PROBE_EVERY: Duration = Duration::from_millis(10);
/// A read the daemon does not answer in this long counts as failed and the client dials again.
const READ_BOUND: Duration = Duration::from_secs(2);
/// How long a take-over waits for the client to reach the new daemon before the next one starts.
/// Longer than the local socket's: the new carrier registers after the new daemon is up.
const REACH_WITHIN: Duration = Duration::from_secs(30);
/// The watched chat's turn: a word every 100 ms for 10 minutes, past the run, cancelled at its end.
const TICKING: &str = "ticking:6000:100";

// ---- The platform and the relay ----

/// The dialer's tickets: a Connect ticket for the daemon's slot, pinning its node key.
struct DialerTickets {
    relay: String,
    daemon_key: String,
}

#[async_trait::async_trait]
impl Tickets for DialerTickets {
    async fn register(&self) -> Result<CarrierAnswer, String> {
        Err("the dialer serves nothing".into())
    }

    async fn connect(&self, peer: &str) -> Result<CarrierAnswer, String> {
        if peer != self.daemon_key {
            return Err("machine.not_found".into());
        }
        Ok(serde_json::from_value(json!({
            "relay": self.relay, "slot": SLOT, "ticket": "open-connect", "expires_at": 0,
            "peer_key": peer,
        }))
        .unwrap())
    }
}

/// The platform the daemon is joined to: `POST /v1/mesh/carrier` gives a Register ticket for the
/// daemon's slot that lets the dialer in; `{"connects": true}` is refused as an older platform
/// refuses it (the daemon then dials with Connect tickets, which it never needs here); every other
/// hub call is a 404, so the mesh's own loops find nothing to do.
async fn platform(relay: String, dialer_key: String) -> String {
    use axum::routing::post;
    let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
    let addr = listener.local_addr().unwrap();
    let carrier = move |body: axum::Json<Value>| {
        let (relay, dialer_key) = (relay.clone(), dialer_key.clone());
        async move {
            use axum::http::StatusCode;
            if body.get("connects").is_some() {
                return (
                    StatusCode::BAD_REQUEST,
                    axum::Json(json!({"error": "unknown field connects"})),
                );
            }
            if body.get("peer").is_some() {
                return (StatusCode::NOT_FOUND, axum::Json(json!({"error": "machine.not_found"})));
            }
            (
                StatusCode::OK,
                axum::Json(json!({"relay": relay, "slot": SLOT, "ticket": "open-register",
                                  "expires_at": 0, "peers": [dialer_key]})),
            )
        }
    };
    let router = axum::Router::new().route("/v1/mesh/carrier", post(carrier)).fallback(|| async {
        (axum::http::StatusCode::NOT_FOUND, axum::Json(json!({"error": "not_found"})))
    });
    tokio::spawn(async move {
        let _ = axum::serve(listener, router).await;
    });
    format!("http://{addr}")
}

async fn relay() -> String {
    // Under HG5_LOG_INFO the in-process relay's register, replace and slot-offline lines go to
    // stderr, each marked HG5_RELAY.
    if std::env::var_os("HG5_LOG_INFO").is_some() {
        struct Marked;
        impl std::io::Write for Marked {
            fn write(&mut self, b: &[u8]) -> std::io::Result<usize> {
                let text = String::from_utf8_lossy(b);
                for line in text.lines() {
                    eprintln!("HG5_RELAY t={} {line}", hg5_t());
                }
                Ok(b.len())
            }
            fn flush(&mut self) -> std::io::Result<()> {
                Ok(())
            }
        }
        let _ = tracing_subscriber::fmt()
            .with_env_filter(tracing_subscriber::EnvFilter::new("cmux_relay=debug"))
            .with_ansi(false)
            .with_writer(|| Marked)
            .try_init();
    }
    let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
    let addr = listener.local_addr().unwrap();
    let relay = cmux_relay::Relay::new(cmux_relay::RelayConfig {
        allow_open: true,
        ..cmux_relay::RelayConfig::default()
    })
    .unwrap();
    let (listener, router) = relay.server_parts(listener);
    tokio::spawn(async move {
        let _ = axum::serve(listener, router).await;
    });
    format!("relay+ws://{addr}")
}

fn random_key() -> [u8; 32] {
    let mut key = [0u8; 32];
    getrandom::fill(&mut key).unwrap();
    key
}

fn public(key: &[u8; 32]) -> String {
    use base64::Engine;
    let secret = x25519_dalek::StaticSecret::from(*key);
    base64::engine::general_purpose::STANDARD
        .encode(x25519_dalek::PublicKey::from(&secret).as_bytes())
}

// ---- The daemon ----

struct Daemon {
    child: Option<Child>,
    home: PathBuf,
    socket: PathBuf,
}

impl Daemon {
    /// A daemon joined to `platform` with its node key made first, so the dialer can pin it.
    /// Returns it and the node key's public half.
    fn joined(platform: &str) -> (Self, String) {
        // Short: socket paths must stay under the macOS limit.
        let home = std::env::temp_dir().join(format!("amd-hg5-{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&home);
        std::fs::create_dir_all(&home).unwrap();
        {
            use std::os::unix::fs::PermissionsExt;
            std::fs::set_permissions(&home, std::fs::Permissions::from_mode(0o700)).unwrap();
        }
        std::fs::write(
            home.join("config.json"),
            json!({"harnesses": {"fake": {"argv": ["python3", FAKE]}}, "defaultHarness": "fake",
                   "permissionPolicy": "approve-all",
                   "meshRelay": {"url": platform, "credential": "join"}})
            .to_string(),
        )
        .unwrap();
        // The machine join the carrier serves on (`meshRelay.credential: "join"`): its record,
        // as `acpmux machine join` writes it, naming this platform.
        let key = acpmux::cli::mesh_node_key::load_or_create_at(&home).unwrap();
        // The record names the node key its hub knows (`wgPublicKey`, required since the
        // join records it).
        let record = home.join("machine-credential.json");
        std::fs::write(
            &record,
            json!({"credential": "cmm_handoff_gap_path5", "machine_id": "machine_hg5",
                   "team_id": "team_hg5", "name": "hg5", "hub_origin": platform,
                   "last_heartbeat": null, "revoked": false,
                   "wgPublicKey": key.public_key_base64()})
            .to_string(),
        )
        .unwrap();
        {
            use std::os::unix::fs::PermissionsExt;
            std::fs::set_permissions(&record, std::fs::Permissions::from_mode(0o600)).unwrap();
        }
        let socket = home.join("s.sock");
        let mut daemon = Self { child: None, home, socket };
        daemon.start_with(&[]);
        (daemon, key.public_key_base64())
    }

    fn pid(&self) -> u64 {
        self.child.as_ref().unwrap().id() as u64
    }

    fn take_over(&mut self) {
        hg5_flush_refused();
        eprintln!("HG5_TAKEOVER t={}", hg5_t());
        let mut old = self.child.take().expect("a daemon runs");
        self.start_with(&["--take-over"]);
        let status = old.wait().unwrap();
        assert!(status.success(), "the daemon taken over exited badly: {status}");
    }

    fn start_with(&mut self, extra: &[&str]) {
        let mut command = std::process::Command::new(daemon_env::bin());
        daemon_env::apply(&mut command, &self.home, daemon_env::Agents::StandIn, &[]);
        command
            .args(["daemon", "run", "--listen", "127.0.0.1:0", "--token", TOKEN])
            .args([
                "--ready-fd",
                "1",
                "--log",
                if std::env::var_os("HG5_LOG_INFO").is_some() { "info" } else { "warn" },
            ])
            .args(extra)
            .env("ACPMUX_HOME", &self.home)
            .env("ACPMUX_SOCKET", &self.socket)
            .env("ACPMUX_CATALOG_FETCH", "0")
            .env("ACPMUX_LOGIN_ENV", "0")
            .stdin(Stdio::null())
            .stdout(Stdio::piped())
            .stderr(Stdio::inherit());
        let mut child = command.spawn().expect("start daemon");
        let mut stdout = BufReader::new(child.stdout.take().unwrap());
        let mut ready = String::new();
        while stdout.read_line(&mut ready).unwrap() > 0 && !ready.contains("\"ready\":true") {
            ready.clear();
        }
        assert!(ready.contains("\"ready\":true"), "daemon not ready");
        if let Some(bound) = serde_json::from_str::<Value>(&ready)
            .ok()
            .and_then(|v| v["socket"].as_str().map(PathBuf::from))
        {
            self.socket = bound;
        }
        // The daemon logs to stdout: under HG5_LOG_INFO its carrier and stop lines go to stderr.
        if std::env::var_os("HG5_LOG_INFO").is_some() {
            let pid = child.id();
            std::thread::spawn(move || {
                let mut line = String::new();
                let mut seen = 0u32;
                while stdout.read_line(&mut line).unwrap_or(0) > 0 {
                    seen += 1;
                    if seen <= 5
                        || [
                            "carrier", "handing", "handed", "stopp", "watchdog", "relay",
                            "shutting", "regist", "slot", "close", "lease", "exit",
                        ]
                        .iter()
                        .any(|k| line.contains(k))
                    {
                        eprintln!("HG5_LOG t={} pid={pid} {}", hg5_t(), line.trim_end());
                    }
                    line.clear();
                }
            });
        }
        self.child = Some(child);
    }

    async fn rpc(&self) -> Rpc {
        let s = tokio::net::UnixStream::connect(&self.socket).await.expect("daemon socket");
        let (rd, wr) = s.into_split();
        Rpc { lines: tokio::io::BufReader::new(rd).lines(), wr, next: 0 }
    }

    fn events(&self, session: &str) -> Vec<Value> {
        let dir = self.home.join("sessions").join(session).join("events");
        let mut files: Vec<PathBuf> = std::fs::read_dir(&dir)
            .map(|d| d.filter_map(|e| e.ok().map(|e| e.path())).collect())
            .unwrap_or_default();
        files.sort();
        files
            .iter()
            .flat_map(|f| {
                std::fs::read_to_string(f)
                    .unwrap_or_default()
                    .lines()
                    .map(str::to_owned)
                    .collect::<Vec<_>>()
            })
            .filter_map(|l| serde_json::from_str(&l).ok())
            .collect()
    }

    fn wait_event(&self, session: &str, what: &str, pred: impl Fn(&Value) -> bool) {
        let deadline = Instant::now() + Duration::from_secs(30);
        while !self.events(session).iter().any(&pred) {
            assert!(Instant::now() < deadline, "no {what} in the log of {session}");
            std::thread::sleep(Duration::from_millis(50));
        }
    }
}

impl Drop for Daemon {
    fn drop(&mut self) {
        if let Some(mut child) = self.child.take() {
            let _ = child.kill();
            let _ = child.wait();
        }
        if let Ok(dir) = std::fs::read_dir(self.home.join("hosts")) {
            for path in dir.filter_map(|e| e.ok().map(|e| e.path())) {
                if path.extension().and_then(|e| e.to_str()) != Some("json") {
                    continue;
                }
                if let Ok(r) =
                    serde_json::from_slice::<Value>(&std::fs::read(&path).unwrap_or_default())
                {
                    for pid in
                        [r["harness_pid"].as_i64(), r["host_pid"].as_i64()].into_iter().flatten()
                    {
                        // SAFETY: process groups this test's daemon created.
                        unsafe { libc::killpg(pid as i32, libc::SIGKILL) };
                    }
                }
            }
        }
        let stops = std::fs::read_dir(&self.home)
            .map(|d| {
                d.filter_map(|e| e.ok())
                    .filter(|e| e.file_name().to_string_lossy().starts_with("hg5-stop-"))
                    .count()
            })
            .unwrap_or(0);
        eprintln!("HG5_MARKERS stop_files={stops}");
        let _ = std::fs::remove_dir_all(&self.home);
    }
}

/// A local-socket client, for the load and the watched turn.
struct Rpc {
    lines: tokio::io::Lines<tokio::io::BufReader<tokio::net::unix::OwnedReadHalf>>,
    wr: tokio::net::unix::OwnedWriteHalf,
    next: i64,
}

impl Rpc {
    async fn send(&mut self, method: &str, params: Value) -> i64 {
        self.next += 1;
        let line = json!({"jsonrpc": "2.0", "id": self.next, "method": method, "params": params});
        self.wr.write_all(format!("{line}\n").as_bytes()).await.unwrap();
        self.next
    }

    async fn call(&mut self, method: &str, params: Value) -> Value {
        let id = self.send(method, params).await;
        loop {
            let line = tokio::time::timeout(Duration::from_secs(30), self.lines.next_line())
                .await
                .expect("daemon answered in time")
                .unwrap()
                .expect("daemon closed the socket");
            let v: Value = serde_json::from_str(&line).unwrap();
            if v.get("id") == Some(&json!(id)) {
                assert!(v.get("error").is_none(), "{method} failed: {v}");
                return v["result"].clone();
            }
        }
    }
}

fn chunk(e: &Value, text: &str) -> bool {
    e["msg"]["params"]["update"]["sessionUpdate"] == "agent_message_chunk"
        && e["msg"]["params"]["update"]["content"]["text"] == text
}

async fn new_session(daemon: &Daemon) -> String {
    let created =
        daemon.rpc().await.call("session/new", json!({"cwd": daemon.home, "mcpServers": []})).await;
    created["sessionId"].as_str().expect("session id").to_owned()
}

fn make_fifo(path: &Path) {
    let c = std::ffi::CString::new(path.as_os_str().as_encoded_bytes()).unwrap();
    // SAFETY: valid NUL-terminated path.
    assert_eq!(unsafe { libc::mkfifo(c.as_ptr(), 0o600) }, 0);
}

/// The load a take-over carries, as `handoff_gap.rs` gives it: [`RUNNING`] agents inside a tool
/// call, each on its gate, and [`IDLE`] chats with one finished turn.
async fn start_load(daemon: &Daemon) -> (Vec<(String, PathBuf)>, Vec<String>) {
    let mut running = Vec::new();
    let mut clients = Vec::new();
    for i in 0..RUNNING {
        let session = new_session(daemon).await;
        let gate = daemon.home.join(format!("g{i}"));
        make_fifo(&gate);
        let mut client = daemon.rpc().await;
        let text = format!("work-gate: {}", gate.display());
        client
            .send(
                "session/prompt",
                json!({"sessionId": session, "prompt": [{"type": "text", "text": text}]}),
            )
            .await;
        clients.push(client);
        running.push((session, gate));
    }
    for (session, _) in &running {
        daemon.wait_event(session, "the running tool call", |e| e["kind"] == "tool_call");
    }
    drop(clients);
    let mut idle = Vec::new();
    for i in 0..IDLE {
        let session = new_session(daemon).await;
        let text = format!("idle chat {i}");
        daemon
            .rpc()
            .await
            .call(
                "session/prompt",
                json!({"sessionId": session, "prompt": [{"type": "text", "text": text}]}),
            )
            .await;
        idle.push(session);
    }
    (running, idle)
}

fn release_load(running: &[(String, PathBuf)]) {
    for (_, gate) in running {
        if let Ok(mut writer) =
            std::fs::OpenOptions::new().write(true).custom_flags(libc::O_NONBLOCK).open(gate)
        {
            let _ = std::io::Write::write_all(&mut writer, b"go");
        }
    }
}

/// The client that started the watched turn, on the local socket: its `session/prompt` open.
async fn hold_prompt(socket: PathBuf, session: String) {
    let s = tokio::net::UnixStream::connect(&socket).await.expect("dial for the prompt");
    let (rd, wr) = s.into_split();
    let mut conn = Rpc { lines: tokio::io::BufReader::new(rd).lines(), wr, next: 0 };
    conn.call("initialize", json!({"protocolVersion": 1})).await;
    conn.send(
        "session/prompt",
        json!({"sessionId": session, "prompt": [{"type": "text", "text": TICKING}]}),
    )
    .await;
    while let Ok(Some(_)) = conn.lines.next_line().await {}
}

// ---- The client on the other machine ----

type Ws = tokio_tungstenite::WebSocketStream<acpmux::hub_carrier::HubStream>;

/// One answer: when it came and which daemon (pid) gave it.
type Answer = (Instant, u64);

/// Refusals since the last take-over: (first ms, last ms, count, kind and reason of the first).
static HG5_REFUSED: std::sync::Mutex<Option<(u128, u128, u32, String)>> =
    std::sync::Mutex::new(None);

fn hg5_refused(kind: &str, why: &str) {
    let t = hg5_t();
    let mut r = HG5_REFUSED.lock().unwrap();
    match r.as_mut() {
        Some(r) => {
            r.1 = t;
            r.2 += 1;
        }
        None => {
            *r = Some((t, t, 1, format!("{kind} {}", why.chars().take(120).collect::<String>())))
        }
    }
}

/// One line per take-over: how many dials were refused, from when to when, and why.
fn hg5_flush_refused() {
    if let Some((first, last, n, why)) = HG5_REFUSED.lock().unwrap().take() {
        eprintln!("HG5_REFUSED n={n} first_t={first} last_t={last} first_why={why}");
    }
}

fn hg5_t() -> u128 {
    static START: std::sync::OnceLock<Instant> = std::sync::OnceLock::new();
    START.get_or_init(Instant::now).elapsed().as_millis()
}

#[derive(Default)]
struct Seen {
    answers: Vec<Answer>,
    /// Requests that went unanswered (the circuit ended, or no answer in [`READ_BOUND`]).
    failed: u64,
    /// Dials the carrier refused or that reached no WebSocket.
    refused: u64,
    redials: u64,
    /// The `seq` of each record of the watched chat delivered (a page's or live), in order.
    seqs: Vec<u64>,
}

struct Conn {
    ws: Ws,
    next: i64,
}

/// One request on `conn`, noting the watched chat's events read meanwhile; its result, `None` when
/// the circuit broke, the read went unanswered or the daemon answered an error.
async fn ask(
    conn: &mut Conn,
    method: &str,
    params: Value,
    session: &str,
    seqs: &mut Vec<u64>,
) -> Option<Value> {
    conn.next += 1;
    let id = conn.next;
    let msg = json!({"jsonrpc": "2.0", "id": id, "method": method, "params": params});
    tokio::time::timeout(READ_BOUND, conn.ws.send(Message::text(msg.to_string())))
        .await
        .ok()?
        .ok()?;
    let read = async {
        loop {
            let text = match conn.ws.next().await? {
                Ok(Message::Text(t)) => t.to_string(),
                Ok(Message::Binary(b)) => String::from_utf8_lossy(&b).into_owned(),
                Ok(Message::Close(_)) | Err(_) => return None,
                Ok(_) => continue,
            };
            for line in text.lines().filter(|l| !l.trim().is_empty()) {
                let Ok(v) = serde_json::from_str::<Value>(line) else { continue };
                if v.get("id") == Some(&json!(id)) {
                    return v.get("result").cloned();
                }
                if v["method"] == "_acpmux/event"
                    && v["params"]["sessionId"] == session
                    && let Some(seq) = v["params"]["seq"].as_u64()
                {
                    seqs.push(seq);
                }
            }
        }
    };
    tokio::time::timeout(READ_BOUND, read).await.ok()?
}

/// Dials the daemon's slot through the relay, opens the WebSocket, says `initialize` and attaches
/// `session` with its event stream (after the last record held, or the newest few at first).
async fn dial_attached(
    carrier: &HubCarrier,
    daemon_key: &str,
    session: &str,
    seen: &mut Seen,
) -> Option<Conn> {
    let stream = match tokio::time::timeout(READ_BOUND * 5, carrier.dial(daemon_key)).await {
        Ok(Ok(stream)) => stream,
        other => {
            let why = match other {
                Ok(Err(e)) => format!("{e:#}"),
                _ => "timeout".into(),
                Ok(Ok(_)) => unreachable!(),
            };
            hg5_refused("dial", &why);
            seen.refused += 1;
            return None;
        }
    };
    let mut request = "ws://127.0.0.1:9/".into_client_request().unwrap();
    request.headers_mut().insert("authorization", format!("Bearer {TOKEN}").parse().unwrap());
    let ws =
        match tokio::time::timeout(READ_BOUND, tokio_tungstenite::client_async(request, stream))
            .await
        {
            Ok(Ok((ws, _))) => ws,
            other => {
                let why = match other {
                    Ok(Err(e)) => format!("{e}"),
                    _ => "timeout".into(),
                    Ok(Ok(_)) => unreachable!(),
                };
                hg5_refused("ws", &why);
                seen.refused += 1;
                return None;
            }
        };
    let mut conn = Conn { ws, next: 0 };
    ask(&mut conn, "initialize", json!({"protocolVersion": 1}), session, &mut seen.seqs).await?;
    let mut params =
        json!({"sessionId": session, "waitLogs": false, "eventStream": true, "visible": true});
    match seen.seqs.iter().max() {
        Some(last) => params["afterSeq"] = json!(last),
        None => params["limit"] = json!(20),
    }
    let page = ask(&mut conn, "_acpmux/attach", params, session, &mut seen.seqs).await?;
    for e in page["events"].as_array().into_iter().flatten() {
        if let Some(seq) = e["seq"].as_u64() {
            seen.seqs.push(seq);
        }
    }
    Some(conn)
}

async fn carrier_probe(
    carrier: Arc<HubCarrier>,
    daemon_key: String,
    session: String,
    stop: Arc<AtomicBool>,
    heard: Arc<AtomicU64>,
) -> Seen {
    let mut seen = Seen::default();
    let mut conn: Option<Conn> = None;
    let mut first = true;
    while !stop.load(Ordering::Relaxed) {
        if conn.is_none() {
            conn = dial_attached(&carrier, &daemon_key, &session, &mut seen).await;
            match conn {
                Some(_) if !first => seen.redials += 1,
                Some(_) => first = false,
                None => {
                    seen.failed += 1;
                    tokio::time::sleep(PROBE_EVERY).await;
                    continue;
                }
            }
        }
        let c = conn.as_mut().expect("dialed");
        match ask(c, "_acpmux/status", json!({}), &session, &mut seen.seqs).await {
            Some(result) => {
                if let Some(pid) = result["pid"].as_u64() {
                    seen.answers.push((Instant::now(), pid));
                    heard.store(pid, Ordering::Relaxed);
                }
            }
            None => {
                seen.failed += 1;
                conn = None;
            }
        }
        tokio::time::sleep(PROBE_EVERY).await;
    }
    seen
}

async fn reached(heard: &AtomicU64, pid: u64) -> bool {
    let deadline = Instant::now() + REACH_WITHIN;
    while heard.load(Ordering::Relaxed) != pid && Instant::now() < deadline {
        tokio::time::sleep(PROBE_EVERY).await;
    }
    heard.load(Ordering::Relaxed) == pid
}

fn gap_ms(answers: &[Answer], old: u64, new: u64) -> Option<u128> {
    let last_old = answers.iter().rev().find(|(_, pid)| *pid == old)?.0;
    let first_new = answers.iter().find(|(_, pid)| *pid == new)?.0;
    Some(first_new.saturating_duration_since(last_old).as_millis())
}

fn percentile(sorted: &[u128], p: usize) -> u128 {
    sorted[((sorted.len() * p).div_ceil(100)).saturating_sub(1).min(sorted.len() - 1)]
}

#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn handoff_gap_path5_through_the_hub_carrier_across_take_overs_under_load() {
    let _ = HERMETIC;
    let take_overs = std::env::var("ACPMUX_HANDOFF_GAP_PATH5_TAKE_OVERS")
        .ok()
        .and_then(|n| n.parse().ok())
        .unwrap_or(TAKE_OVERS);
    let relay = relay().await;
    let dialer_key = random_key();
    let platform = platform(relay.clone(), public(&dialer_key)).await;
    let (mut daemon, daemon_key) = tokio::task::block_in_place(|| Daemon::joined(&platform));
    let timings = Timings {
        control: Duration::from_secs(5),
        handshake: Duration::from_secs(5),
        ..Timings::default()
    };
    let tickets = Arc::new(DialerTickets { relay, daemon_key: daemon_key.clone() });
    let carrier = HubCarrier::new(tickets, dialer_key, timings);

    let (running, idle) = start_load(&daemon).await;
    let watched = new_session(&daemon).await;
    let prompter = tokio::spawn(hold_prompt(daemon.socket.clone(), watched.clone()));
    daemon.wait_event(&watched, "tick3", |e| chunk(e, "tick3 "));

    let stop = Arc::new(AtomicBool::new(false));
    let heard = Arc::new(AtomicU64::new(0));
    let prober = tokio::spawn(carrier_probe(
        carrier.clone(),
        daemon_key.clone(),
        watched.clone(),
        stop.clone(),
        heard.clone(),
    ));
    let mut pids = vec![daemon.pid()];
    // The first registration may take a few seconds (the daemon's carrier starts after it is up).
    let first = reached(&heard, pids[0]).await;
    if !first {
        stop.store(true, Ordering::Relaxed);
        let seen = prober.await.unwrap();
        panic!(
            "the client never reached the daemon through the carrier: failed={} refused={}",
            seen.failed, seen.refused
        );
    }
    tokio::time::sleep(Duration::from_millis(200)).await;

    let mut unreached = 0;
    for n in 0..take_overs {
        tokio::task::block_in_place(|| daemon.take_over());
        let pid = daemon.pid();
        pids.push(pid);
        if !reached(&heard, pid).await {
            unreached += 1;
        }
        tokio::time::sleep(Duration::from_millis(200)).await;
        eprintln!("handoff_gap_path5: take-over {n} done");
    }
    stop.store(true, Ordering::Relaxed);
    let seen = prober.await.unwrap();

    let mut gaps = Vec::new();
    for (n, pair) in pids.windows(2).enumerate() {
        match gap_ms(&seen.answers, pair[0], pair[1]) {
            Some(gap) => {
                eprintln!("handoff_gap_path5: take-over {n}: {gap} ms");
                gaps.push(gap);
            }
            None => eprintln!("handoff_gap_path5: take-over {n}: not heard from both"),
        }
    }
    let mut sorted = gaps.clone();
    sorted.sort_unstable();
    let (p50, p95, max) = if sorted.is_empty() {
        (None, None, None)
    } else {
        (
            Some(percentile(&sorted, 50)),
            Some(percentile(&sorted, 95)),
            Some(sorted[sorted.len() - 1]),
        )
    };

    // Events: every record of the watched chat the log holds between the first and the last the
    // client got must have reached it once.
    let got: std::collections::HashMap<u64, usize> =
        seen.seqs.iter().fold(Default::default(), |mut m, s| {
            *m.entry(*s).or_default() += 1;
            m
        });
    let (lo, hi) = (*got.keys().min().unwrap_or(&0), *got.keys().max().unwrap_or(&0));
    let logged: Vec<u64> = daemon
        .events(&watched)
        .iter()
        .filter_map(|e| e["seq"].as_u64())
        .filter(|s| (lo..=hi).contains(s))
        .collect();
    let lost = logged.iter().filter(|s| !got.contains_key(s)).count();
    let duplicated: usize = got.values().map(|n| n - 1).sum();
    let sessions = running.iter().map(|(s, _)| s).chain(&idle).chain(std::iter::once(&watched));
    let unknown_turns = sessions
        .map(|s| {
            daemon.events(s).iter().filter(|e| e["msg"]["detail"] == "outcome_unknown").count()
        })
        .sum::<usize>();

    let show = |v: Option<u128>| v.map_or("none".to_owned(), |v| v.to_string());
    hg5_flush_refused();
    println!(
        "handoff-gap-path5: p50_ms={} p95_ms={} max_ms={} failed={} refused={} lost_events={lost} \
         dup_events={duplicated} unknown_turns={unknown_turns} unreached={unreached} n={}",
        show(p50),
        show(p95),
        show(max),
        seen.failed,
        seen.refused,
        gaps.len()
    );
    let result = json!({
        "schema": "acpmux.handoff-gap-path5.v1", "path": "hub-carrier-take-over",
        "n": gaps.len(), "take_overs": take_overs, "p50_ms": p50, "p95_ms": p95, "max_ms": max,
        "failed_requests": seen.failed, "refused_connects": seen.refused, "redials": seen.redials,
        "lost_events": lost, "duplicate_events": duplicated, "unknown_turns": unknown_turns,
        "unreached": unreached, "events_seen": seen.seqs.len(), "gaps_ms": gaps,
    });
    println!("HANDOFF_GAP_PATH5 {result}");
    if let Some(dir) = std::env::var_os("ACPMUX_HANDOFF_GAP_OUT") {
        let dir = PathBuf::from(dir);
        std::fs::create_dir_all(&dir).unwrap();
        std::fs::write(
            dir.join("handoff-gap-path5.json"),
            serde_json::to_vec_pretty(&result).unwrap(),
        )
        .unwrap();
    }

    prompter.abort();
    let _ = daemon.rpc().await.send("session/cancel", json!({"sessionId": watched})).await;
    release_load(&running);
}
