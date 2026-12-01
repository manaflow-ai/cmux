//! The last-known-good route goes first on the next launch, a stale memory costs at most one
//! attempt, and `--upgrade` keeps SSH first.

use super::*;
use std::sync::atomic::AtomicU32;

/// The default attempt budget: what a black-holed route costs before the next is tried.
fn default_attempt_budget() -> Duration {
    ReconnectPolicy::default().attempt_timeout
}

/// A daemon key for the memory's file.
const DAEMON: [u8; 32] = [7; 32];

/// Route `index` answers after `delays[index]`, with `ok[index]`; on paused time.
struct TimedAttempt {
    delays: Vec<Duration>,
    ok: Vec<bool>,
    /// Routes in the order they started.
    dialed: std::sync::Mutex<Vec<usize>>,
    /// Routes whose dial ran to its answer (a raced loser that was dropped never gets here).
    answered: std::sync::Mutex<Vec<usize>>,
}

impl TimedAttempt {
    fn new(delays: Vec<Duration>, ok: Vec<bool>) -> Self {
        Self { delays, ok, dialed: Default::default(), answered: Default::default() }
    }

    fn dialed(&self) -> Vec<usize> {
        self.dialed.lock().unwrap().clone()
    }

    fn answered(&self) -> Vec<usize> {
        self.answered.lock().unwrap().clone()
    }
}

#[async_trait]
impl InitialRouteAttempt<usize> for TimedAttempt {
    async fn bootstrap_ssh(
        &self,
        _endpoint: &Url,
        _upgrade: bool,
    ) -> Result<(), InitialRouteAttemptError> {
        Ok(())
    }

    async fn connect(
        &self,
        index: usize,
        _request: ConnectRequest,
    ) -> Result<usize, InitialRouteAttemptError> {
        self.dialed.lock().unwrap().push(index);
        tokio::time::sleep(self.delays[index]).await;
        self.answered.lock().unwrap().push(index);
        if self.ok[index] {
            Ok(index)
        } else {
            Err(InitialRouteAttemptError::Route {
                error: anyhow!("route {index} timed out"),
                retryable: true,
            })
        }
    }
}

/// One launch over `routes` with the memory in `state`: time to connected and the route.
async fn timed_launch(
    routes: &[ResolvedRouteCandidate],
    state: &Path,
    attempt: &TimedAttempt,
) -> (Duration, usize) {
    let memory = LastGoodRoute::open(Some(state), Some(DAEMON)).unwrap();
    let started = tokio::time::Instant::now();
    let selected = select_initial_route_from(
        routes,
        RouteOrder::serial(memory.first(routes, false)),
        SessionId([21; 16]),
        LanePolicy::Single,
        AuthKind::Enrolled,
        false,
        attempt,
    )
    .await
    .unwrap();
    memory.connected(&routes[selected].endpoint);
    (started.elapsed(), selected)
}

/// The duress number: route 0 black-holed (it answers only when its whole attempt budget is
/// up), route 1 connects in 30 ms. Before, every launch waited out route 0; now the first does
/// and the repeat dials route 1 first. Virtual (paused) time.
#[tokio::test(start_paused = true)]
async fn a_black_holed_first_route_costs_only_the_first_launch() {
    let state = tempfile::tempdir().unwrap();
    let routes = vec![
        test_route("wss://stale-lan.example/v1/link"),
        test_route("wss://working.example/v1/link"),
    ];
    let budget = default_attempt_budget();
    let fresh = || TimedAttempt::new(vec![budget, Duration::from_millis(30)], vec![false, true]);

    // Before: the candidates' own order on every launch (`select_initial_route`, the code
    // feat-cmux-next runs).
    let mut before = Vec::new();
    for _ in 0..2 {
        let attempt = fresh();
        let started = tokio::time::Instant::now();
        let selected = select_initial_route(
            &routes,
            SessionId([21; 16]),
            LanePolicy::Single,
            AuthKind::Enrolled,
            false,
            &attempt,
        )
        .await
        .unwrap();
        assert_eq!((selected, attempt.dialed()), (1, vec![0, 1]));
        before.push(started.elapsed());
    }

    let first = fresh();
    let (first_launch, selected) = timed_launch(&routes, state.path(), &first).await;
    assert_eq!(selected, 1);
    assert_eq!(first.dialed(), [0, 1]);

    let repeat = fresh();
    let (repeat_launch, selected) = timed_launch(&routes, state.path(), &repeat).await;
    assert_eq!(selected, 1);
    assert_eq!(repeat.dialed(), [1], "the remembered route was not dialed first");

    eprintln!(
        "route 0 black-holed, budget {budget:?}: before: first {:?}, repeat {:?}; \
         after: first {first_launch:?}, repeat {repeat_launch:?}",
        before[0], before[1]
    );
    assert_eq!(before, [budget + Duration::from_millis(30); 2]);
    assert_eq!(first_launch, budget + Duration::from_millis(30));
    assert_eq!(repeat_launch, Duration::from_millis(30));
}

/// A remembered route that fails is forgotten: the launch after it pays it once, falls back
/// in order, and the next launch remembers the route that connected instead.
#[tokio::test(start_paused = true)]
async fn a_remembered_route_that_fails_costs_one_attempt_and_is_forgotten() {
    let state = tempfile::tempdir().unwrap();
    let routes = vec![
        test_route("wss://a.example/v1/link"),
        test_route("wss://b.example/v1/link"),
        test_route("wss://c.example/v1/link"),
    ];
    let memory = LastGoodRoute::open(Some(state.path()), Some(DAEMON)).unwrap();
    memory.connected(&routes[2].endpoint);
    drop(memory);

    // Route 2 went dead; route 0 works.
    let budget = default_attempt_budget();
    let attempt = TimedAttempt::new(
        vec![Duration::from_millis(10), Duration::from_millis(10), budget],
        vec![true, true, false],
    );
    let memory = LastGoodRoute::open(Some(state.path()), Some(DAEMON)).unwrap();
    assert_eq!(memory.first(&routes, false), Some(2));
    memory.failed(&routes[2].endpoint);
    assert_eq!(memory.first(&routes, false), None, "a failed memory is forgotten at once");
    assert!(memory.flush(Duration::from_secs(10)), "the write runs behind; it ends");
    assert_eq!(
        LastGoodRoute::open(Some(state.path()), Some(DAEMON)).unwrap().first(&routes, false),
        None,
        "and on disk"
    );
    let (_, selected) = timed_launch(&routes, state.path(), &attempt).await;
    assert_eq!(selected, 0);
    assert_eq!(attempt.dialed(), [0]);
    assert_eq!(
        LastGoodRoute::open(Some(state.path()), Some(DAEMON)).unwrap().first(&routes, false),
        Some(0)
    );
}

