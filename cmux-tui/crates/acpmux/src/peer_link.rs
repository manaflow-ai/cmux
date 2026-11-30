//! One peer link (`peer.rs`): timeouts, retry waits, what clients see while down. A slow
//! peer shows `degraded`/`reconnecting` with last sessions, never dropped.

use crate::rpc::RpcError;
use acpmux_list_types::resume::ResumeErrorClass;
use serde_json::{Value, json};
use std::time::Duration;

/// `ACPMUX_PEER_TIMEOUT_SECS`: connect (handshake 3x); `ACPMUX_PEER_PING_SECS`: ping;
/// `ACPMUX_PEER_REQUEST_SECS`: request; `ACPMUX_PEER_START_SECS`: `session/new`;
/// `ACPMUX_PEER_REPLACE_SECS` (off): replace sooner.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct LinkTimings {
    /// ssh, the tunnel and the WebSocket upgrade; also the remote config read.
    // timeout: a dead route must fail setup so reconnect picks another.
    pub connect: Duration,
    /// `initialize` and `_acpmux/watch` once the WebSocket is open.
    // timeout: long bound for a wedged handshake; the link retries.
    pub handshake: Duration,
    /// A ping goes out this often; any byte from the peer counts as an answer.
    pub ping_every: Duration,
    /// A quiet link's (`Peer::link_quiet`: ready, idle past `peer_demand::QUIET_AFTER`) wait
    /// after an answered ping (`ACPMUX_PEER_QUIET_PING_MS`, 0 off); not counted as silence, any
    /// use resets to `ping_every`. Under `DOUBT_AFTER` (`peer_paths.rs`).
    pub quiet_ping_every: Option<Duration>,
    /// Silent intervals before drop, at first; `SilenceBudget` grows it.
    pub ping_misses: u32,
    /// Ping env set: budget stays fixed.
    pub fixed_silence: bool,
    /// Silent-link checks scale with RTT (`peer_link_quality::probe_wait`, `silence_floor`),
    /// always on; off is for tests.
    pub rtt_adaptive: bool,
    /// `ACPMUX_PEER_REPLACE_SECS`: silence after which a link dials its replacement while
    /// still reading; capped at the budget, `None` = at the budget (`dial_replacement!`).
    pub replace_after: Option<Duration>,
    /// A send stalled this long drops the link; > silence budget (slow uplinks).
    // timeout: a non-reading peer holds all queued writes.
    pub send: Duration,
    /// A link that stayed ready this long starts its next backoff over.
    pub stable_after: Duration,
    /// How long one request waits for the peer's answer.
    // timeout: a peer that never answers nor closes needs a bound.
    pub request: Duration,
    /// Forwarded `session/new` wait, past the peer's own; `Peer::send_request` uses max(this, `request`).
    // timeout: bounds a remote handler that stays connected but never answers.
    pub start: Duration,
    /// `Peer::await_reconnect` wait before `peer_unreachable`; 0: refuse now.
    pub reconnect_wait: Duration,
}

/// Peer's `session/new` budget + link slack.
pub const START_DEFAULT: Duration =
    Duration::from_secs(crate::hub::SESSION_NEW_BUDGET.as_secs() + 15);

impl Default for LinkTimings {
    fn default() -> Self {
        Self {
            connect: Duration::from_secs(30),
            handshake: Duration::from_secs(90),
            // Finds a dead link in 2-2.5 s, not 80, so chats move at once (`session move --from-snapshot`).
            // 2 s = `NETWORK_PROBE`; late peers raise `SilenceBudget`. At 6 s detection was 93% of
            // recovery (scripts/measure/fleet-recovery-bench.py, N=20: 6256 of 6761 ms p50).
            // Leo, 2026-11-24: "I thought we literally measured stuff within, like, you know, sub-second type things"
            ping_every: Duration::from_millis(500),
            // 150 us/ping (cmux#66462): 500 ms cost 6.2% idle CPU at 200 machines; quiet: 2 s.
            quiet_ping_every: Some(Duration::from_secs(2)),
            ping_misses: 4,
            fixed_silence: false,
            rtt_adaptive: true,
            replace_after: None,
            send: Duration::from_secs(80),
            stable_after: Duration::from_secs(60),
            request: Duration::from_secs(600),
            start: START_DEFAULT,
            reconnect_wait: Duration::from_secs(5),
        }
    }
}

impl LinkTimings {
    pub fn from_env() -> Self {
        let secs = |key: &str| {
            std::env::var(key).ok().and_then(|v| v.trim().parse::<u64>().ok()).filter(|n| *n > 0)
        };
        let mut t = Self::default();
        if let Some(n) = secs("ACPMUX_PEER_TIMEOUT_SECS") {
            t.connect = Duration::from_secs(n);
            t.handshake = Duration::from_secs(n * 3);
        }
        if let Some(n) = secs("ACPMUX_PEER_PING_SECS") {
            t.ping_every = Duration::from_secs(n);
            t.fixed_silence = true;
            // A fixed ping is the ping: no quieter one unless that is set too.
            t.quiet_ping_every = None;
        }
        if let Some(ms) = std::env::var("ACPMUX_PEER_QUIET_PING_MS")
            .ok()
            .and_then(|v| v.trim().parse::<u64>().ok())
        {
            t.quiet_ping_every = (ms > 0).then(|| Duration::from_millis(ms));
        }
        t.quiet_ping_every = t.quiet_ping_every.filter(|every| *every > t.ping_every);
        if let Some(n) = std::env::var("ACPMUX_PEER_REPLACE_SECS")
            .ok()
            .and_then(|v| v.trim().parse::<f64>().ok())
            .filter(|n| n.is_finite() && *n > 0.0)
        {
            t.replace_after = Some(Duration::from_secs_f64(n));
        }
        if let Some(n) = secs("ACPMUX_PEER_REQUEST_SECS") {
            t.request = Duration::from_secs(n);
        }
        if let Some(n) = secs("ACPMUX_PEER_START_SECS") {
            t.start = Duration::from_secs(n);
        }
        if let Some(ms) = std::env::var("ACPMUX_PEER_RECONNECT_WAIT_MS")
            .ok()
            .and_then(|v| v.trim().parse::<u64>().ok())
        {
            t.reconnect_wait = Duration::from_millis(ms);
        }
        t
    }

