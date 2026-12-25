#![cfg(unix)]
//! RFD 0164 A6, no dead view: after a drop, how long from the link's return
//! to a correct screen, at 1x, 10x and 100x missed output.
//!
//! A real PTY behind a remote workspace session on the direct CMXR WebSocket
//! carrier, through a loopback TCP proxy that can drop every carrier, refuse
//! redials while the link is down, and caps daemon-to-client bytes at
//! [`LINK_BYTES_PER_SECOND`] shared by every carrier (one phone link, not a
//! loopback pipe). Just before the link drops the PTY starts printing
//! `scale` x [`UNIT_BYTES`] of output and then a marker line; the daemon
//! holds it, and pauses the PTY once this client lags a full event window,
//! so the larger bursts finish after the link is back.
//!
//! At the link's return the test times, from the same instant:
//! - replay: the process event stream (what a client draws from today)
//!   delivers the marker, after every missed byte ahead of it;
//! - snapshot: the first terminal snapshot (the request
//!   `WorkspaceClient::resume_terminal` sends) whose screen holds the marker.
//!
//! It runs once with `CMUX_REMOTE_SNAPSHOT_RESUME` off (the snapshot rides the
//! bulk lane, behind the replay) and once with it on (the control lane), and
//! prints one `A6 NO-DEAD-VIEW` line per run. The screens are checked; the
//! times are printed, not asserted.

use std::collections::BTreeMap;
use std::net::SocketAddr;
use std::sync::Arc;
use std::time::Duration;

use cmux_remote::client::{ProcessEventStream, WorkspaceClient};
use cmux_remote::connection::{
    ClientConnection, ClientConnectionConfig, ReconnectPolicy, RedialBudget,
};
use cmux_remote::crypto::{ClientAuthMode, StaticIdentity};
use cmux_remote::daemon::{RemoteDaemon, serve_direct_websocket};
use cmux_remote::identity::AuthDatabase;
use cmux_remote::observability::ConnectionState;
use cmux_remote::provider::{ConnectRequest, DirectWebSocketProvider, TransportProvider};
use cmux_remote::service::{EndpointRole, ServiceMultiplexer};
use cmux_remote::services::DaemonServices;
use cmux_remote::session::SessionLimits;
use cmux_remote::workspace::WorkspaceService;
use cmux_remote_protocol::{
    ByteString, LanePolicy, ProcessEnvironment, ProcessEvent, ProcessIo, ProcessLifetime,
    ProcessTerminalSnapshot, PtyEofPolicy, SessionId, WorkspaceRequest, WorkspaceResponse,
};
use tempfile::tempdir;
use tokio::io::{AsyncReadExt, AsyncWriteExt};
use tokio::net::{TcpListener, TcpStream};
use tokio::sync::{Mutex, watch};
use tokio::time::Instant;
use url::Url;
use zeroize::Zeroizing;

const MAXIMUM_FRAME_BYTES: usize = 65_535;
/// One unit of missed output: about 500 lines of 64 bytes.
const UNIT_BYTES: usize = 32 * 1024;
const SCALES: [usize; 3] = [1, 10, 100];
/// 2 MiB/s (about 17 Mbit/s) daemon to client, shared by every carrier.
const LINK_BYTES_PER_SECOND: f64 = 2.0 * 1024.0 * 1024.0;
const CHUNK_BYTES: usize = 16 * 1024;
/// The PTY's retained output (the daemon's per-process maximum): 100x fits.
const RETAINED_OUTPUT_BYTES: u32 = 4 * 1024 * 1024;
const RUN_TIMEOUT: Duration = Duration::from_secs(60);
const STEP_TIMEOUT: Duration = Duration::from_secs(30);
const TAIL_BYTES: usize = 4 * 1024;
const LINK_DOWN_FOR: Duration = Duration::from_secs(1);
const SNAPSHOT_RETRY: Duration = Duration::from_millis(20);

#[derive(Clone, Copy, Default)]
struct LinkState {
    down: bool,
    cut_epoch: u64,
}

/// Loopback TCP between the client and the daemon. `drop_link` closes every
/// carrier and refuses new ones until `restore_link`.
struct LinkProxy {
    address: SocketAddr,
    state: watch::Sender<LinkState>,
    task: tokio::task::JoinHandle<()>,
}

/// The earliest instant the shared downlink is free again.
type Downlink = Arc<Mutex<Instant>>;

