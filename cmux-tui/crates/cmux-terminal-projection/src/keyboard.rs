//! The grid the phone claims, and where a full-screen app's grid sits while
//! the soft keyboard is up (Leo, 2026-11-12: "the resizing is so wack when j
//! tap the thijg"; 2026-11-15: "i meant previously there was the thing that
//! stopped the resizing when you closed the ios built in keyboard").
//!
//! - The rows ([`pty_rows`]) are those of the keyboard-down layout, the
//!   toolbar's bottom to the composer stack's resting top, for a shell and a
//!   full-screen TUI alike. The soft keyboard showing or closing never resizes
//!   the remote PTY: a resize makes the Mac reset the mirror and the app
//!   (Claude Code, Codex, vim) redraw, which reads as the content jumping on
//!   every keyboard tap.
//! - With the keyboard up, a TUI's grid keeps its rows and is inset instead:
//!   its bottom rides the composer stack, its top is clipped under the
//!   toolbar, and [`keyboard_lift`] moves it down only as far as the cursor's
//!   row needs to stay on screen.
//! - The top exception (Leo, 2026-11-15: "just... add the thing? add the top
//!   exception? why roll the whole thing back"): while the keyboard clips a
//!   full-screen app's top, its first header rows (Claude Code's header box,
//!   htop's meters, vim's first lines) stay pinned at the top of the area,
//!   drawn from the same frame, over a body that keeps the cursor's row in
//!   view ([`keyboard_placement`]). Nothing is resized: the phone shows the
//!   rows it already has, twice.
//!
//! Lengths are points (the platform's layout unit); rows and the cursor row
//! are cells from the grid's top. The iOS terminal page calls these through
//! cmux-mobile-link-ffi (`TerminalGridSizing` in CmuxMobileTerminal); UIKit
//! measures and moves the views, the decisions are here.

/// The app's rows pinned above the body while the keyboard clips its top. A
/// fixed count: the header box of Claude Code and Codex is three rows, and the
/// phone does not see the app's scroll margins (Ghostty keeps them). Capped at
/// a third of the visible rows, so the body keeps two thirds of the area.
pub const DEFAULT_HEADER_ROWS: i64 = 3;

/// Where a full-screen app's grid sits while the keyboard clips it.
#[derive(Debug, Clone, Copy, PartialEq)]
pub struct Placement {
    /// How far the grid moves down (points, whole rows or the whole clipped part).
    pub lift: f64,
    /// The grid's first rows pinned at the top of the area (0: none).
    pub header_rows: i64,
    /// Points under the header rows that the header also covers: the part of
    /// a body row cut by the header's edge when the body cannot move to a row
    /// boundary (Leo, 2026-11-29: "the thing clashes"). 0: none.
    pub header_cover: f64,
}

impl Placement {
    const fn new(lift: f64, header_rows: i64) -> Self {
        Self { lift, header_rows, header_cover: 0.0 }
    }
}

/// The geometry of one terminal page: the cell height and how many header
/// rows the top exception pins.
#[derive(Debug, Clone, Copy, PartialEq)]
pub struct GridSizing {
    pub cell_height: f64,
    pub header_rows: i64,
}

impl GridSizing {
    pub const fn new(cell_height: f64) -> Self {
        Self { cell_height, header_rows: DEFAULT_HEADER_ROWS }
    }
}

/// The rows for the PTY: keyboard-down geometry only. At least one row.
pub fn pty_rows(cell_height: f64, resting_stack_top: f64, chrome_top: f64) -> i64 {
    let rows = ((resting_stack_top - chrome_top) / cell_height.max(1.0)).floor();
    // `as` saturates (NaN reads 0), so a degenerate layout claims one row.
    (rows as i64).max(1)
}

