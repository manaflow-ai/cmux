use super::*;

fn rect(x: f64, y: f64, width: f64, height: f64) -> Rect {
    Rect { x, y, width, height, ..Default::default() }
}

#[test]
fn probe_card_is_the_head_row_of_a_workspace_card() {
    let card = rect(8.0, 100.0, 200.0, 90.0);
    assert_eq!(probe_card(card, Some(30.0)), rect(8.0, 100.0, 200.0, 30.0));
    assert_eq!(probe_card(card, Some(120.0)), card);
    assert_eq!(probe_card(card, None), card);
}

#[test]
fn moving_up_keeps_its_direction_without_a_vertical_move() {
    assert!(moving_up(10.0, 20.0, false));
    assert!(!moving_up(30.0, 20.0, true));
    assert!(moving_up(20.0, 20.0, true));
    assert!(!moving_up(20.0, 20.0, false));
}

#[test]
fn probe_points_lead_with_the_edge_the_drag_moves_toward() {
    let card = rect(0.0, 100.0, 200.0, 30.0);
    assert_eq!(probe_points(card, true), (100.0, 115.0));
    assert_eq!(probe_points(card, false), (130.0, 115.0));
}

#[test]
fn probe_edge_names_the_point_that_decided() {
    assert_eq!(probe_edge(true, true, 115.0, 100.0), ("centre", 115.0));
    assert_eq!(probe_edge(false, true, 115.0, 100.0), ("top", 100.0));
    assert_eq!(probe_edge(false, false, 115.0, 130.0), ("bottom", 130.0));
}

#[test]
fn row_fraction_is_zero_for_an_empty_row() {
    assert_eq!(row_fraction(115.0, 100.0, 30.0), 0.5);
    assert_eq!(row_fraction(115.0, 100.0, 0.0), 0.0);
}

#[test]
fn doc_card_y_uses_the_rest_centre_for_a_morphing_card() {
    // Grab 20 down a 40-high lifted card whose rest row is 30: the rest top is 15 above the pointer.
    assert_eq!(doc_card_y(true, 200.0, 20.0, 30.0, 40.0, 999.0), 200.0);
    // A zero-high lift divides by one, not zero.
    assert_eq!(doc_card_y(true, 200.0, 10.0, 30.0, 0.0, 999.0), -85.0);
    assert_eq!(doc_card_y(false, 200.0, 20.0, 30.0, 40.0, 123.0), 123.0);
}

#[test]
fn over_home_is_top_inclusive_bottom_exclusive() {
    let rest = rect(0.0, 100.0, 200.0, 30.0);
    assert!(over_home(100.0, rest));
    assert!(over_home(129.9, rest));
    assert!(!over_home(130.0, rest));
    assert!(!over_home(99.9, rest));
}

#[test]
fn a_refused_place_keeps_the_last_open_gap() {
    assert!(keeps_last_gap(false, true, true));
    assert!(!keeps_last_gap(true, true, true));
    assert!(!keeps_last_gap(false, false, true));
    assert!(!keeps_last_gap(false, true, false));
}

#[test]
fn rest_frame_lifts_a_grouped_row_at_the_inset() {
    assert_eq!(rest_frame(rect(28.0, 50.0, 180.0, 30.0), 8.0), rect(8.0, 50.0, 200.0, 30.0));
    assert_eq!(rest_frame(rect(4.0, 50.0, 180.0, 30.0), 8.0), rect(4.0, 50.0, 180.0, 30.0));
}

#[test]
fn only_one_unstacked_row_morphs_and_a_stack_badges_what_it_hides() {
    assert!(morphs(1, false));
    assert!(!morphs(1, true));
    assert!(!morphs(3, false));
    assert_eq!(lift_count(true, 3, 3), 1);
    assert_eq!(lift_count(true, 3, 5), 5);
    assert_eq!(lift_count(false, 0, 4), 4);
}

#[test]
fn morph_step_scales_the_grab_point_and_steps_into_a_group() {
    let old = rect(8.0, 90.0, 200.0, 30.0);
    // To a 100x60 block slot: the grab point scales, the card follows the pointer on x.
    let step =
        morph_step(old, rect(0.0, 0.0, 100.0, 60.0), false, None, 8.0, 50.0, 100.0, 40.0, 10.0)
            .unwrap();
    assert_eq!(
        step,
        MorphStep {
            // struct-literal-ok: the expected step names every field it asserts
            frame: rect(30.0, 80.0, 100.0, 60.0),
            grab_offset_x: 20.0,
            grab_offset_y: 20.0
        }
    );
    // Back to its row, into a group one step in: x locks to the inset plus the step.
    let step = morph_step(
        old,
        rect(8.0, 0.0, 200.0, 30.0),
        true,
        Some(20.0),
        8.0,
        50.0,
        100.0,
        40.0,
        10.0,
    )
    .unwrap();
    assert_eq!(step.frame, rect(28.0, 90.0, 180.0, 30.0));
    assert_eq!((step.grab_offset_x, step.grab_offset_y), (36.0, 10.0));
    // Already that shape: nothing to do.
    assert_eq!(
        morph_step(old, rect(8.0, 0.0, 200.0, 30.0), true, None, 8.0, 50.0, 100.0, 40.0, 10.0),
        None
    );
    // A slot of the same size off the row's x is not a morph either (x is the pointer's there).
    assert_eq!(
        morph_step(old, rect(90.0, 0.0, 200.0, 30.0), false, None, 8.0, 50.0, 100.0, 40.0, 10.0),
        None
    );
    // A zero-sized old card keeps the grab point.
    let step = morph_step(
        rect(0.0, 0.0, 0.0, 0.0),
        rect(0.0, 0.0, 10.0, 10.0),
        false,
        None,
        0.0,
        5.0,
        5.0,
        3.0,
        4.0,
    )
    .unwrap();
    assert_eq!((step.grab_offset_x, step.grab_offset_y), (3.0, 4.0));
}

#[test]
fn under_card_needs_more_than_two_points_of_overlap() {
    let cards = [rect(0.0, 100.0, 200.0, 30.0)];
    assert!(is_under_card(rect(0.0, 127.0, 200.0, 30.0), &cards));
    assert!(!is_under_card(rect(0.0, 128.0, 200.0, 30.0), &cards));
    // Touching on x only is no intersection.
    assert!(!is_under_card(rect(200.0, 100.0, 50.0, 30.0), &cards));
    assert!(!is_under_card(rect(0.0, 100.0, 200.0, 30.0), &[]));
}

#[test]
fn look_rows_join_the_viewed_rows_and_the_realized_band() {
    let tops = [0.0, 30.0, 60.0, 90.0, 120.0];
    // The band from 45 reaches back to the row starting at 30, up to before 100.
    assert_eq!(look_rows(&[4, 0], &tops, Some((45.0, 100.0))), vec![0, 1, 2, 3, 4]);
    assert_eq!(look_rows(&[4], &tops, Some((60.0, 61.0))), vec![2, 4]);
    // A band above the first row starts at row 0.
    assert_eq!(look_rows(&[], &tops, Some((-50.0, 10.0))), vec![0]);
    assert_eq!(look_rows(&[3, 1, 3], &tops, None), vec![1, 3]);
    assert_eq!(look_rows(&[], &[], Some((0.0, 100.0))), Vec::<usize>::new());
}

#[test]
fn same_frame_is_within_half_a_point() {
    let frame = rect(10.0, 20.0, 100.0, 30.0);
    assert!(is_same_frame(frame, rect(10.5, 19.5, 100.5, 29.5)));
    assert!(!is_same_frame(frame, rect(10.6, 20.0, 100.0, 30.0)));
}
