//! The daemon's runtime that stops running tasks names what it is stuck on, before anything
//! replaces it.
//!
//! On 2026-11-27 Leo's daemon wrote nothing for 20 minutes (15:12:30 to 15:32:37Z) and then
//! logged "this machine did not run for 20m 6s ... kind=stopped" (`hub/resume.rs`). The Mac was
//! awake (its display stayed on, `pmset -g log`), nothing sent the daemon SIGSTOP
//! (`killed-by-agents.log`, `mac_mem_backstop`), and none of the instrumented locks logged a long
//! hold (`hub/held_lock.rs` logs only when a hold ends). So the runtime itself ran no task:
//! a chat's finished turn and Leo's steers sat in it, and the chat read "Thinking" for 20
//! minutes. Leo: "mango has been "thinking" for an inordinate amount of time. i think they're
//! bugged and we need to fix this bug". Nothing recorded what the workers were blocked on, and
//! the waiter that now replaces a silent holder (`hung_holder.rs`, 15 s) ends the evidence too.
//!
//! This is the recorder. The runtime's workers store a beat each time one parks (a worker parks
//! only once it has run every task it had, [`parked`]); a plain OS
//! thread, off the runtime, checks it every [`CHECK_EVERY`] while a worker is awake. A beat older than [`STALL`] (well
//! under `hung_holder::SERVING_STALL`) is a stalled runtime: one WARN line with how long and the
//! runtime's counts, and the stacks of every thread written to `$ACPMUX_HOME/stalls/` (macOS:
//! `/usr/bin/sample`; Linux: each thread's state, wait channel and syscall from `/proc`). A stall
//! that goes on is captured again at [`SECOND_CAPTURE`], so two captures show whether the
//! threads moved. When the beat comes back, one WARN line says for how long it stopped.
//! When this thread's own sleep came back late as well, the whole process or machine did not run
//! (a sleep, a pause, SIGSTOP): that is `resume.rs`'s gap, not a stalled runtime, and it is not
//! captured. Captures are bounded: [`MAX_CAPTURES_PER_HOUR`], the newest [`KEEP`] files kept.
//!
//! On 2026-11-28 a Linux daemon stalled 74 times in eight hours, and the captures could not say
//! what held it. The blocking pool's threads carry the workers' name (`tokio-rt-worker`), so
//! "53 runtime threads in fsync" was read as 53 of 32 workers blocked, when most were the pool's
//! (which is where blocking I/O belongs) and, in most captures, every worker was parked and one
//! ran user code. And each syscall's fd was a number in a process that no longer existed. So a
//! capture marks the workers ([`mark_worker`], from the runtime's park hook: only a worker
//! parks), names the file behind each fd-taking syscall (`/proc/self/fd`), and opens with a
//! summary of what the workers do. The first capture of each daemon is kept beside the newest
//! [`KEEP`] (a run of restarts had pruned the start of every stall that mattered), and the
//! capture's own time is not read as the process not running: all 17 "this whole process did not
//! run" lines that day came right after a capture that took 5 to 87 s on the slow disk.
//!
//! On 2026-11-29 a daemon on cmux16 sat 22 hours at 0% CPU with every worker on one std mutex
//! (a `Session::inbox_load` re-entry), and nothing ended it: Leo, "anyways it mostly just doesnt
//! load". A recorder alone leaves a wedge running until a person kills it. So a stall still going
//! at [`STALL_EXIT`] (`ACPMUX_STALL_EXIT_SECS` overrides it, `off` or `0` turns it off) is taken
//! as one the runtime will not leave: the watch takes a last capture, logs it, and ends the
//! process through the stop's hard exit (this daemon's own child agents, its pid file and its
//! end within the exit's bound) with [`EXIT_RUNTIME_STALL`], so the supervisor or the next client
//! starts a fresh daemon. It never signals anything else, and a stall that recovers before the
//! bound only logs.
//!
//! On 2026-11-28 the daemon's own beat, a task each 500 ms, and this check each second woke an
//! idle daemon about 3 times a second (cmux20-bench: 11.4 wakeups/s against a 1.0/s budget, with
//! the home watch's wakes for the beat file). An idle runtime has nothing to stall on: while every
//! worker is parked the watch thread sleeps until one unparks ([`unparked`]), and it sends a
//! probe task only when the workers stay awake and none parks for a check (a saturated runtime),
//! so an idle daemon sets no timer here.
//!
//! On 2026-12-04 Leo's daemon froze for 17 s on a Mac whose swap was full (25 of 25.6 GB), and the
//! capture could not say why: a release build is stripped, so `sample` listed `??? (in cmux)`
//! addresses only, and `sample` took 8.6 s to start under that swap, so it caught the runtime
//! after the stall had ended. Leo: "how can we prevent the daemon from getting stuck". So the
//! stall's first line now comes before any capture and names, with no symbols, what the threads
//! are stuck inside ([`stuck_polls`]: every `Scope` task and every request names itself while it
//! is polled, `cmux_scope::polling`), and how many pages the process read back from disk
//! meanwhile ([`page_ins`]: a stall under swap is page-ins on a runtime thread, not a lock). A
//! macOS capture lists the workers' thread ids, as `sample` prints them, after its call graph.

