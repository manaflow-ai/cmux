//! A failed first connect is a recovery, not an exit (cmuxterm-hq#7766): a headless link
//! keeps its own socket up, says where it is, redials within its budget and at once on a
//! network change, and becomes ready without a restart once the daemon answers. A permanent
//! error still ends it.

use super::*;
use cmux_remote::admin::{AdminRequest, LinkStatus, call_admin, link_admin_socket};
use cmux_remote::network_watch::NetworkWatch;

/// Bounds a step that waits for an event; a passing run never waits this long.
const HANG_GUARD: Duration = Duration::from_secs(20);

/// Fails every connect with a retryable transport error until `up`, then dials the Unix
/// daemon at `unix_path`.
struct WhenUpProvider {
    calls: Arc<AtomicUsize>,
    up: Arc<AtomicBool>,
    unix_path: PathBuf,
    unix: UnixProvider,
}

#[async_trait]
impl TransportProvider for WhenUpProvider {
    fn name(&self) -> &'static str {
        "when-up"
    }

    fn schemes(&self) -> &'static [&'static str] {
        &["when-up"]
    }

    fn supported_client_auth(&self) -> SupportedClientAuthModes {
        SupportedClientAuthModes::DeviceOrCarrier
    }

    async fn connect(
        &self,
        mut request: ConnectRequest,
    ) -> Result<Arc<dyn LinkGroup>, ProviderError> {
        self.calls.fetch_add(1, Ordering::AcqRel);
        if !self.up.load(Ordering::Acquire) {
            return Err(ProviderError::Link(cmux_remote::link::LinkError::Transport(
                "nothing answers at the daemon yet".into(),
            )));
        }
        request.endpoint = unix_test_route(&self.unix_path);
        self.unix.connect(request).await
    }
}

struct Fixture {
    directory: tempfile::TempDir,
    calls: Arc<AtomicUsize>,
    up: Arc<AtomicBool>,
    options: ClientRuntimeOptions,
}

impl Fixture {
    fn unix_path(&self) -> PathBuf {
        self.directory.path().join("daemon.sock")
    }

    fn local_socket(&self) -> PathBuf {
        self.directory.path().join("client.sock")
    }

    /// Serves the daemon. The second value holds the daemon's accepted connections; dropping it
    /// closes every one.
    async fn serve(
        &self,
    ) -> (
        cmux_remote::daemon::UnixServer,
        tokio::sync::mpsc::Receiver<Arc<cmux_remote::daemon::ServerConnection>>,
    ) {
        let auth = AuthDatabase::load_or_create(
            self.directory.path().join("daemon"),
            "first-connect-recovery",
            true,
        )
        .unwrap();
        let (daemon, clients) = RemoteDaemon::new(auth, SessionLimits::default());
        let server = serve_unix(daemon, &self.unix_path(), MAX_CARRIER_FRAME_BYTES).await.unwrap();
        self.up.store(true, Ordering::Release);
        (server, clients)
    }
}

/// A link whose daemon is not there yet. Its startup timeout is far shorter than the wait for
/// the daemon, so a link that still ended its first connect at the startup timeout fails.
fn fixture(reconnect: ReconnectPolicy) -> Fixture {
    let directory = tempfile::tempdir().unwrap();
    let calls = Arc::new(AtomicUsize::new(0));
    let up = Arc::new(AtomicBool::new(false));
    let mut providers = cmux_remote::provider::ProviderRegistry::default();
    providers
        .register(Arc::new(WhenUpProvider {
            calls: calls.clone(),
            up: up.clone(),
            unix_path: directory.path().join("daemon.sock"),
            unix: UnixProvider::new(MAX_CARRIER_FRAME_BYTES),
        }))
        .unwrap();
    let providers = Arc::new(providers);
    let route = ResolvedRouteCandidate::resolve(
        Url::parse("when-up://daemon").unwrap(),
        BTreeMap::new(),
        &providers,
    )
    .unwrap();
    let mut options = reconnect_test_options(vec![route]);
    options.providers = providers;
    options.auth = ClientAuthMode::Carrier;
    options.reconnect = reconnect;
    options.startup_timeout = Duration::from_millis(300);
    options.state_dir = directory.path().join("client");
    options.local_socket = Some(directory.path().join("client.sock"));
    Fixture { directory, calls, up, options }
}

