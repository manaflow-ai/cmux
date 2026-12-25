#![cfg(target_os = "linux")]
//! What the client's mux bridge costs (the path a remote terminal's output takes on the Mac and in
//! the CLI), over a real daemon session on loopback:
//!
//! - `output`: `MUX_BRIDGE_MB` MB of terminal text as `output` lines of each `MUX_BRIDGE_CHUNKS`
//!   size: MB/s, and the CPU time of the bridge's own thread (the daemon, the stub mux and the app
//!   each have theirs).
//! - `key`: one short request and its one-byte `output`, one at a time on an idle link: what a
//!   key press waits for.
//!
//! Prints one `MUX-BRIDGE {json}` row per run. Run it through
//! `scripts/measure/mux-bridge-output-linux.sh`, on a quiet worker.
use std::collections::BTreeMap;
use std::io::{BufRead, BufReader, Read, Write};
use std::path::{Path, PathBuf};
use std::sync::mpsc;
use std::time::{Duration, Instant};

use base64::Engine as _;
use cmux_remote::connection::{ClientConnection, ClientConnectionConfig, ReconnectPolicy};
use cmux_remote::crypto::{ClientAuthMode, StaticIdentity};
use cmux_remote::daemon::{RemoteDaemon, serve_direct_websocket};
use cmux_remote::identity::AuthDatabase;
use cmux_remote::provider::{ConnectRequest, DirectWebSocketProvider, TransportProvider};
use cmux_remote::service::{EndpointRole, ServiceMultiplexer};
use cmux_remote::services::DaemonServices;
use cmux_remote::session::SessionLimits;
use cmux_remote::workspace::WorkspaceService;
use cmux_remote_protocol::{LanePolicy, SessionId};
use url::Url;
use zeroize::Zeroizing;

const FRAME: usize = 1024 * 1024;
const REQUEST: &[u8] = b"{\"id\":1,\"cmd\":\"snapshot\",\"surface\":3}\n";

fn cpu_ns() -> u64 {
    let stat = std::fs::read_to_string("/proc/thread-self/schedstat").unwrap();
    stat.split_whitespace().next().unwrap().parse().unwrap()
}

fn runtime() -> tokio::runtime::Runtime {
    tokio::runtime::Builder::new_current_thread().enable_all().build().unwrap()
}

/// `total` bytes of build-log-like text as `output` lines of `chunk` bytes, in one buffer.
fn lines(total: usize, chunk: usize) -> (Vec<u8>, usize) {
    let engine = &base64::engine::general_purpose::STANDARD;
    let (mut out, mut offset, mut count, mut n) = (Vec::new(), 0, 0, 0_u64);
    let mut text = Vec::new();
    while offset < total {
        while text.len() < chunk {
            n = n.wrapping_mul(6364136223846793005).wrapping_add(1442695040888963407);
            text.extend_from_slice(
                format!(
                    "\x1b[32m   Compiling\x1b[0m crate-{:x} v0.{}.{} (/work/src/{:x}.rs)\r\n",
                    n >> 40,
                    n >> 60,
                    (n >> 50) & 63,
                    n >> 44
                )
                .as_bytes(),
            );
        }
        let data: Vec<u8> = text.drain(..chunk).collect();
        let line = serde_json::json!({"event": "output", "surface": 3, "generation": 7, "offset": offset, "data": engine.encode(&data)});
        serde_json::to_writer(&mut out, &line).unwrap();
        out.push(b'\n');
        offset += chunk;
        count += 1;
    }
    (out, count)
}