use cmux_tui_util::sort::SliceSortErased as _;
use std::path::{Path, PathBuf};
use std::sync::OnceLock;
use std::sync::atomic::{AtomicU64, Ordering};
use std::time::{Duration, Instant};

/// How often the OS thread looks at the beat: each check is a wakeup of an idle daemon, and a
/// stall is still seen within [`STALL`] plus one check, well under the waiter's replace.
pub(crate) const CHECK_EVERY: Duration = Duration::from_millis(2500);
/// A beat this old is a stalled runtime. At load 60 a runnable worker waits tens to hundreds of
/// milliseconds for a core (`hung_holder.rs`), so 5 s is a runtime that runs nothing, and it
/// is a third of the 15 s after which a waiter replaces the daemon: the stacks come first.
// timeout: the stall's threshold, no event to wait for; when passed it logs and captures stacks
pub(crate) const STALL: Duration = Duration::from_secs(5);
/// A stall still going at this age is captured a second time.
// timeout: the second capture's age, no event to wait for; when passed it captures again
pub(crate) const SECOND_CAPTURE: Duration = Duration::from_secs(60);
/// A stall still going at this age ends the daemon ([`Step::Wedged`]): a minute in which no
/// worker ran a single task is a wedge (a lock no task gives back), not load. At load 60 a worker
/// waits hundreds of milliseconds for a core, and the waiter replaces a silent holder at 15 s.
// timeout: bound on a held runtime; when passed the process exits non-zero for a fresh start
pub(crate) const STALL_EXIT: Duration = Duration::from_secs(60);
/// Overrides [`STALL_EXIT`] in whole seconds; `off` or `0` turns the exit off.
pub(crate) const STALL_EXIT_ENV: &str = "ACPMUX_STALL_EXIT_SECS";
/// The daemon's exit status when its runtime stayed held past [`STALL_EXIT`].
pub(crate) const EXIT_RUNTIME_STALL: i32 = super::stop_causes::EXIT_RUNTIME_STALL;

/// The stall exit's bound from `value` (the env's): none when off, never under [`STALL`].
pub(crate) fn stall_exit_from(value: Option<&str>) -> Option<Duration> {
    let bound = match value.map(str::trim) {
        None | Some("") => STALL_EXIT,
        Some("off") | Some("0") => return None,
        Some(secs) => match secs.parse::<u64>() {
            Ok(secs) => Duration::from_secs(secs),
            Err(_) => STALL_EXIT,
        },
    };
    Some(bound.max(STALL))
}

fn stall_exit() -> Option<Duration> {
    stall_exit_from(std::env::var(STALL_EXIT_ENV).ok().as_deref())
}

/// The most captures in one hour, whatever the stalls: a runtime that stalls every minute
/// writes a few files, not hundreds.
pub(crate) const MAX_CAPTURES_PER_HOUR: usize = 6;
/// The newest capture files kept in `stalls/`.
pub(crate) const KEEP: usize = 20;
/// Each daemon's first capture is kept too, for this many of the newest daemons.
pub(crate) const KEEP_FIRSTS: usize = 20;
/// The most one capture may take: `sample` runs for 2 s; a capture past this is ended.
// timeout: bound on one stack capture; when passed the capture is killed and the line says so
#[cfg(target_os = "macos")]
const CAPTURE_BOUND: Duration = Duration::from_secs(20);

/// What one check decided.
#[derive(Debug, Clone, PartialEq, Eq)]
pub(crate) enum Step {
    /// The runtime beats.
    Fine,
    /// The runtime ran no task for `silent`; `capture` says whether to take stacks now.
    Stalled { silent: Duration, capture: bool, first: bool },
    /// The runtime beats again after a stall of about `stopped`.
    Recovered { stopped: Duration },
    /// This thread itself did not run for `gap`: the process or machine stopped, not the runtime.
    ProcessLate { gap: Duration },
    /// The stall outlasted the exit's bound: capture (when the hourly bound allows) and exit.
    Wedged { silent: Duration, capture: bool },
}

/// The check's state: sans I/O, so a test feeds times instead of stalling a runtime.
#[derive(Debug, Default)]
pub(crate) struct Watch {
    /// The beat's age when the stall was first seen, and when (watch time).
    stall: Option<Stall>,
    /// When captures were taken (watch time), the last hour's.
    captures: Vec<Duration>,
    /// A stall this old ends the daemon; none never does.
    exit_after: Option<Duration>,
}

#[derive(Debug, Clone, Copy)]
struct Stall {
    /// The beat that went stale (watch time).
    beat: Duration,
    /// Captures taken for this stall.
    taken: u8,
}

impl Watch {
    /// A watch whose stall past `exit_after` is [`Step::Wedged`].
    pub(crate) fn exiting(exit_after: Option<Duration>) -> Self {
        Self { exit_after, ..Self::default() }
    }

