#![cfg(unix)]
//! RFD 0164 A6, no dead view, on the mux path (`cmux.protocol/2`, what the iOS
//! app and `cmux carrier dial` speak): how long from a resume to a correct
//! screen when `scale` x [`UNIT_BYTES`] of missed output is queued ahead of
//! the snapshot READY, at 1x, 10x and 100x.
//!
//! A real daemon session on the direct CMXR WebSocket carrier, through a
//! loopback TCP proxy that caps daemon-to-client bytes at
//! [`LINK_BYTES_PER_SECOND`] (one phone link). The daemon's mux socket is a
//! stub: on the app's resume request it writes the missed `output` lines and
//! then the READY whose screen already holds them. The app talks to the
//! client's mux bridge (`serve_mux_bridge`) over a local socket and times the
//! READY's arrival.
//!
//! With `CMUX_REMOTE_SNAPSHOT_RESUME` off the READY rides bulk behind the
//! replay. With it on it rides control and overtakes it, and the client
//! drops the replayed output the READY already holds; the test checks the app
//! sees no output from before the READY's offset after the READY (a correct
//! screen), and prints one `A6 MUX NO-DEAD-VIEW` line per run.

use std::collections::BTreeMap;
use std::net::SocketAddr;
use std::path::Path;
use std::sync::Arc;
use std::time::Duration;

use base64::Engine as _;
use cmux_remote::connection::{
    ClientConnection, ClientConnectionConfig, ReconnectPolicy, RedialBudget,
};
use cmux_remote::crypto::{ClientAuthMode, StaticIdentity};
use cmux_remote::daemon::{RemoteDaemon, serve_direct_websocket};
use cmux_remote::identity::AuthDatabase;
use cmux_remote::provider::{ConnectRequest, DirectWebSocketProvider, TransportProvider};
use cmux_remote::service::{EndpointRole, ServiceMultiplexer};
use cmux_remote::services::DaemonServices;
use cmux_remote::session::SessionLimits;
use cmux_remote::workspace::WorkspaceService;
use cmux_remote_protocol::{LanePolicy, SessionId};
use tempfile::tempdir;
use tokio::io::{AsyncBufReadExt, AsyncReadExt, AsyncWriteExt, BufReader};
use tokio::net::{TcpListener, TcpStream, UnixListener, UnixStream};
use tokio::sync::{Mutex, oneshot};
use tokio::time::Instant;
use url::Url;
use zeroize::Zeroizing;

const MAXIMUM_FRAME_BYTES: usize = 65_535;
/// One unit of missed output, as in `no_dead_view_e2e`.
const UNIT_BYTES: usize = 32 * 1024;
/// Raw terminal bytes per `output` line.
const LINE_BYTES: usize = 4 * 1024;
const SCALES: [usize; 3] = [1, 10, 100];
/// 2 MiB/s (about 17 Mbit/s) daemon to client.
const LINK_BYTES_PER_SECOND: f64 = 2.0 * 1024.0 * 1024.0;
const CHUNK_BYTES: usize = 16 * 1024;
const RUN_TIMEOUT: Duration = Duration::from_secs(60);
const SURFACE: u64 = 3;
const GENERATION: u64 = 1;

/// Loopback TCP to the daemon, daemon-to-client bytes paced at the link rate.
async fn start_link(upstream: SocketAddr) -> (SocketAddr, tokio::task::JoinHandle<()>) {
    let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
    let address = listener.local_addr().unwrap();
    let downlink = Arc::new(Mutex::new(Instant::now()));
    let task = tokio::spawn(async move {
        loop {
            let Ok((downstream, _)) = listener.accept().await else { return };
            tokio::spawn(carry(downstream, upstream, downlink.clone()));
        }
    });
    (address, task)
}

async fn carry(downstream: TcpStream, upstream: SocketAddr, downlink: Arc<Mutex<Instant>>) {
    let Ok(upstream) = TcpStream::connect(upstream).await else { return };
    let _ = downstream.set_nodelay(true);
    let _ = upstream.set_nodelay(true);
    let (mut client_read, mut client_write) = downstream.into_split();
    let (mut daemon_read, mut daemon_write) = upstream.into_split();
    let uplink = async {
        let _ = tokio::io::copy(&mut client_read, &mut daemon_write).await;
    };
    let paced = async {
        let mut buffer = vec![0_u8; CHUNK_BYTES];
        loop {
            let Ok(size) = daemon_read.read(&mut buffer).await else { return };
            if size == 0 {
                return;
            }
            let ready = {
                let mut free = downlink.lock().await;
                let start = (*free).max(Instant::now());
                *free = start + Duration::from_secs_f64(size as f64 / LINK_BYTES_PER_SECOND);
                *free
            };
            tokio::time::sleep_until(ready).await;
            if client_write.write_all(&buffer[..size]).await.is_err() {
                return;
            }
        }
    };
    tokio::select! {
        _ = uplink => {}
        _ = paced => {}
    }
}