/// Redials fast, on a real clock, with a budget that never runs dry.
fn fast_policy() -> ReconnectPolicy {
    ReconnectPolicy {
        initial_delay: Duration::from_millis(10),
        maximum_delay: Duration::from_millis(100),
        attempt_timeout: Duration::from_secs(2),
        full_jitter: false,
        heartbeat_interval: None,
        redial_budget: cmux_remote::connection::RedialBudget {
            capacity: 1_000,
            refill_interval: Duration::from_millis(1),
        },
        ..ReconnectPolicy::default()
    }
}

async fn link_call(path: &Path, request: AdminRequest) -> LinkStatus {
    let response = call_admin(path, &request).await.unwrap();
    assert!(response.ok, "{:?}", response.error);
    serde_json::from_value(response.result.unwrap()).unwrap()
}

async fn wait_for_path(path: &Path) {
    tokio::time::timeout(HANG_GUARD, async {
        while !path.exists() {
            tokio::time::sleep(Duration::from_millis(10)).await;
        }
    })
    .await
    .unwrap_or_else(|_| panic!("{} never appeared", path.display()));
}

/// The first connect fails while the daemon is not there; the link's socket says so (not
/// connected, with the reason) and a short await-ready answers `down` by its deadline. Past the
/// startup timeout the daemon appears, and the same process becomes ready: await-ready answers
/// `connected` and the runtime starts, with no restart.
#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn a_failed_first_connect_becomes_ready_once_the_daemon_appears() {
    let fixture = fixture(fast_policy());
    let options = fixture.options.clone();
    let started = thread::spawn(move || start_recovering_client_runtime(options, || true));
    let admin = link_admin_socket(&fixture.local_socket());
    wait_for_path(&admin).await;

    tokio::time::timeout(HANG_GUARD, async {
        while fixture.calls.load(Ordering::Acquire) < 2 {
            tokio::time::sleep(Duration::from_millis(10)).await;
        }
    })
    .await
    .expect("the first connect was not redialed");
    let status = link_call(&admin, AdminRequest::LinkState).await;
    assert!(matches!(status.state.as_str(), "connecting" | "disconnected"), "{status:?}");
    let status = link_call(&admin, AdminRequest::AwaitReady { within_ms: 200 }).await;
    assert_eq!(status.state, "down", "{status:?}");
    assert!(
        status.reason.as_deref().is_some_and(|reason| reason.contains("nothing answers")),
        "{status:?}"
    );

    // Well past the startup timeout: the link is still there, and still redialing.
    tokio::time::sleep(Duration::from_millis(600)).await;
    assert!(!started.is_finished(), "the link ended before its daemon appeared");
    let (server, _clients) = fixture.serve().await;
    let status = link_call(&admin, AdminRequest::AwaitReady { within_ms: 10_000 }).await;
    assert_eq!(status, LinkStatus { state: "connected".into(), reason: None });

    let runtime = tokio::task::spawn_blocking(move || started.join().unwrap())
        .await
        .unwrap()
        .expect("the link did not start once its daemon appeared");
    assert!(runtime.info().local_socket.exists());
    let status = link_call(&admin, AdminRequest::LinkState).await;
    assert_eq!(status, LinkStatus { state: "connected".into(), reason: None });
    tokio::task::spawn_blocking(move || runtime.shutdown()).await.unwrap().unwrap();
    server.shutdown().await.unwrap();
}

/// A first connect parked after its burst dials again as soon as the network changes, not
/// after its backoff (30 s here).
#[tokio::test]
async fn a_network_change_redials_a_parked_first_connect_at_once() {
    let mut fixture = fixture(ReconnectPolicy {
        initial_delay: Duration::from_secs(30),
        maximum_delay: Duration::from_secs(30),
        attempts_per_recovery: 1,
        ..fast_policy()
    });
    fixture.options.reconnect.maximum_attempts = None;
    let watch = NetworkWatch::manual();
    let (_shutdown_tx, shutdown_rx) = watch::channel(false);
    let options = fixture.options.clone();
    let network = watch.subscribe();
    let dial = tokio::spawn(async move {
        connect_first_available_watching(&options, shutdown_rx, network).await
    });

    tokio::time::timeout(HANG_GUARD, async {
        while fixture.calls.load(Ordering::Acquire) < 1 {
            tokio::time::sleep(Duration::from_millis(10)).await;
        }
    })
    .await
    .expect("the first connect never dialed");
    // Let the failed dial park.
    tokio::time::sleep(Duration::from_millis(100)).await;
    assert_eq!(fixture.calls.load(Ordering::Acquire), 1);

    let (server, _clients) = fixture.serve().await;
    let changed = std::time::Instant::now();
    watch.signal();
    let (connection, _) = tokio::time::timeout(HANG_GUARD, dial)
        .await
        .expect("the network change did not redial the parked first connect")
        .unwrap()
        .unwrap();
    let took = changed.elapsed();
    assert!(took < Duration::from_secs(5), "redialed {took:?} after the network change");
    assert_eq!(fixture.calls.load(Ordering::Acquire), 2);
    connection.close().await.unwrap();
    server.shutdown().await.unwrap();
}