    /// Silence before a drop; `SilenceBudget` grows it.
    pub fn silence_budget(&self) -> Duration {
        self.ping_every * self.ping_misses
    }

    /// Silence before a replacement dial.
    pub fn replace_at(&self, silence: Duration) -> Duration {
        self.replace_after.map_or(silence, |after| after.min(silence))
    }
}

static FRAMES_HEARD: std::sync::atomic::AtomicU64 = std::sync::atomic::AtomicU64::new(0);

/// A peer link read a frame.
pub fn heard_frame() {
    FRAMES_HEARD.fetch_add(1, std::sync::atomic::Ordering::Relaxed);
}

/// Rises while a link is down: net up ([`SilenceBudget::dial_struggled`]).
pub fn frames_heard() -> u64 {
    FRAMES_HEARD.load(std::sync::atomic::Ordering::Relaxed)
}

/// Per-peer silence before links drop: starts at `LinkTimings::silence_budget` (2 s); an answer
/// past half the budget raises it to twice that gap; a silence drop reopening within a connect
/// deadline doubles it; capped at `CAP` (80 s, pre-#38015). After `stable_after` without late
/// answers it halves, not under twice the longest gap. Fixed `ACPMUX_PEER_PING_SECS` pins it.
///
/// A network loss (redial failed or restarted) resets it: run 43783279032 grew it 6 -> 12 -> 20 s
/// from 10 s drops. But a failed redial while other links heard frames ([`frames_heard`]) is a
/// slow peer: resetting then (2026-11-28 21:33Z, 7 s -> 2 s) dropped a loaded lane's link once a
/// minute, each a new `initialize` and 1.3 MB session list.
#[derive(Debug, Clone)]
pub struct SilenceBudget {
    floor: Duration,
    cap: Duration,
    fixed: bool,
    current: Duration,
    /// When the budget last grew or shrank, while it is over the floor.
    moved_at: Option<tokio::time::Instant>,
    /// The longest gap between answers since `moved_at`.
    longest: Duration,
    /// Silence drop; quick reopen doubles.
    dropped_at: Option<tokio::time::Instant>,
    reopen: Duration,
    stable_after: Duration,
    /// A dial failed/restarted with no frame heard elsewhere.
    struggled: bool,
    /// [`frames_heard`] when the last link was dropped for silence or by a probe.
    frames_at_drop: Option<u64>,
    /// The last link was dropped by a request that got no answer (`probe_dropped`).
    probe_dropped: bool,
    /// Probe-dropped link reopened at once: slow peer; wait out the budget till it resets.
    slow_proven: bool,
    /// Smoothed ping RTT and its deviation (RFC 6298), from `answered_in`.
    srtt: Option<Duration>,
    rttvar: Duration,
}

impl SilenceBudget {
    /// The old fixed budget: 4 pings 20 s apart.
    pub const CAP: Duration = Duration::from_secs(80);
    /// Floor after an instant reopen: a live peer 7 s late gets 12 s and flaps once, not thrice.
    pub const SLOW_PEER: Duration = Duration::from_secs(12);

    pub fn new(timings: &LinkTimings) -> Self {
        let floor = timings.silence_budget();
        Self {
            floor,
            cap: Self::CAP.max(floor),
            fixed: timings.fixed_silence,
            current: floor,
            moved_at: None,
            longest: Duration::ZERO,
            dropped_at: None,
            reopen: timings.connect,
            stable_after: timings.stable_after,
            struggled: false,
            frames_at_drop: None,
            probe_dropped: false,
            slow_proven: false,
            srtt: None,
            rttvar: Duration::ZERO,
        }
    }

    pub fn current(&self) -> Duration {
        self.current
    }

    fn raise(&mut self, to: Duration, now: tokio::time::Instant) {
        if self.fixed || to <= self.current {
            return;
        }
        self.current = to.min(self.cap);
        self.moved_at = Some(now);
        self.longest = Duration::ZERO;
    }

    /// The peer answered after `gap` without a byte.
    pub fn answered_after(&mut self, gap: Duration, now: tokio::time::Instant) {
        self.longest = self.longest.max(gap);
        if gap * 2 > self.current {
            self.raise(gap * 2, now);
        }
    }

    /// RFC 6298 smoothing of a late `rtt` (loaded host) sets [`Self::probe_wait`]; budget stays 2x
    /// RTO. cosmic-gray 2026-11-22, load 80-100: 788 drops/3 h, 295 by 2 s probes, 493 at 6-19 s.
    pub fn answered_in(&mut self, rtt: Duration, now: tokio::time::Instant) {
        match self.srtt {
            None => {
                self.srtt = Some(rtt);
                self.rttvar = rtt / 2;
            }
            Some(srtt) => {
                let deviation = srtt.abs_diff(rtt);
                self.rttvar = (self.rttvar * 3 + deviation) / 4;
                self.srtt = Some((srtt * 7 + rtt) / 8);
            }
        }
        self.raise(self.rto() * 2, now);
    }

    /// RTO: srtt + 4 * rttvar; zero before any pong.
    pub fn rto(&self) -> Duration {
        self.srtt.map_or(Duration::ZERO, |srtt| srtt + self.rttvar * 4)
    }

    /// Silent-link probe wait: `floor` (`NETWORK_PROBE`), or a later RTO, under the budget.
    pub fn probe_wait(&self, floor: Duration) -> Duration {
        if self.fixed {
            return floor;
        }
        floor.max(self.rto()).min(self.current.max(floor))
    }