/// Incompressible terminal bytes, so the line codec cannot shrink the replay.
fn noise(seed: u64, len: usize) -> Vec<u8> {
    let mut state = seed.wrapping_mul(0x9e37_79b9_7f4a_7c15) | 1;
    (0..len)
        .map(|_| {
            state ^= state << 13;
            state ^= state >> 7;
            state ^= state << 17;
            (state & 0xff) as u8
        })
        .collect()
}

/// The daemon's mux socket: on any request line, the missed output, then the
/// READY at the offset after it.
fn stub_mux(path: &Path, missed_bytes: usize) -> tokio::task::JoinHandle<()> {
    let listener = UnixListener::bind(path).unwrap();
    tokio::spawn(async move {
        let Ok((socket, _)) = listener.accept().await else { return };
        let (reader, mut writer) = socket.into_split();
        let mut reader = BufReader::new(reader);
        let mut request = String::new();
        if reader.read_line(&mut request).await.unwrap_or(0) == 0 {
            return;
        }
        let engine = &base64::engine::general_purpose::STANDARD;
        let mut offset = 0_usize;
        while offset < missed_bytes {
            let data = noise(offset as u64, LINE_BYTES.min(missed_bytes - offset));
            let line = serde_json::json!({
                "event": "output", "surface": SURFACE, "generation": GENERATION,
                "offset": offset, "data": engine.encode(&data),
            });
            offset += data.len();
            let mut bytes = serde_json::to_vec(&line).unwrap();
            bytes.push(b'\n');
            if writer.write_all(&bytes).await.is_err() {
                return;
            }
        }
        let ready = serde_json::json!({
            "event": "snapshot", "surface": SURFACE, "phase": "ready",
            "generation": GENERATION, "offset": offset, "data": "",
        });
        let mut bytes = serde_json::to_vec(&ready).unwrap();
        bytes.push(b'\n');
        let _ = writer.write_all(&bytes).await;
        // Hold the socket open: the session is live.
        let mut sink = Vec::new();
        let _ = reader.read_to_end(&mut sink).await;
    })
}

struct Run {
    scale: usize,
    snapshot_resume: bool,
    ready: Duration,
    output_lines_before_ready: usize,
}

#[tokio::test(flavor = "current_thread")]
async fn mux_screen_is_correct_from_the_ready_before_the_replay_drains() {
    let mut runs = Vec::new();
    for snapshot_resume in [false, true] {
        // SAFETY: this binary's only test, on one thread; both ends read the
        // flag when a mux stream opens, after this.
        unsafe {
            std::env::set_var(
                cmux_remote::client::SNAPSHOT_RESUME_ENV,
                if snapshot_resume { "1" } else { "0" },
            );
        }
        for scale in SCALES {
            let run = tokio::task::LocalSet::new()
                .run_until(tokio::time::timeout(RUN_TIMEOUT, run_once(scale, snapshot_resume)))
                .await
                .unwrap_or_else(|_| panic!("A6 mux run {scale}x flag={snapshot_resume} timed out"));
            println!(
                "A6 MUX NO-DEAD-VIEW scale={}x missed_bytes={} snapshot_resume={} \
                 ready_ms={} output_lines_before_ready={}",
                run.scale,
                run.scale * UNIT_BYTES,
                if run.snapshot_resume { "on" } else { "off" },
                run.ready.as_millis(),
                run.output_lines_before_ready,
            );
            runs.push(run);
        }
    }
    println!("A6 MUX NO-DEAD-VIEW TABLE (resume -> correct screen, ms)");
    println!("| missed output | flag off (READY on bulk) | flag on (READY on control) |");
    println!("|---|---|---|");
    for scale in SCALES {
        let pick = |flag: bool| {
            runs.iter().find(|run| run.scale == scale && run.snapshot_resume == flag).unwrap()
        };
        println!(
            "| {scale}x ({} KiB) | {} | {} |",
            scale * UNIT_BYTES / 1024,
            pick(false).ready.as_millis(),
            pick(true).ready.as_millis(),
        );
    }
}

