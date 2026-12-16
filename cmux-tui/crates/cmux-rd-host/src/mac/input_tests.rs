use super::*;

#[test]
fn a_window_session_routes_to_its_owner_and_a_display_session_to_the_hid_tap() {
    assert_eq!(route_for(Some(42), Some(501)), Route::Window { pid: 501, window: 42 });
    assert_eq!(route_for(None, None), Route::Hid);
    assert_eq!(route_for(None, Some(501)), Route::Hid);
    // No owner known (the window is closing): the route it had before window routing.
    assert_eq!(route_for(Some(42), None), Route::Hid);
    assert_eq!(route_for(Some(42), Some(0)), Route::Hid);
    assert_eq!(route_for(Some(42), Some(-1)), Route::Hid);
}

#[test]
fn moves_and_scrolls_are_always_addressed_buttons_only_in_the_front_app() {
    assert!(addressed(event_type::MOUSE_MOVED, false));
    assert!(addressed(SCROLL_WHEEL, false));
    for kind in [
        event_type::LEFT_MOUSE_DOWN,
        event_type::LEFT_MOUSE_UP,
        event_type::LEFT_MOUSE_DRAGGED,
        event_type::RIGHT_MOUSE_DOWN,
        event_type::RIGHT_MOUSE_UP,
        event_type::OTHER_MOUSE_DOWN,
        event_type::OTHER_MOUSE_DRAGGED,
    ] {
        // A press addressed to a background app's window orders that window front.
        assert!(!addressed(kind, false), "kind {kind} in a background app");
        assert!(addressed(kind, true), "kind {kind} in the front app");
    }
}

#[test]
fn a_point_maps_into_the_window_it_is_in_and_follows_a_move() {
    let at = Bounds { x: 100.0, y: 50.0, width: 640.0, height: 400.0 };
    assert_eq!(window_point(CGPoint::new(100.0, 50.0), at), CGPoint::new(0.0, 0.0));
    assert_eq!(window_point(CGPoint::new(420.5, 250.0), at), CGPoint::new(320.5, 200.0));
    // The window moved (same size): the same stream pixel is the same point inside it.
    let moved = Bounds { x: -300.0, y: 900.0, ..at };
    assert_eq!(window_point(CGPoint::new(20.5, 1100.0), moved), CGPoint::new(320.5, 200.0));
}
