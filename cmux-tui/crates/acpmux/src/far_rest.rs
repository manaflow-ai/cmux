//! Whether the far machine of a daemon's circuits rests: it said it is pausing
//! (`hub_carrier_quiet.rs`, `PAUSING_NOTE`) and nothing since says it is back. A paused Cloud machine is resumed
//! by any packet, so while it rests nothing here sends to it on its own: no keepalive, no peer
//! link ping, no path probe, no reopen and no redial. What a person does is not held: a message, a
//! request or an open goes out at once, and that packet is the wake.
//!
//! One [`FarRest`] per far daemon, shared by every circuit to it and by its peer link, and it
//! outlives the circuits: a circuit the relay closes during the pause leaves the rest standing.
//! Before, the note lived on one circuit and the next record cleared it, so the answer to a peer
//! link's own ping, on its way as the machine paused, ended the quiet the note asked for.
//!
//! A machine that never says it pauses never rests.

use std::collections::HashMap;
use std::sync::{Arc, Mutex};
use std::time::Duration;

use tokio::sync::watch;
use tokio::time::Instant;

/// How long after the note a record is still one the machine sent on its way into the pause. A
/// later one says it runs. A machine that resumes sooner says so itself (`AWAKE_NOTE`).
pub(crate) const SETTLE: Duration = Duration::from_secs(5);

/// One far machine's rest: since when, or not at all.
#[derive(Debug)]
pub(crate) struct FarRest {
    since: watch::Sender<Option<Instant>>,
}

impl Default for FarRest {
    fn default() -> Self {
        Self { since: watch::channel(None).0 }
    }
}

impl FarRest {
    /// The machine said it is pausing.
    pub(crate) fn pausing(&self) {
        self.since.send_replace(Some(Instant::now()));
    }

    /// A record came from it: past [`SETTLE`] it runs. Whether that ended a rest.
    pub(crate) fn heard(&self) -> bool {
        self.since.send_if_modified(|since| {
            let back = since.is_some_and(|at| at.elapsed() >= SETTLE);
            if back {
                *since = None;
            }
            back
        })
    }

    /// The machine said it is awake, or something here uses it (that use wakes it). Whether that
    /// ended a rest.
    pub(crate) fn end(&self) -> bool {
        self.since.send_if_modified(|since| since.take().is_some())
    }

    /// Since when it rests, while it does.
    pub(crate) fn since(&self) -> Option<Instant> {
        *self.since.borrow()
    }

    pub(crate) fn resting(&self) -> bool {
        self.since().is_some()
    }

    /// Wakes at each start and end of a rest.
    pub(crate) fn watch(&self) -> watch::Receiver<Option<Instant>> {
        self.since.subscribe()
    }
}

/// The rests of the machines a carrier dials, by daemon.
#[derive(Debug, Default)]
pub(crate) struct FarRests(Mutex<HashMap<String, Arc<FarRest>>>);

impl FarRests {
    pub(crate) fn of(&self, daemon: &str) -> Arc<FarRest> {
        let mut rests = self.0.lock().unwrap_or_else(|e| e.into_inner());
        if let Some(rest) = rests.get(daemon) {
            return rest.clone();
        }
        let rest = Arc::new(FarRest::default());
        rests.insert(daemon.to_owned(), rest.clone());
        rest
    }
}

#[cfg(all(test, acpmux_tests_rest))]
#[path = "far_rest_tests.rs"]
mod tests;