    /// One check at `now` (time since the watch's origin): the newest beat at `beat` on the same
    /// clock, and how late this thread's own sleep came back.
    pub(crate) fn check(&mut self, now: Duration, beat: Duration, own_late: Duration) -> Step {
        let silent = now.saturating_sub(beat);
        if own_late >= STALL {
            // The thread did not run either: whatever silence the beat shows, the runtime had no
            // chance to run. A stall seen before is over (the process ran again), unnamed.
            self.stall = None;
            return Step::ProcessLate { gap: own_late };
        }
        if silent < STALL {
            return match self.stall.take() {
                Some(stall) => Step::Recovered { stopped: beat.saturating_sub(stall.beat) },
                None => Step::Fine,
            };
        }
        let first = self.stall.is_none();
        let wedged = self.exit_after.is_some_and(|bound| silent >= bound);
        let stall = self.stall.get_or_insert(Stall { beat, taken: 0 });
        // The exit's own capture is the last word on what held it, whatever was taken before.
        let due = wedged
            || match stall.taken {
                0 => true,
                1 => silent >= SECOND_CAPTURE,
                _ => false,
            };
        self.captures.retain(|&at| now.saturating_sub(at) < Duration::from_secs(3600));
        let capture = due && self.captures.len() < MAX_CAPTURES_PER_HOUR;
        if due {
            // A capture refused by the hourly bound still counts as this stall's: no retry each second.
            stall.taken += 1;
        }
        if capture {
            self.captures.push(now);
        }
        if wedged {
            return Step::Wedged { silent, capture };
        }
        // One line when it starts and one per capture; the rest of a long stall is quiet.
        if first || capture { Step::Stalled { silent, capture, first } } else { Step::Fine }
    }
}

/// The watch's clock origin, shared by the beat and the check.
fn origin() -> Instant {
    static ORIGIN: OnceLock<Instant> = OnceLock::new();
    *ORIGIN.get_or_init(Instant::now)
}

/// The newest beat, in ms since [`origin`].
static BEAT_MS: AtomicU64 = AtomicU64::new(0);

/// Monotonic ms since [`origin`] when the last runtime stall/pause event was observed, plus one
/// (0: never). Updated on `Step::Stalled` (before stack capture), `Step::ProcessLate`, and
/// `Step::Recovered` so cancel grace waits see stalls even while a capture is still running.
static STALL_EVENT_MS: AtomicU64 = AtomicU64::new(0);

fn stamp() {
    let ms = u64::try_from(origin().elapsed().as_millis()).unwrap_or(u64::MAX);
    BEAT_MS.store(ms, Ordering::Relaxed);
}

fn mark_stall_event() {
    let ms = u64::try_from(origin().elapsed().as_millis()).unwrap_or(u64::MAX - 1);
    STALL_EVENT_MS.store(ms.saturating_add(1), Ordering::Release);
}

fn should_mark_stall_event(step: &Step) -> bool {
    matches!(step, Step::Stalled { .. } | Step::ProcessLate { .. } | Step::Recovered { .. })
}

fn stalled_since_ms(event_plus_one: u64, since_ms: u64) -> bool {
    event_plus_one > 0 && event_plus_one.saturating_sub(1) >= since_ms
}

/// Whether the daemon's runtime saw a stall, process pause, or stall recovery at or after `since`.
pub(crate) fn stalled_since(since: Instant) -> bool {
    let event = STALL_EVENT_MS.load(Ordering::Acquire);
    if event == 0 {
        return false;
    }
    let since_ms =
        u64::try_from(since.saturating_duration_since(origin()).as_millis()).unwrap_or(u64::MAX);
    stalled_since_ms(event, since_ms)
}

/// The longest the watch sleeps on a parked runtime before it looks again, in case the unpark
/// hook is not the one this runtime runs (a runtime built elsewhere): one wake in 10 minutes.
// timeout: bound on the idle sleep; when passed the watch looks at the runtime again
const IDLE_REST_BOUND: Duration = Duration::from_secs(600);

/// Whether the park hook ran on this process's runtime: only then does an unpark wake the watch.
static HOOKED: std::sync::atomic::AtomicBool = std::sync::atomic::AtomicBool::new(false);
/// The watch sleeps on a parked runtime ([`rest`]); the first unpark ends the sleep.
static RESTING: std::sync::atomic::AtomicBool = std::sync::atomic::AtomicBool::new(false);
static REST: (std::sync::Mutex<()>, std::sync::Condvar) =
    (std::sync::Mutex::new(()), std::sync::Condvar::new());
/// A probe task the watch sent is not run yet: one at a time, however long the stall.
static PROBING: std::sync::atomic::AtomicBool = std::sync::atomic::AtomicBool::new(false);

/// The runtime's park hook (`cli/entry.rs`): a worker ran out of tasks, so the runtime runs them.
pub(crate) fn parked() {
    HOOKED.store(true, Ordering::Relaxed);
    mark_worker();
    stamp();
}

/// The runtime's unpark hook (`cli/entry.rs`): wakes the watch when it sleeps on a parked runtime.
/// One atomic load per unpark otherwise.
pub(crate) fn unparked() {
    if RESTING.load(Ordering::SeqCst) {
        let _turn = REST.0.lock().unwrap_or_else(|e| e.into_inner());
        RESTING.store(false, Ordering::SeqCst);
        stamp();
        REST.1.notify_all();
    }
}

/// Whether every worker is parked now (tokio counts each park and each unpark of a worker, from 0
/// for one that starts awake: an odd count is a parked worker).
fn all_parked(metrics: &tokio::runtime::RuntimeMetrics) -> bool {
    (0..metrics.num_workers()).all(|w| metrics.worker_park_unpark_count(w) % 2 == 1)
}