    /// The link is dropped for silence; `frames` is [`frames_heard`] now.
    pub fn dropped(&mut self, now: tokio::time::Instant, frames: u64) {
        self.dropped_at = Some(now);
        self.frames_at_drop = Some(frames);
    }

    /// Dial opened no path or restarted (`frames`: [`frames_heard`] now): network loss unless
    /// others heard frames; not a handshake drop.
    pub fn dial_struggled(&mut self, frames: u64) {
        let heard_elsewhere = self.frames_at_drop.is_some_and(|at| frames > at);
        self.struggled |= !heard_elsewhere;
    }

    /// No reply in `NETWORK_PROBE`; `frames` = [`frames_heard`].
    pub fn probe_dropped(&mut self, frames: u64) {
        self.probe_dropped = true;
        self.frames_at_drop = Some(frames);
    }

    /// Probe now (`NETWORK_PROBE`) rather than wait out the budget.
    pub fn may_probe(&self) -> bool {
        !self.fixed && !self.slow_proven
    }

    /// A new link's WebSocket opened: the peer's daemon answers.
    pub fn opened(&mut self, now: tokio::time::Instant) {
        let struggled = std::mem::take(&mut self.struggled);
        self.frames_at_drop = None;
        let probed = std::mem::take(&mut self.probe_dropped);
        let dropped = self.dropped_at.take();
        if struggled {
            // Network loss: forget what links taught.
            self.current = self.floor;
            self.moved_at = None;
            self.longest = Duration::ZERO;
            self.slow_proven = false;
            // A new route: its round trip is measured again.
            self.srtt = None;
            self.rttvar = Duration::ZERO;
            return;
        }
        if probed {
            self.slow_proven = true;
            self.raise((self.current * 2).max(Self::SLOW_PEER), now);
        } else if dropped.is_some_and(|at| now.saturating_duration_since(at) <= self.reopen) {
            self.raise((self.current * 2).max(Self::SLOW_PEER), now);
        }
    }

    /// Steps the budget down after calm `stable_after`.
    pub fn settle(&mut self, now: tokio::time::Instant) {
        let Some(at) = self.moved_at else { return };
        if now.saturating_duration_since(at) < self.stable_after {
            return;
        }
        // Nor under 2x RTO: a late peer keeps its room.
        self.current = (self.current / 2)
            .max(self.longest * 2)
            .max(self.rto() * 2)
            .max(self.floor)
            .min(self.cap);
        self.moved_at = (self.current > self.floor).then_some(now);
        self.longest = Duration::ZERO;
        if self.moved_at.is_none() {
            self.slow_proven = false;
        }
    }
}

/// Doubling `BASE`..`CAP` with equal jitter so peers desync; never gives up; `WANTED_CAP`
/// while a client waits (`Peer::want`).
#[derive(Debug, Clone, Default)]
pub struct Backoff {
    failures: u32,
}

impl Backoff {
    pub const BASE: Duration = Duration::from_millis(500);
    pub const CAP: Duration = Duration::from_secs(60);
    /// A restart or failed handshake costs an open chat 1 s, not a minute.
    pub const WANTED_CAP: Duration = Duration::from_secs(1);

    /// `delay` past `WANTED_CAP` redrawn in its upper half; `jitter`: `0.0..1.0`.
    pub fn wanted(delay: Duration, jitter: f64) -> Duration {
        Self::wanted_after(delay, jitter, 0)
    }

    /// Failures retried within `WANTED_CAP`; then doubling to `WANTED_SLOW_CAP`.
    pub const WANTED_FAST_FAILURES: u32 = 3;
    /// Dozens of off/unreachable wanted peers redialed each second held the daemon at 130-220%
    /// CPU, Mac load 76 (2026-11-28); each failure is an ssh login.
    pub const WANTED_SLOW_CAP: Duration = Duration::from_secs(15);

    /// The bound on a wanted peer's wait after `failures` failed attempts in a row.
    pub fn wanted_cap(failures: u32) -> Duration {
        let doublings = failures.saturating_sub(Self::WANTED_FAST_FAILURES).min(8);
        Self::WANTED_CAP.saturating_mul(1u32 << doublings).min(Self::WANTED_SLOW_CAP)
    }

    /// `wanted` after `failures` in a row: cap `wanted_cap(failures)`.
    pub fn wanted_after(delay: Duration, jitter: f64, failures: u32) -> Duration {
        let cap = Self::wanted_cap(failures);
        if delay <= cap {
            return delay;
        }
        let half = cap.mul_f64(0.5);
        half.saturating_add(cap.mul_f64(jitter.clamp(0.0, 1.0) / 2.0))
    }

    /// The delay before the next attempt; `jitter` is in `0.0..1.0`.
    pub fn next(&mut self, jitter: f64) -> Duration {
        let step = Self::BASE.saturating_mul(1u32 << self.failures.min(16)).min(Self::CAP);
        self.failures = self.failures.saturating_add(1);
        step / 2 + step.mul_f64(jitter.clamp(0.0, 1.0) / 2.0)
    }

    pub fn reset(&mut self) {
        self.failures = 0;
    }

    /// The first wait after the remote refused this computer's ssh login.
    pub const LOGIN_REFUSED_BASE: Duration = Duration::from_secs(5 * 60);
    /// The longest wait between refused logins.
    pub const LOGIN_REFUSED_CAP: Duration = Duration::from_secs(60 * 60);

    /// Least wait after the `refusals`-th refused login in a row: doubling `LOGIN_REFUSED_BASE`
    /// to `LOGIN_REFUSED_CAP`, +0-20% `jitter`. Each try counts toward ban tools, so never
    /// loop; an explicit reconnect tries at once.
    pub fn login_refused(refusals: u32, jitter: f64) -> Duration {
        let doublings = refusals.saturating_sub(1).min(8);
        let step =
            Self::LOGIN_REFUSED_BASE.saturating_mul(1u32 << doublings).min(Self::LOGIN_REFUSED_CAP);
        step + step.mul_f64(jitter.clamp(0.0, 1.0) / 5.0)
    }