/// The top exception: the header rows stay at the top of the area and the
/// body under them is lifted only as far as the cursor's row needs. No header
/// while the grid fits, while the lift already shows the grid's top (the
/// cursor is near it), or when the cursor is in the header rows (the grid's
/// top is shown as it is).
///
/// `area_rows`: the area's rows (the host, bottom-pinned to the stack) when
/// the grid is shorter and sits at its top (a Mac grid smaller than the page).
/// The empty rows under the grid are lifted out first, so the grid keeps its
/// place under the toolbar and only what is still clipped moves.
pub fn keyboard_placement(
    sizing: GridSizing,
    grid_rows: i64,
    visible_height: f64,
    cursor_row: Option<i64>,
    area_rows: Option<i64>,
) -> Placement {
    let cell = sizing.cell_height;
    // NaN or not positive: no cell, no placement.
    if cell.partial_cmp(&0.0) != Some(std::cmp::Ordering::Greater) || grid_rows <= 0 {
        return Placement::new(0.0, 0);
    }
    if let Some(area_rows) = area_rows.filter(|&area| area > grid_rows) {
        let blank = (area_rows as f64 * cell - visible_height.max(0.0))
            .min((area_rows - grid_rows) as f64 * cell)
            .max(0.0);
        let mut placement = keyboard_placement(sizing, grid_rows, visible_height, cursor_row, None);
        placement.lift += blank;
        return placement;
    }
    let clipped = grid_rows as f64 * cell - visible_height.max(0.0);
    if clipped <= 0.5 {
        return Placement::new(0.0, 0);
    }
    let visible_rows = (visible_height.max(0.0) / cell).floor() as i64;
    let header = sizing.header_rows.min(visible_rows / 3).max(0);
    if cursor_row.is_some_and(|row| row < header) {
        return Placement::new(clipped, 0);
    }
    // The header covers the area's first rows: the body is that much shorter.
    let lift = keyboard_lift(cell, grid_rows, visible_height - header as f64 * cell, cursor_row);
    if lift >= clipped - 0.5 {
        return Placement::new(clipped, 0);
    }
    aligned(cell, Placement::new(lift, header), clipped, visible_height.max(0.0), cursor_row)
}

/// The body's rows meet the header's bottom edge (Leo, 2026-11-29: "the thing
/// clashes"). The area is rarely a whole number of rows, so a whole-row lift
/// left the clipped part's fraction as a body row half cut under the header.
/// The body moves up to the next row edge while the cursor's row stays under
/// the header, else down while it stays above the stack; when neither fits
/// (Claude Code's input on the last row, the grid already at the stack) the
/// header covers the cut row's visible part.
fn aligned(
    cell: f64,
    placement: Placement,
    clipped: f64,
    visible_height: f64,
    cursor_row: Option<i64>,
) -> Placement {
    let header = placement.header_rows as f64 * cell;
    // How far into a row the body's first visible point is (`%` keeps the
    // dividend's sign, as Swift's truncatingRemainder does).
    let into = (clipped - placement.lift) % cell;
    if placement.header_rows <= 0 || into <= 0.5 || cell - into <= 0.5 {
        return placement;
    }
    let shown = cell - into;
    let cursor_top = |lift: f64| cursor_row.map(|row| row as f64 * cell - clipped + lift);
    let up = placement.lift - shown;
    if up >= 0.0 && cursor_top(up).is_some_and(|top| top >= header - 0.01) {
        return Placement::new(up, placement.header_rows);
    }
    let down = placement.lift + into;
    if down < clipped - 0.5
        && let Some(top) = cursor_top(down)
        && top >= header - 0.01
        && top + cell <= visible_height + 0.01
    {
        return Placement::new(down, placement.header_rows);
    }
    Placement { lift: placement.lift, header_rows: placement.header_rows, header_cover: shown }
}

/// How far a TUI's grid (bottom-pinned to the composer stack's top) moves
/// down, in points, so the cursor's row stays visible while the keyboard
/// covers the bottom of the page. 0 while the whole grid fits, or the cursor
/// is already below the clipped top; never more than the clipped part. Whole
/// rows, so no row is cut at the top edge by the lift itself.
///
/// - `grid_rows`: rows of the grid (the claimed rows).
/// - `visible_height`: the TUI area's height now (toolbar to stack top).
/// - `cursor_row`: the cursor's row from the grid's top (none: unknown).
pub fn keyboard_lift(
    cell_height: f64,
    grid_rows: i64,
    visible_height: f64,
    cursor_row: Option<i64>,
) -> f64 {
    if cell_height.partial_cmp(&0.0) != Some(std::cmp::Ordering::Greater) || grid_rows <= 0 {
        return 0.0;
    }
    let clipped = grid_rows as f64 * cell_height - visible_height.max(0.0);
    let Some(cursor_row) = cursor_row.filter(|&row| row >= 0) else { return 0.0 };
    if clipped <= 0.5 {
        return 0.0;
    }
    let cursor_top = cursor_row.min(grid_rows - 1) as f64 * cell_height;
    if cursor_top >= clipped {
        return 0.0;
    }
    let rows = ((clipped - cursor_top) / cell_height - 0.001).ceil();
    clipped.min(rows * cell_height)
}

#[cfg(test)]
#[path = "keyboard_tests.rs"]
mod tests;