/// Sleeps while `idle` says the runtime is parked, until a worker unparks (at most
/// [`IDLE_REST_BOUND`]); whether it slept.
fn rest(idle: impl Fn() -> bool) -> bool {
    rest_for(IDLE_REST_BOUND, idle)
}

/// [`rest`], at most `bound`.
pub(crate) fn rest_for(bound: Duration, idle: impl Fn() -> bool) -> bool {
    if !HOOKED.load(Ordering::Relaxed) {
        return false;
    }
    let turn = REST.0.lock().unwrap_or_else(|e| e.into_inner());
    // Set before the look: an unpark after it ends the sleep.
    RESTING.store(true, Ordering::SeqCst);
    if !idle() {
        RESTING.store(false, Ordering::SeqCst);
        return false;
    }
    let _turn = REST
        .1
        .wait_timeout_while(turn, bound, |_| RESTING.load(Ordering::SeqCst))
        .unwrap_or_else(|e| e.into_inner());
    RESTING.store(false, Ordering::SeqCst);
    // At the bound with every worker still parked: the runtime ran every task it had, so the beat
    // is now. Left at the last park, the bound read as a stall of its own length.
    if idle() {
        stamp();
    }
    true
}

/// Starts the beat on the current runtime and the watch thread. Called once from the daemon's
/// start, inside its runtime.
pub(crate) fn start() {
    let Ok(runtime) = tokio::runtime::Handle::try_current() else {
        return;
    };
    stamp();
    #[cfg(debug_assertions)]
    test_wedge(&runtime);
    let dir = crate::config::home().join("stalls");
    let spawned = std::thread::Builder::new()
        .name("acpmux-stall-watch".into())
        .spawn(move || watch(runtime, dir));
    if let Err(error) = spawned {
        tracing::warn!(%error, "cannot start the runtime stall watch; a stall will not be recorded");
    }
}

fn watch(runtime: tokio::runtime::Handle, dir: PathBuf) {
    let exit_after = stall_exit();
    if let Some(bound) = exit_after {
        tracing::debug!(
            exit_after_s = bound.as_secs(),
            "stall watch: a held runtime ends the daemon"
        );
    }
    let metrics = runtime.metrics();
    drive(
        None,
        exit_after,
        || rest(|| all_parked(&metrics)),
        std::thread::sleep,
        || origin().elapsed(),
        || {
            let beat = Duration::from_millis(BEAT_MS.load(Ordering::Relaxed));
            // Awake workers and no park for a check: a saturated runtime parks seldom, so ask it
            // to run one task (a stalled one never runs it).
            if origin().elapsed().saturating_sub(beat) >= CHECK_EVERY
                && !all_parked(&metrics)
                && !PROBING.swap(true, Ordering::Relaxed)
            {
                runtime.spawn(async {
                    stamp();
                    PROBING.store(false, Ordering::Relaxed);
                });
            }
            beat
        },
        |step| act(&runtime, &dir, step),
    );
}

/// The watch's loop, its clock and actions passed in so a test can run it: sleep, check, act. The
/// next sleep's lateness counts from when the action ended, so a capture slow on a slow disk is
/// this thread's own work, not the process not running; so is `rest`'s sleep on a parked runtime.
/// `rounds` bounds it for a test.
pub(crate) fn drive(
    rounds: Option<usize>,
    exit_after: Option<Duration>,
    mut rest: impl FnMut() -> bool,
    mut sleep: impl FnMut(Duration),
    mut now: impl FnMut() -> Duration,
    mut beat: impl FnMut() -> Duration,
    mut act: impl FnMut(Step),
) {
    let mut state = Watch::exiting(exit_after);
    let mut last = now();
    let mut done = 0;
    while rounds.is_none_or(|r| done < r) {
        done += 1;
        // A parked runtime has nothing to stall on: the sleep until a worker unparks is neither
        // the process not running nor a silent runtime (the unpark stamps the beat).
        if rest() {
            last = now();
        }
        sleep(CHECK_EVERY);
        let woke = now();
        let own_late = woke.saturating_sub(last).saturating_sub(CHECK_EVERY);
        act(state.check(woke, beat(), own_late));
        last = now();
    }
}

/// Pages this process read back from disk since it started (`ru_majflt`: on macOS the faults
/// that waited on a page-in, swap included). None where it cannot be read.
#[cfg(unix)]
pub(crate) fn page_ins() -> Option<u64> {
    let mut usage = std::mem::MaybeUninit::<libc::rusage>::zeroed();
    // SAFETY: getrusage fills the struct it is given; RUSAGE_SELF is always valid.
    let ok = unsafe { libc::getrusage(libc::RUSAGE_SELF, usage.as_mut_ptr()) } == 0;
    // SAFETY: zeroed is a valid rusage, and getrusage filled it on success.
    ok.then(|| u64::try_from(unsafe { usage.assume_init() }.ru_majflt).unwrap_or(0))
}

/// Windows has no getrusage: page-ins are unknown there.
#[cfg(not(unix))]
pub(crate) fn page_ins() -> Option<u64> {
    None
}

/// The page-ins at the last check that found the runtime running: a stall's page-ins are the
/// count since then. `u64::MAX` before the first.
static PAGE_INS_BEFORE: AtomicU64 = AtomicU64::new(u64::MAX);

