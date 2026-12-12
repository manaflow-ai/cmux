//! A daemon runtime that stops (a restart, an update) ends its sessions with the notice their
//! clients asked for (`session-close-notice-v1`). This stops a real daemon runtime, twice, and
//! checks the three parts of that stop a client depends on:
//!
//! - From the owner's stop on, the daemon takes no new link: a client that dials then is
//!   refused with a retryable "stopping", and its next dial reaches the next daemon.
//! - The services keep running while the sessions end: a terminal stream whose control-lane
//!   send waits for the client's acknowledgements (so it holds the lane) finishes that send, and
//!   the notice goes out. The client then opens no channel for a resume.
//! - The client reads past the notice: a stream whose last bytes and end the daemon sent just
//!   before it stopped arrives whole, each byte once, though the notice overtakes them in the
//!   client's queues (the control lane is read first).
//!
//! The client is a `ClientConnection` on the daemon's Unix link socket, the session code a link
//! runs, with two seams: its link group counts each channel it opens, and its session reader can
//! be held (a reader busy elsewhere), so the daemon's frames wait in the client's queues unread
//! and unacknowledged. The terminal host is a socket of the test's, at the daemon's mux path.

use super::*;
use bytes::Bytes;
use cmux_remote::bridge::OpenedMuxControl;
use cmux_remote::link::FrameLink;
use cmux_remote::observability::TransportSnapshot;
use cmux_remote::provider::{CarrierEvidence, LinkRequest, ProviderCapabilities, UnixProvider};
use cmux_remote::service::{ServiceError, SessionEndpoint};
use cmux_remote::session::ReceivedFrame;
use cmux_remote_protocol::{FrameFlags, Lane};
use tokio::io::{AsyncBufReadExt, AsyncReadExt, AsyncWriteExt};
use tokio::net::{UnixListener, UnixStream};

/// Bounds a step that waits for an event; a passing run never waits this long.
const STEP: Duration = Duration::from_secs(20);
/// The terminal host wrote nothing more for this long: the daemon stopped reading its stream,
/// because the stream's control-lane send waits on the client's acknowledgements.
const QUIET: Duration = Duration::from_millis(500);
/// The second daemon's bound for its notice, in place of the product's 250 ms: wide enough for
/// a loaded machine, and short of [`STEP`], so a stop that holds the notice up still ends.
const NOTICE_BOUND: Duration = Duration::from_secs(5);
const SESSION: &str = "stopping-daemon";

/// A client's link group that counts each channel the client opens.
struct CountingGroup {
    inner: Arc<dyn LinkGroup>,
    opens: Arc<AtomicUsize>,
}

#[async_trait]
impl LinkGroup for CountingGroup {
    fn description(&self) -> &str {
        self.inner.description()
    }

    fn capabilities(&self) -> ProviderCapabilities {
        self.inner.capabilities()
    }

    fn evidence(&self) -> &CarrierEvidence {
        self.inner.evidence()
    }

    async fn transport_snapshot(&self) -> TransportSnapshot {
        self.inner.transport_snapshot().await
    }

    async fn open(&self, request: LinkRequest) -> Result<Box<dyn FrameLink>, ProviderError> {
        self.opens.fetch_add(1, Ordering::SeqCst);
        self.inner.open(request).await
    }

    async fn close(&self) -> Result<(), ProviderError> {
        self.inner.close().await
    }
}

/// A client session's reader the test can hold. While held, the frames the daemon sends wait in
/// the client's queues, unread and so unacknowledged. A frame the reader was already waiting for
/// when the hold began waits with it.
struct HeldReader {
    connection: Arc<ClientConnection>,
    open: watch::Sender<bool>,
}

impl HeldReader {
    fn hold(&self) {
        self.open.send_replace(false);
    }

    fn release(&self) {
        self.open.send_replace(true);
    }

    async fn opened(&self) {
        let mut open = self.open.subscribe();
        let _ = open.wait_for(|open| *open).await;
    }
}

#[async_trait]
impl SessionEndpoint for HeldReader {
    async fn send_frame(
        &self,
        expected_generation: Option<u64>,
        lane: Lane,
        stream: u64,
        payload: Bytes,
        flags: FrameFlags,
    ) -> Result<u64, ServiceError> {
        SessionEndpoint::send_frame(
            &*self.connection,
            expected_generation,
            lane,
            stream,
            payload,
            flags,
        )
        .await
    }

    async fn receive_frame(&self) -> Result<Option<ReceivedFrame>, ServiceError> {
        self.opened().await;
        let received = SessionEndpoint::receive_frame(&*self.connection).await;
        self.opened().await;
        received
    }

