//! Leo, 2026-11-12: "the resizing is so wack when j tap the thijg";
//! 2026-11-15: "i meant previously there was the thing that stopped the
//! resizing when you closed the ios built in keyboard". The soft keyboard
//! insets the page; it never resizes the Mac's PTY.

use super::*;

const SIXTEEN: GridSizing = GridSizing::new(16.0);

fn placed(lift: f64, header_rows: i64) -> Placement {
    Placement::new(lift, header_rows)
}

#[test]
fn keyboard_down_gives_the_resting_rows() {
    assert_eq!(pty_rows(16.4, 676.0, 62.0), 37);
}

/// The rows follow the page's own resting top: a dock or inset change (the
/// composer coming in, a tab's insets arriving) changes them.
#[test]
fn the_rows_follow_the_resting_top() {
    assert_eq!(pty_rows(16.4, 600.0, 62.0), 32);
    assert_eq!(pty_rows(16.4, 810.0, 62.0), 45);
    // Landscape, as the rotation test measures it.
    assert_eq!(pty_rows(16.4, 330.0, 24.0), 18);
}

#[test]
fn a_degenerate_layout_claims_one_row() {
    assert_eq!(pty_rows(16.4, 10.0, 62.0), 1);
    assert_eq!(pty_rows(0.0, 0.0, 0.0), 1);
}

#[test]
fn no_lift_while_the_grid_fits() {
    assert_eq!(keyboard_lift(16.0, 37, 37.0 * 16.0, Some(0)), 0.0);
}

#[test]
fn no_lift_when_the_cursor_is_below_the_clipped_top() {
    // Keyboard up: 20 rows visible of 37; the prompt near the bottom (Claude Code, a shell).
    assert_eq!(keyboard_lift(16.0, 37, 20.0 * 16.0, Some(30)), 0.0);
    assert_eq!(keyboard_lift(16.0, 37, 20.0 * 16.0, Some(17)), 0.0);
}

#[test]
fn a_cursor_under_the_toolbar_lifts_the_grid_by_whole_rows() {
    // vim on line 1 with the keyboard up: 17 rows clipped at the top.
    assert_eq!(keyboard_lift(16.0, 37, 20.0 * 16.0, Some(0)), 17.0 * 16.0);
    assert_eq!(keyboard_lift(16.0, 37, 20.0 * 16.0, Some(10)), 7.0 * 16.0);
    // Unknown cursor: the bottom rows stay above the keyboard.
    assert_eq!(keyboard_lift(16.0, 37, 20.0 * 16.0, None), 0.0);
    assert_eq!(keyboard_lift(16.0, 37, 20.0 * 16.0, Some(-1)), 0.0);
}

/// The top exception (Leo, 2026-11-15: "add the top exception? why roll the
/// whole thing back"): 37 rows, 20 visible with the keyboard up.
#[test]
fn the_header_stays_above_a_body_that_keeps_the_cursor() {
    let place = |cursor| keyboard_placement(SIXTEEN, 37, 20.0 * 16.0, cursor, None);
    // Claude Code: the cursor in its input box on the last row. The header's
    // 3 rows pin above the bottom 17.
    assert_eq!(place(Some(36)), placed(0.0, 3));
    assert_eq!(place(Some(20)), placed(0.0, 3));
    // The cursor mid-grid: the body moves down until the cursor's row is just
    // under the header (row 10 at the body's top).
    assert_eq!(place(Some(10)), placed(10.0 * 16.0, 3));
    assert_eq!(place(Some(15)), placed(5.0 * 16.0, 3));
    // The cursor near the top: the grid's top as it is, no header.
    assert_eq!(place(Some(3)), placed(17.0 * 16.0, 0));
    assert_eq!(place(Some(0)), placed(17.0 * 16.0, 0));
    // Unknown cursor: header over the bottom rows.
    assert_eq!(place(None), placed(0.0, 3));
    // The grid fits: nothing to pin.
    assert_eq!(keyboard_placement(SIXTEEN, 20, 20.0 * 16.0, Some(19), None), placed(0.0, 0));
    // A short area keeps two thirds for the body: 6 visible rows, 2 header rows.
    assert_eq!(keyboard_placement(SIXTEEN, 37, 6.0 * 16.0, Some(36), None), placed(0.0, 2));
}