/// How many pages were read back from disk since the runtime last ran; none when unknown.
fn page_ins_since_running() -> Option<u64> {
    let before = PAGE_INS_BEFORE.load(Ordering::Relaxed);
    (before != u64::MAX).then_some(())?;
    page_ins().map(|now| now.saturating_sub(before))
}

/// A poll that has run this long is one a thread is stuck inside, not a busy one.
pub(crate) const STUCK_POLL: Duration = Duration::from_millis(500);
/// The most stuck polls one line names.
pub(crate) const STUCK_NAMED: usize = 8;

/// The named polls running for at least [`STUCK_POLL`], longest first, as one field:
/// `rpc session/list on tokio-rt-worker for 12.3s; ...`, or `none named`.
pub(crate) fn stuck_polls(polls: &[cmux_scope::polling::Polled]) -> String {
    let stuck: Vec<String> = polls
        .iter()
        .filter(|p| p.for_ >= STUCK_POLL)
        .take(STUCK_NAMED)
        .map(|p| format!("{} on {} for {:.1}s", p.name, p.thread, p.for_.as_secs_f64()))
        .collect();
    if stuck.is_empty() { "none named".into() } else { stuck.join("; ") }
}

/// The stall's first line, before any capture (which can take seconds under swap): what the
/// threads are stuck inside, and the page-ins since the runtime last ran.
fn name_the_stall(silent: Duration) {
    let polls = cmux_scope::polling::polling_now();
    tracing::warn!(
        silent_ms = silent.as_millis() as u64,
        stuck = %stuck_polls(&polls),
        page_ins = page_ins_since_running().map_or_else(|| "unknown".into(), |n| n.to_string()),
        "the daemon's runtime is stalled; these tasks are stuck inside a poll"
    );
}

fn act(runtime: &tokio::runtime::Handle, dir: &Path, step: Step) {
    if should_mark_stall_event(&step) {
        mark_stall_event();
    }
    if matches!(step, Step::Fine | Step::Recovered { .. } | Step::ProcessLate { .. })
        && let Some(now) = page_ins()
    {
        PAGE_INS_BEFORE.store(now, Ordering::Relaxed);
    }
    match step {
        Step::Fine => {}
        Step::ProcessLate { gap } => {
            tracing::info!(
                gap_ms = gap.as_millis() as u64,
                "stall watch: this whole process did not run (a sleep, pause or stop), not a stalled runtime"
            );
        }
        Step::Recovered { stopped } => {
            tracing::warn!(
                stopped_ms = stopped.as_millis() as u64,
                "the daemon's runtime runs tasks again after a stall"
            );
        }
        Step::Stalled { silent, capture, first } => {
            name_the_stall(silent);
            let counts = counts(runtime);
            let started = Instant::now();
            let file = capture.then(|| capture_stacks(dir)).flatten();
            tracing::warn!(
                silent_ms = silent.as_millis() as u64,
                first,
                %counts,
                capture_ms = started.elapsed().as_millis() as u64,
                stacks = file.as_ref().map(|f| f.display().to_string()).unwrap_or_else(|| "none".into()),
                "the daemon's runtime has run no task: every worker is blocked or busy"
            );
        }
        Step::Wedged { silent, capture } => {
            name_the_stall(silent);
            let counts = counts(runtime);
            let file = capture.then(|| capture_stacks(dir)).flatten();
            tracing::error!(
                silent_ms = silent.as_millis() as u64,
                %counts,
                stacks = file.as_ref().map(|f| f.display().to_string()).unwrap_or_else(|| "none".into()),
                status = EXIT_RUNTIME_STALL,
                "the daemon's runtime has run no task for too long: a wedge it will not leave; exiting for a fresh start"
            );
            super::stop_watchdog::exit_wedged();
        }
    }
}

/// Debug builds only: with `ACPMUX_TEST_WEDGE_RUNTIME` set, once the file `test-wedge` appears in
/// the home every worker blocks on one std mutex no one gives back, as on cmux16 on 2026-11-29
/// (`tests/runtime_wedge.rs`). Release builds have no seam.
#[cfg(debug_assertions)]
fn test_wedge(runtime: &tokio::runtime::Handle) {
    if std::env::var_os("ACPMUX_TEST_WEDGE_RUNTIME").is_none() {
        return;
    }
    static HELD: std::sync::Mutex<()> = std::sync::Mutex::new(());
    let trigger = crate::config::home().join("test-wedge");
    let workers = runtime.metrics().num_workers();
    let handle = runtime.clone();
    let _ = std::thread::Builder::new().name("acpmux-test-wedge".into()).spawn(move || {
        while !trigger.exists() {
            std::thread::sleep(Duration::from_millis(20));
        }
        let guard = HELD.lock().unwrap_or_else(|e| e.into_inner());
        // More tasks than workers: each idle worker takes one and blocks in it.
        for _ in 0..workers.saturating_mul(4).max(4) {
            handle.spawn(async {
                let _held = HELD.lock();
            });
        }
        std::mem::forget(guard);
        loop {
            std::thread::park();
        }
    });
}

/// The thread ids of the runtime's workers, as they first park.
#[cfg_attr(not(any(target_os = "linux", target_os = "macos")), allow(dead_code))]
static WORKERS: std::sync::Mutex<Vec<i64>> = std::sync::Mutex::new(Vec::new());

