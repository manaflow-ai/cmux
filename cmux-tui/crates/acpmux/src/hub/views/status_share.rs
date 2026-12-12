//! `_acpmux/status` shared by the callers that ask together.
//!
//! A status build walks every live chat (host pressure's background-task folders, agent slots,
//! stuck scans), about 440 ms of a worker on a Mac with ~25 chats and ~1,400 tasks, and the app
//! asked about 150 times a minute: status was 98% of the daemon's request work (Leo's NIGHTLY,
//! 2026-11-29; `docs/findings/2026-11-29-cpu-vs-claude-code.md` in cmuxterm-hq). Each caller
//! built its own, side by side.
//!
//! Now one build runs at a time, and a build answers every request that arrived before it
//! began. A reply is never older than its request (a build that began before a request
//! arrived does not answer it; the request waits for the next build), so no caller reads a
//! state from before it asked, and N callers at once cost at most two builds instead of N.

use serde_json::Value;
use std::future::Future;
use std::sync::atomic::{AtomicU64, Ordering};
use std::sync::{Arc, Mutex, PoisonError};

/// Each hub's share, by its address: kept here, not as a field, so `hub/mod.rs` (over the
/// size line) does not grow. A later hub at a freed hub's address takes its share; that share
/// answers only requests that arrive after its last build, so it builds that hub's status anew.
static SHARES: Mutex<Vec<(usize, Arc<StatusShare>)>> = Mutex::new(Vec::new());

/// The share of the hub at `hub`.
pub(super) fn of<T>(hub: &T) -> Arc<StatusShare> {
    let key = std::ptr::from_ref(hub) as usize;
    let mut shares = SHARES.lock().unwrap_or_else(PoisonError::into_inner);
    if let Some((_, share)) = shares.iter().find(|(k, _)| *k == key) {
        return share.clone();
    }
    let share = Arc::<StatusShare>::default();
    shares.push((key, share.clone()));
    share
}

#[derive(Default)]
pub(crate) struct StatusShare {
    /// Requests that have arrived, numbered from 1.
    arrived: AtomicU64,
    /// The newest build: the arrival number it answers up to, and its reply. Held across a
    /// build, so builds run one at a time.
    newest: tokio::sync::Mutex<Option<(u64, Value)>>,
    /// Builds run (tests and the duress readout).
    builds: AtomicU64,
}

impl StatusShare {
    /// The reply to a request arriving now: the newest build if it began after this request
    /// arrived, else a new build that every request waiting with this one shares.
    pub(crate) async fn run<F: Future<Output = Value>>(&self, build: impl FnOnce() -> F) -> Value {
        let ticket = self.arrived.fetch_add(1, Ordering::SeqCst) + 1;
        let mut newest = self.newest.lock().await;
        if let Some((covers, reply)) = newest.as_ref()
            && *covers >= ticket
        {
            return reply.clone();
        }
        // Every request numbered up to here arrived before this build begins.
        let covers = self.arrived.load(Ordering::SeqCst);
        self.builds.fetch_add(1, Ordering::Relaxed);
        let reply = build().await;
        *newest = Some((covers, reply.clone()));
        reply
    }

    #[cfg(all(test, acpmux_tests_hub))]
    pub(crate) fn builds(&self) -> u64 {
        self.builds.load(Ordering::Relaxed)
    }
}

#[cfg(all(test, acpmux_tests_hub))]
#[path = "status_share_tests.rs"]
mod tests;