    fn subscribe_generation(&self) -> watch::Receiver<u64> {
        SessionEndpoint::subscribe_generation(&*self.connection)
    }

    async fn close_session(&self) -> Result<(), ServiceError> {
        SessionEndpoint::close_session(&*self.connection).await
    }

    fn carrier_recovering(&self) -> bool {
        SessionEndpoint::carrier_recovering(&*self.connection)
    }

    fn tunnel_resumes(&self) -> bool {
        SessionEndpoint::tunnel_resumes(&*self.connection)
    }
}

/// One client: its identity is kept across dials, as a link keeps its own.
struct Client {
    identity: StaticIdentity,
    session: SessionId,
}

/// A client's linked session.
struct Linked {
    reader: Arc<HeldReader>,
    multiplexer: Arc<ServiceMultiplexer>,
    opens: Arc<AtomicUsize>,
}

impl Client {
    async fn dial(
        &self,
        link_socket: &Path,
        opens: &Arc<AtomicUsize>,
    ) -> Result<Arc<ClientConnection>, ConnectionError> {
        let group = UnixProvider::new(MAX_CARRIER_FRAME_BYTES)
            .connect(ConnectRequest {
                endpoint: unix_test_route(link_socket),
                session: self.session,
                lane_policy: LanePolicy::Single,
                routing: BTreeMap::new(),
            })
            .await
            .unwrap();
        let group: Arc<dyn LinkGroup> =
            Arc::new(CountingGroup { inner: group, opens: opens.clone() });
        tokio::time::timeout(
            STEP,
            ClientConnection::connect(
                group,
                ClientConnectionConfig {
                    identity: self.identity.clone(),
                    expected_daemon: None,
                    auth: ClientAuthMode::Carrier,
                    device_name: "stopping-daemon-test".into(),
                    session: self.session,
                    lane_policy: LanePolicy::Single,
                    limits: SessionLimits::default(),
                    reconnect: ReconnectPolicy {
                        maximum_attempts: Some(1),
                        heartbeat_interval: None,
                        ..ReconnectPolicy::default()
                    },
                },
            ),
        )
        .await
        .expect("the dial did not settle")
    }

    async fn link(&self, link_socket: &Path) -> Linked {
        let opens = Arc::new(AtomicUsize::new(0));
        let connection = self.dial(link_socket, &opens).await.expect("the client did not link");
        let reader = Arc::new(HeldReader { connection, open: watch::channel(true).0 });
        let multiplexer = ServiceMultiplexer::new(reader.clone(), EndpointRole::Client);
        Linked { reader, multiplexer, opens }
    }
}

impl Linked {
    /// Opens a terminal stream; the daemon connects to the test's terminal host for it, writes
    /// its carrier role stamp and reads the answer.
    async fn open_terminal(&self, host: &UnixListener) -> Terminal {
        let accepting = async {
            let (socket, _) = host.accept().await.unwrap();
            let mut socket = tokio::io::BufReader::new(socket);
            let mut stamp = String::new();
            socket.read_line(&mut stamp).await.unwrap();
            assert!(stamp.ends_with('\n'), "no role stamp: {stamp:?}");
            let mut socket = socket.into_inner();
            socket.write_all(b"{}\n").await.unwrap();
            socket
        };
        let (opened, socket) = tokio::time::timeout(STEP, async {
            tokio::join!(OpenedMuxControl::open(&self.multiplexer), accepting)
        })
        .await
        .expect("the terminal stream did not open");
        let opened = opened.expect("the terminal stream was refused");
        let (bridge_end, test_end) = tokio::io::duplex(1 << 20);
        let (bridge_read, bridge_write) = tokio::io::split(bridge_end);
        tokio::spawn(async move {
            let _ = opened.bridge(bridge_read, bridge_write).await;
        });
        let (output, typing) = tokio::io::split(test_end);
        Terminal { output, _typing: typing, host: socket }
    }

    /// Waits (bounded) until the client's session ended, and returns whether it ended as one
    /// the daemon no longer has.
    async fn ended_as_gone(&self) -> bool {
        let mut fatal = self.multiplexer.subscribe_fatal();
        tokio::time::timeout(STEP, fatal.wait_for(Option::is_some))
            .await
            .expect("the client's session did not end")
            .expect("the multiplexer went away");
        self.multiplexer.session_unavailable()
    }
}

