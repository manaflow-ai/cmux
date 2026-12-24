//! How long this process could not run its tasks lately: a link's silence while it was starved
//! is not the peer's (cmuxterm-hq RFD 0124, "starved is slow, never dead").
//!
//! One canary task per process sleeps [`TICK`] at a time on the daemon's runtime and records how
//! late each wake was, by the second, for the last [`KEPT`] seconds, while a link loop watches
//! ([`watch`]); with none it waits with no timer. A link reads the meter over its own silence
//! only, which its loop watched throughout. A link's loop takes the
//! starved time over the window it was silent ([`Starved::within`]) off that silence before it
//! judges it against the budget. The loop's own late tick (`peer_runtime_io.rs`) saw only the
//! tick that ran; a host at load 187 on 15 cores (cosmic-gray, 2026-11-27) starves every tick a
//! little, which sums past a 2 s floor (cmux#54786) and dropped about 6k links in a day, each a
//! redial and a punch.

use std::sync::OnceLock;
use std::sync::atomic::{AtomicBool, AtomicU64, AtomicUsize, Ordering::Relaxed};
use std::time::{Duration, Instant};

/// How often the canary wakes.
pub const TICK: Duration = Duration::from_millis(100);
/// A wake later than this is starvation; under it, timer slack.
pub const SLACK: Duration = Duration::from_millis(20);
/// Seconds of history kept: past the silence cap (80 s) twice over.
pub const KEPT: usize = 256;

/// Starved milliseconds by the second.
pub struct Starved {
    origin: Instant,
    /// Starved milliseconds in second `epochs[i]`, at `i = second % KEPT`.
    millis: [AtomicU64; KEPT],
    epochs: [AtomicU64; KEPT],
}

impl Default for Starved {
    fn default() -> Self {
        Self::new(Instant::now())
    }
}

impl Starved {
    pub fn new(origin: Instant) -> Self {
        Self {
            origin,
            millis: std::array::from_fn(|_| AtomicU64::new(0)),
            epochs: std::array::from_fn(|_| AtomicU64::new(u64::MAX)),
        }
    }

    fn second(&self, at: Instant) -> u64 {
        at.saturating_duration_since(self.origin).as_secs()
    }

    /// A wake at `at` came `late`.
    pub fn record(&self, at: Instant, late: Duration) {
        if late <= SLACK {
            return;
        }
        let second = self.second(at);
        let i = (second % KEPT as u64) as usize;
        if let (Some(epoch), Some(ms)) = (self.epochs.get(i), self.millis.get(i)) {
            if epoch.swap(second, Relaxed) != second {
                ms.store(0, Relaxed);
            }
            ms.fetch_add(late.as_millis() as u64, Relaxed);
        }
    }

    /// The time this process was starved in the `window` before `now` (to the second, one
    /// second more so a stall recorded as it ended counts), never more than the window.
    pub fn within(&self, now: Instant, window: Duration) -> Duration {
        let last = self.second(now);
        let seconds = (window.as_secs() + 1).min(KEPT as u64 - 1);
        let mut millis = 0;
        for second in last.saturating_sub(seconds)..=last {
            let i = (second % KEPT as u64) as usize;
            if let (Some(epoch), Some(ms)) = (self.epochs.get(i), self.millis.get(i))
                && epoch.load(Relaxed) == second
            {
                millis += ms.load(Relaxed);
            }
        }
        Duration::from_millis(millis).min(window)
    }
}

/// The process's meter.
pub fn global() -> &'static Starved {
    static METER: OnceLock<Starved> = OnceLock::new();
    METER.get_or_init(Starved::default)
}

/// Who wants the meter: the link loops that read it. The canary wakes only while one holds a
/// [`Watch`]; with none it waits on `wake` and costs the process no wakeups.
pub struct Gate {
    watchers: AtomicUsize,
    wake: tokio::sync::Notify,
    /// Canary wakes so far (tests).
    ticks: AtomicU64,
}