/// The runtime's park hook (`cli/entry.rs`): records this thread as a worker, once. The blocking
/// pool's threads never park through it, so a capture tells the two apart.
pub(crate) fn mark_worker() {
    thread_local! {
        static MARKED: std::cell::Cell<bool> = const { std::cell::Cell::new(false) };
    }
    if MARKED.with(|m| m.replace(true)) {
        return;
    }
    if let Some(tid) = this_tid() {
        WORKERS.lock().unwrap_or_else(|e| e.into_inner()).push(tid);
    }
}

#[cfg(target_os = "linux")]
fn this_tid() -> Option<i64> {
    // SAFETY: gettid takes no arguments and cannot fail.
    Some(unsafe { libc::syscall(libc::SYS_gettid) } as i64)
}

/// macOS: the thread's 64-bit id, the number `sample` prints as `Thread_<id>`.
#[cfg(target_os = "macos")]
fn this_tid() -> Option<i64> {
    let mut tid: u64 = 0;
    // SAFETY: a null thread is the calling one; the id is written to `tid`.
    let ok = unsafe { libc::pthread_threadid_np(0, &mut tid) } == 0;
    ok.then(|| i64::try_from(tid).ok()).flatten()
}

#[cfg(not(any(target_os = "linux", target_os = "macos")))]
fn this_tid() -> Option<i64> {
    None
}

#[cfg(any(target_os = "linux", target_os = "macos"))]
fn workers() -> Vec<i64> {
    WORKERS.lock().unwrap_or_else(|e| e.into_inner()).clone()
}

/// The runtime's counts a stuck runtime can still be read for, from any thread.
fn counts(runtime: &tokio::runtime::Handle) -> String {
    let metrics = runtime.metrics();
    format!(
        "workers={} alive_tasks={} global_queue={}",
        metrics.num_workers(),
        metrics.num_alive_tasks(),
        metrics.global_queue_depth()
    )
}

/// Writes every thread's stack (or state, where stacks cannot be read) to a new file in `dir`,
/// prunes the old ones, and returns the file; None when nothing could be written.
fn capture_stacks(dir: &Path) -> Option<PathBuf> {
    crate::home_fs::create_dirs(dir).ok()?;
    let stamp = chrono_like_stamp();
    let file = dir.join(format!("stall-{stamp}-{}.txt", std::process::id()));
    let written = write_stacks(&file);
    prune(dir, KEEP);
    match written {
        Ok(()) => Some(file),
        Err(error) => {
            tracing::warn!(%error, file = %file.display(), "stall watch: could not capture the stacks");
            None
        }
    }
}

/// UTC wall time as `YYYYMMDDTHHMMSSZ`, for file names that sort by time.
fn chrono_like_stamp() -> String {
    let secs = std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .map(|d| d.as_secs())
        .unwrap_or(0);
    let (days, rem) = (secs / 86_400, secs % 86_400);
    let (y, m, d) = civil_from_days(days as i64);
    format!("{y:04}{m:02}{d:02}T{:02}{:02}{:02}Z", rem / 3600, rem % 3600 / 60, rem % 60)
}

/// Days since 1970-01-01 to a civil date (Howard Hinnant's algorithm).
pub(crate) fn civil_from_days(z: i64) -> (i64, u32, u32) {
    let z = z + 719_468;
    let era = z.div_euclid(146_097);
    let doe = z.rem_euclid(146_097);
    let yoe = (doe - doe / 1460 + doe / 36_524 - doe / 146_096) / 365;
    let doy = doe - (365 * yoe + yoe / 4 - yoe / 100);
    let mp = (5 * doy + 2) / 153;
    let d = (doy - (153 * mp + 2) / 5 + 1) as u32;
    let m = if mp < 10 { mp + 3 } else { mp - 9 } as u32;
    let y = yoe + era * 400 + i64::from(m <= 2);
    (y, m, d)
}

/// Keeps the newest `keep` `stall-*.txt` files in `dir`, and the first file of each of the newest
/// [`KEEP_FIRSTS`] daemons (the pid ends the name): a daemon restarted again and again would
/// otherwise prune the start of its own stall.
pub(crate) fn prune(dir: &Path, keep: usize) {
    let Ok(entries) = std::fs::read_dir(dir) else { return };
    let mut files: Vec<PathBuf> = entries
        .filter_map(|e| e.ok().map(|e| e.path()))
        .filter(|p| {
            p.file_name()
                .and_then(|n| n.to_str())
                .is_some_and(|n| n.starts_with("stall-") && n.ends_with(".txt"))
        })
        .collect();
    // The names start with the UTC time: by name is by age.
    files.sort();
    let mut firsts: Vec<&PathBuf> = Vec::new();
    let mut seen = std::collections::HashSet::new();
    for file in &files {
        if seen.insert(capture_pid(file)) {
            firsts.push(file);
        }
    }
    let firsts: std::collections::HashSet<&PathBuf> =
        firsts.iter().rev().take(KEEP_FIRSTS).copied().collect();
    let extra = files.len().saturating_sub(keep);
    for old in files.iter().take(extra).filter(|f| !firsts.contains(f)) {
        let _ = crate::home_fs::remove_file(old);
    }
}

/// The pid a capture's name ends with (`stall-<stamp>-<pid>.txt`).
fn capture_pid(file: &Path) -> String {
    file.file_stem()
        .and_then(|n| n.to_str())
        .and_then(|n| n.rsplit_once('-'))
        .map(|(_, pid)| pid.to_string())
        .unwrap_or_default()
}