#[test]
fn a_remembered_route_no_longer_a_candidate_or_stale_is_ignored() {
    let state = tempfile::tempdir().unwrap();
    let gone = test_route("wss://gone.example/v1/link");
    let routes = vec![test_route("wss://a.example/v1/link"), test_route("wss://b.example/v1/link")];
    LastGoodRoute::open(Some(state.path()), Some(DAEMON)).unwrap().connected(&gone.endpoint);
    let memory = LastGoodRoute::open(Some(state.path()), Some(DAEMON)).unwrap();
    assert_eq!(memory.first(&routes, false), None);

    // Another daemon's memory is its own.
    LastGoodRoute::open(Some(state.path()), Some([8; 32])).unwrap().connected(&routes[1].endpoint);
    assert_eq!(memory.first(&routes, false), None);
    assert_eq!(
        LastGoodRoute::open(Some(state.path()), Some([8; 32])).unwrap().first(&routes, false),
        Some(1)
    );

    // An entry older than the staleness bound reads as none.
    let path = state.path().join(route_last_good::FILE_NAME);
    let text = fs::read_to_string(&path).unwrap();
    let mut file: serde_json::Value = serde_json::from_str(&text).unwrap();
    for entry in file["daemons"].as_object_mut().unwrap().values_mut() {
        entry["at"] = serde_json::json!(1_000);
        for network in entry["networks"].as_object_mut().into_iter().flat_map(|n| n.values_mut()) {
            network["at"] = serde_json::json!(1_000);
        }
    }
    fs::write(&path, serde_json::to_vec(&file).unwrap()).unwrap();
    assert_eq!(
        LastGoodRoute::open(Some(state.path()), Some([8; 32])).unwrap().first(&routes, false),
        None
    );

    // No pinned daemon key: nothing is kept. Garbage reads as empty.
    assert!(LastGoodRoute::open(Some(state.path()), None).is_none());
    fs::write(&path, b"not json").unwrap();
    assert_eq!(
        LastGoodRoute::open(Some(state.path()), Some([8; 32])).unwrap().first(&routes, false),
        None
    );

    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt as _;
        LastGoodRoute::open(Some(state.path()), Some(DAEMON))
            .unwrap()
            .connected(&routes[0].endpoint);
        let mode = fs::metadata(&path).unwrap().permissions().mode();
        assert_eq!(mode & 0o777, 0o600);
    }
}

#[tokio::test]
async fn upgrade_keeps_ssh_first_over_a_remembered_route() {
    let state = tempfile::tempdir().unwrap();
    let routes =
        vec![test_route("ssh://upgrade.example"), test_route("wss://fallback.example/v1/link")];
    let memory = LastGoodRoute::open(Some(state.path()), Some(DAEMON)).unwrap();
    memory.connected(&routes[1].endpoint);
    assert_eq!(memory.first(&routes, false), Some(1));
    assert_eq!(memory.first(&routes, true), None, "--upgrade never reorders");

    // Even handed a first route, an upgrade dials SSH at 0 first.
    let attempt = FakeInitialRouteAttempt {
        fail_ssh_bootstrap: false,
        fail_provider_index: None,
        events: Default::default(),
    };
    let selected = select_initial_route_from(
        &routes,
        RouteOrder::raced(Some(1), RouteRace::after(None)),
        SessionId([22; 16]),
        LanePolicy::Single,
        AuthKind::Enrolled,
        true,
        &attempt,
    )
    .await
    .unwrap();
    assert_eq!(selected, "ssh://upgrade.example");
    assert_eq!(
        attempt.events.lock().unwrap().first(),
        Some(&FakeInitialRouteEvent::Bootstrap {
            endpoint: "ssh://upgrade.example".into(),
            upgrade: true
        })
    );
}

/// Every route failing still lists each route's failure, in the order dialed.
#[tokio::test(start_paused = true)]
async fn every_route_failing_still_lists_each_failure() {
    let routes = vec![test_route("wss://a.example/v1/link"), test_route("wss://b.example/v1/link")];
    let attempt = TimedAttempt::new(vec![Duration::from_millis(1); 2], vec![false, false]);
    let error = select_initial_route_from(
        &routes,
        RouteOrder::serial(Some(1)),
        SessionId([23; 16]),
        LanePolicy::Single,
        AuthKind::Enrolled,
        false,
        &attempt,
    )
    .await
    .unwrap_err();
    assert_eq!(attempt.dialed(), [1, 0]);
    let text = error.to_string();
    assert!(text.contains("wss://b.example/: route 1 timed out"), "{text}");
    assert!(text.contains("wss://a.example/: route 0 timed out"), "{text}");
}