impl Gate {
    pub const fn new() -> Self {
        Self {
            watchers: AtomicUsize::new(0),
            wake: tokio::sync::Notify::const_new(),
            ticks: AtomicU64::new(0),
        }
    }

    /// The meter is wanted until the returned guard drops.
    pub fn watch(&'static self) -> Watch {
        self.watchers.fetch_add(1, Relaxed);
        self.wake.notify_one();
        Watch(self)
    }

    pub fn ticks(&self) -> u64 {
        self.ticks.load(Relaxed)
    }
}

impl Default for Gate {
    fn default() -> Self {
        Self::new()
    }
}

/// A link loop's hold on the meter (see [`Gate`]).
pub struct Watch(&'static Gate);

impl Drop for Watch {
    fn drop(&mut self) {
        self.0.watchers.fetch_sub(1, Relaxed);
    }
}

fn gate() -> &'static Gate {
    static GATE: Gate = Gate::new();
    &GATE
}

/// A link loop wants the meter until the guard drops. Starts the canary on this runtime, once
/// per process. Outside a runtime, nothing: the meter reads zero and no silence is discounted.
///
/// Nor in this crate's unit tests. The meter is process-wide and runs on wall-clock time. A test
/// binary runs its ~11,600 tests in parallel, each on its own runtime, the link tests on a paused
/// clock. The canary, on whichever test's runtime started it, would record the whole binary's
/// load. Every other test's link would then take that real starvation off its virtual silence.
/// On a loaded runner, a dead quiet link was dropped 3.5 s after a request instead of within 2 s
/// (`a_request_on_a_dead_quiet_link_drops_it_within_2_s`). The canary's own tests drive
/// [`canary`] with their own meter (`peer_starved_tests.rs`).
pub fn watch() -> Watch {
    static STARTED: AtomicBool = AtomicBool::new(false);
    let watch = gate().watch();
    if !cfg!(test)
        && let Ok(handle) = tokio::runtime::Handle::try_current()
        && !STARTED.swap(true, Relaxed)
    {
        handle.spawn(canary(global(), gate()));
    }
    watch
}

/// Sleep `TICK` and record how late each wake came, by the wall clock: under a paused test
/// clock the sleeps return at once and record nothing.
pub async fn canary(meter: &'static Starved, gate: &'static Gate) {
    loop {
        // No link loop reads the meter: wait for one, with no timer (a `watch` stores a permit, so
        // one that comes between the load and the wait is not missed).
        while gate.watchers.load(Relaxed) == 0 {
            gate.wake.notified().await;
        }
        let asked = Instant::now();
        tokio::time::sleep(TICK).await;
        gate.ticks.fetch_add(1, Relaxed);
        let now = Instant::now();
        meter.record(now, now.saturating_duration_since(asked).saturating_sub(TICK));
    }
}

/// How long the canary stays armed after a link stops showing stress, so bursty load spikes
/// do not flap the canary on and off.
pub const CALM_HOLD: Duration = Duration::from_secs(10);

/// One link loop's on-demand hold on the process starvation canary ([`watch`]).
///
/// A healthy link whose ticks run on time and whose pings are answered within their interval
/// holds no [`Watch`], so the 100 ms canary parks completely (0 wakeups/s) while all peer links
/// are healthy or idle. On the first sign of stress — a tick late past [`SLACK`], an unanswered
/// ping still out at the next tick, or an active silence/wake/replacement countdown — it arms
/// the canary immediately and keeps it armed for [`CALM_HOLD`] after stress clears.
pub struct DemandWatch {
    gate: &'static Gate,
    spawn: bool,
    held: Option<Watch>,
    hold_until: Option<tokio::time::Instant>,
}

impl Default for DemandWatch {
    fn default() -> Self {
        Self::new()
    }
}

impl DemandWatch {
    pub fn new() -> Self {
        Self { gate: gate(), spawn: true, held: None, hold_until: None }
    }

