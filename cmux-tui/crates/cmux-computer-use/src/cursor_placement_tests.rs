use super::*;

#[derive(Clone)]
struct Win {
    id: u32,
    pid: i32,
    layer: i64,
    frame: Rect,
    alpha: f64,
}

impl StackedWindow for Win {
    fn id(&self) -> u32 {
        self.id
    }
    fn pid(&self) -> i32 {
        self.pid
    }
    fn layer(&self) -> i64 {
        self.layer
    }
    fn frame(&self) -> Rect {
        self.frame
    }
    fn alpha(&self) -> f64 {
        self.alpha
    }
}

fn win(id: u32, pid: i32, layer: i64, x: f64, y: f64, width: f64, height: f64) -> Win {
    Win { id, pid, layer, frame: Rect { x, y, width, height }, alpha: 1.0 }
}

fn p(x: f64, y: f64) -> Point {
    Point { x, y }
}

const OWN: i32 = 999;
const RESTING: bool = false;
const GLIDING: bool = true;

#[test]
fn cursor_hides_under_two_stacked_foreground_apps_and_resolves_window_at() {
    let own = win(30, OWN, 0, 0.0, 0.0, 24.0, 24.0);
    let app2 = win(11, 101, 0, 750.0, 50.0, 200.0, 500.0);
    let cmux = win(10, 100, 0, 0.0, 0.0, 800.0, 600.0);
    let target = win(20, 200, 0, 100.0, 100.0, 900.0, 400.0);
    let stacked = vec![own, app2, cmux, target];

    for gliding in [RESTING, GLIDING] {
        assert_eq!(
            placement_for(p(850.0, 200.0), Some(20), &stacked, OWN, gliding),
            Placement::Hidden
        );
        assert_eq!(
            placement_for(p(970.0, 200.0), Some(20), &stacked, OWN, gliding),
            Placement::AboveWindow { window_id: 20, level: 0 }
        );
    }
    assert_eq!(window_at(p(850.0, 200.0), &stacked, OWN), Some(11));
    assert_eq!(window_at(p(970.0, 200.0), &stacked, OWN), Some(20));
}

#[test]
fn cursor_is_hidden_when_target_window_is_behind_cmux_or_offscreen() {
    let cmux = win(10, 100, 0, 0.0, 0.0, 800.0, 600.0);
    let calc = win(20, 200, 0, 100.0, 100.0, 900.0, 400.0);
    let own = win(30, OWN, 0, 0.0, 0.0, 24.0, 24.0);
    let stack = vec![own, cmux, calc];

    // Covered by cmux in front.
    assert_eq!(placement_for(p(300.0, 200.0), Some(20), &stack, OWN, RESTING), Placement::Hidden);
    // Peeking out to the right of cmux: right above calc.
    assert_eq!(
        placement_for(p(850.0, 200.0), Some(20), &stack, OWN, RESTING),
        Placement::AboveWindow { window_id: 20, level: 0 }
    );
    // The overlay's own panel occludes nothing.
    assert_eq!(
        placement_for(p(10.0, 10.0), Some(10), &stack, OWN, RESTING),
        Placement::AboveWindow { window_id: 10, level: 0 }
    );
    // Target not on screen (minimized, hidden, another Space).
    assert_eq!(placement_for(p(300.0, 200.0), Some(99), &stack, OWN, GLIDING), Placement::Hidden);
    // No target window (Show Cursor spotlight): floats on top.
    assert_eq!(placement_for(p(300.0, 200.0), None, &stack, OWN, RESTING), Placement::AlwaysOnTop);
}

