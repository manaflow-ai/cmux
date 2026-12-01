//! When a new grid size reaches the Mac, and the rows a full-screen app's
//! area shows while the Mac redraws at them.
//!
//! - [`ResizeSettle`] (user report 2026-10-14, "blinking and oscillating"):
//!   every resize makes the Mac reset the phone's mirror and replay the whole
//!   history, and an inline TUI such as Codex redraw its whole transcript.
//!   Layout passes measured the page mid-change (the toolbar or keyboard
//!   insets in flux) and sent 53x39 then 53x42 40 ms apart: two resets and two
//!   full redraws for nothing. A size goes to the Mac only once it has held
//!   for [`RESIZE_SETTLE_MS`]; one that reverts before then is dropped. The
//!   first size goes at once (the attach needs it).
//! - [`TuiGridHold`] (design/terminal M-BLACK): a chrome change (Hide
//!   Toolbar, a tab's insets, the composer's resting height) changes the
//!   page's rows, but the grid on screen is still the Mac's old one until the
//!   resize's mirror reset and replay are in. Sized to the new rows at once,
//!   the area showed the old grid off the composer, or over a band of black,
//!   and then the replay moved it again. So while that answer is on its way,
//!   the area keeps the old grid's rows, pinned to the composer.
//!
//! Sans-I/O: the platform measures, sleeps and sends; the decisions are here.
//! The iOS terminal page calls these through cmux-mobile-link-ffi.

/// How long a measured size must hold before it goes to the Mac.
pub const RESIZE_SETTLE_MS: u64 = 250;

/// A grid, columns by rows.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct GridSize {
    pub columns: i64,
    pub rows: i64,
}

impl GridSize {
    pub const fn new(columns: i64, rows: i64) -> Self {
        Self { columns, rows }
    }
}

/// What the page does with a measured size.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum ResizeAction {
    /// Send now (the first size).
    SendNow(GridSize),
    /// Wait [`RESIZE_SETTLE_MS`], then ask [`ResizeSettle::settled`].
    Wait,
    Nothing,
}

/// The debounce between the page's layout and the Mac's PTY size.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Default)]
pub struct ResizeSettle {
    /// The size the Mac was last given.
    pub applied: Option<GridSize>,
    /// A size measured but not yet sent.
    pub pending: Option<GridSize>,
}

impl ResizeSettle {
    /// The layout measured `size`.
    pub fn measured(&mut self, size: GridSize) -> ResizeAction {
        let Some(applied) = self.applied else {
            self.applied = Some(size);
            self.pending = None;
            return ResizeAction::SendNow(size);
        };
        if size == applied {
            self.pending = None;
            return ResizeAction::Nothing;
        }
        if self.pending == Some(size) {
            return ResizeAction::Nothing;
        }
        self.pending = Some(size);
        ResizeAction::Wait
    }

    /// The settle passed since the last change: the size to send, if any.
    pub fn settled(&mut self) -> Option<GridSize> {
        let size = self.pending.take()?;
        self.applied = Some(size);
        Some(size)
    }
}

/// The rows a full-screen app's area keeps while the Mac's new grid is on its
/// way (none: the area shows the page's rows).
#[derive(Debug, Clone, Copy, PartialEq, Eq, Default)]
pub struct TuiGridHold {
    pub held_rows: Option<i64>,
}

impl TuiGridHold {
    /// The page's rows changed from `old` to `new` while the screen shows the
    /// Mac's grid of `shown_rows` rows (none: a local session, whose grid
    /// follows a resize at once).
    pub fn rows_changed(&mut self, old: i64, new: i64, shown_rows: Option<i64>) {
        let Some(shown_rows) = shown_rows.filter(|&shown| shown != new) else {
            self.held_rows = None;
            return;
        };
        // Held already (the rows changed back before the Mac answered): the
        // grid on screen is still the one held.
        if self.held_rows.is_some() {
            return;
        }
        // Only the phone's own grid is held: a grid another device set is
        // shown letterboxed or shifted as it is.
        self.held_rows = (shown_rows == old).then_some(shown_rows);
    }

    /// A replay at the Mac's grid of `rows` rows is parsed; the page has
    /// `page` rows, and `claim_pending` says a resize to them is still to be
    /// answered. The area shows the page's rows, or, while the page's own
    /// answer is still coming, the replay's grid (40, then 25 asked, then 30).
    pub fn replayed(&mut self, rows: Option<i64>, page: i64, claim_pending: bool) {
        self.held_rows = rows.filter(|&rows| rows != page && claim_pending);
    }

    /// The app left the alternate screen, or no answer came.
    pub fn release(&mut self) {
        self.held_rows = None;
    }

    /// The rows the area shows for the page's `page` rows.
    pub fn rows(&self, page: i64) -> i64 {
        self.held_rows.unwrap_or(page)
    }
}

#[cfg(test)]
#[path = "resize_tests.rs"]
mod tests;