/// A permanent error (the daemon's key is not the pinned one) still ends a recovering link at
/// once, with the reason, instead of redialing it.
#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn a_permanent_first_connect_error_still_ends_the_link() {
    let mut fixture = fixture(fast_policy());
    fixture.options.expected_daemon = Some([7; 32]);
    let (server, _clients) = fixture.serve().await;
    let options = fixture.options.clone();
    let result = tokio::time::timeout(
        HANG_GUARD,
        tokio::task::spawn_blocking(move || start_recovering_client_runtime(options, || true)),
    )
    .await
    .expect("a permanent error did not end the link")
    .unwrap();
    let error = match result {
        Ok(_) => panic!("a link with the wrong daemon key started"),
        Err(error) => error,
    };
    assert!(format!("{error:#}").to_lowercase().contains("key"), "{error:#}");
    assert_eq!(fixture.calls.load(Ordering::Acquire), 1, "a permanent error was redialed");
    server.shutdown().await.unwrap();
}

/// A recovering link whose owner is gone stops waiting for its first connect.
#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn a_recovering_link_ends_when_its_owner_goes() {
    let fixture = fixture(fast_policy());
    let owner = Arc::new(AtomicBool::new(true));
    let alive = owner.clone();
    let options = fixture.options.clone();
    let started = tokio::task::spawn_blocking(move || {
        start_recovering_client_runtime(options, move || alive.load(Ordering::Acquire))
    });
    tokio::time::sleep(Duration::from_millis(500)).await;
    assert!(!started.is_finished(), "the link ended while its owner was there");
    owner.store(false, Ordering::Release);
    let result = tokio::time::timeout(HANG_GUARD, started)
        .await
        .expect("the link outlived its owner")
        .unwrap();
    assert!(result.is_err(), "the link started without a daemon");
}

