//! Duplicate send during a switch (RFD 0164 A5), on a paused clock with the real
//! `RemoteDaemon` and `ClientConnection` over in-memory links.
//!
//! A link freezes for a moment (a false suspicion or a short stall), make before break (A4)
//! moves the session to a slower route, and the first link comes back. Without A5 every
//! keystroke and its echo now take the slow route's round trip; with A5 the interactive lane
//! still rides the old link for the window, the receiver keeps whichever copy lands first,
//! and the echo comes back at the fast link's round trip. When the window ends the old link
//! closes and the slow route carries alone.
//!
//! The flag is process wide, so this file is one test that measures off, then on.
//!
//! Run (from `cmux-tui/`): `cargo test -p cmux-remote --test it_e2e_env switch_duplicate_e2e:: -- --nocapture`.

use std::collections::VecDeque;
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{Arc, Mutex, MutexGuard, PoisonError};
use std::time::Duration;

use async_trait::async_trait;
use bytes::Bytes;
use cmux_remote::connection::{
    ClientConnection, ClientConnectionConfig, ReconnectGroupSource, ReconnectPolicy,
};
use cmux_remote::crypto::{ClientAuthMode, NetworkPeer, StaticIdentity};
use cmux_remote::daemon::{DaemonSessionPolicy, InboundLink, RemoteDaemon};
use cmux_remote::identity::AuthDatabase;
use cmux_remote::link::{FrameLink, LinkError};
use cmux_remote::observability::TransportSnapshot;
use cmux_remote::provider::{
    CarrierEvidence, LinkGroup, LinkRequest, ProviderCapabilities, ProviderError,
};
use cmux_remote::session::SessionLimits;
use cmux_remote::switch_duplicate;
use cmux_remote_protocol::{FrameFlags, Lane, LanePolicy, SessionId};
use tempfile::TempDir;
use tokio::sync::{mpsc, watch};
use tokio::time::Instant;

const MAXIMUM_FRAME_BYTES: usize = 65_535;
/// The slow route's one-way delay: a 300 ms round trip.
const SLOW_ONE_WAY: Duration = Duration::from_millis(150);
const WINDOW: Duration = Duration::from_secs(3);
const ECHO_STREAM: u64 = 9;

fn lock<T>(m: &Mutex<T>) -> MutexGuard<'_, T> {
    m.lock().unwrap_or_else(PoisonError::into_inner)
}

/// One direction of one in-memory link; every frame is due `delay` after it was sent.
#[derive(Default)]
struct Pipe {
    state: Mutex<PipeState>,
    changed: watch::Sender<u64>,
}

#[derive(Default)]
struct PipeState {
    queue: VecDeque<(Instant, Bytes)>,
    finished: bool,
    cut: bool,
    /// Frozen: a send waits, nothing arrives.
    held: bool,
}

impl Pipe {
    fn poke(&self) {
        self.changed.send_modify(|n| *n = n.wrapping_add(1));
    }

    fn hold(&self, held: bool) {
        lock(&self.state).held = held;
        self.poke();
    }
}

struct MemLink {
    out: Arc<Pipe>,
    inc: Arc<Pipe>,
    delay: Duration,
}

#[async_trait]
impl FrameLink for MemLink {
    fn description(&self) -> &str {
        "memory link"
    }

    fn maximum_frame_bytes(&self) -> usize {
        MAXIMUM_FRAME_BYTES
    }

    async fn send(&self, frame: Bytes) -> Result<(), LinkError> {
        let mut changed = self.out.changed.subscribe();
        loop {
            changed.borrow_and_update();
            {
                let mut s = lock(&self.out.state);
                if s.cut || s.finished {
                    return Err(LinkError::Closed);
                }
                if !s.held {
                    s.queue.push_back((Instant::now() + self.delay, frame));
                    break;
                }
            }
            if changed.changed().await.is_err() {
                return Err(LinkError::Closed);
            }
        }
        self.out.poke();
        Ok(())
    }

    async fn receive(&self) -> Result<Option<Bytes>, LinkError> {
        let mut changed = self.inc.changed.subscribe();
        loop {
            changed.borrow_and_update();
            let due = {
                let mut s = lock(&self.inc.state);
                if s.cut {
                    return Err(LinkError::Transport("memory link cut".into()));
                }
                if s.held {
                    None
                } else if let Some((at, _)) = s.queue.front() {
                    if *at <= Instant::now() {
                        return Ok(s.queue.pop_front().map(|(_, frame)| frame));
                    }
                    Some(*at)
                } else if s.finished {
                    return Ok(None);
                } else {
                    None
                }
            };
            match due {
                Some(at) => {
                    tokio::select! {
                        () = tokio::time::sleep_until(at) => {}
                        _ = changed.changed() => {}
                    }
                }
                None => {
                    if changed.changed().await.is_err() {
                        return Ok(None);
                    }
                }
            }
        }
    }