/// The runtime's own attempt over a real Unix daemon: the first launch waits out the stalled
/// route and remembers the Unix one; the repeat dials the Unix route first and never touches
/// the stalled provider.
#[tokio::test]
async fn the_runtime_attempt_remembers_the_route_that_connected() {
    let directory = tempfile::tempdir().unwrap();
    let daemon_auth =
        AuthDatabase::load_or_create(directory.path().join("daemon"), "last-good", true).unwrap();
    let (daemon, _clients) = RemoteDaemon::new(daemon_auth, SessionLimits::default());
    let unix_path = directory.path().join("daemon.sock");
    let server = serve_unix(daemon, &unix_path, MAX_CARRIER_FRAME_BYTES).await.unwrap();

    let calls = Arc::new(AtomicUsize::new(0));
    let mut providers = cmux_remote::provider::ProviderRegistry::default();
    providers.register(Arc::new(HangingStartupProvider { calls: calls.clone() })).unwrap();
    providers.register(Arc::new(UnixProvider::new(MAX_CARRIER_FRAME_BYTES))).unwrap();
    let providers = Arc::new(providers);
    let routes = [Url::parse("hanging-startup://daemon").unwrap(), unix_test_route(&unix_path)]
        .into_iter()
        .map(|route| ResolvedRouteCandidate::resolve(route, BTreeMap::new(), &providers).unwrap())
        .collect();
    let mut options = reconnect_test_options(routes);
    options.providers = providers;
    options.auth = ClientAuthMode::Carrier;
    options.reconnect.full_jitter = false;
    options.reconnect.attempt_timeout = Duration::from_millis(200);
    options.state_dir = directory.path().join("client");

    for launch in 0..2u8 {
        // Each launch is a new client process: a fresh session (the daemon refuses a closed
        // session's generation 0 again).
        options.session = SessionId([40 + launch; 16]);
        let memory = LastGoodRoute::open(Some(&options.state_dir), Some(DAEMON)).unwrap();
        let first = memory.first(&options.routes, false);
        assert_eq!(first, (launch == 1).then_some(1));
        let (_shutdown_tx, shutdown_rx) = watch::channel(false);
        let attempt = RuntimeInitialRouteAttempt {
            options: &options,
            shutdown: shutdown_rx,
            last_good: Some(&memory),
        };
        let (connection, selected) = tokio::time::timeout(
            Duration::from_secs(30),
            select_initial_route_from(
                &options.routes,
                RouteOrder::serial(first),
                options.session,
                options.lane_policy,
                client_auth_kind(&options.auth),
                false,
                &attempt,
            ),
        )
        .await
        .expect("selection hung")
        .expect("the Unix route did not connect");
        assert_eq!(selected, format!("unix://{}", unix_path.display()));
        connection.close().await.unwrap();
    }
    assert_eq!(calls.load(Ordering::Acquire), 1, "the repeat launch dialed the stalled route");
    // Each leg's outcome is counted in the file: the Unix route won both launches; the stalled
    // route lost once (timed out, or outrun) and was never dialed again.
    let file: serde_json::Value = serde_json::from_slice(
        &fs::read(options.state_dir.join(route_last_good::FILE_NAME)).unwrap(),
    )
    .unwrap();
    assert_eq!(file["legs"]["unix"]["won"], 2, "{file}");
    let stalled = file["legs"]["hanging-startup"].as_object().unwrap();
    assert_eq!(stalled.values().map(|count| count.as_u64().unwrap()).sum::<u64>(), 1, "{file}");
    assert!(stalled.get("won").is_none(), "{file}");
    server.shutdown().await.unwrap();
}

/// A network the test switches by hand (its fingerprint, from a v4 source of that number).
fn switchable(
    start: u32,
) -> (
    Arc<AtomicU32>,
    impl Fn() -> Option<cmux_braid_path::Fingerprint> + Send + Sync + Clone + 'static,
) {
    let network = Arc::new(AtomicU32::new(start));
    let read = network.clone();
    let probe =
        move || cmux_braid_path::Fingerprint::of(Some(read.load(Ordering::Acquire).into()), None);
    (network, probe)
}

/// Each network keeps its own winner: the route that won at home leads at home, not on the
/// café's network, and an entry written with no network is read on any network as the latest.
#[test]
fn each_network_remembers_its_own_route() {
    let state = tempfile::tempdir().unwrap();
    let routes = vec![test_route("wss://a.example/v1/link"), test_route("wss://b.example/v1/link")];
    let open = |network: &str| {
        LastGoodRoute::open_on(Some(state.path()), Some(DAEMON), Some(network.to_owned())).unwrap()
    };

    // An entry with no network (offline, or an older client): only a latest.
    LastGoodRoute::open_on(Some(state.path()), Some(DAEMON), None)
        .unwrap()
        .connected(&routes[0].endpoint);
    assert_eq!(open("1").first(&routes, false), Some(0), "a latest is read on any network");

    open("1").connected(&routes[1].endpoint);
    assert_eq!(open("1").first(&routes, false), Some(1));
    assert_eq!(open("2").first(&routes, false), Some(1), "a network never seen takes the latest");
    open("2").connected(&routes[0].endpoint);
    assert_eq!(open("1").first(&routes, false), Some(1), "home keeps its winner");
    assert_eq!(open("2").first(&routes, false), Some(0), "the café keeps its own");
}

/// A route that failed on this network is dialed after every other route (not skipped), until
/// it connects again or the network changes.
#[tokio::test(start_paused = true)]
async fn a_broken_route_is_dialed_last_until_it_connects_or_the_network_changes() {
    let state = tempfile::tempdir().unwrap();
    let routes = vec![
        test_route("wss://a.example/v1/link"),
        test_route("wss://b.example/v1/link"),
        test_route("wss://c.example/v1/link"),
    ];
    let (network, probe) = switchable(1);
    let memory =
        LastGoodRoute::open_on(Some(state.path()), Some(DAEMON), None).unwrap().watching(probe);
    assert_eq!(memory.late(&routes), 0);
    memory.failed(&routes[0].endpoint);
    assert_eq!(memory.late(&routes), 0b001);

    // Every route fails: the broken one is still dialed, last.
    let attempt = TimedAttempt::new(vec![Duration::from_millis(10); 3], vec![false; 3]);
    let _ = select_initial_route_from(
        &routes,
        RouteOrder::serial(None).with_late(memory.late(&routes)),
        SessionId([27; 16]),
        LanePolicy::Single,
        AuthKind::Enrolled,
        false,
        &attempt,
    )
    .await;
    assert_eq!(attempt.dialed(), [1, 2, 0]);

    // Raced too: the broken route starts after the others.
    let attempt = TimedAttempt::new(vec![Duration::from_millis(400); 3], vec![false, false, true]);
    let selected = select_initial_route_from(
        &routes,
        RouteOrder::raced(None, RouteRace::after(None)).with_late(memory.late(&routes)),
        SessionId([28; 16]),
        LanePolicy::Single,
        AuthKind::Enrolled,
        false,
        &attempt,
    )
    .await
    .unwrap();
    assert_eq!((selected, attempt.dialed()), (2, vec![1, 2, 0]));

    // Five minutes later it is still broken; a success clears it.
    tokio::time::advance(Duration::from_secs(299)).await;
    assert_eq!(memory.late(&routes), 0b001);
    memory.connected(&routes[0].endpoint);
    assert_eq!(memory.late(&routes), 0);

    // A new network forgets every broken mark.
    memory.failed(&routes[1].endpoint);
    assert_eq!(memory.late(&routes), 0b010);
    network.store(2, Ordering::Release);
    assert_eq!(memory.late(&routes), 0);
}

