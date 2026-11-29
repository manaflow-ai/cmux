use super::*;

#[test]
fn a_mouse_notch_up_is_one_step_up_in_x_sign() {
    let mut w = WheelSteps::default();
    // AppKit: positive deltaY = content moves down = scrolled up = X button 4 (negative).
    assert_eq!(w.add(0, 100, false), (0, -1));
    assert_eq!(w.add(0, -300, false), (0, 3));
    assert_eq!(w.add(100, 0, false), (-1, 0), "positive dx scrolls left (button 6)");
}

#[test]
fn trackpad_points_are_not_wheel_clicks() {
    let mut w = WheelSteps::default();
    // A 100-point swipe down (content up): 4 steps, where each point used to be a click (100).
    assert_eq!(w.add(0, -10_000, true), (0, 4));
}

#[test]
fn a_slow_swipe_carries_its_remainder() {
    let mut w = WheelSteps::default();
    let mut total = 0;
    for _ in 0..50 {
        total += w.add(0, -100, true).1; // one point per event
    }
    assert_eq!(total, 2, "50 points at one point an event still scroll two steps");
}

#[test]
fn switching_device_drops_the_rest() {
    let mut w = WheelSteps::default();
    assert_eq!(w.add(0, -2400, true), (0, 0));
    assert_eq!(w.add(0, -100, false), (0, 1), "a notch after a swipe is exactly one step");
}

#[test]
fn one_event_is_capped() {
    let mut w = WheelSteps::default();
    assert_eq!(w.add(i32::MAX, i32::MIN, false), (-MAX_STEPS, MAX_STEPS));
}

#[test]
fn windows_units_keep_the_wheel_sign_and_send_fractions() {
    let mut w = WheelSteps::default();
    assert_eq!(w.windows_units(0, 100, false), (0, 120), "a notch up is +WHEEL_DELTA");
    let mut w = WheelSteps::default();
    // 10 points of a swipe: 0.4 of a notch, sent at once as 48 units.
    assert_eq!(w.windows_units(0, 1000, true), (0, 48));
    assert_eq!(w.windows_units(100, 0, false).0, -120, "precise to line drops the rest");
    let mut w = WheelSteps::default();
    assert_eq!(
        w.windows_units(100, 0, false),
        (-120, 0),
        "content right = scroll left = negative HWHEEL"
    );
}
