//! Part of `hub_carrier_mux.rs`: a circuit that rides a fallback relay, and when its next try at
//! moving back is due.

use super::Mux;
use std::time::{Duration, Instant};

impl Mux {
    /// The circuit rides a fallback relay: try moving it back after `first`.
    pub(crate) fn fell_back(&self, first: Duration) {
        *self.rehome.lock().unwrap_or_else(|e| e.into_inner()) =
            Some((Instant::now() + first, first));
    }

    /// The circuit rides a fallback relay and its next try at moving back is due.
    pub(crate) fn rehome_due(&self) -> bool {
        !self.is_closed()
            && self
                .rehome
                .lock()
                .unwrap_or_else(|e| e.into_inner())
                .is_some_and(|(at, _)| Instant::now() >= at)
    }

    /// A try at moving back found the first relay still not carrying: the next try waits twice
    /// as long, up to `most`.
    pub(crate) fn rehome_later(&self, most: Duration) {
        let mut rehome = self.rehome.lock().unwrap_or_else(|e| e.into_inner());
        if let Some((at, wait)) = rehome.as_mut() {
            *wait = (*wait * 2).clamp(Duration::from_millis(1), most);
            *at = Instant::now() + *wait;
        }
    }
}
