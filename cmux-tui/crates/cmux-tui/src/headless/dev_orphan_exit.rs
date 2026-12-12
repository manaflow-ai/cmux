//! DEV owner orphan exit. A tagged DEV app starts its session owner
//! (`cmux-app-<tag>`) and its Chief owner (`cmux-chief-<home hash>`)
//! detached, so they outlive the app on purpose, and scripts delete
//! throwaway tag bundles without stopping them. In a DEV build only (the
//! bundle around this executable is `com.cmuxterm.app.debug.<tag>`) such an
//! OWNER stops itself when no client has been connected for
//! [`ORPHAN_EXIT_DELAY`] AND either its own executable is gone, it has no
//! live terminal, or its tag's app is closed ([`app_closed`]: the app's
//! control socket answered once, or the app's frontend connected, and the
//! socket has refused connects for the delay since; 43 owners with live
//! terminals of 28 closed tags held one Mac at load 300, 2026-11-23). The owner's own journal plugin (the bundled screen
//! detector, which connects back at start and stays) is not a client here:
//! counting it kept every DEV owner alive for days (cmux issue 23086). With
//! its executable present and a live terminal an owner never stops. It
//! never ends a terminal and never signals a terminal host: the hosts keep
//! running for the next owner of the session to adopt (live shells are the
//! recovery design). Release builds never start the watcher.
//!
//! One waiting thread, woken by client arrivals and departures or by its
//! deadline on an injected clock. A deleted executable sends no event, so
//! after the delay an owner that keeps live terminals looks again every
//! [`ORPHAN_RECHECK`] (the daemon's idle-close reaper uses the same kind of
//! bounded interval).
//!
//! The hour counts the time the Mac slept (see [`Moment`]), and no wait is
//! longer than [`ORPHAN_RECHECK`]: the wait runs on the awake clock, which
//! stops during sleep, so a sleep past the hour is seen within one recheck of
//! waking.
//!
//! Test seams, debug builds only: `CMUX_TUI_TEST_DEV_ORPHAN_OWNER=1` makes a
//! `cmux-app-<tag>` owner count as DEV without a DEV bundle;
//! `CMUX_TUI_TEST_DEV_ORPHAN_DELAY_MS` and `CMUX_TUI_TEST_DEV_ORPHAN_RECHECK_MS`
//! replace the two intervals.

use cmux_tui_core::server::orphan_shutdown::MuxOrphanShutdownExt;
use std::path::{Path, PathBuf};
use std::sync::{Arc, Condvar, Mutex, MutexGuard, PoisonError};
use std::time::{Duration, Instant, SystemTime};

/// How long an owner must have had no client before it may stop.
pub(crate) const ORPHAN_EXIT_DELAY: Duration = Duration::from_secs(60 * 60);
/// How often an owner past the delay that keeps live terminals looks for
/// its executable again.
pub(crate) const ORPHAN_RECHECK: Duration = Duration::from_secs(10 * 60);

/// Debug builds only (test seams for out-of-process tests; release builds
/// ignore them): `1` makes an owner of a `cmux-app-<tag>` session count as a
/// DEV owner without a DEV bundle around its executable.
#[cfg(debug_assertions)]
pub(crate) const TEST_DEV_OWNER_ENV: &str = "CMUX_TUI_TEST_DEV_ORPHAN_OWNER";
/// Debug builds only: replaces [`ORPHAN_EXIT_DELAY`], in milliseconds.
#[cfg(debug_assertions)]
pub(crate) const TEST_DELAY_ENV: &str = "CMUX_TUI_TEST_DEV_ORPHAN_DELAY_MS";
/// Debug builds only: replaces [`ORPHAN_RECHECK`], in milliseconds.
#[cfg(debug_assertions)]
pub(crate) const TEST_RECHECK_ENV: &str = "CMUX_TUI_TEST_DEV_ORPHAN_RECHECK_MS";

/// The watcher's two intervals.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) struct Timing {
    pub(crate) delay: Duration,
    pub(crate) recheck: Duration,
}

impl Timing {
    pub(crate) const STANDARD: Self = Self { delay: ORPHAN_EXIT_DELAY, recheck: ORPHAN_RECHECK };