/// Raced over `routes` with `first` leading: time to connected and the route.
async fn raced_launch(
    routes: &[ResolvedRouteCandidate],
    first: Option<usize>,
    race: RouteRace,
    attempt: &TimedAttempt,
) -> Result<(Duration, usize), String> {
    let started = tokio::time::Instant::now();
    select_initial_route_from(
        routes,
        RouteOrder::raced(first, race),
        SessionId([24; 16]),
        LanePolicy::Single,
        AuthKind::Enrolled,
        false,
        attempt,
    )
    .await
    .map(|selected| (started.elapsed(), selected))
    .map_err(|error| error.to_string())
}

/// The duress number for the first launch, which the memory cannot help: route 0 black-holed
/// (it answers only when its whole budget is up), route 1 connects in 30 ms. Serial, the first
/// launch waits out route 0; raced, route 1 starts after the 250 ms stagger and wins, and
/// route 0's dial is dropped unanswered. Virtual (paused) time.
#[tokio::test(start_paused = true)]
async fn a_raced_first_launch_never_waits_out_a_black_holed_route() {
    let routes = vec![
        test_route("wss://stale-lan.example/v1/link"),
        test_route("wss://working.example/v1/link"),
    ];
    let budget = default_attempt_budget();
    let fresh = || TimedAttempt::new(vec![budget, Duration::from_millis(30)], vec![false, true]);

    let serial = fresh();
    let state = tempfile::tempdir().unwrap();
    let (before, selected) = timed_launch(&routes, state.path(), &serial).await;
    assert_eq!(selected, 1);

    let raced = fresh();
    let (after, selected) =
        raced_launch(&routes, None, RouteRace::after(None), &raced).await.unwrap();
    assert_eq!(selected, 1);
    assert_eq!(raced.dialed(), [0, 1]);
    assert_eq!(raced.answered(), [1], "the black-holed loser was not dropped");
    eprintln!(
        "route 0 black-holed, budget {budget:?}: first launch serial {before:?}, raced {after:?}"
    );
    assert_eq!(before, budget + Duration::from_millis(30));
    assert_eq!(after, cmux_braid_path::race::STAGGER_UNKNOWN + Duration::from_millis(30));
    assert!(after <= Duration::from_secs(1));
}

/// The first route to connect wins even when it started later, and a route that connects
/// within the stagger never starts the next.
#[tokio::test(start_paused = true)]
async fn the_first_to_connect_wins_and_a_fast_route_races_nobody() {
    let routes = vec![
        test_route("wss://slow.example/v1/link"),
        test_route("wss://fast.example/v1/link"),
        test_route("wss://unused.example/v1/link"),
    ];
    let ms = Duration::from_millis;
    // Route 0 connects at 600 ms; route 1 starts at 250 ms and connects at 350 ms; route 2
    // starts at 500 ms and is dropped.
    let attempt = TimedAttempt::new(vec![ms(600), ms(100), ms(400)], vec![true; 3]);
    let (took, selected) =
        raced_launch(&routes, None, RouteRace::after(None), &attempt).await.unwrap();
    assert_eq!((took, selected), (ms(350), 1));
    assert_eq!(attempt.dialed(), [0, 1]);
    assert_eq!(attempt.answered(), [1]);

    let attempt = TimedAttempt::new(vec![ms(40), ms(1), ms(1)], vec![true; 3]);
    let (took, selected) =
        raced_launch(&routes, None, RouteRace::after(None), &attempt).await.unwrap();
    assert_eq!((took, selected), (ms(40), 0));
    assert_eq!(attempt.dialed(), [0], "a route that connected within the stagger raced");
}

/// A route that fails starts the next at once, not after the stagger.
#[tokio::test(start_paused = true)]
async fn a_failed_route_starts_the_next_at_once() {
    let routes = vec![
        test_route("wss://refused.example/v1/link"),
        test_route("wss://working.example/v1/link"),
    ];
    let ms = Duration::from_millis;
    let attempt = TimedAttempt::new(vec![ms(5), ms(30)], vec![false, true]);
    let (took, selected) =
        raced_launch(&routes, None, RouteRace::after(None), &attempt).await.unwrap();
    assert_eq!((took, selected), (ms(35), 1));
}