async fn run_once(scale: usize, snapshot_resume: bool) -> Run {
    let missed_bytes = scale * UNIT_BYTES;
    let sockets = tempdir().unwrap();
    let mux_path = sockets.path().join("mux.sock");
    let bridge_path = sockets.path().join("bridge.sock");
    let stub = stub_mux(&mux_path, missed_bytes);

    let auth_state = tempdir().unwrap();
    let auth =
        AuthDatabase::load_or_create(auth_state.path(), "no-dead-view-mux-e2e", false).unwrap();
    let (daemon, mut accepted) = RemoteDaemon::new(auth.clone(), SessionLimits::default());
    let server =
        serve_direct_websocket(daemon, "127.0.0.1:0".parse().unwrap(), MAXIMUM_FRAME_BYTES, false)
            .await
            .unwrap();
    let (link, link_task) = start_link(server.local_addr()).await;
    let endpoint = Url::parse(&format!("ws://{link}/v1/link")).unwrap();
    let invitation = auth.create_invitation(Duration::from_secs(60), Vec::new()).await.unwrap();
    let approver = tokio::spawn({
        let auth = auth.clone();
        async move {
            let pending = auth.wait_for_pending(Duration::from_secs(5)).await.unwrap();
            auth.approve(&pending.first().unwrap().invitation_id).await.unwrap();
        }
    });
    let provider = DirectWebSocketProvider::new(MAXIMUM_FRAME_BYTES);
    let session = SessionId([0xa7; 16]);
    let group = provider
        .connect(ConnectRequest {
            // struct-literal-ok: no Default (endpoint and session have none); matches the other e2e tests
            endpoint,
            session,
            lane_policy: LanePolicy::Auto,
            routing: BTreeMap::new(),
        })
        .await
        .unwrap();
    let client = ClientConnection::connect(
        group,
        ClientConnectionConfig {
            // struct-literal-ok: no Default (identity, auth have none); matches the other e2e tests
            identity: StaticIdentity::generate().unwrap(),
            expected_daemon: Some(auth.identity().public_key()),
            auth: ClientAuthMode::Invitation {
                secret: Zeroizing::new(invitation.secret_bytes().unwrap()),
                id: invitation.id,
            },
            device_name: "no-dead-view-mux-client".into(),
            session,
            lane_policy: LanePolicy::Auto,
            limits: SessionLimits::default(),
            reconnect: ReconnectPolicy {
                // struct-literal-ok: every timing is set on purpose for the paced-link measurement
                initial_delay: Duration::from_millis(10),
                maximum_delay: Duration::from_millis(50),
                attempt_timeout: Duration::from_secs(5),
                full_jitter: false,
                heartbeat_interval: None,
                heartbeat_timeout: Duration::from_millis(50),
                suspect_after: None,
                maximum_attempts: None,
                maximum_duration: None,
                attempts_per_recovery: 3,
                redial_budget: RedialBudget {
                    capacity: 100_000,
                    refill_interval: Duration::from_millis(1),
                },
            },
        },
    )
    .await
    .unwrap();
    approver.await.unwrap();
    let daemon_client =
        tokio::time::timeout(Duration::from_secs(5), accepted.recv()).await.unwrap().unwrap();
    let services = DaemonServices::new(WorkspaceService::new(), Some(mux_path));
    let service_task = tokio::task::spawn_local({
        let services = services.clone();
        let daemon_client = daemon_client.clone();
        async move { services.serve_client(daemon_client).await }
    });
    let multiplexer = ServiceMultiplexer::new(client.clone(), EndpointRole::Client);
    let bridge_listener = UnixListener::bind(&bridge_path).unwrap();
    let (stop_bridge, bridge_stopped) = oneshot::channel();
    let bridge = tokio::task::spawn_local({
        let multiplexer = multiplexer.clone();
        async move {
            cmux_remote::bridge::serve_mux_bridge(multiplexer, &bridge_listener, bridge_stopped)
                .await;
        }
    });

    let app = UnixStream::connect(&bridge_path).await.unwrap();
    let (app_reader, mut app_writer) = app.into_split();
    let mut app_reader = BufReader::new(app_reader);
    let started = Instant::now();
    app_writer.write_all(b"{\"id\":1,\"cmd\":\"snapshot\",\"surface\":3}\n").await.unwrap();
    let mut line = Vec::new();
    let mut output_lines_before_ready = 0;
    let ready = loop {
        line.clear();
        let size = app_reader.read_until(b'\n', &mut line).await.unwrap();
        assert_ne!(size, 0, "the bridge closed before the READY");
        let value: serde_json::Value = serde_json::from_slice(&line).unwrap();
        match (value["event"].as_str(), value["phase"].as_str()) {
            (Some("snapshot"), Some("ready")) => break started.elapsed(),
            (Some("output"), _) => output_lines_before_ready += 1,
            _ => {}
        }
    };
    if snapshot_resume {
        // A correct screen: nothing the READY already holds is drawn again.
        let tail = tokio::time::timeout(Duration::from_millis(200), async {
            loop {
                line.clear();
                if app_reader.read_until(b'\n', &mut line).await.unwrap_or(0) == 0 {
                    return;
                }
                let value: serde_json::Value = serde_json::from_slice(&line).unwrap();
                if value["event"] == "output" {
                    let offset = value["offset"].as_u64().unwrap();
                    assert!(
                        offset >= missed_bytes as u64,
                        "stale output at {offset} after the READY"
                    );
                }
            }
        });
        let _ = tail.await;
    }

    let _ = stop_bridge.send(());
    let _ = bridge.await;
    drop(app_writer);
    service_task.abort();
    stub.abort();
    link_task.abort();
    client.close().await.ok();
    Run { scale, snapshot_resume, ready, output_lines_before_ready }
}