#[test]
fn a_resting_cursor_never_follows_an_old_tip_outside_the_target_window() {
    let mut target = win(20, 200, 0, -200.0, 100.0, 300.0, 200.0);
    let tip = p(-100.0, 150.0);
    let placement = |w: &Win| placement_for(tip, Some(20), std::slice::from_ref(w), OWN, RESTING);
    assert_eq!(placement(&target), Placement::AboveWindow { window_id: 20, level: 0 });
    target.frame.x = 200.0;
    assert_eq!(placement(&target), Placement::Hidden, "window moved");
    target.frame.x = -200.0;
    target.frame.width = 100.0;
    assert_eq!(placement(&target), Placement::Hidden, "right edge is exclusive");
    target.frame.width = 300.0;
    target.frame.height = 50.0;
    assert_eq!(placement(&target), Placement::Hidden, "bottom edge is exclusive");
    target.frame.height = 200.0;
    target.alpha = 0.0;
    assert_eq!(placement(&target), Placement::Hidden, "transparent window");
    target.alpha = 1.0;
    target.frame.width = 1.0;
    assert_eq!(placement(&target), Placement::Hidden, "collapsed window");
}

/// #84379: a cursor's first show starts at the person's pointer (usually
/// outside the window the agent acts in) and glides in. Every glide frame
/// outside the target was hidden, so the cursor popped in only at the end of
/// its glide, or not at all when the glide stayed outside the window.
#[test]
fn a_gliding_cursor_shows_above_its_target_before_it_enters_the_window() {
    let target = win(20, 200, 0, 400.0, 100.0, 600.0, 400.0);
    let stack = vec![target];
    // The person's pointer, left of the window: the glide's first frame.
    assert_eq!(
        placement_for(p(150.0, 300.0), Some(20), &stack, OWN, GLIDING),
        Placement::AboveWindow { window_id: 20, level: 0 }
    );
    // Halfway, still outside.
    assert_eq!(
        placement_for(p(300.0, 280.0), Some(20), &stack, OWN, GLIDING),
        Placement::AboveWindow { window_id: 20, level: 0 }
    );
    // At rest at the same point outside, it hides.
    assert_eq!(placement_for(p(300.0, 280.0), Some(20), &stack, OWN, RESTING), Placement::Hidden);
}

#[test]
fn a_gliding_cursor_still_hides_behind_another_app_in_front() {
    let cmux = win(10, 100, 0, 0.0, 0.0, 380.0, 600.0);
    let target = win(20, 200, 0, 400.0, 100.0, 600.0, 400.0);
    let stack = vec![cmux, target];
    assert_eq!(placement_for(p(150.0, 300.0), Some(20), &stack, OWN, GLIDING), Placement::Hidden);
    assert_eq!(
        placement_for(p(390.0, 300.0), Some(20), &stack, OWN, GLIDING),
        Placement::AboveWindow { window_id: 20, level: 0 }
    );
}

/// #84379: the agent choosing in its app's open menu (or popup) acts in a
/// window of the target app at the menu layer, in front of the target and
/// often beyond its bounds. The cursor shows above that menu instead of
/// hiding as if another app covered it.
#[test]
fn a_cursor_in_its_apps_menu_shows_above_the_menu() {
    let target = win(20, 200, 0, 400.0, 100.0, 600.0, 400.0);
    // A popup menu of the same app reaching below the window's bottom edge.
    let menu = win(21, 200, 101, 450.0, 120.0, 220.0, 500.0);
    let stack = vec![menu, target];
    for gliding in [RESTING, GLIDING] {
        // On a menu item inside the window's bounds.
        assert_eq!(
            placement_for(p(500.0, 300.0), Some(20), &stack, OWN, gliding),
            Placement::AboveWindow { window_id: 21, level: 101 }
        );
        // On a menu item below the window.
        assert_eq!(
            placement_for(p(500.0, 560.0), Some(20), &stack, OWN, gliding),
            Placement::AboveWindow { window_id: 21, level: 101 }
        );
    }
    // Off the menu, inside the window: right above the target.
    assert_eq!(
        placement_for(p(800.0, 300.0), Some(20), &stack, OWN, RESTING),
        Placement::AboveWindow { window_id: 20, level: 0 }
    );
}

#[test]
fn another_window_of_the_same_app_in_front_still_covers_the_cursor() {
    let front_document = win(22, 200, 0, 300.0, 50.0, 300.0, 300.0);
    let target = win(20, 200, 0, 400.0, 100.0, 600.0, 400.0);
    let stack = vec![front_document, target];
    assert_eq!(placement_for(p(500.0, 200.0), Some(20), &stack, OWN, RESTING), Placement::Hidden);
}
