//! A session whose client went away is held for hours (the resume lease), so a long cut resumes
//! with nothing lost. What held sessions keep stays bounded: at most `MAX_HELD_SESSIONS` are held
//! (the oldest ends first), and a new client that finds every slot taken gets the slot of the
//! oldest held session instead of a refusal.
//!
//! A client "goes away" here as on a cut network: its carrier runs through a TCP proxy that the
//! test drops, so the daemon sees the link end with no goodbye.

use std::collections::BTreeMap;
use std::net::SocketAddr;
use std::sync::Arc;
use std::time::Duration;

use cmux_remote::connection::{ClientConnection, ClientConnectionConfig, ReconnectPolicy};
use cmux_remote::crypto::{ClientAuthMode, StaticIdentity};
use cmux_remote::daemon::{
    DaemonSessionPolicy, DirectWebSocketServer, MAX_HELD_SESSIONS, RemoteDaemon,
    serve_direct_websocket,
};
use cmux_remote::identity::AuthDatabase;
use cmux_remote::observability::ConnectionState;
use cmux_remote::provider::{ConnectRequest, DirectWebSocketProvider, TransportProvider};
use cmux_remote::session::SessionLimits;
use cmux_remote_protocol::{LanePolicy, SessionId};
use tempfile::{TempDir, tempdir};
use tokio::net::{TcpListener, TcpStream};
use url::Url;
use zeroize::Zeroizing;

const MAXIMUM_FRAME_BYTES: usize = 65_535;
const STEP_TIMEOUT: Duration = Duration::from_secs(10);

/// Carries TCP both ways until dropped; dropping it ends every carrier through it.
struct Proxy {
    address: SocketAddr,
    task: tokio::task::JoinHandle<()>,
}

impl Proxy {
    async fn start(upstream: SocketAddr) -> Self {
        let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
        let address = listener.local_addr().unwrap();
        let task = tokio::spawn(async move {
            let mut carriers = tokio::task::JoinSet::new();
            while let Ok((mut client, _)) = listener.accept().await {
                carriers.spawn(async move {
                    let Ok(mut daemon) = TcpStream::connect(upstream).await else { return };
                    let _ = tokio::io::copy_bidirectional(&mut client, &mut daemon).await;
                });
            }
        });
        Self { address, task }
    }
}

impl Drop for Proxy {
    fn drop(&mut self) {
        self.task.abort();
    }
}

struct Host {
    _state: TempDir,
    auth: Arc<AuthDatabase>,
    daemon: Arc<RemoteDaemon>,
    server: DirectWebSocketServer,
    identity: StaticIdentity,
    reading: tokio::task::JoinHandle<()>,
}

impl Host {
    /// A daemon with the default (long) resume lease and `client_limit` slots. Its application
    /// reads every session, so it sees a link that ends.
    async fn start(client_limit: usize) -> Self {
        Self::start_with(client_limit, DaemonSessionPolicy::default()).await
    }

    /// A daemon with `policy` (a lease, or none: [`DaemonSessionPolicy::held`]).
    async fn start_with(client_limit: usize, policy: DaemonSessionPolicy) -> Self {
        let state = tempdir().unwrap();
        let auth = AuthDatabase::load_or_create(state.path(), "held-sessions-e2e", false).unwrap();
        let (daemon, mut accepted) = RemoteDaemon::with_client_limit(
            auth.clone(),
            SessionLimits::default(),
            policy,
            client_limit,
        )
        .unwrap();
        let reading = tokio::spawn(async move {
            let mut sessions = tokio::task::JoinSet::new();
            while let Some(connection) = accepted.recv().await {
                sessions
                    .spawn(async move { while let Ok(Some(_)) = connection.receive().await {} });
            }
        });
        let server = serve_direct_websocket(
            daemon.clone(),
            "127.0.0.1:0".parse().unwrap(),
            MAXIMUM_FRAME_BYTES,
            false,
        )
        .await
        .unwrap();
        let host = Self {
            _state: state,
            auth,
            daemon,
            server,
            identity: StaticIdentity::generate().unwrap(),
            reading,
        };
        host.enroll().await;
        host
    }

    /// Enrolls this test's device with one session it then closes.
    async fn enroll(&self) {
        let invitation =
            self.auth.create_invitation(Duration::from_secs(60), Vec::new()).await.unwrap();
        let approver = tokio::spawn({
            let auth = self.auth.clone();
            async move {
                let pending = auth.wait_for_pending(STEP_TIMEOUT).await.unwrap();
                auth.approve(&pending[0].invitation_id).await.unwrap();
            }
        });
        let auth = ClientAuthMode::Invitation {
            id: invitation.id.clone(),
            secret: Zeroizing::new(invitation.secret_bytes().unwrap()),
        };
        let first = self.connect(self.server.local_addr(), auth, SessionId([0xe0; 16])).await;
        approver.await.unwrap();
        first.close().await.unwrap();
        self.wait_for_sessions(0).await;
    }

