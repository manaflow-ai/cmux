use crate::Frame;
use crate::placement::{can_grab_title_bar, contain, keeps_shown_frame, restored_frame};

fn f(x: f64, y: f64, width: f64, height: f64) -> Frame {
    Frame { x, y, width, height }
}

const BUILT_IN: Frame = Frame { x: 0.0, y: 0.0, width: 1512.0, height: 944.0 };
const EXTERNAL: Frame = Frame { x: 1512.0, y: 0.0, width: 2560.0, height: 1415.0 };

#[test]
fn a_saved_frame_on_its_display_comes_back_exactly() {
    let frame = f(1700.0, 200.0, 1200.0, 800.0);
    assert_eq!(restored_frame(&frame, &[BUILT_IN, EXTERNAL], Some(1), false), frame);
    assert_eq!(restored_frame(&frame, &[], None, true), frame);
}

#[test]
fn a_window_whose_display_is_gone_moves_onto_the_screen_showing_most_of_it() {
    let frame = f(1400.0, 100.0, 1200.0, 800.0);
    let placed = restored_frame(&frame, &[BUILT_IN], None, true);
    assert_eq!(placed, f(312.0, 100.0, 1200.0, 800.0));
}

#[test]
fn a_window_no_screen_shows_is_centered_and_shrunk_on_its_saved_display() {
    let frame = f(9000.0, 9000.0, 2000.0, 800.0);
    assert_eq!(restored_frame(&frame, &[BUILT_IN], Some(0), false), f(0.0, 72.0, 1512.0, 800.0));
}

#[test]
fn the_title_bar_must_show_enough_to_grab() {
    assert!(can_grab_title_bar(&f(100.0, 100.0, 800.0, 600.0), &BUILT_IN));
    assert!(!can_grab_title_bar(&f(1480.0, 100.0, 800.0, 600.0), &BUILT_IN));
    assert_eq!(contain(&f(-50.0, 900.0, 800.0, 600.0), &BUILT_IN), f(0.0, 344.0, 800.0, 600.0));
}

#[test]
fn a_window_already_drawn_keeps_its_frame_on_the_same_screen() {
    let shown = f(100.0, 80.0, 1200.0, 800.0);
    // The record's frame differs by a clamp or an older save: the window stays where it drew.
    assert!(keeps_shown_frame(&shown, &f(100.0, 60.0, 1200.0, 820.0), &[BUILT_IN, EXTERNAL]));
    assert!(keeps_shown_frame(&shown, &shown, &[BUILT_IN]));
}

#[test]
fn a_record_on_another_display_still_moves_the_window() {
    let shown = f(100.0, 80.0, 1200.0, 800.0);
    assert!(!keeps_shown_frame(&shown, &f(1700.0, 200.0, 1200.0, 800.0), &[BUILT_IN, EXTERNAL]));
}

#[test]
fn a_window_shown_off_every_screen_takes_the_record() {
    let shown = f(5000.0, 5000.0, 800.0, 600.0);
    assert!(!keeps_shown_frame(&shown, &f(100.0, 80.0, 800.0, 600.0), &[BUILT_IN]));
    assert!(!keeps_shown_frame(&f(100.0, 80.0, 800.0, 600.0), &f(110.0, 80.0, 800.0, 600.0), &[]));
}
