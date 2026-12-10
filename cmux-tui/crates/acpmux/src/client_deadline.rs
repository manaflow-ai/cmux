//! How long a CLI call waits on a daemon that does not answer. cmux16, 2026-11-29: behind one
//! wedged daemon (pid 59317, 22 h at 0% CPU) 515 `acpmux --json ls` clients and 604 starters
//! piled up, holding 7.2 GiB and 9 GiB of swap; each call waited minutes on a holder that would
//! never answer, and its caller started the next one meanwhile.
//!
//! - Every connection's hello is bounded ([`bound`]): a daemon that accepts and never answers
//!   ends the call with [`not_answering`], not a hang.
//! - A one-shot call (`ls`, `status`, `info`, `last`, `pending`, `send`, `register`,
//!   [`arm`]) never waits out a live lock holder that does not answer: past the bound it fails
//!   with the same error, and leaves replacing a hung holder to the one standing start
//!   (`daemon/hung_holder.rs`). A read among them ([`Kind::Read`]) bounds each reply too.
//!
//! `ACPMUX_CLIENT_TIMEOUT_MS` sets the bound; the default is the serving stall bound, the time a
//! busy daemon at high load still answers inside.

use std::sync::OnceLock;
use std::sync::atomic::{AtomicU8, Ordering};
use std::time::{Duration, Instant};

/// The env var that sets [`bound`], in milliseconds.
pub(crate) const ENV: &str = "ACPMUX_CLIENT_TIMEOUT_MS";

/// The default [`bound`].
// timeout: hazard is a daemon that accepts and never answers; fallback is the error naming it.
pub(crate) const DEFAULT: Duration = Duration::from_secs(15);

/// What kind of one-shot call this process is, when it is one.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) enum Kind {
    /// A read (`ls`, `status`, `info`, `last`, `pending`): its replies are bounded too.
    Read,
    /// A short write (`send`, `register`): only its wait on a holder is bounded.
    Write,
}

static ARMED: AtomicU8 = AtomicU8::new(0);

/// The interactive deadline of one local call (RFD 0124 R2): a person's `ls` or `send` answers
/// within it at 10x cores load, counted from the process's start.
pub(crate) const INTERACTIVE: Duration = Duration::from_millis(500);

static STARTED: OnceLock<Instant> = OnceLock::new();

/// Marks this process's start, the moment [`interactive_left`] counts from (`cli/entry.rs`, first
/// thing in `process_main`).
pub(crate) fn mark_start() {
    let _ = STARTED.set(Instant::now());
}

/// What is left of [`INTERACTIVE`] for this call: all of it when [`mark_start`] never ran (a
/// library caller or a test), none once it has passed.
pub(crate) fn interactive_left() -> Duration {
    left_of(STARTED.get().map(Instant::elapsed))
}

pub(crate) fn left_of(elapsed: Option<Duration>) -> Duration {
    INTERACTIVE.saturating_sub(elapsed.unwrap_or_default())
}

/// Marks this process as a one-shot call of `kind` (`cli/entry.rs`).
pub(crate) fn arm(kind: Kind) {
    ARMED.store(
        match kind {
            Kind::Read => 1,
            Kind::Write => 2,
        },
        Ordering::Relaxed,
    );
}

/// The one-shot kind [`arm`] set, if any.
pub(crate) fn armed() -> Option<Kind> {
    #[cfg(test)]
    if let Some((kind, _)) = TEST.with(std::cell::Cell::get) {
        return kind;
    }
    match ARMED.load(Ordering::Relaxed) {
        1 => Some(Kind::Read),
        2 => Some(Kind::Write),
        _ => None,
    }
}

/// The bound: `ACPMUX_CLIENT_TIMEOUT_MS` when it parses to more than 0, else [`DEFAULT`].
pub(crate) fn bound() -> Duration {
    #[cfg(test)]
    if let Some((_, bound)) = TEST.with(std::cell::Cell::get) {
        return bound;
    }
    parse(std::env::var(ENV).ok().as_deref())
}

fn parse(value: Option<&str>) -> Duration {
    value
        .and_then(|v| v.trim().parse::<u64>().ok())
        .filter(|ms| *ms > 0)
        .map_or(DEFAULT, Duration::from_millis)
}

/// The error of a call whose daemon did not answer `what` within `waited`: the lock holder's
/// pid when one lives, and the way out.
pub(crate) fn not_answering(what: &str, waited: Duration, pid: Option<u32>) -> anyhow::Error {
    let who = pid.map_or_else(|| "pid unknown".to_owned(), |pid| format!("pid {pid}"));
    anyhow::anyhow!(
        "acpmux daemon not answering ({who}, wedged?): no answer to {what} in {:.1}s; its log is \
         {}; `acpmux daemon restart` replaces it ({ENV} sets this bound)",
        waited.as_secs_f64(),
        crate::config::home().join("daemon.log").display()
    )
}

/// The live holder of this home's daemon lock.
pub(crate) fn holder_pid() -> Option<u32> {
    #[cfg(unix)]
    {
        crate::daemon::live_holder_pid(&crate::config::home().join("daemon.lock"))
    }
    #[cfg(not(unix))]
    {
        None
    }
}

// A test's own kind and bound, on its thread only: the process-wide ones would bound every other
// test's calls.
#[cfg(test)]
thread_local! {
    static TEST: std::cell::Cell<Option<(Option<Kind>, Duration)>> =
        const { std::cell::Cell::new(None) };
}

/// Sets this thread's kind and bound for a test (a current-thread runtime polls on it).
#[cfg(test)]
pub(crate) fn set_for_test(kind: Option<Kind>, bound: Duration) {
    TEST.with(|t| t.set(Some((kind, bound))));
}

// Its holders are unix sockets; Windows has no socket daemon to wedge.
#[cfg(all(test, acpmux_tests_rest, unix))]
#[path = "client_deadline_tests.rs"]
mod tests;