/// The stagger follows the leading route's remembered connect time: `max(250 ms, 1.5 ×)`, at
/// most 2 s; the memory keeps the time across launches.
#[tokio::test(start_paused = true)]
async fn the_stagger_follows_the_remembered_connect_time() {
    let ms = Duration::from_millis;
    assert_eq!(RouteRace::after(None).stagger, ms(250));
    assert_eq!(RouteRace::after(Some(ms(20))).stagger, cmux_braid_path::stagger_floor());
    assert_eq!(RouteRace::after(None).stagger, cmux_braid_path::race::STAGGER_UNKNOWN);
    assert_eq!(RouteRace::after(Some(ms(400))).stagger, ms(600));
    assert_eq!(RouteRace::after(Some(ms(9_000))).stagger, Duration::from_secs(2));

    let state = tempfile::tempdir().unwrap();
    let routes = vec![test_route("wss://a.example/v1/link"), test_route("wss://b.example/v1/link")];
    let memory = LastGoodRoute::open(Some(state.path()), Some(DAEMON)).unwrap();
    memory.connected_in(&routes[1].endpoint, ms(400));
    // The write runs behind (F2); shadowing keeps this memory alive, so let it land first.
    assert!(memory.flush(Duration::from_secs(10)));
    let memory = LastGoodRoute::open(Some(state.path()), Some(DAEMON)).unwrap();
    assert_eq!(memory.first(&routes, false), Some(1));
    assert_eq!(memory.connect_time(), Some(ms(400)));
    // Within a quarter: kept as is. Further: rewritten.
    memory.connected_in(&routes[1].endpoint, ms(450));
    assert_eq!(memory.connect_time(), Some(ms(400)));
    memory.connected_in(&routes[1].endpoint, ms(100));
    assert!(memory.flush(Duration::from_secs(10)));
    assert_eq!(
        LastGoodRoute::open(Some(state.path()), Some(DAEMON)).unwrap().connect_time(),
        Some(ms(100))
    );

    // Leading route 1 remembered at 400 ms: route 0 starts beside it only at 600 ms.
    let attempt = TimedAttempt::new(vec![ms(10), ms(700)], vec![true, true]);
    let (took, selected) =
        raced_launch(&routes, Some(1), RouteRace::after(Some(ms(400))), &attempt).await.unwrap();
    assert_eq!((took, selected), (ms(610), 0));
    assert_eq!(attempt.dialed(), [1, 0]);
}

/// Every raced route failing lists each failure in dial order, whichever answered first.
#[tokio::test(start_paused = true)]
async fn a_raced_pass_that_fails_lists_failures_in_dial_order() {
    let routes = vec![test_route("wss://a.example/v1/link"), test_route("wss://b.example/v1/link")];
    let ms = Duration::from_millis;
    // Route 0 fails at 900 ms, route 1 (started at 250 ms) at 260 ms.
    let attempt = TimedAttempt::new(vec![ms(900), ms(10)], vec![false, false]);
    let text = raced_launch(&routes, None, RouteRace::after(None), &attempt).await.unwrap_err();
    let a = text.find("wss://a.example/: route 0 timed out").expect(&text);
    let b = text.find("wss://b.example/: route 1 timed out").expect(&text);
    assert!(a < b, "{text}");
}

/// Reconnect route `index` answers with a group after `delays[index]`, or fails.
struct TimedReconnect {
    delays: Vec<Duration>,
    ok: Vec<bool>,
    answered: std::sync::Mutex<Vec<usize>>,
}

#[async_trait]
impl ReconnectRouteAttempt<usize> for TimedReconnect {
    async fn connect(
        &self,
        index: usize,
        _request: ConnectRequest,
        _auth: AuthKind,
    ) -> Result<usize, ProviderError> {
        tokio::time::sleep(self.delays[index]).await;
        self.answered.lock().unwrap().push(index);
        if self.ok[index] {
            Ok(index)
        } else {
            Err(ProviderError::Transport(format!("route {index} timed out")))
        }
    }
}

/// An established link whose route failed: the reconnect pass starts one past it, at a
/// black-holed route. Serial, it waits that route's whole budget; raced, the next route starts
/// after the stagger and wins. Virtual (paused) time.
#[tokio::test(start_paused = true)]
async fn a_raced_reconnect_never_waits_out_a_black_holed_route() {
    let routes = vec![
        test_route("wss://failed.example/v1/link"),
        test_route("wss://black-holed.example/v1/link"),
        test_route("wss://working.example/v1/link"),
    ];
    let budget = default_attempt_budget();
    let ms = Duration::from_millis;
    let mut took = Vec::new();
    for race in [None, Some(RouteRace::after(None))] {
        let attempt = TimedReconnect {
            delays: vec![ms(1), budget, ms(30)],
            ok: vec![false, false, true],
            answered: Default::default(),
        };
        let started = tokio::time::Instant::now();
        let (index, group) = route_race::select_reconnect_routes(
            &routes,
            1,
            race,
            SessionId([25; 16]),
            LanePolicy::Single,
            AuthKind::Enrolled,
            &attempt,
        )
        .await
        .unwrap();
        assert_eq!((index, group), (2, 2));
        took.push(started.elapsed());
    }
    eprintln!("reconnect, route 1 black-holed: serial {:?}, raced {:?}", took[0], took[1]);
    assert_eq!(took, [budget + ms(30), cmux_braid_path::race::STAGGER_UNKNOWN + ms(30)]);
}

/// The B2 duress number: a laptop dials its daemon at home (the LAN route wins), then at the
/// office (the LAN address is black-holed there, the relay wins), then at home again. Before
/// B2 the one memory held the office's relay, so the home dial put the slower relay first;
/// with a memory per network, home dials the LAN route first again. Virtual (paused) time.
#[tokio::test(start_paused = true)]
async fn coming_home_dials_the_home_route_first_again() {
    let state = tempfile::tempdir().unwrap();
    let routes = vec![
        test_route("wss://192.168.1.20:7443/v1/link"),
        test_route("wss://relay.example/v1/link"),
    ];
    let budget = default_attempt_budget();
    let lan = Duration::from_millis(4);
    let relay = Duration::from_millis(180);
    let at_home = || TimedAttempt::new(vec![lan, relay], vec![true, true]);
    let at_office = || TimedAttempt::new(vec![budget, relay], vec![false, true]);

    async fn launch_on(
        network: Option<&str>,
        routes: &[ResolvedRouteCandidate],
        state: &Path,
        attempt: &TimedAttempt,
    ) -> (Duration, usize) {
        let memory =
            LastGoodRoute::open_on(Some(state), Some(DAEMON), network.map(str::to_owned)).unwrap();
        let started = tokio::time::Instant::now();
        let selected = select_initial_route_from(
            routes,
            RouteOrder::serial(memory.first(routes, false)),
            SessionId([21; 16]),
            LanePolicy::Single,
            AuthKind::Enrolled,
            false,
            attempt,
        )
        .await
        .unwrap();
        memory.connected(&routes[selected].endpoint);
        (started.elapsed(), selected)
    }

    let mut took = Vec::new();
    for (label, network) in [("before B2", None), ("after B2", Some(("home", "office")))] {
        let dir = state.path().join(label.replace(' ', "-"));
        let (home, office) = network.unzip();
        let (_, selected) = launch_on(home, &routes, &dir, &at_home()).await;
        assert_eq!(selected, 0);
        let (_, selected) = launch_on(office, &routes, &dir, &at_office()).await;
        assert_eq!(selected, 1);
        let back = at_home();
        let (home_again, selected) = launch_on(home, &routes, &dir, &back).await;
        took.push((label, home_again, selected, back.dialed()));
    }
    eprintln!("home, office, home again (LAN {lan:?}, relay {relay:?}): {took:?}");
    assert_eq!(took[0].1, relay, "before: the office's relay first at home");
    assert_eq!((took[0].2, took[0].3.clone()), (1, vec![1]));
    assert_eq!(took[1].1, lan, "after: the home LAN route first at home");
    assert_eq!((took[1].2, took[1].3.clone()), (0, vec![0]));
}