    /// [`Timing::STANDARD`], or in a debug build the test overrides.
    fn for_owner() -> Self {
        #[cfg(debug_assertions)]
        {
            let millis = |key: &str| {
                std::env::var(key)
                    .ok()
                    .and_then(|value| value.parse::<u64>().ok())
                    .map(Duration::from_millis)
            };
            Self {
                delay: millis(TEST_DELAY_ENV).unwrap_or(Self::STANDARD.delay),
                recheck: millis(TEST_RECHECK_ENV).unwrap_or(Self::STANDARD.recheck),
            }
        }
        #[cfg(not(debug_assertions))]
        Self::STANDARD
    }
}

/// Debug builds only: the [`TEST_DEV_OWNER_ENV`] override.
fn test_dev_owner() -> bool {
    #[cfg(debug_assertions)]
    {
        std::env::var(TEST_DEV_OWNER_ENV).is_ok_and(|value| value == "1")
    }
    #[cfg(not(debug_assertions))]
    false
}

/// Whether `bundle_id` is a DEV build's (`com.cmuxterm.app.debug[.<tag>]`).
pub(crate) fn is_dev_build(bundle_id: Option<&str>) -> bool {
    bundle_id.is_some_and(crate::app_identity::is_debug_bundle)
}

/// The bundle id of the app around `exe`, from its Info.plist only (never an
/// inherited `CMUX_BUNDLE_ID`), read once at start: once the bundle is
/// deleted it cannot be read.
pub(crate) fn bundle_id_of(exe: &Path) -> Option<String> {
    crate::app_identity::AppIdentity::detect(|_| None, Some(exe))?.bundle_id
}

/// What the owner can observe, read only when a decision needs it.
pub(crate) trait OrphanFacts: Send + Sync {
    /// Connected clients of any role, except the owner's own journal plugin.
    fn clients(&self) -> usize;
    fn executable_present(&self) -> bool;
    /// Live terminals; `None` when the registry could not be read (the owner
    /// then keeps its terminals).
    fn live_terminals(&self) -> Option<usize>;
    /// Whether this tag's app is provably closed ([`app_closed`]). Probes the
    /// app's control socket; false when the owner has no socket to probe.
    fn app_closed(&self) -> bool {
        false
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) enum Decision {
    /// A client is connected: wait for a change.
    Serve,
    /// Look again after this long (or on a change).
    Wait(Duration),
    /// Stop the owner; terminals and their hosts keep running.
    Exit,
}

/// A moment by two clocks. `Instant` is the awake clock on a Mac
/// (`CLOCK_UPTIME_RAW`): it stops while the Mac sleeps, so on a laptop that
/// sleeps every night [`ORPHAN_EXIT_DELAY`] counted on it alone took far
/// longer than an hour of real time (the same bug kept abandoned terminal
/// hosts 8 to 16 days on Leo's Mac, cmux#48608). The wall clock counts sleep;
/// a wall clock set back counts nothing, and the awake time still does.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) struct Moment {
    pub(crate) awake: Instant,
    pub(crate) wall: SystemTime,
}

impl Moment {
    /// The longer of the awake and the wall time from `earlier` to `self`.
    pub(crate) fn since(self, earlier: Self) -> Duration {
        let awake = self.awake.saturating_duration_since(earlier.awake);
        awake.max(self.wall.duration_since(earlier.wall).unwrap_or_default())
    }
}

/// The policy. `idle_since` is when the owner last had no client (start, or
/// the last client's departure); `None` while one is connected.
#[cfg(test)]
pub(crate) fn decide(idle_since: Option<Moment>, now: Moment, facts: &dyn OrphanFacts) -> Decision {
    decide_with(idle_since, now, facts, Timing::STANDARD)
}

/// The policy with explicit intervals (`decide` uses the standard ones).
/// Idle time counts the Mac's sleep (see [`Moment`]). A wait is at most
/// `timing.recheck`: the watcher waits on the awake clock, so a wait to the
/// full deadline would not notice a long sleep.
pub(crate) fn decide_with(
    idle_since: Option<Moment>,
    now: Moment,
    facts: &dyn OrphanFacts,
    timing: Timing,
) -> Decision {
    let Some(since) = idle_since else { return Decision::Serve };
    let idle = now.since(since);
    if idle < timing.delay {
        return Decision::Wait((timing.delay - idle).min(timing.recheck));
    }
    if orphaned(facts) { Decision::Exit } else { Decision::Wait(timing.recheck) }
}