    async fn close(&self) -> Result<(), LinkError> {
        lock(&self.out.state).finished = true;
        self.out.poke();
        {
            let mut s = lock(&self.inc.state);
            s.cut = true;
            s.queue.clear();
        }
        self.inc.poke();
        Ok(())
    }
}

struct TestGroup {
    name: &'static str,
    daemon: Arc<RemoteDaemon>,
    evidence: CarrierEvidence,
    delay: Duration,
    /// Frozen: every link, the ones dialed meanwhile too, carries nothing until thawed.
    frozen: AtomicBool,
    links: Mutex<Vec<(Arc<Pipe>, Arc<Pipe>)>>,
}

impl TestGroup {
    fn new(name: &'static str, daemon: Arc<RemoteDaemon>, delay: Duration) -> Arc<Self> {
        Arc::new(Self {
            name,
            daemon,
            evidence: CarrierEvidence::Relay { provider: "test".into() },
            delay,
            frozen: AtomicBool::new(false),
            links: Mutex::new(Vec::new()),
        })
    }

    fn freeze(&self, held: bool) {
        self.frozen.store(held, Ordering::Release);
        for (up, down) in lock(&self.links).iter() {
            up.hold(held);
            down.hold(held);
        }
    }
}

#[async_trait]
impl LinkGroup for TestGroup {
    fn description(&self) -> &str {
        self.name
    }

    fn capabilities(&self) -> ProviderCapabilities {
        ProviderCapabilities::MULTI_STREAM
    }

    fn evidence(&self) -> &CarrierEvidence {
        &self.evidence
    }

    async fn transport_snapshot(&self) -> TransportSnapshot {
        TransportSnapshot { provider: "test".into(), route: self.name.into(), selected_path: None }
    }

    async fn open(&self, _request: LinkRequest) -> Result<Box<dyn FrameLink>, ProviderError> {
        let up = Arc::new(Pipe::default());
        let down = Arc::new(Pipe::default());
        {
            let mut links = lock(&self.links);
            if self.frozen.load(Ordering::Acquire) {
                up.hold(true);
                down.hold(true);
            }
            links.push((up.clone(), down.clone()));
        }
        let client = MemLink { out: up.clone(), inc: down.clone(), delay: self.delay };
        let server = MemLink { out: down, inc: up, delay: self.delay };
        let daemon = self.daemon.clone();
        tokio::spawn(async move {
            let _ = daemon
                .accept(InboundLink::trusted_network(Box::new(server), NetworkPeer::Relay))
                .await;
        });
        Ok(Box::new(client))
    }

    async fn close(&self) -> Result<(), ProviderError> {
        Ok(())
    }
}

/// Redials go to the slow route.
struct SlowRoute(Arc<TestGroup>);

#[async_trait]
impl ReconnectGroupSource for SlowRoute {
    async fn next_group(&self) -> Result<Arc<dyn LinkGroup>, ProviderError> {
        Ok(self.0.clone())
    }

    fn alternates(&self) -> Option<usize> {
        Some(1)
    }
}

struct Harness {
    _dir: TempDir,
    fast: Arc<TestGroup>,
    client: Arc<ClientConnection>,
    echoes: mpsc::UnboundedReceiver<Bytes>,
    stop: Arc<AtomicBool>,
}

async fn harness() -> Harness {
    let dir = TempDir::new().unwrap();
    let auth = AuthDatabase::load_or_create(dir.path(), "switch-duplicate", false).unwrap();
    let (daemon, mut accepted) = RemoteDaemon::with_policy(
        auth,
        SessionLimits::default(),
        DaemonSessionPolicy { resume_lease: Duration::from_secs(600) },
    )
    .unwrap();
    // The daemon's application echoes every interactive frame, as a shell echoes a key.
    tokio::spawn(async move {
        while let Some(connection) = accepted.recv().await {
            tokio::spawn(async move {
                while let Ok(Some(frame)) = connection.receive().await {
                    if frame.lane == Lane::Interactive {
                        let _ = connection
                            .send(
                                Lane::Interactive,
                                frame.stream,
                                frame.payload,
                                FrameFlags::empty(),
                            )
                            .await;
                    }
                }
            });
        }
    });
    let expected = daemon.auth().identity().public_key();
    let fast = TestGroup::new("fast route", daemon.clone(), Duration::ZERO);
    let slow = TestGroup::new("slow route", daemon, SLOW_ONE_WAY);
    let client = ClientConnection::connect_with_reconnect_groups(
        fast.clone(),
        ClientConnectionConfig {
            sleep: cmux_remote::connection::FarSleep::Untold("a test machine never pauses"),
            identity: StaticIdentity::generate().unwrap(),
            expected_daemon: Some(expected),
            auth: ClientAuthMode::Carrier,
            device_name: "switch-duplicate".into(),
            session: SessionId([5; 16]),
            lane_policy: LanePolicy::Single,
            limits: SessionLimits::default(),
            reconnect: ReconnectPolicy {
                full_jitter: false,
                suspect_after: Some(Duration::from_secs(1)),
                ..ReconnectPolicy::default()
            },
        },
        Some(Arc::new(SlowRoute(slow)) as Arc<dyn ReconnectGroupSource>),
    )
    .await
    .unwrap();
    let (echo, echoes) = mpsc::unbounded_channel();
    let stop = Arc::new(AtomicBool::new(false));
    let reader = client.clone();
    let stopped = stop.clone();
    tokio::spawn(async move {
        while let Ok(Some(frame)) = reader.receive().await {
            if stopped.load(Ordering::Acquire) {
                return;
            }
            if frame.lane == Lane::Interactive && frame.stream == ECHO_STREAM {
                let _ = echo.send(frame.payload);
            }
        }
    });
    Harness { _dir: dir, fast, client, echoes, stop }
}

