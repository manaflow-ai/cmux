use super::*;

fn ids(of: &[&str]) -> Vec<String> {
    of.iter().map(|id| id.to_string()).collect()
}

#[test]
fn tear_off_is_past_any_side() {
    assert!(!past_tear_off(0.0, 0.0, 200.0, 30.0, 20.0));
    assert!(!past_tear_off(-20.0, 50.0, 200.0, 30.0, 20.0));
    assert!(past_tear_off(100.0, -21.0, 200.0, 30.0, 20.0));
    assert!(past_tear_off(100.0, 51.0, 200.0, 30.0, 20.0));
    assert!(past_tear_off(-21.0, 10.0, 200.0, 30.0, 20.0));
    assert!(past_tear_off(221.0, 10.0, 200.0, 30.0, 20.0));
}

#[test]
fn trailing_limit_pinned_stays_unpinned_follows_the_viewport() {
    assert_eq!(trailing_limit(true, 100.0, 400.0), 100.0);
    assert_eq!(trailing_limit(false, 100.0, 400.0), 400.0);
    assert_eq!(trailing_limit(false, 500.0, 400.0), 500.0);
}

#[test]
fn held_index_waits_for_the_threshold_of_the_passed_tab() {
    let widths = [100.0, 200.0, 100.0];
    let threshold = |w: f64| 16.0 * w / 200.0;
    // Moving right from 0 to 2: the tab passed is the one at index 1 (200 wide): threshold 16.
    assert_eq!(held_index(2, 0, false, &widths, 100.0, 15.0, 0.0, threshold), 0);
    assert_eq!(held_index(2, 0, false, &widths, 100.0, 17.0, 0.0, threshold), 2);
    // Moving left from 2 to 0: the passed tab is at 0 (100 wide): threshold 8.
    assert_eq!(held_index(0, 2, false, &widths, 100.0, 8.0, 0.0, threshold), 2);
    assert_eq!(held_index(0, 2, false, &widths, 100.0, 9.0, 0.0, threshold), 0);
}

#[test]
fn held_index_is_not_held_for_a_group_change_no_move_or_no_others() {
    let threshold = |_: f64| 1000.0;
    assert_eq!(held_index(2, 0, true, &[1.0, 1.0], 1.0, 0.0, 0.0, threshold), 2);
    assert_eq!(held_index(1, 1, false, &[1.0, 1.0], 1.0, 0.0, 0.0, threshold), 1);
    assert_eq!(held_index(1, 0, false, &[], 1.0, 0.0, 0.0, threshold), 1);
    // An index past the others clamps to the last one.
    assert_eq!(held_index(9, 0, false, &[50.0], 1.0, 0.0, 0.0, |w| w), 0);
}

#[test]
fn autoscroll_speed_in_each_fade() {
    // Strip 300 wide, no pinned band, 40 fades, gain 0.5.
    assert_eq!(autoscroll_speed(150.0, 0.0, 40.0, 300.0, 0.5), 0.0);
    assert_eq!(autoscroll_speed(10.0, 0.0, 40.0, 300.0, 0.5), -15.0);
    assert_eq!(autoscroll_speed(290.0, 0.0, 40.0, 300.0, 0.5), 15.0);
    // A pointer left of the pinned band reads as at its end.
    assert_eq!(autoscroll_speed(-50.0, 60.0, 40.0, 300.0, 0.5), -20.0);
}

#[test]
fn reordered_ids_moves_and_clamps() {
    let all = ids(&["a", "b", "c"]);
    assert_eq!(reordered_ids(&all, "a", 2), ids(&["b", "c", "a"]));
    assert_eq!(reordered_ids(&all, "c", 0), ids(&["c", "a", "b"]));
    assert_eq!(reordered_ids(&all, "b", 99), ids(&["a", "c", "b"]));
    assert_eq!(reordered_ids(&all, "b", -4), ids(&["b", "a", "c"]));
    assert_eq!(reordered_ids(&all, "z", 1), all);
}