/// macOS: `sample` of this process for 2 s, every thread's stack with its counts.
#[cfg(target_os = "macos")]
fn write_stacks(file: &Path) -> std::io::Result<()> {
    // cmux-process (cmuxterm-hq#9096): the sampler ends with this handle if the capture returns early.
    let mut child = cmux_process::Command::new("/usr/bin/sample")
        .arg(std::process::id().to_string())
        .args(["2", "10", "-mayDie", "-file"])
        .arg(file)
        .stdin(cmux_process::Stdio::null())
        .stdout(cmux_process::Stdio::null())
        .stderr(cmux_process::Stdio::piped())
        .spawn()?;
    let deadline = Instant::now() + CAPTURE_BOUND;
    while Instant::now() < deadline {
        if let Some(status) = child.try_wait()? {
            if status.success() {
                append_workers(file, &workers());
                return Ok(());
            }
            let mut err = String::new();
            if let Some(mut stderr) = child.stderr.take() {
                let _ = std::io::Read::read_to_string(&mut stderr, &mut err);
            }
            return Err(std::io::Error::other(format!("sample exited {status}: {}", err.trim())));
        }
        std::thread::sleep(Duration::from_millis(100));
    }
    let _ = child.kill();
    let _ = child.wait();
    Err(std::io::Error::other(format!(
        "sample ran past {} s and was ended",
        CAPTURE_BOUND.as_secs()
    )))
}

/// macOS: the workers' thread ids after `sample`'s report, as it prints them (`Thread_<id>`): the
/// blocking pool's threads carry the workers' name, so only these say which is which.
#[cfg(target_os = "macos")]
fn append_workers(file: &Path, workers: &[i64]) {
    let ids: Vec<String> = workers.iter().map(|t| format!("Thread_{t}")).collect();
    let line = format!("\n# runtime workers ({}): {}\n", ids.len(), ids.join(" "));
    let appended = crate::home_fs::OpenOptions::new()
        .append(true)
        .open(file)
        .and_then(|mut f| std::io::Write::write_all(&mut f, line.as_bytes()));
    if let Err(error) = appended {
        tracing::debug!(%error, "stall watch: could not list the workers in the capture");
    }
}

/// Linux: each thread's name, state, wait channel and current syscall from `/proc/self/task`
/// (no ptrace, no root): enough to tell a lock wait (futex) from disk or network I/O. Workers are
/// marked `role=worker`; a syscall that takes an fd names its file (`fd=...`). A summary of the
/// workers and of the files threads wait on comes first.
#[cfg(target_os = "linux")]
fn write_stacks(file: &Path) -> std::io::Result<()> {
    let workers = workers();
    // This thread reads its own `syscall` file mid-read: name it as the capture, not as a wait.
    let me = own_tid();
    let mut lines = Vec::new();
    let mut summary = Summary::default();
    for entry in std::fs::read_dir("/proc/self/task")? {
        let task = entry?.path();
        let read = |name: &str| std::fs::read_to_string(task.join(name)).unwrap_or_default();
        let tid = task.file_name().and_then(|n| n.to_str()).unwrap_or("?").to_string();
        let stat = read("stat");
        // The state is the field after the parenthesized name.
        let state = stat
            .rsplit_once(") ")
            .map(|(_, rest)| rest.chars().next().unwrap_or('?'))
            .unwrap_or('?');
        let syscall = read("syscall").trim().to_string();
        let wchan = read("wchan").trim().to_string();
        let worker = tid.parse::<i64>().is_ok_and(|t| workers.contains(&t));
        let capture = me.as_deref() == Some(tid.as_str());
        let blocked = if capture { None } else { blocked_on(&syscall) };
        let fd = blocked.and_then(|b| b.fd).and_then(|fd| {
            std::fs::read_link(format!("/proc/self/fd/{fd}")).ok().map(|p| p.display().to_string())
        });
        summary.add(worker, state, &wchan, blocked.map(|b| b.name), fd.as_deref());
        let mut line = format!(
            "tid={tid} comm={} state={state} wchan={wchan} syscall={syscall}",
            read("comm").trim()
        );
        if worker {
            line.push_str(" role=worker");
        }
        if capture {
            line.push_str(" role=capture");
        }
        if let Some(b) = blocked {
            line.push_str(&format!(" call={}", b.name));
        }
        if let Some(fd) = &fd {
            line.push_str(&format!(" fd={fd}"));
        }
        line.push('\n');
        let stack = read("stack");
        if !stack.is_empty() {
            line.push_str(&stack);
        }
        lines.push(line);
    }
    let mut out = summary.render(workers.len());
    for line in lines {
        out.push_str(&line);
    }
    // A new file of its own name (stamp and pid): no atomic replace, so no temp and no
    // `dead_temps::hold` stripe, which a worker blocked inside another home write can hold while
    // this capture runs before the wedge exit (review of #66150's home_fs move).
    use std::io::Write as _;
    crate::home_fs::OpenOptions::new()
        .write(true)
        .create_new(true)
        .mode(0o600)
        .open(file)?
        .write_all(out.as_bytes())
}