/// A terminal stream's ends: what the client reads, what it types (never, here: kept open so
/// the stream ends only from the host's side), and the terminal host's socket.
struct Terminal {
    output: tokio::io::ReadHalf<tokio::io::DuplexStream>,
    _typing: tokio::io::WriteHalf<tokio::io::DuplexStream>,
    host: UnixStream,
}

fn daemon_options(state_root: &Path) -> DaemonRuntimeOptions {
    DaemonRuntimeOptions {
        session: SESSION.into(),
        state_dir: Some(state_root.to_path_buf()),
        link_socket: None,
        admin_socket: None,
        direct_websocket: None,
        allow_insecure_non_loopback: false,
        trusted_carrier_websocket: false,
        workspace_http: None,
        relays: Vec::new(),
        carrier_grant_config: None,
        iroh: false,
        advertised_routes: Vec::new(),
        resume_lease: Duration::from_secs(30),
        replaceable_sidecar: true,
        local_sockets: Vec::new(),
    }
}

async fn start_daemon(mux_socket: PathBuf, state_root: &Path) -> DaemonRuntimeHandle {
    let options = daemon_options(state_root);
    tokio::task::spawn_blocking(move || start_daemon_runtime(mux_socket, options))
        .await
        .unwrap()
        .expect("the daemon did not start")
}

/// The owner stops `daemon` on a thread of its own; returns once the daemon stopped taking links
/// and has not ended its sessions (`pause`), with the stop to join.
fn stop_until_paused(
    daemon: DaemonRuntimeHandle,
    pause: &DaemonCleanupPauseHandle,
) -> tokio::sync::oneshot::Receiver<anyhow::Result<()>> {
    let (stopped, stop) = tokio::sync::oneshot::channel();
    // Not joined: a stop that hangs fails the test at its bound instead of hanging it.
    thread::spawn(move || {
        let _ = stopped.send(daemon.shutdown());
    });
    // Bounded (`wait_until_reached`).
    tokio::task::block_in_place(|| pause.wait_until_reached());
    stop
}

async fn join_stop(stop: tokio::sync::oneshot::Receiver<anyhow::Result<()>>) {
    tokio::time::timeout(STEP, stop)
        .await
        .expect("the daemon did not stop")
        .expect("the daemon's stop ended with no result")
        .expect("the daemon's stop failed");
}

/// A terminal's output lines, on the stream's bulk lane.
fn output_lines(count: usize) -> Vec<u8> {
    let mut lines = Vec::new();
    for line in 0..count {
        let data = format!("{line:04}-{}", "o".repeat(200));
        lines.extend_from_slice(
            format!("{{\"event\":\"output\",\"surface\":7,\"data\":\"{data}\"}}\n").as_bytes(),
        );
    }
    lines
}

/// Writes control-lane lines (no event, no request id) until the daemon takes no more for
/// [`QUIET`]: its control-lane send waits on the client's acknowledgements. The socket stays
/// open, so the stream does not end.
async fn flood_until_stalled(host: &mut UnixStream) {
    let line = format!("{{\"flood\":\"{}\"}}\n", "f".repeat(240));
    let chunk = line.repeat(64);
    loop {
        match tokio::time::timeout(QUIET, host.write_all(chunk.as_bytes())).await {
            Ok(written) => written.expect("the daemon closed the terminal host's socket"),
            Err(_) => return,
        }
    }
}

