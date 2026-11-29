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
