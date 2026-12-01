//! The unread hold (pure): an acpmux look that cannot read (its daemon status
//! or `ls` unreadable, or no daemon answering while its unit is up) holds an
//! update, for at most [`UNREAD_MAX_HOLD`].
//!
//! The look fails closed: a turn it cannot see might be running, so an
//! unreadable look counts as busy (`busy:unread` in the census). Before this
//! bound nothing ended that wait: a machine whose acpmux stopped answering
//! retried every 15 s and kept its old build for days (census, 2026-11-29: one
//! machine on `busy:unread` since 11-25 21:46Z). The carrier hold had the same
//! shape and its bound ([`super::carrier::CARRIER_MAX_HOLD`]); this is that
//! bound for the acpmux look. Past it the update goes: acpmux's restart keeps
//! and adopts a running turn's agent, and an acpmux that has not answered for
//! the whole bound is more likely fixed by the new build than hurt by it.
//!
//! A look that reads (busy or not) ends the hold; the next unreadable look
//! starts a new one.

use std::time::{Duration, Instant};

/// How long unreadable acpmux looks may hold one update.
pub const UNREAD_MAX_HOLD: Duration = Duration::from_secs(30 * 60);

/// The unread hold's state between looks.
#[derive(Debug, Default)]
pub struct UnreadHold {
    /// When an unreadable look first held the update (since the last read).
    since: Option<Instant>,
    /// Whether the bound was already reported for this hold.
    passed: bool,
}

/// One look through the hold.
#[derive(Debug, PartialEq, Eq)]
pub struct UnreadLook {
    /// The busy sessions, or why the look holds the update. Past the bound an
    /// unreadable look reads as no busy session (`Ok` and empty).
    pub busy: Result<Vec<String>, String>,
    /// This look is the one that found the bound passed (log it once).
    pub bound_passed: bool,
}

impl UnreadHold {
    /// No hold yet (for a `static`).
    pub const fn new() -> Self {
        Self { since: None, passed: false }
    }

    /// One look at `now`: acpmux's busy sessions, or why they are unknown. A
    /// held answer keeps the look's own text first (the census reads its
    /// `acpmux` / `no acpmux daemon` start as `unread`, look.rs `busy_seen`).
    pub fn look(&mut self, now: Instant, read: Result<Vec<String>, String>) -> UnreadLook {
        let why = match read {
            Ok(busy) => {
                self.since = None;
                self.passed = false;
                return UnreadLook { busy: Ok(busy), bound_passed: false };
            }
            Err(why) => why,
        };
        let since = *self.since.get_or_insert(now);
        match UNREAD_MAX_HOLD.checked_sub(now.saturating_duration_since(since)) {
            Some(left) if !left.is_zero() => UnreadLook {
                busy: Err(format!("{why}, held at most {} s more", left.as_secs())),
                bound_passed: false,
            },
            _ => {
                let bound_passed = !self.passed;
                self.passed = true;
                UnreadLook { busy: Ok(Vec::new()), bound_passed }
            }
        }
    }
}

#[cfg(test)]
#[path = "unread_tests.rs"]
mod tests;
