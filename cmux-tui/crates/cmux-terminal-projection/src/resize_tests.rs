//! Leo, 2026-11-12: "the resizing is so wack when j tap the thijg". Cases
//! ported with their expected values from CmuxMobileTerminalTests
//! (TerminalGridSizingTests' settle cases, TerminalTUIGridHoldTests).

use super::*;

const fn size(columns: i64, rows: i64) -> GridSize {
    GridSize::new(columns, rows)
}

#[test]
fn showing_and_closing_the_keyboard_sends_no_resize() {
    let mut settle = ResizeSettle::default();
    assert_eq!(settle.measured(size(53, 37)), ResizeAction::SendNow(size(53, 37)));
    // Every layout pass of the keyboard's animation, up and back down, tapped
    // repeatedly: the claimed rows read the resting top.
    for _ in 0..3 {
        for _ in 0..26 {
            assert_eq!(settle.measured(size(53, 37)), ResizeAction::Nothing);
        }
    }
    assert_eq!(settle.pending, None);
    assert_eq!(settle.settled(), None);
}

#[test]
fn a_rotation_sends_exactly_one_debounced_resize() {
    let mut settle = ResizeSettle::default();
    settle.measured(size(53, 37));
    // Transient sizes, then the landscape page held: each change restarts
    // the wait; nothing is sent.
    let actions: Vec<_> = [size(80, 28), size(104, 18), size(104, 18)]
        .into_iter()
        .map(|pass| settle.measured(pass))
        .collect();
    assert_eq!(actions, [ResizeAction::Wait, ResizeAction::Wait, ResizeAction::Nothing]);
    assert_eq!(settle.settled(), Some(size(104, 18)));
    assert_eq!(settle.settled(), None);
    // The keyboard in landscape: still nothing.
    assert_eq!(settle.measured(size(104, 18)), ResizeAction::Nothing);
}

/// 53x39 then 53x42 40 ms apart, then back: a size that reverts before the
/// settle is dropped.
#[test]
fn a_size_that_reverts_before_the_settle_is_dropped() {
    let mut settle = ResizeSettle::default();
    settle.measured(size(53, 39));
    assert_eq!(settle.measured(size(53, 42)), ResizeAction::Wait);
    assert_eq!(settle.measured(size(53, 39)), ResizeAction::Nothing);
    assert_eq!(settle.settled(), None);
    assert_eq!(settle.applied, Some(size(53, 39)));
}

#[test]
fn the_old_grid_is_kept_until_the_replay() {
    let mut hold = TuiGridHold::default();
    assert_eq!(hold.rows(40), 40);
    // A chrome change: 25 rows asked, the Mac's 40 still drawn.
    hold.rows_changed(40, 25, Some(40));
    assert_eq!(hold.rows(25), 40);
    hold.release();
    assert_eq!(hold.rows(25), 25);
    // And down again.
    hold.rows_changed(25, 40, Some(25));
    assert_eq!(hold.rows(40), 25);
}

#[test]
fn turning_back_before_the_answer_shows_the_page_rows() {
    let mut hold = TuiGridHold::default();
    hold.rows_changed(40, 25, Some(40));
    // The rows changed again before the Mac answered: still the 40 drawn.
    hold.rows_changed(25, 30, Some(40));
    assert_eq!(hold.rows(30), 40);
    hold.rows_changed(30, 40, Some(40));
    assert_eq!(hold.held_rows, None);
    assert_eq!(hold.rows(40), 40);
}

#[test]
fn an_answer_at_earlier_rows_keeps_its_grid_until_the_pages_own() {
    let mut hold = TuiGridHold::default();
    hold.rows_changed(40, 25, Some(40));
    hold.rows_changed(25, 30, Some(40));
    // The answer to 25 is drawn while 30 is still to be answered.
    hold.replayed(Some(25), 30, true);
    assert_eq!(hold.rows(30), 25);
    hold.replayed(Some(30), 30, false);
    assert_eq!(hold.rows(30), 30);
    // A replay that answers nothing pending (the Mac kept its grid).
    hold.rows_changed(30, 40, Some(30));
    hold.replayed(Some(30), 40, false);
    assert_eq!(hold.held_rows, None);
}

#[test]
fn a_local_session_or_another_devices_grid_is_not_held() {
    let mut hold = TuiGridHold::default();
    hold.rows_changed(40, 25, None);
    assert_eq!(hold.held_rows, None);
    // The Mac's grid is another device's (50 rows): shown as it is.
    hold.rows_changed(40, 25, Some(50));
    assert_eq!(hold.held_rows, None);
    // A replay with no grid yet shows the page's rows.
    hold.rows_changed(40, 25, Some(40));
    hold.replayed(None, 25, true);
    assert_eq!(hold.held_rows, None);
}
