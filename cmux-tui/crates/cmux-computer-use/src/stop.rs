//! The person's Stop for one agent session (the cmux menu bar's Stop, the
//! worker's `session` control line). A stopped session acts no more until
//! the person resumes it:
//!
//! - its in-flight call ends at its next checkpoint (between the steps of a
//!   batch, between the keys of paced typing, between the captures of the
//!   settle wait), and returns [`STOPPED_CODE`] in place of its result;
//! - every later call returns [`STOPPED_CODE`] with [`STOPPED_MESSAGE`], which
//!   reaches the agent unchanged as the tool's error text;
//! - other sessions are unaffected, and the agent's terminal or chat keeps
//!   running: only its Computer Use stops.
//!
//! Taking Computer Use from every agent at once (`revoke_sessions`: Stop Computer Use, or turning
//! it off) ends the calls that run at that moment in the same way ([`Stops::revoke_all`]). It
//! names no session: a later call meets the policy again (a fresh approval, or Computer Use off).
//!
//! A call knows on its own thread what may end it ([`enter`]), so the platform's loops ask
//! [`checkpoint`] between two single events (two keys, two points of a drag) without being handed
//! the session. It counts the revocations from before its permission check: one that comes
//! between that check and the first event ends it too.
//!
//! The list lives in memory: a restarted worker forgets it, as it forgets the
//! agent cursors and the menu bar's rows, so the two never disagree (a Stop
//! the worker kept but the menu forgot would leave a refused agent with no
//! Resume). A restart is the person's (Restart in Settings, a grant change)
//! or a crash; like the rest of the policy, Stop is the person's control over
//! agents through Computer Use, not a boundary against code already running
//! as the person, which could end the worker anyway.

use std::cell::RefCell;
use std::collections::HashSet;
use std::sync::atomic::{AtomicBool, AtomicU64, Ordering};
use std::sync::{Arc, Condvar, Mutex, PoisonError, RwLock};
use std::time::{Duration, Instant};

use serde_json::json;

use crate::desktop::{DResult, DesktopError};
use crate::engine::{ToolOutput, set_key};

/// The tool error code of a stopped session's calls.
pub const STOPPED_CODE: &str = "stopped_by_person";

/// What the agent reads when the person stopped it.
pub const STOPPED_MESSAGE: &str = "The person stopped this agent's Computer Use from the cmux menu bar. Do not retry or work around it; tell the person what you were doing and ask whether to continue.";

/// What the agent reads when its call ran while the person took Computer Use from every agent.
pub const REVOKED_MESSAGE: &str = "The person stopped Computer Use for every agent while this call ran, so it ended early. Do not retry or work around it; tell the person what you were doing and wait for them.";

/// The cursor's caption when a stopped session's call is refused.
pub const STOPPED_CAPTION: &str = "Stopped";

/// Counts the person's Stops, process-wide: platform code that waits inside
/// one call (the macOS key-in-app scope) ends its wait when it changes.
static STOP_EPOCH: AtomicU64 = AtomicU64::new(0);

/// Wakes the pauses of running calls ([`sleep`]) at a stop.
static PAUSES: (Mutex<()>, Condvar) = (Mutex::new(()), Condvar::new());

/// A stop is recorded: waits that watch the epoch and pauses end now.
fn wake() {
    STOP_EPOCH.fetch_add(1, Ordering::AcqRel);
    drop(PAUSES.0.lock().unwrap_or_else(PoisonError::into_inner));
    PAUSES.1.notify_all();
}

/// Why a running call has to end.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum End {
    /// The person stopped this agent.
    Stopped,
    /// The person took Computer Use from every agent.
    Revoked,
}

impl End {
    pub fn message(self) -> &'static str {
        match self {
            Self::Stopped => STOPPED_MESSAGE,
            Self::Revoked => REVOKED_MESSAGE,
        }
    }

    /// The error of a call that was running: whether it had acted by then.
    pub(crate) fn during_call(self, acted: bool) -> ToolOutput {
        let mut out = ToolOutput::error(STOPPED_CODE, self.message());
        set_key(&mut out.body, "stopped_during_call", json!(true));
        set_key(&mut out.body, "acted_before_stop", json!(acted));
        out
    }
}

/// The call that runs on this thread.
struct Running {
    stops: Arc<Stops>,
    session: String,
    /// [`Stops::revoke_all`]s before it began.
    revocations: u64,
}

thread_local! {
    static RUNNING: RefCell<Option<Running>> = const { RefCell::new(None) };
}

/// Puts the call before it back when the call ends.
#[must_use = "the call is over when the guard drops"]
pub(crate) struct RunningGuard(Option<Running>);

impl Drop for RunningGuard {
    fn drop(&mut self) {
        RUNNING.with(|running| *running.borrow_mut() = self.0.take());
    }
}

/// `session`'s call runs on this thread until the guard drops. A call inside a call (a batch's
/// step) began when the outer one did.
pub(crate) fn enter(stops: &Arc<Stops>, session: &str) -> RunningGuard {
    RUNNING.with(|running| {
        let mut running = running.borrow_mut();
        let revocations = running
            .as_ref()
            .map_or_else(|| stops.revocations.load(Ordering::Acquire), |outer| outer.revocations);
        let call = Running { stops: Arc::clone(stops), session: session.to_string(), revocations };
        RunningGuard(running.replace(call))
    })
}