/// One keystroke's round trip: send it, wait for its echo.
async fn echo_rtt(h: &mut Harness, key: u32) -> Duration {
    let payload = Bytes::from(key.to_be_bytes().to_vec());
    let start = Instant::now();
    h.client
        .send(Lane::Interactive, ECHO_STREAM, payload.clone(), FrameFlags::empty())
        .await
        .unwrap();
    loop {
        let echoed = tokio::time::timeout(Duration::from_secs(10), h.echoes.recv())
            .await
            .expect("no echo within 10 s")
            .expect("the reader ended");
        if echoed == payload {
            return start.elapsed();
        }
    }
}

/// Freeze the fast link until make before break moves to the slow route, thaw it, and time
/// keystrokes inside the window and after it.
async fn switch_and_measure(window: Option<Duration>) -> (Vec<Duration>, Vec<Duration>) {
    switch_duplicate::set_window_for_tests(Some(window.unwrap_or(Duration::ZERO)));
    let mut h = harness().await;
    assert!(echo_rtt(&mut h, 0).await < Duration::from_millis(5), "the fast link is slow");
    tokio::time::sleep(Duration::from_millis(2_100)).await;
    let mut generation = h.client.subscribe_generation();
    let before = *generation.borrow_and_update();
    h.fast.freeze(true);
    tokio::time::timeout(Duration::from_secs(20), generation.wait_for(|g| *g != before))
        .await
        .expect("make before break never moved to the slow route")
        .unwrap();
    h.fast.freeze(false);
    // Inside the window: every 200 ms, one keystroke.
    let mut inside = Vec::new();
    for key in 1..=5 {
        inside.push(echo_rtt(&mut h, key).await);
        tokio::time::sleep(Duration::from_millis(200)).await;
    }
    // After it the old link is gone and the slow route carries alone.
    tokio::time::sleep(WINDOW + Duration::from_secs(1)).await;
    let mut after = Vec::new();
    for key in 100..103 {
        after.push(echo_rtt(&mut h, key).await);
    }
    assert_eq!(
        *h.client.subscribe_generation().borrow(),
        *generation.borrow(),
        "the link switched again"
    );
    h.stop.store(true, Ordering::Release);
    let _ = h.client.close().await;
    (inside, after)
}

fn median(samples: &[Duration]) -> Duration {
    let mut sorted = samples.to_vec();
    sorted.sort();
    sorted[sorted.len() / 2]
}

struct WindowOverrideReset;

impl Drop for WindowOverrideReset {
    fn drop(&mut self) {
        switch_duplicate::set_window_for_tests(None);
    }
}

#[tokio::test(start_paused = true)]
async fn a_switch_keeps_keystrokes_on_the_old_link_for_the_window() {
    let _env = crate::env_guard::lock().await;
    let _reset = WindowOverrideReset;
    let (off_inside, off_after) = switch_and_measure(None).await;
    let (on_inside, on_after) = switch_and_measure(Some(WINDOW)).await;
    switch_duplicate::set_window_for_tests(None);
    eprintln!("A5 off: echo inside the window {off_inside:?}, after {off_after:?}");
    eprintln!("A5 on ({WINDOW:?}): echo inside the window {on_inside:?}, after {on_after:?}");
    let slow_rtt = SLOW_ONE_WAY * 2;
    // Off: the slow route's round trip from the switch on.
    assert!(median(&off_inside) >= slow_rtt, "off: {off_inside:?}");
    // On: the old link answers first inside the window.
    assert!(median(&on_inside) < slow_rtt / 4, "on: {on_inside:?}");
    // After the window both carry on the slow route alone, and nothing was lost or reordered.
    assert!(median(&on_after) >= slow_rtt, "on, after the window: {on_after:?}");
    assert!(median(&off_after) >= slow_rtt, "off, after the window: {off_after:?}");
}