/// A route that fails on one network is forgotten there and as the latest, but stays the
/// winner on the network it won on. A file from before B2 (no `networks`) reads as the latest.
#[test]
fn a_failure_on_one_network_keeps_the_other_networks_winner() {
    let state = tempfile::tempdir().unwrap();
    let routes = vec![test_route("wss://a.example/v1/link"), test_route("wss://b.example/v1/link")];
    let open = |network: &str| {
        LastGoodRoute::open_on(Some(state.path()), Some(DAEMON), Some(network.to_owned())).unwrap()
    };
    open("home").connected(&routes[0].endpoint);
    open("office").connected(&routes[1].endpoint);
    assert_eq!(open("home").first(&routes, false), Some(0));
    assert_eq!(open("office").first(&routes, false), Some(1));
    // A network never seen takes the latest winner, as before B2.
    assert_eq!(open("cafe").first(&routes, false), Some(1));
    // Route 1 fails at the cafe: forgotten as the latest, kept for the office.
    let cafe = open("cafe");
    cafe.failed(&routes[1].endpoint);
    assert!(cafe.flush(Duration::from_secs(10)));
    assert_eq!(cafe.first(&routes, false), None);
    assert_eq!(open("cafe").first(&routes, false), None);
    assert_eq!(open("office").first(&routes, false), Some(1));
    assert_eq!(open("home").first(&routes, false), Some(0));

    // A file written before B2.
    let path = state.path().join(route_last_good::FILE_NAME);
    let hash = {
        let memory = LastGoodRoute::open_on(Some(state.path()), Some([9; 32]), None).unwrap();
        memory.connected(&routes[0].endpoint);
        let file: serde_json::Value = serde_json::from_slice(&fs::read(&path).unwrap()).unwrap();
        file["daemons"][&"09".repeat(32)]["route"].as_str().unwrap().to_owned()
    };
    let now =
        std::time::SystemTime::now().duration_since(std::time::UNIX_EPOCH).unwrap().as_millis()
            as u64;
    let text = serde_json::json!({"version": 1, "daemons": {
        "07".repeat(32): {"route": hash, "at": now, "connectMs": 12}
    }});
    fs::write(&path, serde_json::to_vec(&text).unwrap()).unwrap();
    let memory = open("home");
    assert_eq!(memory.first(&routes, false), Some(0));
    assert_eq!(memory.connect_time(), Some(Duration::from_millis(12)));
    // Kept on the first win here, as this network's own.
    memory.connected(&routes[0].endpoint);
    let file: serde_json::Value = serde_json::from_slice(&fs::read(&path).unwrap()).unwrap();
    assert_eq!(file["daemons"][&"07".repeat(32)]["networks"]["home"]["route"], hash.as_str());
}

/// At most 16 networks are kept per daemon, the oldest dropped first.
#[test]
fn networks_per_daemon_are_bounded() {
    let state = tempfile::tempdir().unwrap();
    let route = test_route("wss://a.example/v1/link");
    for network in 0..20 {
        LastGoodRoute::open_on(Some(state.path()), Some(DAEMON), Some(format!("n{network:02}")))
            .unwrap()
            .connected(&route.endpoint);
        std::thread::sleep(Duration::from_millis(2));
    }
    let path = state.path().join(route_last_good::FILE_NAME);
    let file: serde_json::Value = serde_json::from_slice(&fs::read(&path).unwrap()).unwrap();
    let networks = file["daemons"][&"07".repeat(32)]["networks"].as_object().unwrap();
    assert_eq!(networks.len(), 16);
    assert!(networks.contains_key("n19") && !networks.contains_key("n03"));
}