    /// The first wait after ssh refused the machine's host key.
    pub const HOST_KEY_REFUSED_BASE: Duration = Duration::from_secs(15);
    /// The longest wait between refused host keys.
    pub const HOST_KEY_REFUSED_CAP: Duration = Duration::from_secs(2 * 60);

    /// Wait after the `refusals`-th refused host key: `HOST_KEY_REFUSED_BASE` doubling to
    /// `HOST_KEY_REFUSED_CAP`, +0-20% `jitter`. No login (no ban risk); causes are brief:
    /// the login's hour held cosmic-gray down ~2 h extra (Air-Blue, 2026-11-26).
    pub fn host_key_refused(refusals: u32, jitter: f64) -> Duration {
        let doublings = refusals.saturating_sub(1).min(8);
        let step = Self::HOST_KEY_REFUSED_BASE
            .saturating_mul(1u32 << doublings)
            .min(Self::HOST_KEY_REFUSED_CAP);
        step + step.mul_f64(jitter.clamp(0.0, 1.0) / 5.0)
    }

    /// Steps drawn since the last `reset`.
    pub fn failures(&self) -> u32 {
        self.failures
    }
}

/// Detects sleep: wall clock outran monotonic (which stops in sleep: `mach_absolute_time`,
/// `CLOCK_MONOTONIC`). Link timers are monotonic, so after a wake a dead link looks fresh and
/// backoff resumes mid-wait. Cheap; a forward time sync reads as sleep: one early probe.
#[derive(Debug, Clone, Copy)]
pub struct SleepWatch {
    wall_ms: u64,
    /// Tokio's clock, so a paused test clock never reads as sleep.
    mono: tokio::time::Instant,
}

impl SleepWatch {
    /// How often a link or a backoff wait checks the clocks.
    pub const EVERY: Duration = Duration::from_secs(5);
    /// A gap between the clocks under this is scheduling noise, not a sleep.
    pub const SLACK: Duration = Duration::from_secs(10);

    pub fn new(wall_ms: u64, mono: tokio::time::Instant) -> Self {
        Self { wall_ms, mono }
    }

    /// From the clocks now.
    pub fn now() -> Self {
        Self::new(crate::store::now_ms(), tokio::time::Instant::now())
    }

    /// Sleep since the last check, if any; resets the watch.
    pub fn check_at(&mut self, wall_ms: u64, mono: tokio::time::Instant) -> Option<Duration> {
        let wall = Duration::from_millis(wall_ms.saturating_sub(self.wall_ms));
        let awake = mono.saturating_duration_since(self.mono);
        *self = Self::new(wall_ms, mono);
        let slept = wall.saturating_sub(awake);
        (slept >= Self::SLACK).then_some(slept)
    }

    /// ``check_at`` with the clocks now.
    pub fn check(&mut self) -> Option<Duration> {
        self.check_at(crate::store::now_ms(), tokio::time::Instant::now())
    }
}

/// Post-wake ping deadline before redial (sleep often kills ssh/TCP); not for busy peers.
// timeout: a socket that survived sleep but can't answer is dead.
//
// For proven-slow peers only (`SilenceBudget::may_probe` false); others get `wake_probe`
// (2 s): a 30 s bound froze remote chats on lid open.
pub const WAKE_PROBE: Duration = Duration::from_secs(30);

/// `peer_network::NETWORK_PROBE` if `may_probe`, else `WAKE_PROBE`. A wake-probe drop that
/// reopens proves slowness (`SilenceBudget::probe_dropped`, `opened`): one extra handshake,
/// not per wake.
pub fn wake_probe(may_probe: bool, network_probe: Duration) -> Duration {
    if may_probe { network_probe.min(WAKE_PROBE) } else { WAKE_PROBE }
}

/// Write gives up at `now + budget`, or an earlier wake-probe deadline so a slept-dead link
/// never holds the probe. Generic for test instants.
pub fn write_deadline<I>(now: I, budget: Duration, wake_probe: Option<I>) -> I
where
    I: Copy + Ord + std::ops::Add<Duration, Output = I>,
{
    let end = now + budget;
    wake_probe.map_or(end, |probe| probe.min(end))
}

/// Bounds a frame write by `budget` of no progress (`wrote`), so moving frames finish;
/// a wake probe's deadline caps the total. No `wrote` (test transport): `budget` from start
/// (`write_deadline`).
pub async fn write_within<F, T>(
    write: F,
    budget: Duration,
    wake_probe: Option<tokio::time::Instant>,
    wrote: Option<&cmux_deadline::Progress>,
) -> Option<T>
where
    F: std::future::Future<Output = T>,
{
    let now = tokio::time::Instant::now();
    match wrote {
        Some(wrote) => {
            let cap = wake_probe.map(|probe| probe.saturating_duration_since(now));
            cmux_deadline::progress_timeout(budget, cap, wrote, write).await.ok()
        }
        None => tokio::time::timeout_at(write_deadline(now, budget, wake_probe), write).await.ok(),
    }
}

/// Last transport read and longest gap since `take_gap`: mid-frame bytes keep a link alive,
/// so a short budget spares slow links (`Peer::serve`).
#[derive(Debug, Clone)]
pub struct Heard {
    origin: tokio::time::Instant,
    at_ms: std::sync::Arc<std::sync::atomic::AtomicU64>,
    gap_ms: std::sync::Arc<std::sync::atomic::AtomicU64>,
    /// `cmux_deadline::ProgressIo` write bytes: `send` runs from the last byte out.
    wrote: cmux_deadline::Progress,
    /// Read bytes, mid-frame too; link reads wait on it (`server::peer_forward`).
    read: cmux_deadline::Progress,
}