    #[cfg(all(test, acpmux_tests_rest))]
    pub(crate) fn with_gate(gate: &'static Gate) -> Self {
        Self { gate, spawn: false, held: None, hold_until: None }
    }

    #[cfg(all(test, acpmux_tests_rest))]
    pub(crate) fn is_armed(&self) -> bool {
        self.held.is_some()
    }

    /// Arms the canary (or extends its hold window) until `now + CALM_HOLD`.
    pub fn arm(&mut self, now: tokio::time::Instant) {
        self.hold_until = Some(now + CALM_HOLD);
        if self.held.is_none() {
            self.held = Some(if self.spawn { watch() } else { self.gate.watch() });
        }
    }

    /// Updates the hold on each `ping.tick()`: arms on any late tick, unanswered ping, or active
    /// probe/replacement/silence deadline; disarms once calm past [`CALM_HOLD`].
    pub fn on_ping_tick(
        &mut self,
        now: tokio::time::Instant,
        late: Duration,
        unanswered_pings: bool,
        active_probe: bool,
    ) {
        if late > SLACK || unanswered_pings || active_probe {
            self.arm(now);
        } else if self.hold_until.is_some_and(|until| now >= until) {
            self.held = None;
            self.hold_until = None;
        }
    }

    /// Releases the hold on a settled pong once [`CALM_HOLD`] has elapsed since the last stress.
    pub fn on_settled(&mut self, now: tokio::time::Instant, settled: bool) {
        if settled && self.hold_until.is_some_and(|until| now >= until) {
            self.held = None;
            self.hold_until = None;
        }
    }
}

/// Whether a peer link needs an extra [`crate::peer_link::SleepWatch::EVERY`] timer alongside its
/// `ping` interval.
///
/// `ping.tick()` runs `SleepWatch::check()` on every tick. The worst-case gap between two
/// `ping.tick()` calls is `ping_every` when `quiet_ping_every` is unset, or
/// `quiet_ping_every + ping_every` if an incoming frame ends a quiet rest right before its tick
/// and resets `ping` to `ping_every`. Only when that bound exceeds `SleepWatch::EVERY` is a
/// separate `wake_check` timer needed.
pub fn needs_wake_check(ping_every: Duration, quiet_ping_every: Option<Duration>) -> bool {
    let worst_gap = match quiet_ping_every {
        Some(quiet) => quiet.saturating_add(ping_every),
        None => ping_every,
    };
    worst_gap > crate::peer_link::SleepWatch::EVERY
}

/// Creates the periodic `SleepWatch::EVERY` interval only when `ping` itself cannot guarantee
/// a sleep check within `SleepWatch::EVERY`.
pub fn wake_check_interval(
    timings: &crate::peer_link::LinkTimings,
) -> Option<tokio::time::Interval> {
    needs_wake_check(timings.ping_every, timings.quiet_ping_every).then(|| {
        let every = crate::peer_link::SleepWatch::EVERY;
        let mut iv = tokio::time::interval_at(tokio::time::Instant::now() + every, every);
        iv.set_missed_tick_behavior(tokio::time::MissedTickBehavior::Delay);
        iv
    })
}

/// Awaits the next `wake_check` tick, or parks forever when `ping.tick()` covers `SleepWatch`.
pub async fn next_wake_check(iv: Option<&mut tokio::time::Interval>) {
    match iv {
        Some(iv) => {
            iv.tick().await;
        }
        None => std::future::pending().await,
    }
}

/// Whether a link silent for `silent` is past its `budget`, once the time this process could
/// not read it (its loop's late tick `late`, the process starved `starved` over the silence) is
/// taken off: the larger of the two, which overlap.
pub fn past_budget(silent: Duration, late: Duration, starved: Duration, budget: Duration) -> bool {
    silent.saturating_sub(late.max(starved)) >= budget
}

#[cfg(all(test, acpmux_tests_rest))]
#[path = "peer_starved_tests.rs"]
mod tests;
