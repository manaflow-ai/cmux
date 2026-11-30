//! A record's encodings its connections share while one sends them (`server::deliver`).

use std::sync::Arc;
use std::sync::atomic::{AtomicUsize, Ordering};

/// What one record's connections share as they send it (its `session/update` line, its
/// `_acpmux/event` params), held while one of them does (a weak share) and, bounded, for the
/// connections still owed the record. Its row is a
/// [`super::SharedRow`], also held for the connections still owed it. The event ring and
/// every connection's queue keep up to 8,192 events each (`Events::new`) whatever their size, and
/// an encoding each event kept stayed until 8,192 later records pushed it out: a held row grew
/// huge-blue's daemon about 1.1 GB an hour (cmuxterm-hq#14649), and the line and params, a copy of
/// the record's whole message each, kept every big tool output two more times while the fleet's
/// daemons grew 520 to 900 MB an hour. The record itself is the one copy an event holds.
/// `T` is a sized value whose heap the last strong share frees: a `Weak<str>` would keep a line's
/// bytes in its allocation.
pub struct Shared<T>(std::sync::Mutex<Slot<T>>);

struct Slot<T> {
    /// The value while a connection still sends it, held or not.
    seen: std::sync::Weak<T>,
    /// The value kept for the connections still owed the record, with its weight (counted in
    /// [`HELD`] and [`HELD_BYTES`]).
    held: Option<(Arc<T>, usize)>,
}

impl<T> Slot<T> {
    fn release(&mut self) {
        if let Some((_, bytes)) = self.held.take() {
            HELD.fetch_sub(1, Ordering::AcqRel);
            HELD_BYTES.fetch_sub(bytes, Ordering::AcqRel);
        }
    }
}

/// About how many bytes a shared value keeps alive, for [`HOLD_MAX_BYTES`] and
/// [`MAX_HELD_BYTES`]. A weight past `cap` may stop counting there.
pub trait Weigh {
    fn weight(&self, cap: usize) -> usize;
}

impl Weigh for String {
    fn weight(&self, _cap: usize) -> usize {
        self.len()
    }
}

impl Weigh for serde_json::Value {
    /// The bytes of its strings and keys plus a few for each other node, stopping once past
    /// `cap`, so a huge tool output costs no full walk.
    fn weight(&self, cap: usize) -> usize {
        use serde_json::Value;
        let mut total = 0usize;
        let mut stack = vec![self];
        while let Some(value) = stack.pop() {
            total += match value {
                Value::String(text) => text.len() + 2,
                Value::Array(items) => {
                    stack.extend(items.iter());
                    2
                }
                Value::Object(map) => {
                    for (key, item) in map {
                        total += key.len() + 4;
                        stack.push(item);
                    }
                    2
                }
                _ => 8,
            };
            if total > cap {
                break;
            }
        }
        total
    }
}

/// How many values, over every record, are held for connections still owed them. Each
/// connection's fan-out task sends a record and lets go of its share before the next one runs,
/// so a weak share alone was built once per attached connection (cmux#65589: 399 lines for 100
/// tokens to 4 connections). Bounded as [`super::SharedRow`] is: only while two or more
/// connections are owed the record, at most this many over every record, and let go when the
/// last one takes it (`server::fanout`) or the event is dropped.
pub(crate) const MAX_HELD: usize = 256;

/// The largest value held for later connections: a bigger one (a large tool output, up to a
/// 31 MiB frame) is built again by each connection, as before cmux#65589's hold, so a connection
/// that lags or closes before it takes the record keeps no big copy alive (review of the hold).
pub(crate) const HOLD_MAX_BYTES: usize = 64 * 1024;

/// The most bytes held over every record: at most [`MAX_HELD`] values of at most
/// [`HOLD_MAX_BYTES`] each would be 16 MiB, and this keeps it there whatever the two are set to.
pub(crate) const MAX_HELD_BYTES: usize = 16 * 1024 * 1024;

static HELD: AtomicUsize = AtomicUsize::new(0);
static HELD_BYTES: AtomicUsize = AtomicUsize::new(0);

impl<T> Default for Shared<T> {
    fn default() -> Self {
        Self(std::sync::Mutex::new(Slot { seen: std::sync::Weak::new(), held: None }))
    }
}

impl<T> Drop for Shared<T> {
    fn drop(&mut self) {
        self.0.get_mut().unwrap_or_else(|e| e.into_inner()).release();
    }
}

impl<T> std::fmt::Debug for Shared<T> {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        let held = self.0.lock().map(|w| w.seen.strong_count() > 0).unwrap_or(false);
        f.debug_struct("Shared").field("held", &held).finish()
    }
}

impl<T: Weigh> Shared<T> {
    /// The value a connection is still sending, else `build`'s, which the next one shares. None
    /// (`build` has none: a gone session, a line too large for one frame) is not kept.
    #[cfg(test)]
    #[cfg_attr(not(test), allow(dead_code))]
    pub(crate) fn get_or_build(&self, build: impl FnOnce() -> Option<T>) -> Option<Arc<T>> {
        self.get_or_build_for(0, build)
    }

    /// As [`Shared::get_or_build`], and the value is kept for the `owed` connections yet to take
    /// the record (`FanoutClock::owed`, this one included) when two or more are, it weighs at most
    /// [`HOLD_MAX_BYTES`], and [`MAX_HELD`] and [`MAX_HELD_BYTES`] allow.
    pub(crate) fn get_or_build_for(
        &self,
        owed: usize,
        build: impl FnOnce() -> Option<T>,
    ) -> Option<Arc<T>> {
        let mut slot = self.0.lock().unwrap_or_else(|e| e.into_inner());
        if let Some(value) = slot.seen.upgrade() {
            return Some(value);
        }
        let value = Arc::new(build()?);
        slot.seen = Arc::downgrade(&value);
        // `seen` upgraded to nothing, so nothing is held: a new hold takes a slot or none.
        if owed > 1 {
            let bytes = value.weight(HOLD_MAX_BYTES);
            if bytes <= HOLD_MAX_BYTES {
                let count = HELD.fetch_add(1, Ordering::AcqRel);
                let total = HELD_BYTES.fetch_add(bytes, Ordering::AcqRel);
                if count < MAX_HELD && total + bytes <= MAX_HELD_BYTES {
                    slot.held = Some((value.clone(), bytes));
                } else {
                    HELD.fetch_sub(1, Ordering::AcqRel);
                    HELD_BYTES.fetch_sub(bytes, Ordering::AcqRel);
                }
            }
        }
        Some(value)
    }

    /// Lets go of the value kept for later connections.
    pub(crate) fn release(&self) {
        self.0.lock().unwrap_or_else(|e| e.into_inner()).release();
    }

    /// Whether a connection still holds what it shares, or it is kept for one (tests).
    #[cfg(test)]
    pub(crate) fn held(&self) -> bool {
        self.0.lock().unwrap_or_else(|e| e.into_inner()).seen.strong_count() > 0
    }
}