impl Default for Heard {
    fn default() -> Self {
        Self {
            origin: tokio::time::Instant::now(),
            at_ms: Default::default(),
            gap_ms: Default::default(),
            wrote: cmux_deadline::Progress::new(),
            read: cmux_deadline::Progress::new(),
        }
    }
}

impl Heard {
    pub fn mark(&self) {
        let ms = self.origin.elapsed().as_millis() as u64;
        let before = self.at_ms.fetch_max(ms, std::sync::atomic::Ordering::Relaxed);
        self.gap_ms.fetch_max(ms.saturating_sub(before), std::sync::atomic::Ordering::Relaxed);
    }

    /// Longest read gap since last call or creation.
    pub fn take_gap(&self) -> Duration {
        Duration::from_millis(self.gap_ms.swap(0, std::sync::atomic::Ordering::Relaxed))
    }

    /// How long since the last byte (since this was made, before any).
    pub fn silent(&self) -> Duration {
        let at = Duration::from_millis(self.at_ms.load(std::sync::atomic::Ordering::Relaxed));
        self.origin.elapsed().saturating_sub(at)
    }

    /// The transport's write progress: each byte it took from a write.
    pub fn wrote(&self) -> &cmux_deadline::Progress {
        &self.wrote
    }

    /// The transport's read progress: each byte it read.
    pub fn read(&self) -> &cmux_deadline::Progress {
        &self.read
    }

    pub fn wrap<S>(&self, inner: S) -> HeardStream<S> {
        self.wrap_early(inner, Vec::new())
    }

    /// [`Self::wrap`], with `early` (a `masked_text_frame`) sent with the HTTP upgrade, saving
    /// a round trip after the 101.
    pub fn wrap_early<S>(&self, inner: S, early: Vec<u8>) -> HeardStream<S> {
        HeardStream {
            inner: cmux_deadline::ProgressIo::new(inner, self.wrote.clone()),
            heard: self.clone(),
            early,
            pending: Vec::new(),
        }
    }
}

/// Reader stalls past this don't count as peer silence (`ReaderHeld`).
pub const READER_HELD: Duration = Duration::from_millis(500);

/// When this daemon stopped reading a link, and when it resumed after a `READER_HELD`+ hold.
/// The loop reads only in its `select!`; an awaiting step (full hub queue, write behind a big
/// frame) reads nothing. Counted as peer silence, that made ~42 resets in 2 h (Mac to lane
/// VM), each "machine is unreachable; queued here".
#[derive(Debug)]
pub struct ReaderHeld {
    stopped: std::sync::Mutex<Option<tokio::time::Instant>>,
    since: tokio::time::Instant,
}

impl Default for ReaderHeld {
    fn default() -> Self {
        Self { stopped: std::sync::Mutex::new(None), since: tokio::time::Instant::now() }
    }
}

impl ReaderHeld {
    /// Dropped when `select!` returns, before handlers: marks the read stop.
    pub fn listen<F>(&self, read: F) -> Listen<'_, F> {
        Listen { read, held: self }
    }

    /// Resuming: the hold, if at least `READER_HELD`.
    pub fn resume(&mut self) -> Option<Duration> {
        let stopped =
            self.stopped.get_mut().unwrap_or_else(std::sync::PoisonError::into_inner).take()?;
        let now = tokio::time::Instant::now();
        let held = now.saturating_duration_since(stopped);
        if held < READER_HELD {
            return None;
        }
        self.since = now;
        Some(held)
    }

    /// Unheld read time; longer silence isn't the peer's.
    pub fn reading(&self) -> Duration {
        self.since.elapsed()
    }
}

/// A link's read inside its `select!` (`ReaderHeld::listen`).
pub struct Listen<'a, F> {
    read: F,
    held: &'a ReaderHeld,
}

impl<F: std::future::Future + Unpin> std::future::Future for Listen<'_, F> {
    type Output = F::Output;

    fn poll(
        mut self: std::pin::Pin<&mut Self>,
        cx: &mut std::task::Context<'_>,
    ) -> std::task::Poll<F::Output> {
        std::pin::Pin::new(&mut self.read).poll(cx)
    }
}

impl<F> Drop for Listen<'_, F> {
    fn drop(&mut self) {
        *self.held.stopped.lock().unwrap_or_else(std::sync::PoisonError::into_inner) =
            Some(tokio::time::Instant::now());
    }
}

/// A stream that marks its `Heard` on each read that returned bytes.
pub struct HeardStream<S> {
    /// Its writes count toward `Heard::wrote`.
    inner: cmux_deadline::ProgressIo<S>,
    heard: Heard,
    /// Bytes to send behind the first write (`Heard::wrap_early`).
    early: Vec<u8>,
    /// Bytes taken from a write but not yet on the inner stream.
    pending: Vec<u8>,
}

/// Masked client text frame (RFC 6455 5.3).
pub fn masked_text_frame(payload: &[u8]) -> Vec<u8> {
    let mut mask = [0u8; 4];
    let _ = getrandom::fill(&mut mask);
    let mut frame = Vec::with_capacity(payload.len() + 14);
    frame.push(0x81);
    match payload.len() {
        n if n < 126 => frame.push(0x80 | n as u8),
        n if n <= u16::MAX as usize => {
            frame.push(0x80 | 126);
            frame.extend_from_slice(&(n as u16).to_be_bytes());
        }
        n => {
            frame.push(0x80 | 127);
            frame.extend_from_slice(&(n as u64).to_be_bytes());
        }
    }
    frame.extend_from_slice(&mask);
    frame.extend(
        payload
            .iter()
            .enumerate()
            .map(|(i, b)| b ^ mask.get(i % mask.len()).copied().unwrap_or_default()),
    );
    frame
}

