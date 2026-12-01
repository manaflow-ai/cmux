//! Reports a source's state: at the first check, then whenever a later check reads another, until
//! stopped. Its owner checks on a tick it already runs (no observer, no timer); the app reads the
//! system's lock and display sleep and passes the reading in.

use crate::stream::wire::SourceState;

#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub struct SourceMonitor {
    last: Option<SourceState>,
    stopped: bool,
}

impl SourceMonitor {
    pub fn new() -> Self {
        Self::default()
    }

    /// The state the last check read; `None` before the first.
    pub fn state(&self) -> Option<SourceState> {
        self.last
    }

    /// Takes one reading; the state to report, if it changed (and the monitor runs).
    pub fn check(&mut self, reading: SourceState) -> Option<SourceState> {
        if self.stopped || self.last == Some(reading) {
            return None;
        }
        self.last = Some(reading);
        Some(reading)
    }

    pub fn stop(&mut self) {
        self.stopped = true;
    }
}

#[cfg(test)]
#[path = "source_tests.rs"]
mod tests;
