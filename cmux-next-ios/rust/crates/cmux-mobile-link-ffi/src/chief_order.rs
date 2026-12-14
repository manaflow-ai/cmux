//! The order of a Chief conversation's change events when two channels carry them: the
//! conversation's long-lived channel (`kept`, on the main lane, low in the tunnel's order) and a
//! second one the phone opens on the chat lane only while the conversation is on screen (`shown`,
//! on the rank of the tab on screen). The phone's glue (CmuxMobileChief `ChiefDaemonBackend`)
//! reads both channels, keeps the events' bodies and passes the clock in; every decision is here.
//!
//! # Why
//!
//! Aziz's order (2026-12-13): the tab on screen, whichever it is (a terminal, an agent's chat or
//! Chief), goes ahead of the full list fetch. A Chief conversation's channel is opened once and
//! stays open while the link lasts, shown or not, so its lane cannot be chosen when the
//! conversation is shown as a terminal's is. And a link channel never moves between lanes.
//!
//! # Rules
//!
//! - Every change event of a conversation carries its `rev`, one more than the one before. Both
//!   channels subscribe to the same events, so an event is known by its `rev`.
//! - An event is applied once, in order: `rev == cursor + 1` is applied, `rev <= cursor` is the
//!   other channel's copy and is dropped ([`Step::Drop`]).
//! - The shown channel subscribes later than the kept one, so its first event may be ahead of
//!   some the kept channel still has in flight. Those are held ([`Step::Hold`]), in order, until
//!   the kept channel fills what is between; then they are applied ([`ChiefOrder::next`]). Nothing
//!   is fetched again for a handover.
//! - A gap on the kept channel means events were lost (it subscribed first and misses none
//!   otherwise): the conversation is read again ([`Step::Resync`]), as before this module.
//! - Held events the kept channel has not filled within [`HOLD_LIMIT_MS`] are a gap too
//!   ([`ChiefOrder::overdue`]).
//! - Leaving the screen closes the shown channel. What it had delivered was true, so held events
//!   stay held; the kept channel never stopped and goes on alone.

use std::collections::BTreeSet;
use std::sync::{Arc, Mutex, PoisonError};

/// How long events of the shown channel wait for the kept channel to fill what is before them.
/// The kept channel is behind only by what was in flight when the shown one subscribed; under a
/// full list fetch on a slow link that was seconds at most in the bench.
pub const HOLD_LIMIT_MS: u64 = 5_000;

/// What to do with a change event that arrived.
#[derive(Debug, Clone, Copy, PartialEq, Eq, uniffi::Enum)]
pub enum Step {
    /// The next one: apply it, move the cursor to it, then apply [`ChiefOrder::next`] while it
    /// gives one.
    Apply,
    /// Already applied (the other channel's copy, or older than the last read): nothing.
    Drop,
    /// Ahead of the cursor on the shown channel: keep its body until [`ChiefOrder::next`] gives it.
    Hold,
    /// Events were lost: read the conversation again, then ask [`ChiefOrder::next`].
    Resync,
}

#[derive(Debug, Default)]
struct Order {
    held: BTreeSet<u64>,
    /// When the oldest wait began: the first hold since nothing was held.
    since_ms: Option<u64>,
}

impl Order {
    fn offer(&mut self, cursor: u64, shown: bool, rev: u64, now_ms: u64) -> Step {
        if rev <= cursor {
            return Step::Drop;
        }
        if rev == cursor.saturating_add(1) {
            return Step::Apply;
        }
        if !shown {
            return Step::Resync;
        }
        if self.held.insert(rev) && self.since_ms.is_none() {
            self.since_ms = Some(now_ms);
        }
        Step::Hold
    }

    fn next(&mut self, cursor: u64, now_ms: u64) -> Option<u64> {
        // What the cursor passed (the kept channel's copies applied, or a read) is no longer held.
        self.held = self.held.split_off(&cursor.saturating_add(1));
        let next = cursor.saturating_add(1);
        let found = self.held.remove(&next);
        // The wait for what is still missing starts over each time the cursor moves.
        self.since_ms = if self.held.is_empty() { None } else { Some(now_ms) };
        found.then_some(next)
    }

    fn overdue(&self, cursor: u64, now_ms: u64) -> bool {
        let waiting = self.held.iter().any(|rev| *rev > cursor);
        waiting && self.since_ms.is_some_and(|since| now_ms.saturating_sub(since) >= HOLD_LIMIT_MS)
    }
}

/// One conversation's event order over its two channels. `cursor` is always the phone's own: the
/// `rev` of the last change it applied or read.
#[derive(Debug, Default, uniffi::Object)]
pub struct ChiefOrder {
    order: Mutex<Order>,
}

#[uniffi::export]
impl ChiefOrder {
    #[uniffi::constructor]
    pub fn new() -> Arc<Self> {
        Arc::new(Self::default())
    }

    /// A change event `rev` arrived on the shown channel (`shown`) or the kept one.
    pub fn offer(&self, cursor: u64, shown: bool, rev: u64, now_ms: u64) -> Step {
        self.order.lock().unwrap_or_else(PoisonError::into_inner).offer(cursor, shown, rev, now_ms)
    }

    /// The held event that is next after `cursor`, if it is held: apply it, move the cursor to it
    /// and ask again. Call after every move of the cursor.
    pub fn next(&self, cursor: u64, now_ms: u64) -> Option<u64> {
        self.order.lock().unwrap_or_else(PoisonError::into_inner).next(cursor, now_ms)
    }

    /// Whether held events have waited [`HOLD_LIMIT_MS`] for the kept channel: read the
    /// conversation again, as for [`Step::Resync`].
    pub fn overdue(&self, cursor: u64, now_ms: u64) -> bool {
        self.order.lock().unwrap_or_else(PoisonError::into_inner).overdue(cursor, now_ms)
    }

    /// How many events are held (the phone's glue drops the bodies of the others).
    pub fn held(&self) -> u32 {
        u32::try_from(self.order.lock().unwrap_or_else(PoisonError::into_inner).held.len())
            .unwrap_or(u32::MAX)
    }
}

/// How long held events wait, for the phone's timer.
#[uniffi::export]
pub fn chief_hold_limit_ms() -> u64 {
    HOLD_LIMIT_MS
}

#[cfg(test)]
#[path = "chief_order_tests.rs"]
mod tests;