impl<S: tokio::io::AsyncWrite + Unpin> HeardStream<S> {
    /// Write out what a write left behind (`early`).
    fn drain(&mut self, cx: &mut std::task::Context<'_>) -> std::task::Poll<std::io::Result<()>> {
        use std::task::Poll;
        use tokio::io::AsyncWrite as _;
        while !self.pending.is_empty() {
            match std::pin::Pin::new(&mut self.inner).poll_write(cx, &self.pending) {
                Poll::Ready(Ok(0)) => {
                    return Poll::Ready(Err(std::io::ErrorKind::WriteZero.into()));
                }
                Poll::Ready(Ok(n)) => {
                    self.pending.drain(..n);
                }
                Poll::Ready(Err(e)) => return Poll::Ready(Err(e)),
                Poll::Pending => return Poll::Pending,
            }
        }
        Poll::Ready(Ok(()))
    }
}

impl<S: tokio::io::AsyncRead + Unpin> tokio::io::AsyncRead for HeardStream<S> {
    fn poll_read(
        mut self: std::pin::Pin<&mut Self>,
        cx: &mut std::task::Context<'_>,
        buf: &mut tokio::io::ReadBuf<'_>,
    ) -> std::task::Poll<std::io::Result<()>> {
        let before = buf.filled().len();
        let polled = std::pin::Pin::new(&mut self.inner).poll_read(cx, buf);
        if matches!(polled, std::task::Poll::Ready(Ok(()))) && buf.filled().len() > before {
            self.heard.mark();
            self.heard.read.bump_by((buf.filled().len() - before) as u64);
        }
        polled
    }
}

impl<S: tokio::io::AsyncWrite + Unpin> tokio::io::AsyncWrite for HeardStream<S> {
    fn poll_write(
        mut self: std::pin::Pin<&mut Self>,
        cx: &mut std::task::Context<'_>,
        buf: &[u8],
    ) -> std::task::Poll<std::io::Result<usize>> {
        std::task::ready!(self.drain(cx))?;
        if self.early.is_empty() {
            return std::pin::Pin::new(&mut self.inner).poll_write(cx, buf);
        }
        // First write + early frame go together.
        let early = std::mem::take(&mut self.early);
        self.pending.extend_from_slice(buf);
        self.pending.extend_from_slice(&early);
        if let std::task::Poll::Ready(Err(e)) = self.drain(cx) {
            return std::task::Poll::Ready(Err(e));
        }
        std::task::Poll::Ready(Ok(buf.len()))
    }

    fn poll_flush(
        mut self: std::pin::Pin<&mut Self>,
        cx: &mut std::task::Context<'_>,
    ) -> std::task::Poll<std::io::Result<()>> {
        std::task::ready!(self.drain(cx))?;
        std::pin::Pin::new(&mut self.inner).poll_flush(cx)
    }

    fn poll_shutdown(
        mut self: std::pin::Pin<&mut Self>,
        cx: &mut std::task::Context<'_>,
    ) -> std::task::Poll<std::io::Result<()>> {
        std::task::ready!(self.drain(cx))?;
        std::pin::Pin::new(&mut self.inner).poll_shutdown(cx)
    }
}

/// Classes a connect end for resume (`acpmux_list_types::resume`) from typed facts, not text:
/// `clean` (Close 1012, path move, stop), `refused` (ssh login or token, 401/403), `timed_out`
/// (past [`LinkTimings`]); else network. Log only; bound: [`Link::park_at_start`],
/// [`Link::retry_delay`].
pub fn link_end_class(clean: bool, refused: bool, timed_out: bool) -> ResumeErrorClass {
    if refused {
        ResumeErrorClass::Auth
    } else if clean {
        ResumeErrorClass::CleanClose
    } else if timed_out {
        ResumeErrorClass::DeadlineExceeded
    } else {
        ResumeErrorClass::Transient
    }
}

/// A fresh jitter in `0.0..1.0` from the OS generator (0.5 if it fails).
pub fn jitter() -> f64 {
    #[cfg(test)]
    if let Some(j) = test_jitter::next() {
        return j;
    }
    let mut b = [0u8; 4];
    if getrandom::fill(&mut b).is_err() {
        return 0.5;
    }
    f64::from(u32::from_le_bytes(b)) / (f64::from(u32::MAX) + 1.0)
}

/// Seeded test jitter: runs replay by seed.
#[cfg(test)]
pub(crate) mod test_jitter {
    use std::cell::Cell;

    thread_local!(static STATE: Cell<Option<u64>> = const { Cell::new(None) });

    /// `jitter` draws from SplitMix64 at `seed` on this thread from now on.
    pub(crate) fn seed(seed: u64) {
        STATE.with(|s| s.set(Some(seed)));
    }

    /// Back to the OS generator.
    pub(crate) fn clear() {
        STATE.with(|s| s.set(None));
    }

    pub(super) fn next() -> Option<f64> {
        STATE.with(|s| {
            let state = s.get()?.wrapping_add(0x9E37_79B9_7F4A_7C15);
            s.set(Some(state));
            let mut z = state;
            z = (z ^ (z >> 30)).wrapping_mul(0xBF58_476D_1CE4_E5B9);
            z = (z ^ (z >> 27)).wrapping_mul(0x94D0_49BB_1331_11EB);
            z ^= z >> 31;
            Some((z >> 11) as f64 / (1u64 << 53) as f64)
        })
    }
}

/// What `host ls` shows for a peer (`state` in `_acpmux/peers`).
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum PeerState {
    /// The first attempt of a peer never reached (this run or a saved one).
    Connecting,
    /// Ready, and the peer answers.
    Connected,
    /// Handshake pending or ping missed: slow, not gone.
    Degraded,
    /// Down after it was reached; its last-known sessions stay listed.
    Reconnecting,
    /// Restarting: redial once, keep sessions.
    Restarting,
    /// Never reached, and attempts failed. Attempts go on.
    Offline,
    /// Idle (`peer_demand.rs`); use connects it.
    Idle,
}