/// The executable is gone, no terminal lives (an unreadable registry keeps
/// the owner), or the tag's app is closed. A closed app leaves the terminal
/// hosts running (stopping the owner never ends a host), so a relaunch of
/// the tag adopts them.
pub(crate) fn orphaned(facts: &dyn OrphanFacts) -> bool {
    !facts.executable_present() || facts.live_terminals() == Some(0) || facts.app_closed()
}

/// Whether a tag's app is provably closed. `answered_ever`: the app's control
/// socket accepted a connect, or its frontend connected to this owner, at some
/// point (a socket that never answered is an app with socket control off, or
/// one that never started: kept). `refusing_since`: the first try of the
/// current unbroken run of refused connects (`None` while it answers). Closed
/// once that run is [`ORPHAN_EXIT_DELAY`] long (`delay`). Pure.
pub(crate) fn app_closed(
    answered_ever: bool,
    refusing_since: Option<Instant>,
    now: Instant,
    delay: Duration,
) -> bool {
    answered_ever
        && refusing_since.is_some_and(|since| now.saturating_duration_since(since) >= delay)
}

/// What one probe of the app's control socket did to the tracked state:
/// returns the new `(answered_ever, refusing_since)`. Pure.
pub(crate) fn observe_app(
    answered_ever: bool,
    refusing_since: Option<Instant>,
    reachable: bool,
    now: Instant,
) -> (bool, Option<Instant>) {
    if reachable { (true, None) } else { (answered_ever, refusing_since.or(Some(now))) }
}

/// The tag's app control socket, followed from this owner's start.
pub(crate) struct AppProbe {
    socket: PathBuf,
    delay: Duration,
    state: Mutex<(bool, Option<Instant>)>,
}

impl AppProbe {
    /// The probe for the DEV app of `executable`'s tag (or the `CMUX_SOCKET_PATH`
    /// this owner was started with); `None` without a tag or a home.
    pub(crate) fn for_owner(executable: &Path, delay: Duration) -> Option<Self> {
        let identity = crate::app_identity::AppIdentity::detect(
            |key| std::env::var(key).ok(),
            Some(executable),
        )?;
        identity.tag.as_ref()?;
        let home = std::env::var_os("HOME").map(PathBuf::from)?;
        let probe = Self {
            socket: identity.control_socket(&home),
            delay,
            state: Mutex::new((false, None)),
        };
        // The app is normally listening when its owner starts: that answer is the proof.
        probe.probe();
        Some(probe)
    }

    fn probe(&self) -> (bool, Option<Instant>) {
        #[cfg(unix)]
        let reachable = std::os::unix::net::UnixStream::connect(&self.socket).is_ok();
        #[cfg(not(unix))]
        let reachable = true;
        let mut state = self.state.lock().unwrap_or_else(PoisonError::into_inner);
        *state = observe_app(state.0, state.1, reachable, Instant::now());
        *state
    }

    /// Probes now; `frontend_seen` (the app's frontend connected to this owner) counts as an
    /// answer once.
    fn closed(&self, frontend_seen: bool) -> bool {
        let (answered, since) = self.probe();
        app_closed(answered || frontend_seen, since, Instant::now(), self.delay)
    }
}

/// The watcher's time source. Tests inject a fake.
pub(crate) trait OrphanClock: Send + Sync {
    /// The awake clock (stops while the Mac sleeps).
    fn now(&self) -> Instant;

    /// The wall clock (counts sleep; may be set back).
    fn wall(&self) -> SystemTime;

    /// Both clocks, read together.
    fn moment(&self) -> Moment {
        Moment { awake: self.now(), wall: self.wall() }
    }

    /// Waits on `changed` until it is notified or `timeout` passes on this
    /// clock (a spurious wake is fine: the caller checks again).
    /// `timeout` is on the awake clock; the policy keeps it at most one
    /// recheck so a sleep is noticed soon after waking.
    fn wait_timeout<'a>(
        &self,
        changed: &Condvar,
        state: MutexGuard<'a, WatchState>,
        timeout: Duration,
    ) -> MutexGuard<'a, WatchState>;
}

