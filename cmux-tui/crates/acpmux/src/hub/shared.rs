//! A record's encodings its connections share while one sends them (`server::deliver`).

use std::sync::Arc;
use std::sync::atomic::{AtomicUsize, Ordering};

/// What one record's connections share as they send it (its `session/update` line, its
/// `_acpmux/event` params), held only while one of them does: a weak share. Its row is a
/// [`super::SharedRow`], also held for the connections still owed it. The event ring and
/// every connection's queue keep up to 8,192 events each (`Events::new`) whatever their size, and
/// an encoding each event kept stayed until 8,192 later records pushed it out: a held row grew
/// huge-blue's daemon about 1.1 GB an hour (cmuxterm-hq#14649), and the line and params, a copy of
/// the record's whole message each, kept every big tool output two more times while the fleet's
/// daemons grew 520 to 900 MB an hour. The record itself is the one copy an event holds.
/// `T` is a sized value whose heap the last strong share frees: a `Weak<str>` would keep a line's
/// bytes in its allocation.
///
/// As a row, it is also held for the connections still owed the event (`get_or_build_for`,
/// released by the last one, `server::fanout`): connections send in turn, not at once, so a weak
/// share alone was let go after each and every one of 4 connections built a streamed token's line
/// again (398 builds for 100 tokens, `fanout_encode_tests`). The hold is bounded as a row's is:
/// only while two or more connections are owed it, at most [`MAX_HELD_SHARES`] over every event,
/// and dropped with the event.
pub struct Shared<T>(std::sync::Mutex<Hold<T>>);

struct Hold<T> {
    /// The value while a connection still holds it, held or not.
    seen: std::sync::Weak<T>,
    /// The value kept for the connections to come (counted in [`HELD_SHARES`]).
    held: Option<Arc<T>>,
}

impl<T> Hold<T> {
    fn release(&mut self) {
        if self.held.take().is_some() {
            HELD_SHARES.fetch_sub(1, Ordering::AcqRel);
        }
    }
}

/// How many shared lines and params, over every event, are held for connections that have not
/// sent them yet. A line is a copy of its record's whole message, so the bound is a count: past
/// it a value is shared only while a connection sends it.
pub(crate) const MAX_HELD_SHARES: usize = 256;

static HELD_SHARES: AtomicUsize = AtomicUsize::new(0);

impl<T> Default for Shared<T> {
    fn default() -> Self {
        Self(std::sync::Mutex::new(Hold { seen: std::sync::Weak::new(), held: None }))
    }
}

impl<T> Drop for Shared<T> {
    fn drop(&mut self) {
        self.0.get_mut().unwrap_or_else(|e| e.into_inner()).release();
    }
}

impl<T> std::fmt::Debug for Shared<T> {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        let held = self.0.lock().map(|h| h.seen.strong_count() > 0).unwrap_or(false);
        f.debug_struct("Shared").field("held", &held).finish()
    }
}

impl<T> Shared<T> {
    /// The value a connection is still sending, else `build`'s, which the next one shares. None
    /// (`build` has none: a gone session, a line too large for one frame) is not kept.
    pub(crate) fn get_or_build(&self, build: impl FnOnce() -> Option<T>) -> Option<Arc<T>> {
        self.get_or_build_for(0, build)
    }

    /// As [`Shared::get_or_build`], and the value is kept for the `owed` connections yet to take
    /// the event (`FanoutClock::owed`) when two or more do and the global bound allows.
    pub(crate) fn get_or_build_for(
        &self,
        owed: usize,
        build: impl FnOnce() -> Option<T>,
    ) -> Option<Arc<T>> {
        let mut hold = self.0.lock().unwrap_or_else(|e| e.into_inner());
        if let Some(value) = hold.seen.upgrade() {
            return Some(value);
        }
        let value = Arc::new(build()?);
        hold.seen = Arc::downgrade(&value);
        // `seen` upgraded to nothing, so nothing is held: a new hold takes a slot or none.
        if owed > 1 {
            if HELD_SHARES.fetch_add(1, Ordering::AcqRel) < MAX_HELD_SHARES {
                hold.held = Some(value.clone());
            } else {
                HELD_SHARES.fetch_sub(1, Ordering::AcqRel);
            }
        }
        Some(value)
    }

    /// Lets go of the value kept for later connections.
    pub(crate) fn release(&self) {
        self.0.lock().unwrap_or_else(|e| e.into_inner()).release();
    }

    /// Whether a connection still holds what it shares (tests).
    #[cfg(test)]
    pub(crate) fn held(&self) -> bool {
        self.0.lock().unwrap_or_else(|e| e.into_inner()).seen.strong_count() > 0
    }
}