impl PeerState {
    /// `_acpmux/peer_state_changed` `link`, unfolded; old apps: `MachineLink::folded`.
    pub fn wire(self) -> crate::protocol::peer_state::MachineLink {
        use crate::protocol::peer_state::MachineLink as W;
        match self {
            Self::Connecting => W::Connecting,
            Self::Connected => W::Connected,
            Self::Degraded => W::Degraded,
            Self::Reconnecting => W::Reconnecting,
            Self::Restarting => W::Restarting,
            Self::Offline => W::Offline,
            Self::Idle => W::Idle,
        }
    }

    pub fn as_str(self) -> &'static str {
        match self {
            Self::Connecting => "connecting",
            Self::Connected => "connected",
            Self::Degraded => "degraded",
            Self::Reconnecting => "reconnecting",
            Self::Restarting => "restarting",
            Self::Offline => "offline",
            Self::Idle => "idle",
        }
    }
}

/// Heartbeat freshness for up (`mesh_book::PUSHED_FRESH_MS`).
pub const BEAT_FRESH_MS: u64 = 2 * 60_000;

/// Offline only if the link failed two dials in a row since ready and the hub had no heartbeat
/// in [`BEAT_FRESH_MS`]; idle closes (`Link::idle`) and restarts never count.
///
/// Until 2026-11-29 one failed ssh dial said "Peer HOST is offline", so a lane VM whose ssh
/// stalled while it heartbeat was called offline every few minutes.
pub fn offline_verdict(link: &Link, hub_beat: Option<u64>, now: u64) -> bool {
    let link_down = !link.is_ready() && link.down_since.is_some() && link.attempts >= 2;
    let hub_silent = hub_beat.is_none_or(|at| now.saturating_sub(at) > BEAT_FRESH_MS);
    link_down && hub_silent
}

/// Heard this recently: `Link::coming_back`.
pub const COMING_BACK_MS: u64 = 30_000;

/// Down this long: retries park hourly.
pub const PARK_AFTER_MS: u64 = 24 * 60 * 60 * 1_000;

/// The link's history, in wall-clock milliseconds (`store::now_ms`).
#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub struct Link {
    restarting: bool,
    /// Unused: undialed (`peer_demand.rs`).
    pub(crate) idle: bool,
    open: bool,
    ready: bool,
    overdue: bool,
    /// Last frame from the peer (or the saved value from an earlier run).
    pub last_seen: Option<u64>,
    /// When the link last went down, while it is down.
    pub down_since: Option<u64>,
    /// A parked peer's next automatic attempt, preserved across daemon updates.
    pub next_retry_at: Option<u64>,
    /// Next automatic attempt while down (`nextRetryAt`); None while open. Reported only;
    /// the run loop keeps its delay.
    pub retry_at: Option<u64>,
    /// Failed attempts since the link was last ready.
    pub attempts: u32,
    /// When the link last became ready.
    ready_at: Option<u64>,
    /// When the WebSocket last opened, while it is open.
    opened_at: Option<u64>,
}

impl Link {
    pub fn state(&self) -> PeerState {
        if self.restarting {
            return PeerState::Restarting;
        }
        if self.idle && !self.open {
            // Down when it was last linked: offline, and it reconnects on use.
            return if self.down_since.is_some() { PeerState::Offline } else { PeerState::Idle };
        }
        match (self.open, self.ready && !self.overdue) {
            (true, true) => PeerState::Connected,
            (true, false) => PeerState::Degraded,
            (false, _) if self.last_seen.is_some() => PeerState::Reconnecting,
            (false, _) if self.attempts == 0 && self.down_since.is_none() => PeerState::Connecting,
            (false, _) => PeerState::Offline,
        }
    }

    pub fn is_ready(&self) -> bool {
        self.open && self.ready
    }

    /// Should a request wait (`Peer::await_reconnect`): handshaking, restarting, first
    /// attempt pending, or heard within [`COMING_BACK_MS`].
    pub fn coming_back(&self, now: u64) -> bool {
        self.open
            || self.restarting
            || (self.attempts == 0 && self.down_since.is_none())
            || self.last_seen.is_some_and(|at| now.saturating_sub(at) < COMING_BACK_MS)
    }

    /// An unforced reconnect (`Hub::reconnect_peer_with`) spares a ready link or one
    /// handshaking under `young`; an older handshake may never finish.
    pub fn keeps_on_reconnect(&self, now: u64, young: Duration) -> bool {
        if !self.open {
            return false;
        }
        self.ready
            || self.opened_at.is_some_and(|at| now.saturating_sub(at) < young.as_millis() as u64)
    }

    /// A saved `lastSeen` from an earlier run of this daemon.
    pub fn seed(&mut self, last_seen: Option<u64>) {
        if self.last_seen.is_none() {
            self.last_seen = last_seen;
        }
    }

    /// Only a saved outage seeds retry age; a cached old lastSeen proves nothing.
    pub fn seed_outage(&mut self, down_since: Option<u64>) {
        if !self.open && self.attempts == 0 && self.down_since.is_none() {
            self.down_since = down_since;
        }
    }

    /// A day without a handshake parks retries. First and explicit reconnects run at once;
    /// rows and dead-link refusal ignore this.
    pub fn retry_delay(&self, backoff: &mut Backoff, now: u64, jitter: f64) -> Duration {
        if self.down_since.is_some_and(|at| now.saturating_sub(at) >= PARK_AFTER_MS) {
            // Small positive jitter keeps many retired hosts from retrying in lockstep.
            Duration::from_secs(3_600) + Duration::from_secs(60).mul_f64(jitter.clamp(0.0, 1.0))
        } else {
            backoff.next(jitter)
        }
    }