pub(crate) struct SystemClock;

impl OrphanClock for SystemClock {
    fn now(&self) -> Instant {
        Instant::now()
    }

    fn wall(&self) -> SystemTime {
        SystemTime::now()
    }

    fn wait_timeout<'a>(
        &self,
        changed: &Condvar,
        state: MutexGuard<'a, WatchState>,
        timeout: Duration,
    ) -> MutexGuard<'a, WatchState> {
        changed.wait_timeout(state, timeout).unwrap_or_else(PoisonError::into_inner).0
    }
}

#[derive(Debug, Default)]
pub(crate) struct WatchState {
    idle_since: Option<Moment>,
    stopped: bool,
}

pub(crate) struct OrphanWatch {
    clock: Arc<dyn OrphanClock>,
    facts: Arc<dyn OrphanFacts>,
    timing: Timing,
    state: Mutex<WatchState>,
    changed: Condvar,
}

impl OrphanWatch {
    /// Idle from now unless a client is connected.
    #[cfg(test)]
    pub(crate) fn new(clock: Arc<dyn OrphanClock>, facts: Arc<dyn OrphanFacts>) -> Arc<Self> {
        Self::with_timing(clock, facts, Timing::STANDARD)
    }

    pub(crate) fn with_timing(
        clock: Arc<dyn OrphanClock>,
        facts: Arc<dyn OrphanFacts>,
        timing: Timing,
    ) -> Arc<Self> {
        let watch = Arc::new(Self {
            clock,
            facts,
            timing,
            state: Mutex::new(WatchState::default()),
            changed: Condvar::new(),
        });
        watch.clients_changed();
        watch
    }

    fn lock(&self) -> MutexGuard<'_, WatchState> {
        self.state.lock().unwrap_or_else(PoisonError::into_inner)
    }

    /// A client connected or left. Call it with no registry lock held. The
    /// count is read under the watch lock, so concurrent calls cannot leave
    /// a stale answer (watch lock, then registry lock; the registry never
    /// calls in while it holds its own lock).
    pub(crate) fn clients_changed(&self) {
        let mut state = self.lock();
        if self.facts.clients() > 0 {
            state.idle_since = None;
        } else if state.idle_since.is_none() {
            state.idle_since = Some(self.clock.moment());
        }
        drop(state);
        self.changed.notify_all();
    }

    /// Ends [`OrphanWatch::wait`] with false.
    pub(crate) fn stop(&self) {
        self.lock().stopped = true;
        self.changed.notify_all();
    }

    /// Blocks until the policy says [`Decision::Exit`] (true) or
    /// [`OrphanWatch::stop`] (false).
    pub(crate) fn wait(&self) -> bool {
        let mut state = self.lock();
        loop {
            if state.stopped {
                return false;
            }
            let since = state.idle_since;
            // The facts may take locks of their own: read them unlocked.
            drop(state);
            let decision =
                decide_with(since, self.clock.moment(), self.facts.as_ref(), self.timing);
            state = self.lock();
            if state.stopped {
                return false;
            }
            if state.idle_since != since {
                continue;
            }
            state = match decision {
                Decision::Exit => return true,
                Decision::Serve => self.changed.wait(state).unwrap_or_else(PoisonError::into_inner),
                Decision::Wait(timeout) => self.clock.wait_timeout(&self.changed, state, timeout),
            };
        }
    }
}

/// The real owner's facts.
pub(crate) struct OwnerFacts {
    pub(crate) mux: std::sync::Weak<cmux_tui_core::Mux>,
    pub(crate) executable: PathBuf,
    /// The tag's app socket; `None` for an owner with no tag.
    pub(crate) app: Option<AppProbe>,
}

impl OrphanFacts for OwnerFacts {
    fn clients(&self) -> usize {
        self.mux.upgrade().map_or(0, |mux| mux.user_client_count())
    }

    fn executable_present(&self) -> bool {
        self.executable.exists()
    }

    fn live_terminals(&self) -> Option<usize> {
        self.mux.upgrade()?.live_terminal_count().ok()
    }

    fn app_closed(&self) -> bool {
        let frontend_seen =
            self.mux.upgrade().is_some_and(|mux| mux.control_clients_frontend_seen());
        self.app.as_ref().is_some_and(|app| app.closed(frontend_seen))
    }
}