/// The A/B for RFD 0164's B1 adoption: every timing above, on the pass's own loop
/// (`CMUX_ROUTE_RACE_BRAID=0`) and on Braid's racer, comes out the same.
#[tokio::test(start_paused = true)]
async fn braids_racer_and_the_own_loop_time_every_pass_the_same() {
    let routes = vec![
        test_route("wss://a.example/v1/link"),
        test_route("wss://b.example/v1/link"),
        test_route("wss://c.example/v1/link"),
    ];
    let ms = Duration::from_millis;
    let budget = default_attempt_budget();
    type Case = (Vec<Duration>, Vec<bool>, Option<usize>, Option<RouteRace>, Option<usize>);
    let raced = Some(RouteRace::after(None));
    let cases: Vec<Case> = vec![
        (vec![budget, ms(30), ms(30)], vec![false, true, true], None, raced, None),
        (vec![ms(600), ms(100), ms(400)], vec![true; 3], None, raced, None),
        (vec![ms(5), ms(30), ms(30)], vec![false, true, true], None, raced, None),
        (
            vec![ms(10), ms(700), ms(700)],
            vec![true; 3],
            Some(1),
            Some(RouteRace::after(Some(ms(400)))),
            None,
        ),
        (vec![ms(900), ms(10), ms(10)], vec![false; 3], None, raced, None),
        (vec![ms(50), ms(20), ms(20)], vec![false, false, true], Some(2), None, None),
        // A preferred route beside a remembered fallback: it wins, it fails at once, it is
        // black-holed, and every route fails.
        (vec![ms(10), ms(60), ms(60)], vec![true; 3], Some(1), raced, Some(0)),
        (vec![ms(5), ms(60), ms(60)], vec![false, true, true], Some(1), raced, Some(0)),
        (vec![budget, ms(60), ms(60)], vec![false, true, true], Some(1), raced, Some(0)),
        (vec![ms(5), ms(300), ms(30)], vec![false, false, true], Some(1), raced, Some(0)),
        (vec![ms(5), ms(30), ms(40)], vec![false; 3], Some(2), raced, Some(0)),
    ];
    for (delays, ok, first, race, beside) in cases {
        let mut runs = Vec::new();
        for own in [true, false] {
            route_race::own_loops_for_test(own);
            let attempt = TimedAttempt::new(delays.clone(), ok.clone());
            let started = tokio::time::Instant::now();
            let result = select_initial_route_from(
                &routes,
                RouteOrder { first, race, late: 0, beside },
                SessionId([26; 16]),
                LanePolicy::Single,
                AuthKind::Enrolled,
                false,
                &attempt,
            )
            .await
            .map_err(|error| error.to_string());
            runs.push((started.elapsed(), result, attempt.dialed()));
        }
        route_race::own_loops_for_test(false);
        assert_eq!(
            runs[0], runs[1],
            "delays {delays:?} ok {ok:?} first {first:?} race {race:?} beside {beside:?}"
        );
    }

    // Reconnect: route 1 black-holed, raced and serial.
    for race in [None, Some(RouteRace::after(None))] {
        let mut took = Vec::new();
        for own in [true, false] {
            route_race::own_loops_for_test(own);
            let attempt = TimedReconnect {
                delays: vec![ms(1), budget, ms(30)],
                ok: vec![false, false, true],
                answered: Default::default(),
            };
            let started = tokio::time::Instant::now();
            let won = route_race::select_reconnect_routes(
                &routes,
                1,
                race,
                SessionId([27; 16]),
                LanePolicy::Single,
                AuthKind::Enrolled,
                &attempt,
            )
            .await
            .unwrap();
            took.push((started.elapsed(), won));
        }
        route_race::own_loops_for_test(false);
        assert_eq!(took[0], took[1], "reconnect race {race:?}");
    }
}

/// No dial waits on the disk (cmuxterm-hq#37116 F2): with every write to the file taking
/// 400 ms, a connect and five legs' outcomes (a race's winner and its dropped losers) return at
/// once, and what they changed lands in at most two writes. Before, each one wrote inline: the
/// six took 2.4 s on the dial's task.
#[test]
fn a_dial_never_waits_on_a_slow_disk_and_its_writes_coalesce() {
    let state = tempfile::tempdir().unwrap();
    let path = state.path().join(route_last_good::FILE_NAME);
    let delay = Duration::from_millis(400);
    *route_last_good::SLOW_DISK.lock().unwrap() = Some((path.clone(), delay));
    let before = route_last_good::SLOW_WRITES.load(Ordering::SeqCst);
    let routes = vec![test_route("wss://a.example/v1/link"), test_route("wss://b.example/v1/link")];
    let memory = LastGoodRoute::open(Some(state.path()), Some(DAEMON)).unwrap();

    let started = std::time::Instant::now();
    memory.connected_in(&routes[1].endpoint, Duration::from_millis(30));
    memory.leg(&routes[1].endpoint, cmux_braid_path::Outcome::Won);
    for _ in 0..4 {
        memory.leg(&routes[0].endpoint, cmux_braid_path::Outcome::Outrun);
    }
    let took = started.elapsed();
    assert!(took < delay / 4, "the dial waited on the disk: {took:?}");

    assert!(memory.flush(Duration::from_secs(10)));
    let writes = route_last_good::SLOW_WRITES.load(Ordering::SeqCst) - before;
    *route_last_good::SLOW_DISK.lock().unwrap() = None;
    assert!((1..=2).contains(&writes), "six changes took {writes} writes");
    let file: serde_json::Value = serde_json::from_slice(&fs::read(&path).unwrap()).unwrap();
    assert_eq!(file["legs"]["wss"]["won"], 1, "{file}");
    assert_eq!(file["legs"]["wss"]["outrun"], 4, "{file}");
    assert_eq!(
        LastGoodRoute::open(Some(state.path()), Some(DAEMON)).unwrap().first(&routes, false),
        Some(1),
        "the connect is on disk"
    );
}

/// cmuxterm-hq#37116 F1, the duress number: the preferred route (0, the LAN) was down for one
/// launch, so the relay (1) won and is remembered with its 60 ms connect. The LAN is back and
/// connects in 10 ms. Before, the remembered relay led with a 100 ms stagger, connected at
/// 60 ms, won and was remembered again: the LAN was never dialed on any later launch. Now the
/// LAN starts beside the relay, wins at 10 ms, is remembered, and leads the next launch.
/// Virtual (paused) time.
#[tokio::test(start_paused = true)]
async fn a_remembered_fallback_gives_way_to_the_preferred_route_once_it_answers() {
    let routes =
        vec![test_route("wss://lan.example/v1/link"), test_route("wss://relay.example/v1/link")];
    let ms = Duration::from_millis;
    let state = tempfile::tempdir().unwrap();
    LastGoodRoute::open(Some(state.path()), Some(DAEMON))
        .unwrap()
        .connected_in(&routes[1].endpoint, ms(60));
    let launch = |beside: bool| {
        let state = state.path().to_owned();
        let routes = routes.clone();
        async move {
            let memory = LastGoodRoute::open(Some(&state), Some(DAEMON)).unwrap();
            let first = memory.first(&routes, false);
            let order = RouteOrder::raced(first, RouteRace::after(memory.connect_time()));
            let order =
                if beside { order.with_beside(preferred_beside(&routes, first, 0)) } else { order };
            let attempt = TimedAttempt::new(vec![ms(10), ms(60)], vec![true, true]);
            let started = tokio::time::Instant::now();
            let selected = select_initial_route_from(
                &routes,
                order,
                SessionId([28; 16]),
                LanePolicy::Single,
                AuthKind::Enrolled,
                false,
                &attempt,
            )
            .await
            .unwrap();
            let took = started.elapsed();
            memory.connected_in(&routes[selected].endpoint, took);
            (took, selected, attempt.dialed())
        }
    };

    // Before: three launches, the relay every time, the LAN never dialed.
    for _ in 0..3 {
        assert_eq!(launch(false).await, (ms(60), 1, vec![1]));
    }
    // Now: the LAN wins beside the relay, and the next launch leads with it alone.
    assert_eq!(launch(true).await, (ms(10), 0, vec![1, 0]));
    assert_eq!(launch(true).await, (ms(10), 0, vec![0]));
    eprintln!("LAN back after a relay launch: before 60 ms on the relay forever; now 10 ms");
}