/// ssh exits 255 both for an unreachable host and for a refused login; only the first is
/// redialed, so a recovering link never loops on a bad key or a changed host key.
#[test]
fn ssh_refusals_are_permanent_and_unreachable_hosts_are_not() {
    let failure = |stderr: &str| {
        anyhow::Error::new(BootstrapError::Remote { status: 255, stderr: stderr.into() })
    };
    for refused in [
        "leo@build: Permission denied (publickey).",
        "Host key verification failed.",
        "Received disconnect from 10.0.0.2 port 22:2: Too many authentication failures",
        // A host key type the client does not accept: no redial changes the server's keys.
        "Unable to negotiate with 10.0.0.2 port 22: no matching host key type found. Their offer: ssh-dss",
        "Host key for build has changed and you have requested strict checking.",
        "ECDSA host key for build has changed and you have requested strict checking.",
        "Warning: the ED25519 host key for 'build' differs from the key for the IP address '10.0.0.2'\nOffending key for IP in /Users/leo/.ssh/known_hosts:3\nMatching host key in /Users/leo/.ssh/known_hosts:4\nAre you sure you want to continue connecting (yes/no)? Host key verification failed.",
    ] {
        assert!(!ssh_bootstrap_failure_is_retryable(&failure(refused)), "{refused}");
    }
    for unreachable in [
        "ssh: connect to host build port 22: Network is unreachable",
        "ssh: connect to host build port 22: Connection refused",
        "Connection closed by 10.0.0.2 port 22",
    ] {
        assert!(ssh_bootstrap_failure_is_retryable(&failure(unreachable)), "{unreachable}");
    }
    // The shared connection's own ssh (the first thing a connect runs) is read the same way: a
    // client that starts offline is redialed, a refused login is not.
    let master = |stderr: &str| {
        anyhow::Error::new(BootstrapError::Connection(
            cmux_remote::ssh_control::SshConnectionError::Exited {
                status: Some(255),
                stderr: stderr.into(),
            },
        ))
    };
    assert!(ssh_bootstrap_failure_is_retryable(&master(
        "ssh: connect to host build port 22: Network is unreachable"
    )));
    assert!(ssh_bootstrap_failure_is_retryable(&master(
        "ssh: Could not resolve hostname build: nodename nor servname provided, or not known"
    )));
    assert!(!ssh_bootstrap_failure_is_retryable(&master(
        "leo@build: Permission denied (publickey)."
    )));
    assert!(!ssh_bootstrap_failure_is_retryable(&master("Host key verification failed.")));
    // An ssh that says nothing (`LogLevel QUIET` hides a refused login too) or a bad
    // configuration is not redialed: a redial would prompt again or fail the same way.
    assert!(!ssh_bootstrap_failure_is_retryable(&master("")));
    assert!(!ssh_bootstrap_failure_is_retryable(&master(
        "/home/leo/.ssh/config: line 3: Bad configuration option: foo"
    )));
    // A master that never became ready (a person did not type the password) is not either.
    assert!(!ssh_bootstrap_failure_is_retryable(&anyhow::Error::new(BootstrapError::Connection(
        cmux_remote::ssh_control::SshConnectionError::Timeout,
    ))));
    // Warnings and per-key lines that ssh writes before a connection that goes on: a transport
    // failure after one is still retryable, not a refusal.
    for warning in [
        "Warning: Permanently added the ECDSA host key for IP address '10.0.0.2' to the list of known hosts.",
        "Warning: Permanently added 'build' (ED25519) to the list of known hosts.",
        "Warning: the ED25519 host key for 'build' differs from the key for the IP address '10.0.0.2'",
        "The ED25519 host key is known for build but not for 10.0.0.3",
        "@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@\n@    WARNING: REMOTE HOST IDENTIFICATION HAS CHANGED!     @\n@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@\nPassword authentication is disabled to avoid man-in-the-middle attacks.",
        "sign_and_send_pubkey: signing failed for ED25519 \"/Users/leo/.ssh/id_ed25519\" from agent: agent refused operation",
        "send_pubkey_test: no mutual signature algorithm",
    ] {
        for transport in [
            "Connection closed by 10.0.0.2 port 22",
            "ssh: connect to host build port 22: Connection timed out",
        ] {
            let stderr = format!("{warning}\n{transport}");
            assert!(ssh_bootstrap_failure_is_retryable(&failure(&stderr)), "{stderr}");
        }
    }
}

/// The host daemon restarts (or is replaced by an update): the session it held is gone, and the
/// new daemon refuses to resume it. The link does not end: it opens a new session with the same
/// identity on the same local socket, its owner sees the new session on the sessions channel, and
/// the admin socket answers `connected` again with no action by a person. A network cut longer
/// than the daemon's resume lease ends the same way (the daemon drops the session).
#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn a_daemon_that_lost_the_session_is_relinked_with_a_new_one() {
    let fixture = fixture(fast_policy());
    let (server, clients) = fixture.serve().await;
    let options = fixture.options.clone();
    let runtime = tokio::time::timeout(
        HANG_GUARD,
        tokio::task::spawn_blocking(move || start_recovering_client_runtime(options, || true)),
    )
    .await
    .expect("the link did not start")
    .unwrap()
    .expect("the link did not start");
    let admin = link_admin_socket(&fixture.local_socket());
    let mut sessions = runtime.subscribe_sessions();
    let first = runtime.current_session();

    // The daemon ends with every session it held, and a new one starts in its place.
    drop(clients);
    server.shutdown().await.unwrap();
    let (server, _clients) = fixture.serve().await;

    tokio::time::timeout(HANG_GUARD, sessions.changed())
        .await
        .expect("the link did not open a new session")
        .unwrap();
    let second = runtime.current_session();
    assert!(!Arc::ptr_eq(&first.connection, &second.connection));
    assert_ne!(first.connection.session_id(), second.connection.session_id());
    assert!(!second.gone());
    assert!(!runtime.is_finished(), "the link ended with its lost session");
    assert!(!runtime.session_unavailable());
    assert!(runtime.info().local_socket.exists(), "the local socket did not stay bound");
    let status = link_call(&admin, AdminRequest::AwaitReady { within_ms: 10_000 }).await;
    assert_eq!(status, LinkStatus { state: "connected".into(), reason: None });

    tokio::task::spawn_blocking(move || runtime.shutdown()).await.unwrap().unwrap();
    server.shutdown().await.unwrap();
}

