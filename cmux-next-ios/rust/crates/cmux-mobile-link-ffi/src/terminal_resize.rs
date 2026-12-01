//! The terminal page's resize debounce and its full-screen grid hold
//! (`cmux_terminal_projection::resize`). Value records in, value records out,
//! so `TerminalResizeSettle` and `TerminalTUIGridHold` in CmuxMobileTerminal
//! stay Swift value types; UIKit measures, sleeps and sends.

use cmux_terminal_projection::resize::{self, GridSize, ResizeAction, ResizeSettle, TuiGridHold};

/// A grid, columns by rows.
#[derive(Debug, Clone, Copy, PartialEq, Eq, uniffi::Record)]
pub struct TerminalGridSize {
    pub columns: i64,
    pub rows: i64,
}

impl From<GridSize> for TerminalGridSize {
    fn from(size: GridSize) -> Self {
        Self { columns: size.columns, rows: size.rows }
    }
}

impl From<TerminalGridSize> for GridSize {
    fn from(size: TerminalGridSize) -> Self {
        GridSize::new(size.columns, size.rows)
    }
}

/// The debounce's state: the size the Mac was last given, and one measured
/// but not yet sent.
#[derive(Debug, Clone, Copy, PartialEq, Eq, uniffi::Record)]
pub struct TerminalResizeSettleState {
    pub applied: Option<TerminalGridSize>,
    pub pending: Option<TerminalGridSize>,
}

impl From<TerminalResizeSettleState> for ResizeSettle {
    fn from(state: TerminalResizeSettleState) -> Self {
        ResizeSettle { applied: state.applied.map(Into::into), pending: state.pending.map(Into::into) }
    }
}

impl From<ResizeSettle> for TerminalResizeSettleState {
    fn from(settle: ResizeSettle) -> Self {
        Self { applied: settle.applied.map(Into::into), pending: settle.pending.map(Into::into) }
    }
}

/// What the page does with a measured size.
#[derive(Debug, Clone, Copy, PartialEq, Eq, uniffi::Enum)]
pub enum TerminalResizeAction {
    /// Send now (the first size).
    SendNow {
        size: TerminalGridSize,
    },
    /// Wait the settle, then ask `terminal_resize_settle_settled`.
    Wait,
    Nothing,
}

/// The debounce after a measured size.
#[derive(Debug, Clone, Copy, PartialEq, Eq, uniffi::Record)]
pub struct TerminalResizeMeasured {
    pub state: TerminalResizeSettleState,
    pub action: TerminalResizeAction,
}

/// The debounce after its settle elapsed: the size to send, if any.
#[derive(Debug, Clone, Copy, PartialEq, Eq, uniffi::Record)]
pub struct TerminalResizeSettled {
    pub state: TerminalResizeSettleState,
    pub size: Option<TerminalGridSize>,
}

/// How long a measured size must hold before it goes to the Mac (ms).
#[uniffi::export]
pub fn terminal_resize_settle_ms() -> u64 {
    resize::RESIZE_SETTLE_MS
}

/// The layout measured `size`.
#[uniffi::export]
pub fn terminal_resize_settle_measured(
    state: TerminalResizeSettleState,
    size: TerminalGridSize,
) -> TerminalResizeMeasured {
    let mut settle = ResizeSettle::from(state);
    let action = match settle.measured(size.into()) {
        ResizeAction::SendNow(size) => TerminalResizeAction::SendNow { size: size.into() },
        ResizeAction::Wait => TerminalResizeAction::Wait,
        ResizeAction::Nothing => TerminalResizeAction::Nothing,
    };
    TerminalResizeMeasured { state: settle.into(), action }
}

/// The settle passed since the last change.
#[uniffi::export]
pub fn terminal_resize_settle_settled(state: TerminalResizeSettleState) -> TerminalResizeSettled {
    let mut settle = ResizeSettle::from(state);
    let size = settle.settled().map(Into::into);
    TerminalResizeSettled { state: settle.into(), size }
}

/// The page's rows changed from `old` to `new` while the screen shows the
/// Mac's grid of `shown_rows` rows: the rows the area holds now.
#[uniffi::export]
pub fn terminal_tui_grid_hold_rows_changed(
    held_rows: Option<i64>,
    old: i64,
    new: i64,
    shown_rows: Option<i64>,
) -> Option<i64> {
    let mut hold = TuiGridHold { held_rows };
    hold.rows_changed(old, new, shown_rows);
    hold.held_rows
}

/// A replay at the Mac's grid of `rows` rows is parsed: the rows the area
/// holds now.
#[uniffi::export]
pub fn terminal_tui_grid_hold_replayed(
    held_rows: Option<i64>,
    rows: Option<i64>,
    page: i64,
    claim_pending: bool,
) -> Option<i64> {
    let mut hold = TuiGridHold { held_rows };
    hold.replayed(rows, page, claim_pending);
    hold.held_rows
}

#[cfg(test)]
mod tests {
    use super::*;

    const EMPTY: TerminalResizeSettleState = TerminalResizeSettleState { applied: None, pending: None };
    const PHONE: TerminalGridSize = TerminalGridSize { columns: 53, rows: 37 };
    const LANDSCAPE: TerminalGridSize = TerminalGridSize { columns: 104, rows: 18 };

    #[test]
    fn the_binding_carries_the_settle() {
        assert_eq!(terminal_resize_settle_ms(), 250);
        let first = terminal_resize_settle_measured(EMPTY, PHONE);
        assert_eq!(first.action, TerminalResizeAction::SendNow { size: PHONE });
        let turned = terminal_resize_settle_measured(first.state, LANDSCAPE);
        assert_eq!(turned.action, TerminalResizeAction::Wait);
        assert_eq!(turned.state.pending, Some(LANDSCAPE));
        let settled = terminal_resize_settle_settled(turned.state);
        assert_eq!(settled.size, Some(LANDSCAPE));
        assert_eq!(settled.state, TerminalResizeSettleState { applied: Some(LANDSCAPE), pending: None });
    }

    #[test]
    fn the_binding_carries_the_grid_hold() {
        assert_eq!(terminal_tui_grid_hold_rows_changed(None, 40, 25, Some(40)), Some(40));
        assert_eq!(terminal_tui_grid_hold_rows_changed(Some(40), 25, 30, Some(40)), Some(40));
        assert_eq!(terminal_tui_grid_hold_replayed(Some(40), Some(25), 30, true), Some(25));
        assert_eq!(terminal_tui_grid_hold_replayed(Some(25), Some(30), 30, false), None);
    }
}
