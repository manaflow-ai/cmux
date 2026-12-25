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
//! What ends a rest: a use here, the machine's own word or records on a circuit that is still open,
//! or the hub's address book. The last one is for a machine another device woke after the circuits
//! to it closed: each running machine heartbeats to the hub every 10 s, this daemon reads the book
//! as often, and a heartbeat newer than the pause says it runs ([`FarRest::beat`]). Nothing is
//! asked of the machine.
//!
//! A machine that never says it pauses never rests.

use std::collections::{BTreeMap, HashMap};
use std::sync::{Arc, Mutex};
use std::time::Duration;

use tokio::sync::watch;
use tokio::time::Instant;

/// How long after the note a record is still one the machine sent on its way into the pause. A
/// later one says it runs. A machine that resumes sooner says so itself (`AWAKE_NOTE`).
pub(crate) const SETTLE: Duration = Duration::from_secs(5);

/// How long after the note the address book may still show a heartbeat newer than the last one read
/// though the machine sent it before the pause: [`SETTLE`], and the 5 s the hub serves its book from
/// memory (cmux-platform mesh `BOOK_FRESH_MS`).
pub(crate) const BOOK_SETTLE: Duration = Duration::from_secs(10);

/// Who a circuit is opened for.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) enum Opens {
    /// A dial: something here uses the machine now.
    Use,
    /// This daemon on its own: a hold, a reopen, a move to a better path.
    Own,
}

/// One far machine's rest: since when, or not at all.
#[derive(Debug)]
pub(crate) struct FarRest {
    since: watch::Sender<Option<Instant>>,
    /// The machine's last heartbeat before the pause, by the hub's clock (ms): the one the first
    /// book read past [`BOOK_SETTLE`] shows. None before that read.
    beat: Mutex<Option<u64>>,
}

impl Default for FarRest {
    fn default() -> Self {
        Self { since: watch::channel(None).0, beat: Mutex::default() }
    }
}

impl FarRest {
    /// The machine said it is pausing.
    pub(crate) fn pausing(&self) {
        *self.beat.lock().unwrap_or_else(|e| e.into_inner()) = None;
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

    /// Whether a circuit may open now. A use always may, and ends the rest, also when the note came
    /// after the dial began: the caller carries what it is, so the state is not read twice with a
    /// note between. This daemon's own opens wait.
    pub(crate) fn admits(&self, opens: Opens) -> bool {
        if opens == Opens::Use {
            self.end();
        }
        !self.resting()
    }

    /// The hub's address book lists the machine, last heard at `beat` (ms, the hub's clock). One
    /// newer than its last before the pause: it runs. Whether that ended the rest.
    pub(crate) fn beat(&self, beat: u64) -> bool {
        if self.since().is_none_or(|since| since.elapsed() < BOOK_SETTLE) {
            return false;
        }
        let last = *self.beat.lock().unwrap_or_else(|e| e.into_inner()).get_or_insert(beat);
        beat > last && self.end()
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

    /// A read of the hub's address book: each machine listed and its last heartbeat (ms).
    pub(crate) fn book(&self, beats: &BTreeMap<String, u64>) {
        let rests = self.0.lock().unwrap_or_else(|e| e.into_inner()).clone();
        for (daemon, rest) in rests {
            if beats.get(&daemon).is_some_and(|beat| rest.beat(*beat)) {
                tracing::info!(daemon, "the hub hears the paused machine again: it is back");
            }
        }
    }
}

#[cfg(all(test, acpmux_tests_rest))]
#[path = "far_rest_tests.rs"]
mod tests;