/// Dials the Unix daemon at `unix_path` for scheme `ssh`, as an SSH route whose host runs the
/// daemon: a host in `down` refuses every connect (retryable), and once `refuse_new` is set any
/// connect for a session other than the first one seen is refused too (a host that stopped
/// taking new sessions). `refused` counts those refusals. While `slow_close` is set, closing
/// any of its groups takes 5 s (a carrier that waits out its peer before it ends).
struct GatedSshProvider {
    unix_path: PathBuf,
    unix: UnixProvider,
    down: std::sync::Mutex<Vec<String>>,
    first_session: std::sync::Mutex<Option<SessionId>>,
    refuse_new: AtomicBool,
    refused: watch::Sender<usize>,
    slow_close: Arc<AtomicBool>,
}

#[async_trait]
impl TransportProvider for GatedSshProvider {
    fn name(&self) -> &'static str {
        "gated-ssh"
    }

    fn schemes(&self) -> &'static [&'static str] {
        &["ssh"]
    }

    fn supported_client_auth(&self) -> SupportedClientAuthModes {
        SupportedClientAuthModes::DeviceOrCarrier
    }

    async fn connect(
        &self,
        mut request: ConnectRequest,
    ) -> Result<Arc<dyn LinkGroup>, ProviderError> {
        let host = request.endpoint.host_str().unwrap_or_default().to_owned();
        let first = *self.first_session.lock().unwrap().get_or_insert(request.session);
        let refused = self.down.lock().unwrap().contains(&host)
            || (self.refuse_new.load(Ordering::Acquire) && request.session != first);
        if refused {
            self.refused.send_modify(|count| *count += 1);
            return Err(ProviderError::Link(cmux_remote::link::LinkError::Transport(format!(
                "{host} does not answer"
            ))));
        }
        let route = sanitized_route(&request.endpoint);
        request.endpoint = unix_test_route(&self.unix_path);
        let inner = self.unix.connect(request).await?;
        Ok(Arc::new(SshNamedGroup { route, inner, slow_close: self.slow_close.clone() }))
    }
}

/// The Unix daemon's group, named as the SSH route it stands for: the link's route is the
/// group's description.
struct SshNamedGroup {
    route: String,
    inner: Arc<dyn LinkGroup>,
    slow_close: Arc<AtomicBool>,
}

#[async_trait]
impl LinkGroup for SshNamedGroup {
    fn description(&self) -> &str {
        &self.route
    }

    fn capabilities(&self) -> cmux_remote::provider::ProviderCapabilities {
        self.inner.capabilities()
    }

    fn evidence(&self) -> &cmux_remote::provider::CarrierEvidence {
        self.inner.evidence()
    }

    async fn open(
        &self,
        request: cmux_remote::provider::LinkRequest,
    ) -> Result<Box<dyn cmux_remote::link::FrameLink>, ProviderError> {
        self.inner.open(request).await
    }

    async fn close(&self) -> Result<(), ProviderError> {
        if self.slow_close.load(Ordering::Acquire) {
            // A bounded stand-in for a slow carrier end, not synchronization.
            tokio::time::sleep(Duration::from_secs(5)).await;
        }
        self.inner.close().await
    }
}

/// A link on `routes` (SSH routes the [`GatedSshProvider`] dials), with the key's forced
/// command, so no ssh runs.
fn gated_ssh_fixture(routes: &[&str]) -> (Fixture, Arc<GatedSshProvider>) {
    let mut fixture = fixture(fast_policy());
    let provider = Arc::new(GatedSshProvider {
        unix_path: fixture.unix_path(),
        unix: UnixProvider::new(MAX_CARRIER_FRAME_BYTES),
        down: std::sync::Mutex::new(Vec::new()),
        first_session: std::sync::Mutex::new(None),
        refuse_new: AtomicBool::new(false),
        refused: watch::channel(0).0,
        slow_close: Arc::new(AtomicBool::new(false)),
    });
    let mut providers = cmux_remote::provider::ProviderRegistry::default();
    providers.register(provider.clone()).unwrap();
    let providers = Arc::new(providers);
    fixture.options.routes = routes
        .iter()
        .map(|route| {
            ResolvedRouteCandidate::resolve(Url::parse(route).unwrap(), BTreeMap::new(), &providers)
                .unwrap()
        })
        .collect();
    fixture.options.providers = providers;
    fixture.options.ssh_bootstrap.forced_command = true;
    (fixture, provider)
}

async fn start_link(fixture: &Fixture) -> ClientRuntimeHandle {
    let options = fixture.options.clone();
    tokio::time::timeout(
        HANG_GUARD,
        tokio::task::spawn_blocking(move || start_recovering_client_runtime(options, || true)),
    )
    .await
    .expect("the link did not start")
    .unwrap()
    .expect("the link did not start")
}