#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn a_stopping_daemon_refuses_new_links_keeps_its_services_and_its_last_bytes() {
    let directory = tempfile::tempdir_in("/tmp").unwrap();
    let state_root = directory.path().join("state");
    let (state_dir, link_socket, _) = daemon_paths(SESSION, Some(&state_root)).unwrap();
    let first_host_path = directory.path().join("m1.sock");
    let first_host = UnixListener::bind(&first_host_path).unwrap();
    let first = start_daemon(first_host_path, &state_root).await;
    assert_eq!(first.info().link_socket, link_socket);

    // A stream ends just before the stop: the daemon sends its last output and its end while the
    // client's reader is busy, so they wait in the client's queues, behind nothing on the
    // control lane the notice will take.
    let a =
        Client { identity: StaticIdentity::generate().unwrap(), session: SessionId([0xa1; 16]) };
    let linked_a = a.link(&link_socket).await;
    let Terminal { mut output, _typing: _typing_a, host: mut host_a } =
        linked_a.open_terminal(&first_host).await;
    let read_output = tokio::spawn(async move {
        let mut bytes = Vec::new();
        let _ = output.read_to_end(&mut bytes).await;
        bytes
    });
    linked_a.reader.hold();
    let sent = output_lines(48);
    host_a.write_all(&sent).await.unwrap();
    host_a.shutdown().await.unwrap();
    // The daemon closes the host's socket once its stream handler sent every line and the end.
    let mut rest = Vec::new();
    tokio::time::timeout(STEP, host_a.read_to_end(&mut rest))
        .await
        .expect("the daemon did not finish the stream")
        .unwrap();
    let opens_before_stop = linked_a.opens.load(Ordering::SeqCst);

    // The owner stops the daemon. From then on a new link is refused, retryably.
    let mut first_pause = DaemonCleanupPauseHandle::install(
        state_dir.clone(),
        DaemonCleanupPausePhase::BeforeSessionsEnd,
    );
    let first_stopping = stop_until_paused(first, &first_pause);
    let c =
        Client { identity: StaticIdentity::generate().unwrap(), session: SessionId([0xc1; 16]) };
    let unused = Arc::new(AtomicUsize::new(0));
    match c.dial(&link_socket, &unused).await {
        Err(ConnectionError::Crypto(CryptoError::Refused(refusal))) => {
            assert!(refusal.retryable, "a stopping daemon's refusal is final: {refusal:?}");
            assert!(refusal.reason.contains("stopping"), "{refusal:?}");
        }
        Err(error) => panic!("a stopping daemon refused a new link with {error}"),
        Ok(_) => panic!("a stopping daemon took a new link"),
    }
    first_pause.resume();
    join_stop(first_stopping).await;

    // The client reads on: every byte of the stream once, then the session's end, with no
    // channel opened for a resume.
    linked_a.reader.release();
    let received = tokio::time::timeout(STEP, read_output)
        .await
        .expect("the stream's output did not end")
        .unwrap();
    assert!(
        received == sent,
        "the stream ended just before the stop arrived as {} of {} bytes",
        received.len(),
        sent.len()
    );
    assert!(linked_a.ended_as_gone().await, "the session did not end as one the daemon ended");
    assert_eq!(
        linked_a.opens.load(Ordering::SeqCst),
        opens_before_stop,
        "a channel opened for a resume after the notice"
    );

    // The refused client reaches the next daemon.
    let second_host_path = directory.path().join("m2.sock");
    let second_host = UnixListener::bind(&second_host_path).unwrap();
    let second = start_daemon(second_host_path, &state_root).await;
    let linked_c = c.link(&link_socket).await;

    // A busy control lane: a stream floods it while the client's reader is busy, until the
    // daemon's send waits on the client's acknowledgements, holding the lane.
    let Terminal { output: mut flood, _typing: _typing_c, host: mut host_c } =
        linked_c.open_terminal(&second_host).await;
    let (lines_tx, mut lines) = watch::channel(0_usize);
    let drain = tokio::spawn(async move {
        let mut buffer = vec![0_u8; 64 * 1024];
        let mut count = 0;
        while let Ok(read) = flood.read(&mut buffer).await {
            if read == 0 {
                break;
            }
            count += buffer.get(..read).unwrap_or_default().iter().filter(|b| **b == b'\n').count();
            lines_tx.send_replace(count);
        }
    });
    linked_c.reader.hold();
    flood_until_stalled(&mut host_c).await;
    let opens_before_stop = linked_c.opens.load(Ordering::SeqCst);

    // The notice's bound is the test's here, so a slow machine does not miss it while the held
    // send finishes; the stop's order is what this part checks.
    let _notice_bound = SessionEndNoticeBound::install(state_dir.clone(), NOTICE_BOUND);
    let mut second_pause =
        DaemonCleanupPauseHandle::install(state_dir, DaemonCleanupPausePhase::BeforeSessionsEnd);
    let second_stopping = stop_until_paused(second, &second_pause);
    // The client reads again while the daemon has not ended its sessions: its acknowledgements
    // reach the daemon, so the held send can finish once the daemon polls it.
    linked_c.reader.release();
    let window = SessionLimits::default().delivery_frames_per_lane;
    tokio::time::timeout(STEP, lines.wait_for(|count| *count >= window / 2))
        .await
        .expect("the client did not read the flood")
        .unwrap();
    second_pause.resume();
    join_stop(second_stopping).await;

    assert!(
        linked_c.ended_as_gone().await,
        "the notice did not reach the client past a busy control lane"
    );
    assert_eq!(
        linked_c.opens.load(Ordering::SeqCst),
        opens_before_stop,
        "a channel opened for a resume: the notice was held up"
    );
    drain.abort();
    drop(host_c);
}