impl LinkProxy {
    async fn start(upstream: SocketAddr) -> Self {
        let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
        let address = listener.local_addr().unwrap();
        let (state, _) = watch::channel(LinkState::default());
        let downlink: Downlink = Arc::new(Mutex::new(Instant::now()));
        let task = tokio::spawn({
            let state = state.clone();
            async move {
                loop {
                    let Ok((downstream, _)) = listener.accept().await else { return };
                    if state.borrow().down {
                        drop(downstream);
                        continue;
                    }
                    let state = state.subscribe();
                    let downlink = downlink.clone();
                    tokio::spawn(carry(downstream, upstream, state, downlink));
                }
            }
        });
        Self { address, state, task }
    }

    fn drop_link(&self) {
        self.state.send_modify(|state| {
            state.down = true;
            state.cut_epoch = state.cut_epoch.wrapping_add(1);
        });
    }

    fn restore_link(&self) {
        self.state.send_modify(|state| state.down = false);
    }
}

impl Drop for LinkProxy {
    fn drop(&mut self) {
        self.task.abort();
    }
}

async fn carry(
    downstream: TcpStream,
    upstream: SocketAddr,
    mut state: watch::Receiver<LinkState>,
    downlink: Downlink,
) {
    let epoch = state.borrow().cut_epoch;
    let Ok(upstream) = TcpStream::connect(upstream).await else { return };
    let _ = downstream.set_nodelay(true);
    let _ = upstream.set_nodelay(true);
    let (mut client_read, mut client_write) = downstream.into_split();
    let (mut daemon_read, mut daemon_write) = upstream.into_split();
    let uplink = async {
        let _ = tokio::io::copy(&mut client_read, &mut daemon_write).await;
    };
    let downlink_copy = async {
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
    let cut = async {
        while state.borrow().cut_epoch == epoch {
            if state.changed().await.is_err() {
                return;
            }
        }
    };
    tokio::select! {
        _ = cut => {}
        _ = uplink => {}
        _ = downlink_copy => {}
    }
}

struct Run {
    scale: usize,
    snapshot_resume: bool,
    replay: Duration,
    snapshot: Duration,
    snapshot_bytes: usize,
}

#[tokio::test(flavor = "current_thread")]
async fn screen_is_correct_from_a_snapshot_before_the_replay_drains() {
    let mut runs = Vec::new();
    for snapshot_resume in [false, true] {
        for scale in SCALES {
            let run = tokio::task::LocalSet::new()
                .run_until(tokio::time::timeout(RUN_TIMEOUT, run_once(scale, snapshot_resume)))
                .await
                .unwrap_or_else(|_| panic!("A6 run {scale}x flag={snapshot_resume} timed out"));
            println!(
                "A6 NO-DEAD-VIEW scale={}x missed_bytes={} snapshot_resume={} \
                 replay_to_marker_ms={} snapshot_correct_ms={} snapshot_bytes={}",
                run.scale,
                run.scale * UNIT_BYTES,
                if run.snapshot_resume { "on" } else { "off" },
                run.replay.as_millis(),
                run.snapshot.as_millis(),
                run.snapshot_bytes,
            );
            runs.push(run);
        }
    }
    println!("A6 NO-DEAD-VIEW TABLE (link return -> correct screen, ms)");
    println!("| missed output | replay (today) | snapshot, flag off | snapshot, flag on |");
    println!("|---|---|---|---|");
    for scale in SCALES {
        let pick = |flag: bool| {
            runs.iter().find(|run| run.scale == scale && run.snapshot_resume == flag).unwrap()
        };
        let (off, on) = (pick(false), pick(true));
        println!(
            "| {scale}x ({} KiB) | {} / {} | {} | {} |",
            scale * UNIT_BYTES / 1024,
            off.replay.as_millis(),
            on.replay.as_millis(),
            off.snapshot.as_millis(),
            on.snapshot.as_millis(),
        );
    }
}

async fn run_once(scale: usize, snapshot_resume: bool) -> Run {
    let auth_state = tempdir().unwrap();
    let workspace_root = tempdir().unwrap();
    let auth = AuthDatabase::load_or_create(auth_state.path(), "no-dead-view-e2e", false).unwrap();
    let (daemon, mut accepted) = RemoteDaemon::new(auth.clone(), SessionLimits::default());
    let server =
        serve_direct_websocket(daemon, "127.0.0.1:0".parse().unwrap(), MAXIMUM_FRAME_BYTES, false)
            .await
            .unwrap();
    let proxy = LinkProxy::start(server.local_addr()).await;
    let endpoint = Url::parse(&format!("ws://{}/v1/link", proxy.address)).unwrap();

    let invitation = auth.create_invitation(Duration::from_secs(60), Vec::new()).await.unwrap();
    let approver = tokio::spawn({
        let auth = auth.clone();
        async move {
            let pending = auth.wait_for_pending(Duration::from_secs(5)).await.unwrap();
            auth.approve(&pending.first().unwrap().invitation_id).await.unwrap();
        }
    });
    let provider = DirectWebSocketProvider::new(MAXIMUM_FRAME_BYTES);
    let session = SessionId([0xa6; 16]);
    let group = provider
        .connect(ConnectRequest {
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
            sleep: cmux_remote::connection::FarSleep::Untold("a test machine never pauses"),
            identity: StaticIdentity::generate().unwrap(),
            expected_daemon: Some(auth.identity().public_key()),
            auth: ClientAuthMode::Invitation {
                secret: Zeroizing::new(invitation.secret_bytes().unwrap()),
                id: invitation.id,
            },
            device_name: "no-dead-view-client".into(),
            session,
            lane_policy: LanePolicy::Auto,
            limits: SessionLimits::default(),
            reconnect: ReconnectPolicy {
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
    let services = DaemonServices::new(WorkspaceService::new(), None);
    let service_task = tokio::task::spawn_local({
        let services = services.clone();
        let daemon_client = daemon_client.clone();
        async move { services.serve_client(daemon_client).await }
    });
    let multiplexer = ServiceMultiplexer::new(client.clone(), EndpointRole::Client);
    let workspace = WorkspaceClient::connect(multiplexer.clone()).await.unwrap();
    workspace.set_snapshot_resume(snapshot_resume);

    let opened = workspace
        .request(WorkspaceRequest::OpenWorkspace {
            root: workspace_root.path().to_string_lossy().into_owned(),
        })
        .await
        .unwrap();
    let WorkspaceResponse::Workspace { id: workspace_id, .. } = opened else {
        panic!("open-workspace returned {opened:?}");
    };
    let started = workspace
        .spawn_process_with_events(
            workspace.allocate_process_handle(),
            WorkspaceRequest::SpawnProcess {
                workspace: workspace_id,
                argv: vec![
                    "/bin/sh".into(),
                    "-c".into(),
                    concat!(
                        "stty -echo; printf 'READY\\n'; ",
                        "while read -r n mark done_file; do ",
                        "sleep 0.3; ",
                        "yes 0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcde ",
                        "| head -c \"$n\"; ",
                        "printf '\\n%s\\n' \"$mark\"; ",
                        ": > \"$done_file\"; ",
                        "done"
                    )
                    .into(),
                ],
                cwd: None,
                env: BTreeMap::new(),
                io: ProcessIo::Pty {
                    cols: 80,
                    rows: 24,
                    term: "xterm-256color".into(),
                    eof: PtyEofPolicy::Reject,
                },
                lifetime: ProcessLifetime::Workspace,
                operation: None,
                timeout_ms: Some(120_000),
                retained_output_bytes: Some(RETAINED_OUTPUT_BYTES),
                environment: ProcessEnvironment::Inherit,
            },
        )
        .await
        .unwrap();
    let process = started.process;
    let events = started.events;
    let mut tail = Vec::new();
    wait_for_marker(&events, &mut tail, "READY").await;

    let mark = format!("A6-MARK-{scale}x");
    let done_file = workspace_root.path().join("burst.done");
    let line = format!("{} {mark} {}\n", scale * UNIT_BYTES, done_file.display());
    assert_eq!(
        workspace
            .request(WorkspaceRequest::WriteProcess {
                process,
                write_id: 1,
                data: ByteString::from_bytes(line.as_bytes()),
                eof: false,
            })
            .await
            .unwrap(),
        WorkspaceResponse::ProcessWriteAccepted { process, write_id: 1 }
    );
    // Drop before the PTY's 300 ms pause ends: every byte of the burst is missed.
    let mut state = client.subscribe_state();
    proxy.drop_link();
    tokio::time::timeout(STEP_TIMEOUT, async {
        while *state.borrow_and_update() == ConnectionState::Connected {
            state.changed().await.unwrap();
        }
    })
    .await
    .expect("the client never saw the link drop");
    // The daemon holds this client's place in the output log while the link
    // is down and stops reading the PTY once the client lags a full window
    // (`HELD_EVENT_WINDOW`), so a large burst finishes only after the link is
    // back. Stay down for a fixed time; both paths below wait for the burst.
    tokio::time::sleep(LINK_DOWN_FOR).await;

    proxy.restore_link();
    let link_return = Instant::now();
    let replay = async {
        wait_for_marker(&events, &mut tail, &mark).await;
        link_return.elapsed()
    };
    // The same request `resume_terminal` sends (on the lane the flag picks);
    // timed beside the replay without moving the replay's skip floor.
    // Asked again until the screen shows the burst's last line.
    let snapshot = async {
        tokio::time::timeout(STEP_TIMEOUT, async {
            loop {
                let answer = workspace
                    .request(WorkspaceRequest::SnapshotProcessTerminal { process })
                    .await
                    .unwrap();
                let WorkspaceResponse::ProcessTerminalSnapshot { snapshot } = answer else {
                    panic!("snapshot-process-terminal returned {answer:?}");
                };
                if screen_text(&snapshot).contains(&mark) {
                    return (link_return.elapsed(), snapshot);
                }
                tokio::time::sleep(SNAPSHOT_RETRY).await;
            }
        })
        .await
        .unwrap_or_else(|_| panic!("no snapshot ever showed {mark:?}"))
    };
    let (replay, (snapshot_time, snapshot)) = tokio::join!(replay, snapshot);
    assert!(
        screen_text(&snapshot).contains(&mark),
        "the snapshot taken after the link's return does not show {mark}: {:?}",
        screen_text(&snapshot)
    );
    let snapshot_bytes = serde_json::to_vec(&snapshot).unwrap().len();

    // Snapshot first, missed bytes behind it: after `resume_terminal` the
    // stream yields only output the snapshot does not hold.
    let resumed = workspace.resume_terminal(process, &events).await.unwrap();
    assert!(screen_text(&resumed).contains(&mark));
    let after = format!("A6-AFTER-{scale}x");
    let done_after = workspace_root.path().join("after.done");
    let line = format!("1 {after} {}\n", done_after.display());
    workspace
        .request(WorkspaceRequest::WriteProcess {
            process,
            write_id: 2,
            data: ByteString::from_bytes(line.as_bytes()),
            eof: false,
        })
        .await
        .unwrap();
    let next = tokio::time::timeout(STEP_TIMEOUT, events.receive())
        .await
        .expect("no output after the snapshot")
        .unwrap()
        .expect("process event stream closed");
    assert!(
        next.sequence > resumed.through_sequence,
        "resume_terminal let through output the snapshot already holds: {} <= {}",
        next.sequence,
        resumed.through_sequence
    );
    if let ProcessEvent::Stdout { data, .. } | ProcessEvent::Stderr { data, .. } = next.event {
        tail.extend(data.decode().unwrap());
    }
    wait_for_marker(&events, &mut tail, &after).await;

    drop(events);
    drop(workspace);
    let teardown = Duration::from_secs(3);
    let _ = tokio::time::timeout(teardown, multiplexer.shutdown()).await;
    let _ = tokio::time::timeout(teardown, client.close()).await;
    let _ = tokio::time::timeout(teardown, daemon_client.close()).await;
    service_task.abort();
    let _ = tokio::time::timeout(teardown, server.shutdown()).await;
    Run { scale, snapshot_resume, replay, snapshot: snapshot_time, snapshot_bytes }
}

fn screen_text(snapshot: &ProcessTerminalSnapshot) -> String {
    let mut text = String::new();
    for row in &snapshot.rows {
        for run in &row.runs {
            text.push_str(&run.text);
        }
        text.push('\n');
    }
    text
}

/// Read output until `marker`, keeping a short tail so a long replay stays linear.
async fn wait_for_marker(events: &ProcessEventStream, tail: &mut Vec<u8>, marker: &str) {
    tokio::time::timeout(STEP_TIMEOUT, async {
        loop {
            if String::from_utf8_lossy(tail).contains(marker) {
                tail.clear();
                return;
            }
            let event = events.receive().await.unwrap().expect("process event stream closed");
            match event.event {
                ProcessEvent::Stdout { data, .. } | ProcessEvent::Stderr { data, .. } => {
                    tail.extend(data.decode().unwrap());
                    if tail.len() > TAIL_BYTES {
                        tail.drain(..tail.len() - TAIL_BYTES);
                    }
                }
                other => panic!("unexpected process event before {marker:?}: {other:?}"),
            }
        }
    })
    .await
    .unwrap_or_else(|_| panic!("the process stream never delivered {marker:?}"));
}