/// Review finding: the `.route` record (the SSH route a CLI names in an upgrade hint) kept the
/// first connect's route after a relink landed on another route of the list. It names the route
/// the link is on now.
#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn a_relink_on_another_route_rewrites_the_route_record() {
    let (fixture, provider) = gated_ssh_fixture(&["ssh://host-a", "ssh://host-b"]);
    let (server, clients) = fixture.serve().await;
    let runtime = start_link(&fixture).await;
    let record = tunnel_route_record(&fixture.local_socket());
    let listing = || {
        fs::read_dir(fixture.directory.path())
            .map(|entries| entries.flatten().map(|entry| entry.file_name()).collect::<Vec<_>>())
            .unwrap_or_default()
    };
    let named = fs::read_to_string(&record).unwrap_or_else(|error| {
        panic!(
            "no route record ({error}) for route {:?}, finished {}: {:?}",
            runtime.current_session().route,
            runtime.is_finished(),
            listing()
        )
    });
    assert!(named.contains("host-a"), "{named}");
    let mut sessions = runtime.subscribe_sessions();

    // host-a goes away and the daemon restarts: the relink lands on host-b.
    provider.down.lock().unwrap().push("host-a".into());
    drop(clients);
    server.shutdown().await.unwrap();
    let (server, _clients) = fixture.serve().await;
    tokio::time::timeout(HANG_GUARD, sessions.changed())
        .await
        .expect("the link did not open a new session")
        .unwrap();

    assert!(runtime.current_session().route.contains("host-b"));
    let named = fs::read_to_string(&record).unwrap();
    assert!(named.contains("host-b"), "the route record still names {named}");
    tokio::task::spawn_blocking(move || runtime.shutdown()).await.unwrap().unwrap();
    assert!(!record.exists(), "the route record outlived the link");
    server.shutdown().await.unwrap();
}

/// Review finding: an owner that stopped the link while a relink dialed got an error ("a new
/// one did not open") from a clean stop. The stop ends the link with Ok.
#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn a_stop_during_a_relink_dial_is_a_clean_stop() {
    let (fixture, provider) = gated_ssh_fixture(&["ssh://host-a"]);
    let (server, clients) = fixture.serve().await;
    let runtime = start_link(&fixture).await;
    let mut refused = provider.refused.subscribe();

    // The daemon restarts and the host takes no new session: the relink keeps dialing.
    provider.refuse_new.store(true, Ordering::Release);
    drop(clients);
    server.shutdown().await.unwrap();
    let (server, _clients) = fixture.serve().await;
    tokio::time::timeout(HANG_GUARD, refused.wait_for(|count| *count >= 2))
        .await
        .expect("the relink never dialed")
        .unwrap();

    let stopped = tokio::task::spawn_blocking(move || runtime.shutdown()).await.unwrap();
    assert!(stopped.is_ok(), "a stop during the relink dial failed: {stopped:?}");
    server.shutdown().await.unwrap();
}

/// The relink dials beside the lost session's close, not after it. Closing the lost session
/// says goodbye to a daemon that no longer has it and ends its carrier; a carrier slow to end
/// held the new session back by the close's bound (2 s). On the 600 s cut row the close took
/// 0.1 s of the 1.11 s to a usable terminal.
#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn a_relink_does_not_wait_on_the_lost_sessions_close() {
    let (fixture, provider) = gated_ssh_fixture(&["ssh://host-a"]);
    let (server, clients) = fixture.serve().await;
    let runtime = start_link(&fixture).await;
    let mut sessions = runtime.subscribe_sessions();

    // The daemon restarts (the session is gone) and the lost session's carrier is slow to end.
    provider.slow_close.store(true, Ordering::Release);
    drop(clients);
    server.shutdown().await.unwrap();
    let (server, _clients) = fixture.serve().await;
    let back = std::time::Instant::now();
    tokio::time::timeout(HANG_GUARD, sessions.changed())
        .await
        .expect("the link did not open a new session")
        .unwrap();
    let took = back.elapsed();
    assert!(took < Duration::from_secs(1), "the new session came {took:?} after the daemon");

    provider.slow_close.store(false, Ordering::Release);
    tokio::task::spawn_blocking(move || runtime.shutdown()).await.unwrap().unwrap();
    server.shutdown().await.unwrap();
}