    async fn connect(
        &self,
        address: SocketAddr,
        auth: ClientAuthMode,
        session: SessionId,
    ) -> Arc<ClientConnection> {
        let group = DirectWebSocketProvider::new(MAXIMUM_FRAME_BYTES)
            .connect(ConnectRequest {
                endpoint: Url::parse(&format!("ws://{address}/v1/link")).unwrap(),
                session,
                lane_policy: LanePolicy::Single,
                routing: BTreeMap::new(),
            })
            .await
            .unwrap();
        tokio::time::timeout(
            STEP_TIMEOUT,
            ClientConnection::connect(
                group,
                ClientConnectionConfig {
                    identity: self.identity.clone(),
                    expected_daemon: Some(self.auth.identity().public_key()),
                    auth,
                    device_name: "held-sessions-e2e".into(),
                    session,
                    lane_policy: LanePolicy::Single,
                    limits: SessionLimits::default(),
                    // A client that went away stays away: it does not redial.
                    reconnect: ReconnectPolicy {
                        maximum_attempts: Some(1),
                        heartbeat_interval: None,
                        ..ReconnectPolicy::default()
                    },
                },
            ),
        )
        .await
        .expect("connect did not settle")
        .expect("the session was not admitted")
    }

    /// Waits until the daemon has `count` sessions (a bounded wait on the daemon's own state).
    async fn wait_for_sessions(&self, count: usize) {
        let deadline = tokio::time::Instant::now() + STEP_TIMEOUT;
        loop {
            let now = self.daemon.connections().await.len();
            if now == count {
                return;
            }
            assert!(
                tokio::time::Instant::now() < deadline,
                "the daemon has {now} sessions, not {count}"
            );
            tokio::time::sleep(Duration::from_millis(10)).await;
        }
    }

    /// Waits until the daemon holds `count` sessions for clients that went away (with a lease or
    /// none: a held session waits for its client to reconnect).
    async fn wait_for_held(&self, count: usize) {
        let deadline = tokio::time::Instant::now() + STEP_TIMEOUT;
        loop {
            let mut held = 0;
            for connection in self.daemon.connections().await {
                held += usize::from(
                    connection.snapshot().await.state == ConnectionState::Reconnecting,
                );
            }
            if held == count {
                return;
            }
            assert!(
                tokio::time::Instant::now() < deadline,
                "the daemon holds {held} sessions, not {count}"
            );
            tokio::time::sleep(Duration::from_millis(10)).await;
        }
    }

    async fn stop(self) {
        self.server.shutdown().await.unwrap();
        self.reading.abort();
    }
}

/// Every slot is taken, one by a session whose client went away. A new client gets that slot,
/// not a "too many connected clients" refusal; the client that is still here keeps its session.
#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn a_full_daemon_gives_a_held_sessions_slot_to_a_new_client() {
    let host = Host::start(2).await;
    let proxy = Proxy::start(host.server.local_addr()).await;
    let gone = host.connect(proxy.address, ClientAuthMode::Enrolled, SessionId([0xe1; 16])).await;
    let here = host
        .connect(host.server.local_addr(), ClientAuthMode::Enrolled, SessionId([0xe2; 16]))
        .await;
    drop(proxy);
    host.wait_for_held(1).await;

    let new = host
        .connect(host.server.local_addr(), ClientAuthMode::Enrolled, SessionId([0xe3; 16]))
        .await;

    host.wait_for_sessions(2).await;
    host.wait_for_held(0).await;
    drop(gone);
    here.close().await.unwrap();
    new.close().await.unwrap();
    host.stop().await;
}

/// More clients go away than the daemon holds sessions for: the oldest held ones end, and
/// `MAX_HELD_SESSIONS` stay held for their clients to resume.
#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn at_most_max_held_sessions_are_held() {
    at_most_max_held_sessions_are_held_with(DaemonSessionPolicy::default()).await;
}

/// The same bound for a daemon that holds sessions with no lease at all (a link's own daemon on
/// a host: a client back after days resumes): a held session has no deadline then, and still
/// counts.
#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn at_most_max_held_sessions_are_held_with_no_lease() {
    at_most_max_held_sessions_are_held_with(DaemonSessionPolicy::held()).await;
}

async fn at_most_max_held_sessions_are_held_with(policy: DaemonSessionPolicy) {
    let host = Host::start_with(MAX_HELD_SESSIONS + 4, policy).await;
    let proxy = Proxy::start(host.server.local_addr()).await;
    let mut gone = Vec::new();
    for index in 0..=MAX_HELD_SESSIONS {
        let session = SessionId([0xd0 + u8::try_from(index).unwrap(); 16]);
        gone.push(host.connect(proxy.address, ClientAuthMode::Enrolled, session).await);
    }
    host.wait_for_sessions(MAX_HELD_SESSIONS + 1).await;
    drop(proxy);

    host.wait_for_sessions(MAX_HELD_SESSIONS).await;
    host.wait_for_held(MAX_HELD_SESSIONS).await;
    drop(gone);
    host.stop().await;
}
