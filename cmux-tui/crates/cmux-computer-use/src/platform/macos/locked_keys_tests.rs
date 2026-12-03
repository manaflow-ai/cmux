use super::{ServerWindow, locked_keys_reach_target as reach};

fn w(id: u32, layer: i64, on_screen: bool, alpha: f64) -> ServerWindow {
    ServerWindow { id, layer, on_screen, alpha }
}

#[test]
fn locked_keys_reach_only_the_apps_one_visible_window() {
    assert!(reach(38, &[w(38, 0, true, 1.0)]));
    // An off-screen window, a menu-bar extra and a clear window do not count.
    assert!(reach(
        38,
        &[w(38, 0, true, 1.0), w(39, 0, false, 1.0), w(40, 25, true, 1.0), w(41, 0, true, 0.0)]
    ));
    // A second window, a sheet or a floating panel could hold the keys.
    assert!(!reach(38, &[w(38, 0, true, 1.0), w(39, 0, true, 1.0)]));
    assert!(!reach(38, &[w(38, 0, true, 1.0), w(42, 3, true, 1.0)]));
    // The target itself not visible, or not a normal window.
    assert!(!reach(38, &[w(38, 0, false, 1.0)]));
    assert!(!reach(38, &[w(38, 3, true, 1.0)]));
    assert!(!reach(38, &[]));
}

/// Leo, on a locked Mac: "CAN'T WE DO SOMETHING?" A press on a locked
/// screen names its window whatever the front-app readings say (cmux-ci step
/// bbc84147: unaddressed, the locked click moved no caret); unlocked, the
/// readings decide as before.
#[test]
fn a_locked_press_names_its_window() {
    use super::super::roles::{Aiming, press_aiming};
    use super::press_aiming_now;
    for (a, k) in [(Some(5), Some(5)), (Some(9), Some(9)), (Some(9), Some(5)), (None, None)] {
        assert_eq!(press_aiming_now(true, a, k, 5), Aiming::Addressed, "{a:?} {k:?}");
        assert_eq!(press_aiming_now(false, a, k, 5), press_aiming(a, k, 5), "{a:?} {k:?}");
    }
}