/// The running watcher; [`OrphanExit::stop`] ends and joins it.
pub(crate) struct OrphanExit {
    watch: Arc<OrphanWatch>,
    thread: Option<std::thread::JoinHandle<()>>,
}

impl OrphanExit {
    pub(crate) fn stop(mut self) {
        self.watch.stop();
        if let Some(thread) = self.thread.take() {
            let _ = thread.join();
        }
    }
}

/// Starts the watcher for this headless owner when it is a DEV app owner.
/// On exit it stops the owner as a plain `server stop` does; terminals and
/// their hosts keep running.
pub(crate) fn start_for_owner(mux: &Arc<cmux_tui_core::Mux>) -> Option<OrphanExit> {
    let executable = std::env::current_exe().ok()?;
    let session = mux.session.clone();
    let stopping = Arc::downgrade(mux);
    start(&mux.session, executable, mux, move |facts| {
        let Some(mux) = stopping.upgrade() else { return true };
        let stopped = cmux_tui_core::server::stop_orphaned_owner(&mux, || orphaned(facts));
        if stopped {
            crate::client_log::stderr_log!(
                "lifecycle",
                "{BIN}: stopped orphaned DEV owner {session} (no client for an hour); its terminals keep running"
            );
        }
        stopped
    })
}

/// Starts the watcher for a DEV app or Chief owner; `None` for any other
/// owner (release builds, sessions other than `cmux-app-<tag>`, the per-build
/// `cmux-app--<key hash>` (the untagged DEV build's, per-build isolation S3)
/// and `cmux-chief-<home hash>`, no bundle). `stop_owner` runs on the
/// watcher thread when the policy says exit, with the facts to check again
/// under its fence; it returns false when it did not stop the owner (a
/// client came back, or a terminal started), and the watcher keeps watching.
pub(crate) fn start(
    session: &str,
    executable: PathBuf,
    mux: &Arc<cmux_tui_core::Mux>,
    stop_owner: impl Fn(&dyn OrphanFacts) -> bool + Send + 'static,
) -> Option<OrphanExit> {
    if !is_app_owner_session(session)
        || !(test_dev_owner() || is_dev_build(bundle_id_of(&executable).as_deref()))
    {
        return None;
    }
    let timing = Timing::for_owner();
    let app = AppProbe::for_owner(&executable, timing.delay);
    let facts = Arc::new(OwnerFacts { mux: Arc::downgrade(mux), executable, app });
    let watch = OrphanWatch::with_timing(Arc::new(SystemClock), facts, timing);
    Some(spawn(watch, mux, stop_owner))
}

/// The sessions a cmux app starts detached: its own (`cmux-app-...`) and
/// its Chief home's (`cmux-chief-...`, ChiefHome.swift). A person's own
/// `cmux` sessions (`main`, named ones) are never watched.
pub(crate) fn is_app_owner_session(session: &str) -> bool {
    session.starts_with("cmux-app-") || session.starts_with("cmux-chief-")
}

fn spawn(
    watch: Arc<OrphanWatch>,
    mux: &Arc<cmux_tui_core::Mux>,
    stop_owner: impl Fn(&dyn OrphanFacts) -> bool + Send + 'static,
) -> OrphanExit {
    let observer = Arc::downgrade(&watch);
    mux.add_client_presence_observer(move || {
        if let Some(watch) = observer.upgrade() {
            watch.clients_changed();
        }
    });
    // A client that connected before the observer was installed.
    watch.clients_changed();
    let waiter = watch.clone();
    let thread = std::thread::Builder::new()
        .name("dev-orphan-exit".into())
        .spawn(move || {
            while waiter.wait() {
                if stop_owner(waiter.facts.as_ref()) {
                    return;
                }
                // Not stopped (a client came back, or a terminal started):
                // start the delay again.
                waiter.restart_after_failed_exit();
            }
        })
        .ok();
    OrphanExit { watch, thread }
}

impl OrphanWatch {
    fn restart_after_failed_exit(&self) {
        self.lock().idle_since = None;
        self.clients_changed();
    }
}

#[cfg(test)]
#[path = "dev_orphan_exit_tests.rs"]
mod tests;
