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
//! The list lives in memory: a restarted worker forgets it, as it forgets the
//! agent cursors and the menu bar's rows, so the two never disagree (a Stop
//! the worker kept but the menu forgot would leave a refused agent with no
//! Resume). A restart is the person's (Restart in Settings, a grant change)
//! or a crash; like the rest of the policy, Stop is the person's control over
//! agents through Computer Use, not a boundary against code already running
//! as the person, which could end the worker anyway.

use std::collections::HashSet;
use std::sync::RwLock;
use std::sync::atomic::{AtomicBool, Ordering};

use serde_json::json;

use crate::engine::{ToolOutput, set_key};

/// The tool error code of a stopped session's calls.
pub const STOPPED_CODE: &str = "stopped_by_person";

/// What the agent reads when the person stopped it.
pub const STOPPED_MESSAGE: &str = "The person stopped this agent's Computer Use from the cmux menu bar. Do not retry or work around it; tell the person what you were doing and ask whether to continue.";

/// The cursor's caption when a stopped session's call is refused.
pub const STOPPED_CAPTION: &str = "Stopped";

/// Counts the person's Stops, process-wide: platform code that waits inside
/// one call (the macOS key-in-app scope) ends its wait when it changes.
static STOP_EPOCH: std::sync::atomic::AtomicU64 = std::sync::atomic::AtomicU64::new(0);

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
}

impl Stops {
    /// Stops `session`; false when it already was.
    pub fn stop(&self, session: &str) -> bool {
        let mut sessions = self.sessions.write().unwrap_or_else(std::sync::PoisonError::into_inner);
        let added = sessions.insert(session.to_string());
        self.any.store(true, Ordering::Release);
        STOP_EPOCH.fetch_add(1, Ordering::AcqRel);
        added
    }

    /// Resumes `session`; false when it was not stopped.
    pub fn resume(&self, session: &str) -> bool {
        let mut sessions = self.sessions.write().unwrap_or_else(std::sync::PoisonError::into_inner);
        let removed = sessions.remove(session);
        self.any.store(!sessions.is_empty(), Ordering::Release);
        removed
    }

    pub fn is_stopped(&self, session: &str) -> bool {
        self.any.load(Ordering::Acquire)
            && self
                .sessions
                .read()
                .unwrap_or_else(std::sync::PoisonError::into_inner)
                .contains(session)
    }

    /// The stopped sessions, sorted.
    pub fn list(&self) -> Vec<String> {
        let mut list: Vec<String> = self
            .sessions
            .read()
            .unwrap_or_else(std::sync::PoisonError::into_inner)
            .iter()
            .cloned()
            .collect();
        list.sort();
        list
    }

    /// A checkpoint: `Err` with the stopped error when `session` is stopped.
    pub fn check(&self, session: &str) -> Result<(), ToolOutput> {
        if self.is_stopped(session) { Err(stopped()) } else { Ok(()) }
    }
}

/// The error a stopped session's call returns.
pub fn stopped() -> ToolOutput {
    ToolOutput::error(STOPPED_CODE, STOPPED_MESSAGE)
}

/// The error for a call that was running when the person stopped it: it may
/// have acted before its checkpoint (`acted`), and says so.
pub fn stopped_in_flight(acted: bool) -> ToolOutput {
    let mut out = stopped();
    set_key(&mut out.body, "stopped_during_call", json!(true));
    set_key(&mut out.body, "acted_before_stop", json!(acted));
    out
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
