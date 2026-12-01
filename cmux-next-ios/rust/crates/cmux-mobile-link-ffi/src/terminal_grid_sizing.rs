//! The terminal page's grid and its keyboard placement
//! (`cmux_terminal_projection::keyboard`): the rows the phone claims (the
//! keyboard-down layout, so the soft keyboard never resizes the Mac's PTY)
//! and where a full-screen app's grid sits while the keyboard clips it.
//!
//! `TerminalGridSizing` in CmuxMobileTerminal calls these; UIKit measures and
//! moves the views, the decisions are here.

use cmux_terminal_projection::keyboard::{self, GridSizing};

/// Where a full-screen app's grid sits while the keyboard clips it.
#[derive(Debug, Clone, Copy, PartialEq, uniffi::Record)]
pub struct TerminalKeyboardPlacement {
    /// How far the grid moves down (points).
    pub lift: f64,
    /// The grid's first rows pinned at the top of the area (0: none).
    pub header_rows: i64,
    /// Points under the header rows that the header also covers (0: none).
    pub header_cover: f64,
}

/// The rows for the PTY: the keyboard-down layout, toolbar bottom to the
/// composer stack's resting top. At least one row.
#[uniffi::export]
pub fn terminal_pty_rows(cell_height: f64, resting_stack_top: f64, chrome_top: f64) -> i64 {
    keyboard::pty_rows(cell_height, resting_stack_top, chrome_top)
}

/// The top exception's placement: header rows pinned over a body that keeps
/// the cursor's row in view. `area_rows`: the area's rows when the host grid
/// is shorter and sits at its top.
#[uniffi::export]
pub fn terminal_keyboard_placement(
    cell_height: f64,
    header_rows: i64,
    grid_rows: i64,
    visible_height: f64,
    cursor_row: Option<i64>,
    area_rows: Option<i64>,
) -> TerminalKeyboardPlacement {
    let placement = keyboard::keyboard_placement(
        GridSizing { cell_height, header_rows },
        grid_rows,
        visible_height,
        cursor_row,
        area_rows,
    );
    TerminalKeyboardPlacement {
        lift: placement.lift,
        header_rows: placement.header_rows,
        header_cover: placement.header_cover,
    }
}

/// How far a TUI's grid moves down, in whole rows, so the cursor's row stays
/// visible above the keyboard.
#[uniffi::export]
pub fn terminal_keyboard_lift(
    cell_height: f64,
    grid_rows: i64,
    visible_height: f64,
    cursor_row: Option<i64>,
) -> f64 {
    keyboard::keyboard_lift(cell_height, grid_rows, visible_height, cursor_row)
}

/// The header rows the page pins by default.
#[uniffi::export]
pub fn terminal_default_header_rows() -> i64 {
    keyboard::DEFAULT_HEADER_ROWS
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn the_binding_carries_the_placement() {
        let covered = terminal_keyboard_placement(16.0, 3, 37, 20.5 * 16.0, Some(36), None);
        assert_eq!(covered, TerminalKeyboardPlacement { lift: 0.0, header_rows: 3, header_cover: 8.0 });
        assert_eq!(terminal_keyboard_lift(16.0, 37, 20.0 * 16.0, Some(0)), 17.0 * 16.0);
        assert_eq!(terminal_pty_rows(16.4, 676.0, 62.0), 37);
        assert_eq!(terminal_default_header_rows(), 3);
    }
}