/// The preferred route started beside a fallback never slows the launch: black-holed or
/// refused, the fallback still connects when it would alone, and the dead route goes late.
#[tokio::test(start_paused = true)]
async fn a_dead_preferred_route_beside_the_fallback_costs_the_launch_nothing() {
    let routes =
        vec![test_route("wss://lan.example/v1/link"), test_route("wss://relay.example/v1/link")];
    let ms = Duration::from_millis;
    for lan in [default_attempt_budget(), ms(5)] {
        let attempt = TimedAttempt::new(vec![lan, ms(60)], vec![false, true]);
        let started = tokio::time::Instant::now();
        let selected = select_initial_route_from(
            &routes,
            RouteOrder::raced(Some(1), RouteRace::after(Some(ms(60)))).with_beside(Some(0)),
            SessionId([29; 16]),
            LanePolicy::Single,
            AuthKind::Enrolled,
            false,
            &attempt,
        )
        .await
        .unwrap();
        assert_eq!((started.elapsed(), selected), (ms(60), 1), "LAN answering at {lan:?}");
    }
}

/// Which route starts beside the remembered one: the first candidate ahead of it, skipping a
/// broken one and an SSH route (its bootstrap is too heavy for every launch); none when the
/// remembered route is already first or nothing is remembered.
#[test]
fn the_route_beside_a_fallback_is_the_first_live_one_ahead_of_it() {
    let routes = vec![
        test_route("ssh://box.example"),
        test_route("wss://lan.example/v1/link"),
        test_route("wss://direct.example/v1/link"),
        test_route("wss://relay.example/v1/link"),
    ];
    assert_eq!(preferred_beside(&routes, Some(3), 0), Some(1));
    assert_eq!(preferred_beside(&routes, Some(3), 1 << 1), Some(2));
    assert_eq!(preferred_beside(&routes, Some(3), (1 << 1) | (1 << 2)), None);
    assert_eq!(preferred_beside(&routes, Some(1), 0), None);
    assert_eq!(preferred_beside(&routes, Some(0), 0), None);
    assert_eq!(preferred_beside(&routes, None, 0), None);
}

/// hq#37116 F3: a cancelled SSH bootstrap (the client is shutting down mid-install) says nothing
/// about the route, so the route stays remembered and goes first on the next launch. A bootstrap
/// that really fails (ssh exits 255) still forgets it.
#[tokio::test]
async fn a_cancelled_ssh_bootstrap_keeps_the_remembered_route() {
    let directory = tempfile::tempdir().unwrap();
    let state = directory.path().join("client");
    let endpoint = Url::parse("ssh://cmux@10.0.0.7").unwrap();

    for (case, script, cancelled) in [("cancel", "sleep 30\n", true), ("dead", "exit 255\n", false)]
    {
        let ssh_binary = directory.path().join(format!("ssh-{case}"));
        write_executable(&ssh_binary, format!("#!/bin/sh\n{script}"));
        let ssh = SshProviderConfig {
            ssh_binary: ssh_binary.to_string_lossy().into_owned(),
            ..SshProviderConfig::default()
        };
        let mut options = reconnect_test_options(vec![
            test_route("wss://a.example/v1/link"),
            test_route("ssh://cmux@10.0.0.7"),
        ]);
        options.providers = test_providers(ssh.clone());
        options.ssh = ssh;
        options.ssh_bootstrap.forced_command = false;
        options.ssh_bootstrap.attempt_timeout = Duration::from_secs(30);
        options.state_dir = state.clone();

        LastGoodRoute::open(Some(&state), Some(DAEMON)).unwrap().connected(&endpoint);
        let memory = LastGoodRoute::open(Some(&state), Some(DAEMON)).unwrap();
        assert_eq!(memory.first(&options.routes, false), Some(1), "{case}");

        let (shutdown_tx, shutdown_rx) = watch::channel(false);
        let attempt = RuntimeInitialRouteAttempt {
            options: &options,
            shutdown: shutdown_rx,
            last_good: Some(&memory),
        };
        let bootstrap = attempt.bootstrap_ssh(&endpoint, false);
        tokio::pin!(bootstrap);
        if cancelled {
            // The bootstrap is mid-connect (the stand-in ssh hangs) when the client cancels.
            assert!(
                tokio::time::timeout(Duration::from_millis(200), &mut bootstrap).await.is_err(),
                "the hanging bootstrap returned before the cancel"
            );
            shutdown_tx.send(true).unwrap();
        }
        let Err(error) = tokio::time::timeout(Duration::from_secs(10), bootstrap)
            .await
            .expect("the bootstrap did not end")
        else {
            panic!("{case}: the bootstrap succeeded");
        };

        let remembered = if cancelled { Some(1) } else { None };
        if cancelled {
            assert!(
                matches!(
                    error,
                    InitialRouteAttemptError::Fatal(ref e) if e.is::<SshBootstrapInterrupted>()
                ),
                "a cancel must end selection as a cancel, not a route failure"
            );
        }
        assert_eq!(memory.first(&options.routes, false), remembered, "{case}: in memory");
        assert!(memory.flush(Duration::from_secs(10)), "{case}: the write runs behind; it ends");
        assert_eq!(
            LastGoodRoute::open(Some(&state), Some(DAEMON)).unwrap().first(&options.routes, false),
            remembered,
            "{case}: on disk"
        );
    }
}