#[derive(Clone, Copy)]
/// What the stub mux does with the app's requests.
enum Mux<'a> {
    /// Writes all of it after the first request.
    Output(&'a [u8]),
    /// Answers each request line with one line.
    Echo(&'a [u8]),
}

struct Offer {
    address: std::net::SocketAddr,
    secret: [u8; 32],
    id: String,
    key: [u8; 32],
}

fn daemon(
    mux: PathBuf,
    state: PathBuf,
    offer: mpsc::Sender<Offer>,
    stop: tokio::sync::oneshot::Receiver<()>,
) {
    tokio::task::LocalSet::new().block_on(&runtime(), async move {
        let auth = AuthDatabase::load_or_create(&state, "bridge-bench", false).unwrap();
        let (daemon, mut accepted) = RemoteDaemon::new(auth.clone(), SessionLimits::default());
        let server = serve_direct_websocket(daemon, "127.0.0.1:0".parse().unwrap(), FRAME, false)
            .await
            .unwrap();
        let invitation = auth.create_invitation(Duration::from_secs(60), Vec::new()).await.unwrap();
        offer
            .send(Offer {
                address: server.local_addr(),
                secret: invitation.secret_bytes().unwrap(),
                id: invitation.id.clone(),
                key: auth.identity().public_key(),
            })
            .unwrap();
        let pending = auth.wait_for_pending(Duration::from_secs(20)).await.unwrap();
        auth.approve(&pending.first().unwrap().invitation_id).await.unwrap();
        let client = accepted.recv().await.unwrap();
        let services = DaemonServices::new(WorkspaceService::new(), Some(mux));
        tokio::task::spawn_local(async move { services.serve_client(client).await });
        let _ = stop.await;
    });
}

/// Runs `app` against a bridge to a daemon whose mux is `mux`: what it returns, and the bridge
/// thread's CPU seconds.
fn session<T>(
    dir: &Path,
    stub: Mux<'_>,
    app: impl FnOnce(std::os::unix::net::UnixStream) -> T,
) -> (T, f64) {
    let (mux, bridge) = (dir.join("m"), dir.join("b"));
    let _ = (std::fs::remove_file(&mux), std::fs::remove_file(&bridge));
    let listener = std::os::unix::net::UnixListener::bind(&mux).unwrap();
    let (offer_tx, offer_rx) = mpsc::channel();
    let (stop_daemon, daemon_stop) = tokio::sync::oneshot::channel();
    let state = dir.join(format!("s{:?}", Instant::now()).replace([' ', '{', '}', ':'], ""));
    std::thread::scope(|scope| {
        scope.spawn(move || {
            let (mut socket, _) = listener.accept().unwrap();
            let mut requests = BufReader::new(socket.try_clone().unwrap());
            let mut request = Vec::new();
            while requests.read_until(b'\n', &mut request).unwrap_or(0) > 0 {
                let (Mux::Output(answer) | Mux::Echo(answer)) = stub;
                if socket.write_all(answer).is_err() {
                    return;
                }
                request.clear();
            }
        });
        scope.spawn(move || daemon(mux, state, offer_tx, daemon_stop));
        let offer = offer_rx.recv().unwrap();
        let (bridge_ready, ready) = mpsc::channel();
        let (stop, stopped) = tokio::sync::oneshot::channel();
        let path = bridge.clone();
        let (cpu_tx, cpu_rx) = mpsc::channel();
        let bridge_thread = std::thread::Builder::new().name("mux-bridge".into());
        let spawned = bridge_thread.spawn_scoped(scope, move || {
            tokio::task::LocalSet::new().block_on(&runtime(), async move {
                let session = SessionId([0xa7; 16]);
                let group = DirectWebSocketProvider::new(FRAME)
                    .connect(ConnectRequest {
                        endpoint: Url::parse(&format!("ws://{}/v1/link", offer.address)).unwrap(),
                        session,
                        lane_policy: LanePolicy::Auto,
                        routing: BTreeMap::new(),
                    })
                    .await
                    .unwrap();
                let client = ClientConnection::connect(
                    group,
                    ClientConnectionConfig {
                        sleep: cmux_remote::connection::FarSleep::Untold(
                            "a test machine never pauses",
                        ),
                        identity: StaticIdentity::generate().unwrap(),
                        expected_daemon: Some(offer.key),
                        auth: ClientAuthMode::Invitation {
                            secret: Zeroizing::new(offer.secret),
                            id: offer.id,
                        },
                        device_name: "bench".into(),
                        session,
                        lane_policy: LanePolicy::Auto,
                        limits: SessionLimits::default(),
                        reconnect: ReconnectPolicy::default(),
                    },
                )
                .await
                .unwrap();
                let multiplexer = ServiceMultiplexer::new(client.clone(), EndpointRole::Client);
                let listener = tokio::net::UnixListener::bind(&path).unwrap();
                let before = cpu_ns();
                bridge_ready.send(()).unwrap();
                cmux_remote::bridge::serve_mux_bridge(multiplexer, &listener, stopped).await;
                cpu_tx.send(cpu_ns() - before).unwrap();
                let _ = tokio::time::timeout(Duration::from_secs(2), client.close()).await;
            });
        });
        spawned.unwrap();
        ready.recv().unwrap();
        let result = app(std::os::unix::net::UnixStream::connect(&bridge).unwrap());
        let _ = stop.send(());
        let cpu = cpu_rx.recv().unwrap() as f64 / 1e9;
        let _ = stop_daemon.send(());
        (result, cpu)
    })
}

/// Seconds until the app has every line.
fn output(mut app: std::os::unix::net::UnixStream, count: usize, length: usize) -> f64 {
    let started = Instant::now();
    app.write_all(REQUEST).unwrap();
    let (mut buffer, mut seen, mut bytes) = (vec![0; 1 << 20], 0, 0);
    while seen < count {
        let size = app.read(&mut buffer).unwrap();
        assert_ne!(size, 0, "the bridge closed after {seen} of {count} lines");
        seen += buffer[..size].iter().filter(|byte| **byte == b'\n').count();
        bytes += size;
    }
    assert_eq!((seen, bytes), (count, length), "every line once, unchanged in length");
    started.elapsed().as_secs_f64()
}

/// Sorted microseconds of `count` requests, each sent after the answer to the one before.
fn keys(mut app: std::os::unix::net::UnixStream, count: usize) -> Vec<f64> {
    let mut answers = BufReader::new(app.try_clone().unwrap());
    let mut answer = Vec::new();
    let mut took: Vec<f64> = (0..count)
        .map(|_| {
            std::thread::sleep(Duration::from_millis(1));
            answer.clear();
            let started = Instant::now();
            app.write_all(REQUEST).unwrap();
            assert!(answers.read_until(b'\n', &mut answer).unwrap() > 0, "the bridge closed");
            started.elapsed().as_secs_f64() * 1e6
        })
        .collect();
    took.sort_by(f64::total_cmp);
    took
}

fn setting(name: &str, default: &str) -> String {
    std::env::var(name).unwrap_or_else(|_| default.into())
}

#[test]
#[ignore = "a measurement: scripts/measure/mux-bridge-output-linux.sh"]
fn mux_bridge_output() {
    let total = setting("MUX_BRIDGE_MB", "50").parse::<usize>().unwrap() * 1_000_000;
    let dir = tempfile::tempdir().unwrap();
    for chunk in setting("MUX_BRIDGE_CHUNKS", "200,4096").split(',') {
        let chunk: usize = chunk.parse().unwrap();
        let (data, count) = lines(total, chunk);
        let (wall, cpu) =
            session(dir.path(), Mux::Output(&data), |app| output(app, count, data.len()));
        println!(
            "MUX-BRIDGE {}",
            serde_json::json!({
                "part": "output", "chunk": chunk, "lines": count, "wall_s": wall,
                "mb_s": total as f64 / 1e6 / wall, "bridge_cpu_s": cpu,
                "bridge_cpu_us_per_line": cpu * 1e6 / count as f64,
            })
        );
    }
    let count: usize = setting("MUX_BRIDGE_KEYS", "2000").parse().unwrap();
    if count > 0 {
        let (answer, _) = lines(1, 1);
        let (took, cpu) = session(dir.path(), Mux::Echo(&answer), |app| keys(app, count));
        println!(
            "MUX-BRIDGE {}",
            serde_json::json!({
                "part": "key", "keys": count, "p50_us": took[count / 2], "p95_us": took[count * 95 / 100],
                "p99_us": took[count * 99 / 100], "bridge_cpu_us_per_key": cpu * 1e6 / count as f64,
            })
        );
    }
}
