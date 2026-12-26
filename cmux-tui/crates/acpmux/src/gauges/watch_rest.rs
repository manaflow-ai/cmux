//! The sleep of the lag canary's idle watch (`gauges.rs` `IdleWatch`) while every worker of its
//! runtime sleeps, and the runtime hook that ends it.

use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{Condvar, Mutex, PoisonError};
use std::time::Duration;

/// The canary's watch sleeps on a runtime whose workers all sleep ([`rest`]); the first
/// worker that unparks ends the sleep ([`runtime_unparked`]).
static WATCH_RESTING: AtomicBool = AtomicBool::new(false);
/// Set when a runtime takes the hook ([`unpark_hook`]): only such a runtime may rest the watch.
static WATCH_HOOKED: AtomicBool = AtomicBool::new(false);
static WATCH_REST: (Mutex<()>, Condvar) = (Mutex::new(()), Condvar::new());
/// The longest the watch rests before it looks again, in case a runtime's hook is not this one.
const WATCH_REST_BOUND: Duration = Duration::from_secs(600);

/// Sleeps while every worker of the runtime is parked, until one unparks (at most
/// [`WATCH_REST_BOUND`]). Without the hook (a runtime built elsewhere) it does not sleep.
pub(super) fn rest(metrics: &tokio::runtime::RuntimeMetrics) {
    if !WATCH_HOOKED.load(Ordering::Relaxed) {
        return;
    }
    let turn = WATCH_REST.0.lock().unwrap_or_else(PoisonError::into_inner);
    // Set before the look: an unpark after it ends the sleep.
    WATCH_RESTING.store(true, Ordering::SeqCst);
    if workers_running(metrics) {
        WATCH_RESTING.store(false, Ordering::SeqCst);
        return;
    }
    let _turn = WATCH_REST
        .1
        .wait_timeout_while(turn, WATCH_REST_BOUND, |_| WATCH_RESTING.load(Ordering::SeqCst))
        .unwrap_or_else(PoisonError::into_inner);
    WATCH_RESTING.store(false, Ordering::SeqCst);
}

/// The unpark hook of a runtime whose canary's watch may rest: `and` runs first (the daemon's stall
/// watch, `cli/entry.rs`), then a resting watch looks again. One atomic load per unpark otherwise.
///
/// Taking the hook is what lets the watch rest. It used to learn of the hook from the first unpark:
/// a runtime whose workers took their first task before they ever parked, and then slept, had none,
/// so its watch looked every period for good (23 looks in 1.2 s).
pub(crate) fn unpark_hook(and: fn()) -> impl Fn() + Send + Sync + 'static {
    WATCH_HOOKED.store(true, Ordering::Relaxed);
    move || {
        and();
        runtime_unparked();
    }
}

fn runtime_unparked() {
    if WATCH_RESTING.load(Ordering::SeqCst) {
        wake_resting_watch();
    }
}

/// Ends a resting watch's sleep (its canary is gone).
pub(super) fn wake_resting_watch() {
    let _turn = WATCH_REST.0.lock().unwrap_or_else(PoisonError::into_inner);
    WATCH_RESTING.store(false, Ordering::SeqCst);
    WATCH_REST.1.notify_all();
}

/// Whether any worker of the runtime is unparked now: tokio counts each park and each unpark of a
/// worker, from 0 for a worker that starts awake, so an even count is a worker awake.
pub(super) fn workers_running(metrics: &tokio::runtime::RuntimeMetrics) -> bool {
    (0..metrics.num_workers()).any(|w| metrics.worker_park_unpark_count(w).is_multiple_of(2))
}