/// Why the call on this thread has to end; `None` while it may go on, and outside a call.
pub fn ended() -> Option<End> {
    RUNNING.with(|running| {
        let running = running.borrow();
        let call = running.as_ref()?;
        if call.stops.is_stopped(&call.session) {
            return Some(End::Stopped);
        }
        (call.stops.revocations.load(Ordering::Acquire) != call.revocations).then_some(End::Revoked)
    })
}

/// Between two single events of a call: `Err` when the person stopped it. `acted`: an event went
/// out already.
pub fn checkpoint(acted: bool) -> DResult<()> {
    ended().map_or(Ok(()), |end| Err(DesktopError::Stopped { end, acted }))
}

impl DesktopError {
    /// The same error after `earlier` events of the same call went out (text sent in chunks).
    pub fn after(self, earlier: usize) -> Self {
        match self {
            Self::Stopped { end, acted } => Self::Stopped { end, acted: acted || earlier > 0 },
            other => other,
        }
    }
}

/// Pauses the call on this thread for `time`, or until the person stops it.
pub fn sleep(time: Duration) {
    let Some(until) = Instant::now().checked_add(time) else { return };
    let mut guard = PAUSES.0.lock().unwrap_or_else(PoisonError::into_inner);
    while ended().is_none() {
        let left = until.saturating_duration_since(Instant::now());
        if left.is_zero() {
            return;
        }
        guard = PAUSES.1.wait_timeout(guard, left).unwrap_or_else(PoisonError::into_inner).0;
    }
}

/// The current stop epoch ([`STOP_EPOCH`]).
pub fn epoch() -> u64 {
    STOP_EPOCH.load(Ordering::Acquire)
}

/// The stopped sessions. `is_stopped` is one relaxed load while nothing is
/// stopped, so the checkpoints cost nothing in the common case.
#[derive(Default)]
pub struct Stops {
    any: AtomicBool,
    sessions: RwLock<HashSet<String>>,
    /// How often Computer Use was taken from every agent ([`Self::revoke_all`]).
    revocations: AtomicU64,
}

impl Stops {
    /// Stops `session`; false when it already was.
    pub fn stop(&self, session: &str) -> bool {
        let mut sessions = self.sessions.write().unwrap_or_else(PoisonError::into_inner);
        let added = sessions.insert(session.to_string());
        self.any.store(true, Ordering::Release);
        drop(sessions);
        wake();
        added
    }

    /// Ends every call that runs now, of any session. No session stays stopped by it.
    pub fn revoke_all(&self) {
        self.revocations.fetch_add(1, Ordering::AcqRel);
        wake();
    }

    /// Resumes `session`; false when it was not stopped.
    pub fn resume(&self, session: &str) -> bool {
        let mut sessions = self.sessions.write().unwrap_or_else(PoisonError::into_inner);
        let removed = sessions.remove(session);
        self.any.store(!sessions.is_empty(), Ordering::Release);
        removed
    }

    pub fn is_stopped(&self, session: &str) -> bool {
        self.any.load(Ordering::Acquire)
            && self.sessions.read().unwrap_or_else(PoisonError::into_inner).contains(session)
    }

    /// The stopped sessions, sorted.
    pub fn list(&self) -> Vec<String> {
        let mut list: Vec<String> =
            self.sessions.read().unwrap_or_else(PoisonError::into_inner).iter().cloned().collect();
        list.sort();
        list
    }

    /// A checkpoint: `Err` with the stopped error when `session` is stopped, or the call on this
    /// thread was ended for every agent.
    pub fn check(&self, session: &str) -> Result<(), ToolOutput> {
        if self.is_stopped(session) {
            return Err(stopped());
        }
        ended().map_or(Ok(()), |end| Err(ToolOutput::error(STOPPED_CODE, end.message())))
    }
}

/// The error a stopped session's call returns.
pub fn stopped() -> ToolOutput {
    ToolOutput::error(STOPPED_CODE, STOPPED_MESSAGE)
}

/// Measuring build: one line per event, with the time.
pub fn zoe_sink(what: &str) {
    use std::io::Write;
    static F: std::sync::OnceLock<std::sync::Mutex<std::fs::File>> = std::sync::OnceLock::new();
    let f = F.get_or_init(|| {
        let p = format!("{}/zoe-sink.log", std::env::var("HOME").unwrap_or_default());
        std::sync::Mutex::new(
            std::fs::OpenOptions::new().create(true).append(true).open(p).unwrap(),
        )
    });
    let us =
        std::time::SystemTime::now().duration_since(std::time::UNIX_EPOCH).unwrap().as_micros();
    let _ = writeln!(f.lock().unwrap(), "{us} {what}");
}

#[cfg(test)]
#[path = "stop_tests.rs"]
mod tests;

#[cfg(test)]
#[path = "stop_running_tests.rs"]
mod running_tests;