/// The calling thread's id, from `/proc/thread-self` ("PID/task/TID").
#[cfg(target_os = "linux")]
pub(crate) fn own_tid() -> Option<String> {
    let link = std::fs::read_link("/proc/thread-self").ok()?;
    link.file_name().and_then(|n| n.to_str()).map(str::to_string)
}

/// What a capture's first lines say: the workers' states, and the files threads wait on.
#[cfg(target_os = "linux")]
#[derive(Default)]
struct Summary {
    worker_states: std::collections::BTreeMap<String, usize>,
    files: std::collections::BTreeMap<String, (usize, usize)>,
}

#[cfg(target_os = "linux")]
impl Summary {
    fn add(
        &mut self,
        worker: bool,
        state: char,
        wchan: &str,
        call: Option<&str>,
        fd: Option<&str>,
    ) {
        if worker {
            let what = match (state, call) {
                (_, Some(call)) => format!("{state}:{call}"),
                ('S', None) if wchan.starts_with("futex") => "parked-or-lock".to_string(),
                _ => format!("{state}:{wchan}"),
            };
            *self.worker_states.entry(what).or_default() += 1;
        }
        if let (Some(call), Some(fd)) = (call, fd) {
            // Only waits in a syscall a stalled runtime can be held by; a parked poll is not one.
            if state == 'D' || matches!(call, "flock" | "fsync" | "fdatasync") {
                let at = self.files.entry(format!("{call} {fd}")).or_default();
                if worker { at.0 += 1 } else { at.1 += 1 }
            }
        }
    }

    fn render(&self, workers: usize) -> String {
        let mut out = format!("# workers marked: {workers}\n# worker states:");
        for (what, n) in &self.worker_states {
            out.push_str(&format!(" {what}={n}"));
        }
        out.push('\n');
        let mut files: Vec<_> = self.files.iter().collect();
        files.sort_by_key_erased(|(_, (w, o))| std::cmp::Reverse(w + o));
        for (what, (w, o)) in files.into_iter().take(30) {
            out.push_str(&format!("# waiting: {what} workers={w} others={o}\n"));
        }
        out
    }
}

/// A syscall a thread sits in, by name, and the fd it acts on when its first argument is one.
#[cfg(target_os = "linux")]
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) struct Blocked {
    pub(crate) name: &'static str,
    pub(crate) fd: Option<u64>,
}

/// Reads `/proc/<tid>/syscall` ("NR ARG0 ARG1 ... SP PC"): the call's name for those that act on
/// files, and its fd (a dirfd of `AT_FDCWD` is none).
#[cfg(target_os = "linux")]
pub(crate) fn blocked_on(syscall: &str) -> Option<Blocked> {
    let mut parts = syscall.split_whitespace();
    let nr: i64 = parts.next()?.parse().ok()?;
    let arg0 = parts.next().and_then(|a| u64::from_str_radix(a.trim_start_matches("0x"), 16).ok());
    let name = fd_syscall_name(nr)?;
    // Real fds are small; AT_FDCWD (-100) reads as a huge unsigned value.
    let fd = arg0.filter(|&fd| fd < (1 << 24));
    Some(Blocked { name, fd })
}

#[cfg(all(target_os = "linux", target_arch = "x86_64"))]
fn fd_syscall_name(nr: i64) -> Option<&'static str> {
    Some(match nr {
        0 => "read",
        1 => "write",
        17 => "pread64",
        18 => "pwrite64",
        19 => "readv",
        20 => "writev",
        42 => "connect",
        43 => "accept",
        44 => "sendto",
        45 => "recvfrom",
        46 => "sendmsg",
        47 => "recvmsg",
        73 => "flock",
        74 => "fsync",
        75 => "fdatasync",
        77 => "ftruncate",
        217 => "getdents64",
        257 => "openat",
        258 => "mkdirat",
        263 => "unlinkat",
        264 => "renameat",
        277 => "sync_file_range",
        285 => "fallocate",
        288 => "accept4",
        316 => "renameat2",
        _ => return None,
    })
}

#[cfg(all(target_os = "linux", target_arch = "aarch64"))]
fn fd_syscall_name(nr: i64) -> Option<&'static str> {
    Some(match nr {
        63 => "read",
        64 => "write",
        67 => "pread64",
        68 => "pwrite64",
        65 => "readv",
        66 => "writev",
        202 => "accept",
        203 => "connect",
        206 => "sendto",
        207 => "recvfrom",
        211 => "sendmsg",
        212 => "recvmsg",
        242 => "accept4",
        32 => "flock",
        82 => "fsync",
        83 => "fdatasync",
        46 => "ftruncate",
        61 => "getdents64",
        56 => "openat",
        34 => "mkdirat",
        35 => "unlinkat",
        38 => "renameat",
        84 => "sync_file_range",
        47 => "fallocate",
        276 => "renameat2",
        _ => return None,
    })
}

#[cfg(all(target_os = "linux", not(any(target_arch = "x86_64", target_arch = "aarch64"))))]
fn fd_syscall_name(_nr: i64) -> Option<&'static str> {
    None
}

#[cfg(not(any(target_os = "macos", target_os = "linux")))]
fn write_stacks(_file: &Path) -> std::io::Result<()> {
    Err(std::io::Error::other("no stack capture on this OS"))
}

#[cfg(all(test, acpmux_tests_rest))]
#[path = "runtime_stall_tests.rs"]
mod tests;