/// Leo, 2026-11-29: "the thing clashes": a body row half cut under the pinned
/// header. The area is 20.5 rows tall, so 16.5 of 37 rows are clipped.
#[test]
fn the_body_meets_the_header_on_a_row_edge() {
    let place = |cursor| keyboard_placement(SIXTEEN, 37, 20.5 * 16.0, cursor, None);
    // Claude Code's input on the last row, the grid already at the stack: the
    // body cannot move, so the header covers the cut row's half.
    let covered = Placement { lift: 0.0, header_rows: 3, header_cover: 8.0 };
    assert_eq!(place(Some(36)), covered);
    assert_eq!(place(None), covered);
    // Room under the cursor: the body moves down half a row.
    assert_eq!(place(Some(20)), placed(8.0, 3));
    // The cursor a row below the header: the body moves up half a row instead.
    assert_eq!(place(Some(10)), placed(152.0, 3));
    // The cursor near the top: the grid's own top, already on a row edge.
    assert_eq!(place(Some(0)), placed(16.5 * 16.0, 0));
    // Every placement with a header leaves no part row between it and the body.
    for cursor in [None, Some(36), Some(30), Some(20), Some(15), Some(10), Some(6)] {
        let placement = place(cursor);
        if placement.header_rows == 0 {
            continue;
        }
        let into = (16.5 * 16.0 - placement.lift) % 16.0;
        assert!(
            into < 0.01 || (16.0 - into - placement.header_cover).abs() < 0.01,
            "{cursor:?}: {placement:?}"
        );
    }
}

#[test]
fn a_shorter_host_grid_keeps_its_place_when_the_keyboard_clips_the_area() {
    // A 12-row Mac grid at the top of a 45-row area, the keyboard leaving 25
    // rows: the 20 clipped rows are the blank ones under the grid, so the grid
    // stays in view.
    assert_eq!(
        keyboard_placement(SIXTEEN, 12, 25.0 * 16.0, Some(5), Some(45)),
        placed(20.0 * 16.0, 0)
    );
    // Only 8 rows left: the 33 blank rows go, then the grid's own clip as it was.
    let tight = keyboard_placement(SIXTEEN, 12, 8.0 * 16.0, Some(11), Some(45));
    let own = keyboard_placement(SIXTEEN, 12, 8.0 * 16.0, Some(11), None);
    assert_eq!(tight, Placement { lift: 33.0 * 16.0 + own.lift, ..own });
    // A grid as tall as the area or taller is placed as before.
    assert_eq!(keyboard_placement(SIXTEEN, 40, 37.0 * 16.0, Some(36), Some(37)), placed(0.0, 3));
}

/// The 40-row host is shifted up three rows to keep its last cursor row
/// visible in the phone's 37-row area. Placement must still measure the host
/// grid, so its first three rows can be pinned back above the body.
#[test]
fn a_host_grid_keeps_its_header_when_the_phone_area_is_shorter() {
    assert_eq!(keyboard_placement(SIXTEEN, 40, 37.0 * 16.0, Some(36), None), placed(0.0, 3));
}

#[test]
fn no_cell_or_no_grid_places_nothing() {
    assert_eq!(keyboard_placement(GridSizing::new(0.0), 37, 320.0, Some(0), None), placed(0.0, 0));
    assert_eq!(keyboard_placement(SIXTEEN, 0, 320.0, Some(0), Some(45)), placed(0.0, 0));
    assert_eq!(keyboard_lift(16.0, 0, 320.0, Some(0)), 0.0);
}