    /// Only parked waits survive boot.
    pub fn schedule_retry(&mut self, backoff: &mut Backoff, now: u64, jitter: f64) -> Duration {
        let delay = self.retry_delay(backoff, now, jitter);
        self.next_retry_at = (delay >= Duration::from_secs(3_600))
            .then(|| now.saturating_add(delay.as_millis() as u64));
        delay
    }

    /// Down a day+, not handshaking: hourly retries (`parked`); a list shows it quiet,
    /// not failing. An open WebSocket is retrying now, so not parked.
    pub fn parked(&self, now: u64) -> bool {
        !self.open && self.down_since.is_some_and(|at| now.saturating_sub(at) >= PARK_AFTER_MS)
    }

    /// A parked peer's saved wait at start, reported as `retry_at` (`nextRetryAt`).
    pub fn park_at_start(&mut self, now: u64) -> Option<Duration> {
        let wait = self.parked_retry_wait(now)?;
        self.retry_at = Some(now.saturating_add(wait.as_millis() as u64));
        Some(wait)
    }

    pub fn parked_retry_wait(&self, now: u64) -> Option<Duration> {
        self.next_retry_at.filter(|at| *at > now && self.down_since.is_some()).map(|at| {
            // A wall-clock correction must not strand a peer beyond one retry interval.
            Duration::from_millis(at - now).min(Duration::from_secs(3_660))
        })
    }

    /// The WebSocket opened; the handshake runs.
    pub fn opened(&mut self, now: u64) {
        self.idle = false;
        self.retry_at = None;
        self.opened_at = Some(now);
        self.open = true;
        self.ready = false;
        self.overdue = false;
        self.last_seen = Some(now);
    }

    /// The handshake finished: sessions are listed.
    pub fn ready(&mut self, now: u64) {
        self.restarting = false;
        self.ready = true;
        self.overdue = false;
        self.last_seen = Some(now);
        self.down_since = None;
        self.next_retry_at = None;
        self.attempts = 0;
        self.ready_at = Some(now);
    }

    /// A frame arrived.
    pub fn heard(&mut self, now: u64) {
        self.overdue = false;
        self.last_seen = Some(now);
    }

    /// A ping interval passed without a frame.
    pub fn overdue(&mut self) {
        self.overdue = true;
    }

    /// Close 1012: keep last-seen, count no failure; restarting until ready or failed.
    pub fn restarting(&mut self, now: u64) {
        self.restarting = true;
        self.open = false;
        self.ready = false;
        self.overdue = false;
        self.ready_at = None;
        self.down_since.get_or_insert(now);
    }

    /// Undialed or closed for disuse (`peer_demand.rs`): no failure, outage or retry.
    pub fn idle(&mut self) {
        (self.idle, self.restarting, self.open, self.ready, self.overdue) =
            (true, false, false, false, false);
        (self.ready_at, self.opened_at, self.retry_at) = (None, None, None);
    }

    /// How long the link has been ready, while it is.
    pub fn ready_for(&self, now: u64) -> Option<Duration> {
        let at = self.ready_at.filter(|_| self.is_ready())?;
        Some(Duration::from_millis(now.saturating_sub(at)))
    }

    /// Down; true if ready for `stable_after` (backoff resets).
    pub fn down(&mut self, now: u64, stable_after: Duration) -> bool {
        self.restarting = false;
        let stable = self.is_ready()
            && self
                .ready_at
                .is_some_and(|at| now.saturating_sub(at) >= stable_after.as_millis() as u64);
        self.open = false;
        self.ready = false;
        self.overdue = false;
        self.ready_at = None;
        self.opened_at = None;
        self.attempts = self.attempts.saturating_add(1);
        self.down_since.get_or_insert(now);
        stable
    }
}

/// `40s`, `3m`, `2h`, `5d`.
pub fn ago(ms: u64) -> String {
    let s = ms / 1000;
    match s {
        0..=119 => format!("{s}s"),
        120..=7199 => format!("{}m", s / 60),
        7200..=172_799 => format!("{}h", s / 3600),
        _ => format!("{}d", s / 86_400),
    }
}

/// `huge-blue (reconnecting, last seen 40s ago: connect timed out)`.
pub fn describe(name: &str, link: &Link, error: Option<&str>, now: u64) -> String {
    let seen = match link.last_seen {
        Some(at) => format!(", last seen {} ago", ago(now.saturating_sub(at))),
        None => ", never reached".to_owned(),
    };
    let error = error.map(|e| format!(": {e}")).unwrap_or_default();
    format!("{name} ({}{seen}{error})", link.state().as_str())
}

/// Refusal for a down peer: `peer_unreachable`, retryable; unsent, so never runs twice.
pub fn unreachable_error(name: &str, link: &Link, error: Option<&str>, now: u64) -> RpcError {
    RpcError::internal(format!(
        "peer_unreachable: {}; the request was not sent; `acpmux machine ls` shows when it reconnects",
        describe(name, link, error, now)
    )).with_data(
        json!({
            "reason": "peer_unreachable",
            "retryable": true,
            "try": "acpmux machine ls",
            "detail": "the request was not sent",
            "peer": name,
            "peerState": link.state().as_str(),
            "lastSeen": link.last_seen,
            "error": error,
        }),
    )
}

/// `host ls` state: `state`, else from `connected`; down adds last seen.
pub fn state_label(peer: &Value, now: u64) -> String {
    let connected = peer.get("connected").and_then(Value::as_bool).unwrap_or(false);
    let state = peer.get("state").and_then(Value::as_str).unwrap_or(if connected {
        "connected"
    } else {
        "offline"
    });
    match peer.get("lastSeen").and_then(Value::as_u64) {
        Some(at) if !connected => format!("{state} (seen {} ago)", ago(now.saturating_sub(at))),
        _ => state.to_owned(),
    }
}

#[cfg(test)]
#[path = "peer_link_tests.rs"]
mod tests;
