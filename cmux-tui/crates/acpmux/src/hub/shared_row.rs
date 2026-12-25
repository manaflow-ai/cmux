//! One event's shared rows (`EventRow`, `SharedRow`): moved out of `hub/mod.rs`, unchanged.

use super::*;

/// A [`HubEvent`]'s cells its receivers share: its row without its tools, with them, and with
/// them but no time breakdown (a client that draws none: its `initialize`'s `omitTimeBreakdown`,
/// or an attach's, `SubOpts::omit_time_breakdown`), a peer's row parsed (`peers`, indexed by
/// [`EventRow::peer_cell`]), and the clock of its fan-out to the connections
/// (`gauges::FanoutClock`).
#[derive(Debug, Default)]
pub struct EventRow {
    pub cells: [SharedRow; 3],
    /// A peer's row as `session_changed` carries it, parsed once per record: without and with
    /// tools, each with and without its time breakdown.
    pub peers: [SharedRow; 4],
    /// The record's `_acpmux/event` JSON-RPC notification line (without per-connection `prev` or
    /// `chunkRef`), serialized once directly from `EventRecord` and shared across every local
    /// raw-text event-stream connection.
    pub event_line: Shared<String>,
    pub fanout: crate::gauges::FanoutClock,
}

impl EventRow {
    /// The cell of a peer's row for a connection that wants its `tools` and, when `lean`, no
    /// time breakdown.
    pub fn peer_cell(&self, tools: bool, lean: bool) -> &SharedRow {
        let [full, full_lean, tooled, tooled_lean] = &self.peers;
        match (tools, lean) {
            (false, false) => full,
            (false, true) => full_lean,
            (true, false) => tooled,
            (true, true) => tooled_lean,
        }
    }

    /// The last receiver took the event: every row and line held for the others goes now.
    pub fn release(&self) {
        for cell in self.cells.iter().chain(&self.peers) {
            cell.release();
        }
        self.event_line.release();
    }
}

/// How many rows, over every event, are held for receivers that have not sent them yet. A held
/// row is a built tree (a full one carries up to 512 time spans), so the bound is a count: past
/// it a row is shared only while a receiver sends it, as before.
pub(crate) const MAX_HELD_ROWS: usize = 256;

static HELD_ROWS: AtomicUsize = AtomicUsize::new(0);

/// Rows held now, over every event (a gauge for the tests).
#[cfg(test)]
pub(crate) fn held_rows() -> usize {
    HELD_ROWS.load(Ordering::Acquire)
}

/// One record's row, shared by the connections sending it. It is held until the event's last
/// receiver takes it (`EventRow::release`, called by `server::fanout`), so one build serves all N
/// connections, not one per connection that found it let go. The event ring keeps its last
/// 8,192 events (`Events::new`), so a row each event kept stayed until 8,192 later records pushed
/// it out: a full row carries up to 512 time spans, the tools and the MCP servers as `Value`s,
/// and one host's daemon grew about 1.1 GB an hour to 17 GB; a lane VM's
/// held 1.6 million spans in 6.4 GB after 6 hours. So the hold is bounded three ways: only for an
/// event still owed to two or more connections, at most [`MAX_HELD_ROWS`] rows over every event,
/// and dropped when the last receiver takes it or the event itself is dropped. A receiver that
/// never takes it (a lag, a closed connection) keeps a slot only until the ring lets the event go.
#[derive(Debug, Default)]
pub struct SharedRow(parking_lot::Mutex<Slot>);

#[derive(Debug, Default)]
struct Slot {
    /// The row while a receiver still holds it, held or not.
    seen: std::sync::Weak<Value>,
    /// The row kept for the receivers to come (counted in [`HELD_ROWS`]).
    held: Option<Arc<Value>>,
    /// The `session_patch::Shape` of the current `seen` row, built once on demand by the first
    /// `sessionChangedDelta` watcher and shared across every remaining watcher.
    seen_shape: std::sync::Weak<crate::server::session_patch::Shape>,
    /// Held alongside `held` so later watchers skip re-hashing even after the first finishes.
    held_shape: Option<Arc<crate::server::session_patch::Shape>>,
}

impl Slot {
    fn release(&mut self) {
        self.held_shape = None;
        if self.held.take().is_some() {
            HELD_ROWS.fetch_sub(1, Ordering::AcqRel);
        }
    }
}

impl Drop for SharedRow {
    fn drop(&mut self) {
        self.0.get_mut().release();
    }
}

impl SharedRow {
    /// The row a watcher is still sending, else `build`'s, which the next one shares. Kept no
    /// longer than a receiver sends it.
    pub(crate) fn get_or_build(&self, build: impl FnOnce() -> Option<Value>) -> Option<Arc<Value>> {
        self.get_or_build_for(0, build)
    }

    /// As [`SharedRow::get_or_build`], and the row is kept for the `owed` connections yet to take
    /// the event (`FanoutClock::owed`) when two or more do and the global bound allows.
    pub(crate) fn get_or_build_for(
        &self,
        owed: usize,
        build: impl FnOnce() -> Option<Value>,
    ) -> Option<Arc<Value>> {
        let mut slot = self.0.lock();
        if let Some(row) = slot.seen.upgrade() {
            return Some(row);
        }
        let row = Arc::new(build()?);
        slot.seen = Arc::downgrade(&row);
        slot.seen_shape = std::sync::Weak::new();
        slot.held_shape = None;
        // `seen` upgraded to nothing, so nothing is held: a new hold takes a slot or none.
        if owed > 1 {
            if HELD_ROWS.fetch_add(1, Ordering::AcqRel) < MAX_HELD_ROWS {
                slot.held = Some(row.clone());
            } else {
                HELD_ROWS.fetch_sub(1, Ordering::AcqRel);
            }
        }
        Some(row)
    }

    /// Returns the shared `session_patch::Shape` for `row` (which must be the row returned by
    /// `get_or_build*` on this cell), building it at most once across all watching connections.
    pub(crate) fn shape_for(&self, row: &Arc<Value>) -> Arc<crate::server::session_patch::Shape> {
        {
            let slot = self.0.lock();
            if slot.seen.upgrade().is_some_and(|cur| Arc::ptr_eq(&cur, row))
                && let Some(shape) = slot.seen_shape.upgrade()
            {
                return shape;
            }
        }
        let built = Arc::new(crate::server::session_patch::shape_of(row));
        let mut slot = self.0.lock();
        if slot.seen.upgrade().is_some_and(|cur| Arc::ptr_eq(&cur, row)) {
            if let Some(existing) = slot.seen_shape.upgrade() {
                return existing;
            }
            slot.seen_shape = Arc::downgrade(&built);
            if slot.held.is_some() {
                slot.held_shape = Some(built.clone());
            }
        }
        built
    }

    /// Lets go of the row kept for later receivers.
    pub(crate) fn release(&self) {
        self.0.lock().release();
    }
}
