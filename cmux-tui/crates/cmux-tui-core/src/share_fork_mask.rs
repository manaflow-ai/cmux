//! The secret masker a chat share's fork bundle goes through (`server`'s share fork). It sits below
//! `server` so the setter stays a `Mux` method once `server` is its own crate (RFD 0174 step 5c).

use std::sync::OnceLock;

static MASK: OnceLock<fn(&str) -> String> = OnceLock::new();

impl crate::mux::Mux {
    /// Installs the secret masker a fork's bundle goes through (the cmux-tui binary installs
    /// acpmux's `secret_scan::mask`). With none, every fork is refused.
    pub fn set_share_fork_masker(&self, mask: fn(&str) -> String) {
        let _ = MASK.set(mask);
    }
}

/// The installed masker, if any.
pub(crate) fn masker() -> Option<fn(&str) -> String> {
    MASK.get().copied()
}
