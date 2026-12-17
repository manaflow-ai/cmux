//! Window, pointer and scroll policy, ported case by case from the Swift tests
//! (ThinScrollerTrackTests, FirstClickPolicyTests, SideStepPlacementTests,
//! RestoredWindowPlacementTests, UnparkedFramesTests, WindowListTitleTests, LaunchDisplayTests'
//! ownerScreen), plus golden cases citing the Swift source for the rest.

use cmux_design_core::ffi::*;
use cmux_design_core::ops::{OpError, call};
use cmux_design_core::window::policy::first_click::{FirstClickFacts, takes_first_click};
use cmux_design_core::window::policy::hover_reveal::{HoverReveal, HoverRevealEvent, focus_route};
use cmux_design_core::window::policy::placement::{
    Screen, ToastView, can_grab_title_bar, is_park_display, list_title, owner_screen,
    restored_frame, side_step, toast_avoidance_floor, unparked_frames,
};
use cmux_design_core::window::policy::pointer::{HoverCheck, HoverFacts, hover_check};
use cmux_design_core::window::policy::scroll::{
    EDGE_BOTTOM, EDGE_TOP, EdgeInsets, Elasticity, Fractions, PageEvent, PageLoop, Part, Press,
    ProximityEffect, ProximityEvent, Track, alphas, axis_position, ease, edge_update_is_full,
    fade_fractions, fit_elasticity, hidden_edges, hidden_edges_in_clip, locations, origin_ends,
    page_delta, page_tick, press, proximity, renders_top_down, scroll_to,
};
use cmux_design_core::window::policy::{self, OPS};
use cmux_design_core::window::{EventKind, Point, Rect};
use serde_json::json;

fn r(x: f64, y: f64, w: f64, h: f64) -> Rect {
    Rect::new(x, y, w, h)
}

// MARK: ThinScrollerTrackTests

/// A 200 pt slot from 0 with a 50 pt knob at 30.
const TRACK: Track =
    Track { slot_start: 0.0, slot_length: 200.0, knob_start: 30.0, knob_length: 50.0 };

#[test]
fn a_press_lands_before_on_or_after_the_knob_half_open() {
    assert_eq!(TRACK.part(29.9), Part::Before);
    assert_eq!(TRACK.part(30.0), Part::Knob);
    assert_eq!(TRACK.part(79.9), Part::Knob);
    assert_eq!(TRACK.part(80.0), Part::After);
}

#[test]
fn the_value_puts_the_knob_start_where_the_drag_takes_it() {
    assert_eq!(TRACK.travel(), 150.0);
    assert_eq!(TRACK.value_at_knob_start(0.0), 0.0);
    assert_eq!(TRACK.value_at_knob_start(75.0), 0.5);
    assert_eq!(TRACK.value_at_knob_start(150.0), 1.0);
    assert_eq!(TRACK.value_at_knob_start(-40.0), 0.0);
    assert_eq!(TRACK.value_at_knob_start(400.0), 1.0);
}

#[test]
fn a_jump_centers_the_knob_on_the_press() {
    assert_eq!(TRACK.value_centered_at(100.0), 0.5);
    assert_eq!(TRACK.value_centered_at(5.0), 0.0);
}

#[test]
fn a_knob_as_long_as_the_slot_has_no_travel() {
    let full = Track { slot_start: 0.0, slot_length: 100.0, knob_start: 0.0, knob_length: 100.0 };
    assert_eq!(full.value_at_knob_start(30.0), 0.0);
}

// MARK: FirstClickPolicyTests

/// A press in an unfocused main window (`mainWindow()`: titled, resizable) with no key window;
/// `main` defaults to the window.
fn first_click() -> FirstClickFacts {
    FirstClickFacts {
        app_is_active: true,
        can_become_key: true,
        has_main_window: true,
        main_is_window: true,
        ..FirstClickFacts::default()
    }
}

/// The window's own page (a borderless child window) holds the key.
fn own_page(f: FirstClickFacts) -> FirstClickFacts {
    FirstClickFacts { has_key_window: true, key_descends_from_window: true, ..f }
}

/// A free (parentless) panel holds the key.
fn free_panel(f: FirstClickFacts) -> FirstClickFacts {
    FirstClickFacts { has_key_window: true, key_is_panel: true, key_is_top: true, ..f }
}

#[test]
fn a_press_acts_while_the_windows_own_page_holds_the_key() {
    for event_type in
        [EventKind::LeftMouseDown, EventKind::RightMouseDown, EventKind::OtherMouseDown]
    {
        assert!(
            takes_first_click(&own_page(FirstClickFacts { event_type, ..first_click() })),
            "{event_type:?}"
        );
    }
}

#[test]
fn a_press_acts_while_a_page_inside_a_child_panel_holds_the_key() {
    // The page's parents run through the panel to the window.
    assert!(takes_first_click(&own_page(first_click())));
}

#[test]
fn a_press_acts_while_a_free_panel_or_no_window_holds_the_key() {
    assert!(takes_first_click(&free_panel(first_click())));
    assert!(takes_first_click(&first_click()));
    assert!(takes_first_click(&FirstClickFacts {
        has_main_window: false,
        main_is_window: false,
        ..first_click()
    }));
}

#[test]
fn a_press_in_a_window_behind_another_app_only_brings_it_forward() {
    let inactive = FirstClickFacts { app_is_active: false, ..first_click() };
    assert!(!takes_first_click(&own_page(inactive)));
    assert!(!takes_first_click(&inactive));
}

#[test]
fn a_press_in_a_window_behind_another_main_window_only_brings_it_forward() {
    let behind = FirstClickFacts { main_is_window: false, ..first_click() };
    // The other main window holds the key.
    assert!(!takes_first_click(&FirstClickFacts {
        has_key_window: true,
        key_is_top: true,
        ..behind
    }));
    // That window's own page, or its child panel.
    assert!(!takes_first_click(&FirstClickFacts { has_key_window: true, ..behind }));
    assert!(!takes_first_click(&FirstClickFacts {
        has_key_window: true,
        key_is_panel: true,
        ..behind
    }));
    // A free panel or no window holds the key, but the other window is the main one.
    assert!(!takes_first_click(&free_panel(behind)));
    assert!(!takes_first_click(&behind));
}

#[test]
fn a_sheet_or_a_modal_session_keeps_the_keys() {
    let modal = FirstClickFacts { app_is_modal: true, ..first_click() };
    assert!(!takes_first_click(&own_page(modal)));
    assert!(!takes_first_click(&modal));
}

#[test]
fn a_window_under_a_sheet_keeps_the_keys() {
    assert!(takes_first_click(&own_page(first_click())));
    let sheeted = FirstClickFacts { has_attached_sheet: true, ..first_click() };
    assert!(!takes_first_click(&own_page(sheeted)));
    // The sheet holds the key: a titled panel whose sheetParent is the window.
    assert!(!takes_first_click(&FirstClickFacts {
        has_key_window: true,
        key_is_sheet: true,
        key_is_panel: true,
        key_is_top: true,
        ..sheeted
    }));
    assert!(!takes_first_click(&sheeted));
}

#[test]
fn a_sheet_on_another_window_keeps_the_keys() {
    let sheet = free_panel(first_click());
    assert!(takes_first_click(&sheet));
    let on_owner = FirstClickFacts { key_is_sheet: true, ..sheet };
    assert!(!takes_first_click(&on_owner));
    assert!(!takes_first_click(&FirstClickFacts {
        has_main_window: false,
        main_is_window: false,
        ..on_owner
    }));
}

#[test]
fn a_command_press_acts_over_the_windows_own_page_only() {
    let command = FirstClickFacts { command: true, ..first_click() };
    assert!(takes_first_click(&own_page(command)));
    assert!(!takes_first_click(&free_panel(command)));
    assert!(!takes_first_click(&command));
}

#[test]
fn other_events_keep_appkits_rule() {
    for event_type in
        [EventKind::LeftMouseUp, EventKind::LeftMouseDragged, EventKind::Pressure, EventKind::Other]
    {
        assert!(
            !takes_first_click(&own_page(FirstClickFacts { event_type, ..first_click() })),
            "{event_type:?}"
        );
    }
}

#[test]
fn a_window_that_cannot_become_key_keeps_appkits_rule() {
    assert!(!takes_first_click(&FirstClickFacts { can_become_key: false, ..first_click() }));
}

#[test]
fn first_click_reaches_the_json_op() {
    let reply = call(
        "window.firstClick",
        &json!({"eventType": "leftMouseDown", "appIsActive": true, "canBecomeKey": true}),
    );
    assert_eq!(reply.unwrap(), json!(true));
}

// MARK: SideStepPlacementTests

const SIDE_VISIBLE: Rect = Rect::new(0.0, 0.0, 1440.0, 875.0);

fn tool_window(x: f64) -> Rect {
    r(x, 200.0, 600.0, 500.0)
}

#[test]
fn a_window_covering_none_of_the_pane_stays_put() {
    assert_eq!(side_step(&tool_window(0.0), &r(600.0, 0.0, 840.0, 875.0), &SIDE_VISIBLE), None);
    assert_eq!(side_step(&tool_window(0.0), &r(0.0, 0.0, 1440.0, 150.0), &SIDE_VISIBLE), None);
}

#[test]
fn it_clears_the_pane_on_the_left_when_that_is_the_smaller_move() {
    let pane = r(720.0, 0.0, 720.0, 875.0);
    assert_eq!(
        side_step(&tool_window(220.0), &pane, &SIDE_VISIBLE),
        Some(Point { x: 120.0, y: 200.0 })
    );
}

#[test]
fn it_clears_the_pane_on_the_right_when_that_is_the_smaller_move() {
    let pane = r(0.0, 0.0, 700.0, 875.0);
    assert_eq!(
        side_step(&tool_window(500.0), &pane, &SIDE_VISIBLE),
        Some(Point { x: 700.0, y: 200.0 })
    );
}

#[test]
fn when_it_cannot_clear_the_pane_it_takes_the_side_leaving_more_uncovered() {
    let pane = r(200.0, 0.0, 1000.0, 875.0);
    assert_eq!(
        side_step(&tool_window(420.0), &pane, &SIDE_VISIBLE),
        Some(Point { x: 840.0, y: 200.0 })
    );
}

#[test]
fn the_move_stays_inside_the_visible_frame() {
    let pane = r(700.0, 0.0, 400.0, 875.0);
    assert_eq!(
        side_step(&tool_window(800.0), &pane, &SIDE_VISIBLE),
        Some(Point { x: 100.0, y: 200.0 })
    );
    let screen = r(1440.0, 0.0, 1920.0, 1055.0);
    let on_second =
        side_step(&r(1500.0, 200.0, 600.0, 500.0), &r(1440.0, 0.0, 1000.0, 1055.0), &screen);
    assert_eq!(on_second, Some(Point { x: 2440.0, y: 200.0 }));
}

// MARK: RestoredWindowPlacementTests

fn built_in() -> Screen {
    Screen { id: Some("built-in".into()), visible: r(0.0, 0.0, 1440.0, 875.0) }
}

fn external() -> Screen {
    Screen { id: Some("external".into()), visible: r(1440.0, 0.0, 1920.0, 1055.0) }
}

#[test]
fn a_frame_on_its_connected_display_comes_back_exactly() {
    let frame = r(1600.0, 120.0, 1100.0, 720.0);
    assert_eq!(restored_frame(&frame, Some("external"), &[built_in(), external()]), frame);
}

#[test]
fn a_frame_spanning_two_connected_displays_stays_where_it_was() {
    let frame = r(1000.0, 100.0, 1100.0, 700.0);
    assert_eq!(restored_frame(&frame, Some("built-in"), &[built_in(), external()]), frame);
}

#[test]
fn a_record_with_no_display_keeps_a_grabbable_frame() {
    let frame = r(100.0, 100.0, 800.0, 600.0);
    assert_eq!(restored_frame(&frame, None, &[built_in()]), frame);
}

#[test]
fn a_window_whose_display_is_gone_moves_wholly_onto_a_connected_screen() {
    let placed = restored_frame(&r(1240.0, 100.0, 1100.0, 700.0), Some("external"), &[built_in()]);
    assert_eq!(placed, r(340.0, 100.0, 1100.0, 700.0));
    let v = built_in().visible;
    assert!(
        placed.min_x() >= v.min_x()
            && placed.max_x() <= v.max_x()
            && placed.min_y() >= v.min_y()
            && placed.max_y() <= v.max_y()
    );
}

#[test]
fn a_window_whose_display_is_gone_and_no_screen_shows_is_centered_on_the_main_screen() {
    let placed = restored_frame(&r(2000.0, 100.0, 1100.0, 700.0), Some("external"), &[built_in()]);
    assert_eq!(placed, r(170.0, 87.5, 1100.0, 700.0));
}

#[test]
fn a_window_larger_than_the_screen_it_lands_on_is_shrunk_to_fit() {
    let placed = restored_frame(&r(1440.0, 0.0, 1920.0, 1055.0), Some("external"), &[built_in()]);
    assert_eq!(placed, built_in().visible);
}

#[test]
fn a_window_whose_title_bar_is_off_screen_moves_back_on() {
    let placed = restored_frame(&r(200.0, 400.0, 800.0, 600.0), Some("built-in"), &[built_in()]);
    assert_eq!(placed, r(200.0, 275.0, 800.0, 600.0));
    assert!(can_grab_title_bar(&placed, &built_in().visible));
}

#[test]
fn a_window_with_only_a_sliver_on_screen_moves_wholly_on() {
    let placed = restored_frame(&r(-770.0, 100.0, 800.0, 600.0), Some("built-in"), &[built_in()]);
    assert_eq!(placed, r(0.0, 100.0, 800.0, 600.0));
}

#[test]
fn a_window_off_every_screen_is_centered_on_its_saved_display() {
    let placed = restored_frame(
        &r(-5000.0, 3000.0, 800.0, 600.0),
        Some("external"),
        &[built_in(), external()],
    );
    assert_eq!(placed, r(2000.0, 227.5, 800.0, 600.0));
}

#[test]
fn with_no_screen_the_frame_is_kept() {
    let frame = r(-5000.0, 3000.0, 800.0, 600.0);
    assert_eq!(restored_frame(&frame, Some("external"), &[]), frame);
}

// MARK: UnparkedFramesTests

const UNPARK_VISIBLE: Rect = Rect::new(0.0, 0.0, 1440.0, 875.0);
const PARKED: Rect = Rect::new(1440.0, -900.0, 1440.0, 900.0);

#[test]
fn a_parked_window_is_centered_on_the_persons_screen() {
    let frames = unparked_frames(&[r(1610.0, -810.0, 1100.0, 720.0)], &PARKED, &UNPARK_VISIBLE);
    assert_eq!(frames, vec![Some(r(170.0, 78.0, 1100.0, 720.0))]);
}

#[test]
fn parked_windows_cascade_and_others_stay() {
    let frames = unparked_frames(
        &[
            r(1610.0, -810.0, 1100.0, 720.0),
            r(100.0, 100.0, 500.0, 400.0),
            r(1840.0, -810.0, 640.0, 720.0),
        ],
        &PARKED,
        &UNPARK_VISIBLE,
    );
    assert_eq!(
        frames,
        vec![Some(r(170.0, 78.0, 1100.0, 720.0)), None, Some(r(424.0, 54.0, 640.0, 720.0))]
    );
}

#[test]
fn a_window_larger_than_the_screen_shrinks_to_fit() {
    let frames = unparked_frames(&[r(1440.0, -900.0, 1440.0, 900.0)], &PARKED, &UNPARK_VISIBLE);
    assert_eq!(frames, vec![Some(r(0.0, 0.0, 1440.0, 875.0))]);
}

#[test]
fn nothing_moves_when_the_test_screen_is_the_persons_screen() {
    let frames = unparked_frames(
        &[r(170.0, 78.0, 1100.0, 720.0)],
        &r(0.0, 0.0, 1440.0, 900.0),
        &UNPARK_VISIBLE,
    );
    assert_eq!(frames, vec![None]);
}

#[test]
fn only_the_park_display_is_parked() {
    assert!(is_park_display("cmux parked windows"));
    assert!(!is_park_display("Studio Display XDR"));
    assert!(!is_park_display("Built-in Retina Display"));
}

// MARK: WindowListTitleTests

#[test]
fn windows_on_different_spaces_have_distinct_titles() {
    let personal = list_title(Some("Personal"), Some("leo-workspace"), false, "cmux", "Incognito");
    let work = list_title(Some("Work"), Some("leo-workspace"), false, "cmux", "Incognito");
    assert_eq!(personal, "Personal — leo-workspace");
    assert_eq!(work, "Work — leo-workspace");
    assert_ne!(personal, work);
}

#[test]
fn connecting_windows_still_identify_their_space() {
    assert_eq!(list_title(Some("Personal"), None, false, "cmux", "Incognito"), "Personal");
    assert_eq!(list_title(None, Some("research"), false, "cmux", "Incognito"), "cmux — research");
}

#[test]
fn incognito_titles_identify_the_window_kind() {
    assert_eq!(
        list_title(Some("Private"), Some("research"), true, "cmux", "Incognito"),
        "Incognito — research"
    );
}

// MARK: LaunchDisplayTests (ownerScreen)

#[test]
fn owner_screen_prefers_the_parent_then_the_launch_then_main() {
    assert_eq!(owner_screen(None, Some(1), Some(0)), 1);
    assert_eq!(owner_screen(Some(0), Some(1), Some(0)), 0);
    assert_eq!(owner_screen(None, None, Some(2)), 2);
    assert_eq!(owner_screen(None, None, None), 0);
}

// MARK: Golden: CmuxToastAvoidance.floor

#[test]
fn toast_floor_rises_over_shown_avoiding_views_by_the_gap() {
    let bounds = r(0.0, 0.0, 900.0, 700.0);
    assert_eq!(toast_avoidance_floor(&bounds, None), 0.0);
    let child = |avoids: Rect, hidden: bool, alpha: f64| ToastView {
        hidden,
        alpha,
        avoids: Some(avoids),
        subviews: vec![],
    };
    let root = ToastView {
        subviews: vec![
            child(r(20.0, 600.0, 860.0, 90.0), false, 1.0),
            // Hidden, faded out, or beside the toast's width: none counts.
            child(r(0.0, 0.0, 900.0, 695.0), true, 1.0),
            child(r(0.0, 0.0, 900.0, 695.0), false, 0.01),
            child(r(900.0, 0.0, 100.0, 695.0), false, 1.0),
        ],
        ..ToastView::default()
    };
    // 690 + CmuxToastAvoidance.avoidanceGap 8.
    assert_eq!(toast_avoidance_floor(&bounds, Some(&root)), 698.0);
}

// MARK: Golden: ScrollEdges (ScrollEdgeFade.swift:14-45)

#[test]
fn scroll_edges_report_hidden_content_past_half_a_point() {
    let visible = r(0.0, 0.0, 100.0, 100.0);
    let document = r(0.0, 0.0, 100.0, 300.0);
    // Flipped: at the top, 200 below.
    assert_eq!(hidden_edges(&visible, &document, true), EDGE_BOTTOM);
    // Unflipped: the same origin is the bottom of the document.
    assert_eq!(hidden_edges(&visible, &document, false), EDGE_TOP);
    // ScrollEdgeFade.swift:14 slack 0.5: half a point counts as none; strictly past it counts.
    assert_eq!(hidden_edges(&r(0.0, 0.5, 100.0, 100.0), &document, true), EDGE_BOTTOM);
    assert_eq!(hidden_edges(&r(0.0, 0.6, 100.0, 100.0), &document, true), EDGE_TOP | EDGE_BOTTOM);
    assert_eq!(hidden_edges(&r(0.0, 199.5, 100.0, 100.0), &document, true), EDGE_TOP);
    // A document shorter than the view hides nothing.
    assert_eq!(hidden_edges(&visible, &r(0.0, 0.0, 100.0, 50.0), true), 0);
}

#[test]
fn scroll_edges_in_a_clip_drop_its_insets() {
    let insets = EdgeInsets { top: 20.0, left: 0.0, bottom: 10.0, right: 0.0 };
    let document = r(0.0, 0.0, 100.0, 300.0);
    // Flipped clip at y -20 (scrolled to the top under a 20 pt inset): visible y 0, height 70.
    assert_eq!(
        hidden_edges_in_clip(&r(0.0, -20.0, 100.0, 100.0), &insets, &document, true),
        EDGE_BOTTOM
    );
    assert_eq!(
        hidden_edges_in_clip(&r(0.0, 210.0, 100.0, 100.0), &insets, &document, true),
        EDGE_TOP
    );
}

// MARK: Golden: ScrollEdgeFadeView (ScrollEdgeFade.swift:103-200)

#[test]
fn ease_is_smoothstep_clamped() {
    // ScrollEdgeFade.swift:177 t * t * (3 - 2 * t).
    assert_eq!(ease(-1.0), 0.0);
    assert_eq!(ease(0.25), 0.15625);
    assert_eq!(ease(0.5), 0.5);
    assert_eq!(ease(2.0), 1.0);
}

#[test]
fn alphas_fade_each_hidden_edge_over_nine_stops() {
    assert_eq!(alphas(0), vec![1.0; 18]);
    let top = alphas(EDGE_TOP);
    assert_eq!(top.len(), 18);
    assert_eq!((top[0], top[4], top[8]), (0.0, 0.5, 1.0));
    assert!(top[9..].iter().all(|&a| a == 1.0));
    let bottom = alphas(EDGE_BOTTOM);
    assert!(bottom[..9].iter().all(|&a| a == 1.0));
    assert_eq!((bottom[9], bottom[13], bottom[17]), (1.0, 0.5, 0.0));
}

#[test]
fn fade_fractions_cap_each_band() {
    // Metrics compact: scrollEdgeFade 20, scrollEdgeFadeBottom 38; scrollFadeMaxFraction 0.4.
    assert_eq!(fade_fractions(100.0, 20.0, 38.0, 0.4), Fractions { top: 0.2, bottom: 0.38 });
    assert_eq!(fade_fractions(50.0, 20.0, 38.0, 0.4), Fractions { top: 0.4, bottom: 0.4 });
    // A zero height reads as 1.
    assert_eq!(fade_fractions(0.0, 20.0, 38.0, 0.4), Fractions { top: 0.4, bottom: 0.4 });
}

#[test]
fn locations_place_the_bands_and_the_top_clip() {
    let f = Fractions { top: 0.2, bottom: 0.38 };
    let stops = locations(100.0, f, 0.0, false);
    assert_eq!((stops[0], stops[8], stops[9]), (0.0, 0.2, 1.0 - 0.38));
    assert!((stops[17] - 1.0).abs() < 1e-12);
    let clipped = locations(100.0, f, 10.0, false);
    assert_eq!((clipped[0], clipped[8]), (0.1, 0.1 + 0.2));
    // A held top keeps every top stop at the clip.
    assert!(locations(100.0, f, 10.0, true)[..9].iter().all(|&s| s == 0.1));
    // The clip never eats into the bands: at most 1 - 0.2 - 0.38.
    assert_eq!(locations(100.0, f, 90.0, false)[0], 1.0 - 0.2 - 0.38);
}

#[test]
fn renders_top_down_is_the_parity_of_flipped_layers() {
    assert!(!renders_top_down(&[]));
    assert!(renders_top_down(&[true]));
    assert!(!renders_top_down(&[true, false, true]));
    assert_eq!(
        call("window.scrollRendersTopDown", &json!({"flipped": [true]})).unwrap(),
        json!({"rendersTopDown": true, "startY": 0.0})
    );
}

#[test]
fn an_edge_update_keeps_the_mask_only_when_its_geometry_holds() {
    let f = Fractions { top: 0.2, bottom: 0.38 };
    assert!(!edge_update_is_full(true, (100.0, 100.0), (100.0, 100.0), f, f));
    assert!(edge_update_is_full(false, (100.0, 100.0), (100.0, 100.0), f, f));
    assert!(edge_update_is_full(true, (100.0, 120.0), (100.0, 100.0), f, f));
    assert!(edge_update_is_full(
        true,
        (100.0, 100.0),
        (100.0, 100.0),
        f,
        Fractions { top: 0.2, bottom: 0.4 }
    ));
}

// MARK: Golden: ScrollFitElasticity (ScrollFitElasticity.swift:18-20)

#[test]
fn a_list_that_fits_does_not_bounce() {
    let none = EdgeInsets::default();
    assert_eq!(fit_elasticity(100.0, 100.0, &none), Elasticity::None);
    assert_eq!(fit_elasticity(100.5, 100.0, &none), Elasticity::None);
    assert_eq!(fit_elasticity(100.6, 100.0, &none), Elasticity::Allowed);
    assert_eq!(fit_elasticity(100.0, 100.0, &EdgeInsets { top: 1.0, ..none }), Elasticity::Allowed);
}

// MARK: Golden: ThinScroller+Tracking.swift

#[test]
fn the_track_reads_from_the_top_of_an_unflipped_scroller() {
    // ThinScroller+Tracking.swift:13-20: fromTop(r) = bounds.maxY - r.maxY unflipped.
    let slot = r(0.0, 0.0, 6.0, 200.0);
    let knob = r(0.0, 120.0, 6.0, 50.0);
    assert_eq!(Track::from_rects(&slot, &knob, false, false, 200.0), TRACK);
    assert_eq!(Track::from_rects(&slot, &knob, false, true, 200.0).knob_start, 120.0);
    let wide =
        Track::from_rects(&r(4.0, 0.0, 300.0, 6.0), &r(40.0, 0.0, 60.0, 6.0), true, false, 6.0);
    assert_eq!(
        wide,
        Track { slot_start: 4.0, slot_length: 300.0, knob_start: 40.0, knob_length: 60.0 }
    );
    assert_eq!(axis_position(Point { x: 5.0, y: 30.0 }, false, false, 200.0), 170.0);
    assert_eq!(axis_position(Point { x: 5.0, y: 30.0 }, false, true, 200.0), 30.0);
    assert_eq!(axis_position(Point { x: 5.0, y: 30.0 }, true, false, 200.0), 5.0);
}

#[test]
fn a_press_drags_the_knob_jumps_or_pages() {
    assert_eq!(press(false, &TRACK, 40.0, false, false), Press::WaitForRelease);
    assert_eq!(press(true, &TRACK, 40.0, false, false), Press::Drag { grab: 10.0, jump_to: None });
    assert_eq!(
        press(true, &TRACK, 150.0, false, false),
        Press::Page { part: Part::After, direction: 1.0 }
    );
    assert_eq!(
        press(true, &TRACK, 10.0, false, false),
        Press::Page { part: Part::Before, direction: -1.0 }
    );
    // jumpsToClickedSpot, or Option without it: the knob centers on the press, then drags.
    let jump = Press::Drag { grab: 25.0, jump_to: Some(125.0 / 150.0) };
    assert_eq!(press(true, &TRACK, 150.0, true, false), jump);
    assert_eq!(press(true, &TRACK, 150.0, false, true), jump);
    assert_eq!(
        press(true, &TRACK, 150.0, true, true),
        Press::Page { part: Part::After, direction: 1.0 }
    );
}

#[test]
fn origin_ends_follow_the_clip_and_its_insets() {
    let insets = EdgeInsets { top: 10.0, left: 2.0, bottom: 5.0, right: 3.0 };
    let doc = r(0.0, 0.0, 100.0, 1000.0);
    let clip = r(0.0, 0.0, 100.0, 200.0);
    assert_eq!(origin_ends(&doc, &clip, &insets, false, true), (-10.0, 805.0));
    assert_eq!(origin_ends(&doc, &clip, &insets, false, false), (810.0, -5.0));
    assert_eq!(origin_ends(&r(0.0, 0.0, 500.0, 10.0), &clip, &insets, true, false), (-2.0, 403.0));
    assert_eq!(scroll_to(1.5, (0.0, 800.0)), (1.0, 800.0));
    assert_eq!(scroll_to(0.25, (810.0, -5.0)), (0.25, 606.25));
}

#[test]
fn a_page_is_the_visible_length_less_the_overlap() {
    assert_eq!(page_delta(1.0, Some((0.0, 800.0)), 200.0, 10.0, 0.25), Some(190.0 / 800.0));
    assert_eq!(page_delta(-1.0, Some((810.0, -5.0)), 200.0, 10.0, 0.25), Some(-(190.0 / 815.0)));
    assert_eq!(page_delta(1.0, Some((5.0, 5.0)), 200.0, 10.0, 0.25), None);
    // At least one point.
    assert_eq!(page_delta(1.0, Some((0.0, 800.0)), 0.5, 10.0, 0.25), Some(1.0 / 800.0));
    // No scroll view: the knob's proportion.
    assert_eq!(page_delta(-1.0, None, 200.0, 10.0, 0.25), Some(-0.25));
}

#[test]
fn the_page_loop_repeats_while_the_pointer_stays_past_the_knob() {
    // ThinScroller+Tracking.swift:109-119: 0.5 s, then 0.05 s.
    let mut state = PageLoop::new(Part::After, 150.0);
    assert_eq!(state.wait, 0.5);
    assert_eq!(page_tick(&mut state, PageEvent::Drag { position: 160.0 }), (false, false));
    assert_eq!(state.pointer, 160.0);
    assert_eq!(page_tick(&mut state, PageEvent::Timeout { track: TRACK }), (true, false));
    assert_eq!(state.wait, 0.05);
    let caught_up = Track { knob_start: 140.0, ..TRACK };
    assert_eq!(page_tick(&mut state, PageEvent::Timeout { track: caught_up }), (false, false));
    assert_eq!(page_tick(&mut state, PageEvent::Up), (false, true));
}

#[test]
fn proximity_reports_the_pointer_only_from_the_host() {
    let point = Point { x: 3.0, y: 4.0 };
    assert_eq!(
        proximity(ProximityEvent::Moved { point, in_host: true }),
        ProximityEffect::PointerMoved { point: Some(point) }
    );
    assert_eq!(proximity(ProximityEvent::Moved { point, in_host: false }), ProximityEffect::None);
    assert_eq!(proximity(ProximityEvent::Exited), ProximityEffect::PointerMoved { point: None });
    assert_eq!(
        proximity(ProximityEvent::LiveScroll { shows_on_scroll: true }),
        ProximityEffect::Flash
    );
    assert_eq!(
        proximity(ProximityEvent::LiveScroll { shows_on_scroll: false }),
        ProximityEffect::None
    );
}

#[test]
fn the_style_pin_names_the_default() {
    // ScrollerStylePin.swift:21-23.
    assert_eq!(
        call("window.scrollerStylePin", &json!({})).unwrap(),
        json!({"key": "AppleShowScrollBars", "pinnedValue": "WhenScrolling"})
    );
}

// MARK: Golden: HoverReveal (HoverReveal.swift)

#[test]
fn a_hover_reveal_shows_while_pointed_held_or_focused() {
    let mut reveal = HoverReveal::default();
    assert!(!reveal.is_revealed());
    let step = reveal.step(HoverRevealEvent::Pointer { inside: true });
    assert!(step.state_changed && step.reveal_changed && step.animates);
    assert_eq!(step.alpha, Some(1.0));
    let hold = reveal.step(HoverRevealEvent::Hold);
    assert_eq!((hold.reveal_changed, hold.hold_generation), (false, Some(0)));
    let out = reveal.step(HoverRevealEvent::Pointer { inside: false });
    assert!(out.state_changed && !out.reveal_changed);
    // The window changes: the hold ends with it, and its late release ends nothing.
    let moved = reveal.step(HoverRevealEvent::WindowWillChange);
    assert_eq!((moved.reveal_changed, moved.alpha), (true, Some(0.0)));
    assert_eq!(reveal.generation, 1);
    assert_eq!(reveal.step(HoverRevealEvent::EndHold { generation: 0 }), Default::default());
    // A rest alpha change while resting applies at once (HoverReveal.swift:73-77).
    let rest = reveal.step(HoverRevealEvent::RestAlpha { alpha: 0.3 });
    assert_eq!((rest.alpha, rest.animates), (Some(0.3), false));
    assert_eq!(reveal.view_alpha(), 0.3);
    // A disabled reveal always shows.
    assert!(reveal.step(HoverRevealEvent::SetEnabled { enabled: false }).reveal_changed);
    assert!(reveal.is_revealed());
}

#[test]
fn focus_routes_tell_the_leavers_first() {
    assert_eq!(focus_route(&[1, 2, 3], &[3, 4]), (vec![1, 2], vec![4]));
}

// MARK: Golden: PointerHover.computeHovering

fn hover_facts() -> HoverFacts {
    HoverFacts {
        in_window: true,
        hidden: false,
        hoverable: true,
        window_visible: true,
        requires_key: false,
        is_key: false,
        synthetic: false,
        pointer: Some(Point { x: 10.0, y: 10.0 }),
        region: None,
        bounds: r(0.0, 0.0, 100.0, 100.0),
        visible_rect: r(0.0, 0.0, 100.0, 100.0),
    }
}

#[test]
fn hovering_needs_a_pointer_in_the_shown_region() {
    assert_eq!(hover_check(&hover_facts()), HoverCheck::IfTopmost);
    assert_eq!(
        hover_check(&HoverFacts { pointer: Some(Point { x: 100.0, y: 10.0 }), ..hover_facts() }),
        HoverCheck::No
    );
    assert_eq!(
        hover_check(&HoverFacts { visible_rect: r(0.0, 0.0, 5.0, 100.0), ..hover_facts() }),
        HoverCheck::No
    );
    assert_eq!(
        hover_check(&HoverFacts { region: Some(r(50.0, 0.0, 50.0, 100.0)), ..hover_facts() }),
        HoverCheck::No
    );
    assert_eq!(hover_check(&HoverFacts { pointer: None, ..hover_facts() }), HoverCheck::No);
    assert_eq!(hover_check(&HoverFacts { hidden: true, ..hover_facts() }), HoverCheck::No);
    assert_eq!(hover_check(&HoverFacts { requires_key: true, ..hover_facts() }), HoverCheck::No);
    let hidden_window = HoverFacts { window_visible: false, ..hover_facts() };
    assert_eq!(hover_check(&hidden_window), HoverCheck::No);
    assert_eq!(
        hover_check(&HoverFacts { synthetic: true, ..hidden_window }),
        HoverCheck::IfTopmost
    );
}

// MARK: Dispatch and typed FFI

#[test]
fn every_policy_op_is_reached_through_the_window_area() {
    for name in OPS {
        let reply = call(&format!("window.{name}"), &json!({}));
        assert!(!matches!(reply, Err(OpError::Unknown)), "{name}");
        assert!(!matches!(policy::call(name, &json!({})), Err(OpError::Unknown)), "{name}");
    }
}

#[test]
fn typed_scroll_edges_match_the_json_op() {
    let visible = CmuxDesignRect { x: 0.0, y: 50.0, width: 100.0, height: 100.0 };
    let document = CmuxDesignRect { x: 0.0, y: 0.0, width: 100.0, height: 300.0 };
    assert_eq!(
        cmux_design_scroll_edges_hidden(visible, document, true),
        CMUX_DESIGN_SCROLL_EDGE_TOP | CMUX_DESIGN_SCROLL_EDGE_BOTTOM
    );
    let reply = call(
        "window.scrollEdgesHidden",
        &json!({"visible": {"x": 0, "y": 50, "width": 100, "height": 100}, "document": {"x": 0, "y": 0, "width": 100, "height": 300}, "flipped": true}),
    )
    .unwrap();
    assert_eq!(reply, json!({"top": true, "bottom": true, "mask": 3}));
}

#[test]
fn typed_hover_check_matches_the_pure_function() {
    let bounds = CmuxDesignRect { x: 0.0, y: 0.0, width: 100.0, height: 100.0 };
    let facts = CmuxDesignHoverFacts {
        in_window: true,
        hoverable: true,
        window_visible: true,
        has_pointer: true,
        pointer_x: 10.0,
        pointer_y: 10.0,
        bounds,
        visible_rect: bounds,
        ..CmuxDesignHoverFacts::default()
    };
    // SAFETY: a valid pointer, and null.
    unsafe {
        assert_eq!(cmux_design_pointer_hover_check(&facts), CMUX_DESIGN_HOVER_IF_TOPMOST);
        let outside = CmuxDesignHoverFacts { pointer_x: 100.0, ..facts };
        assert_eq!(cmux_design_pointer_hover_check(&outside), CMUX_DESIGN_HOVER_NO);
        assert_eq!(cmux_design_pointer_hover_check(std::ptr::null()), CMUX_DESIGN_ERR_NULL);
    }
}

#[test]
fn typed_hover_reveal_steps_like_the_state() {
    let mut reveal = CmuxDesignHoverReveal { is_enabled: true, ..CmuxDesignHoverReveal::default() };
    let mut out = CmuxDesignHoverRevealStep::default();
    let pointer = CmuxDesignHoverRevealEvent {
        kind: CMUX_DESIGN_HOVER_REVEAL_POINTER,
        flag: true,
        ..CmuxDesignHoverRevealEvent::default()
    };
    // SAFETY: valid pointers.
    unsafe {
        assert_eq!(cmux_design_hover_reveal_step(&mut reveal, pointer, &mut out), CMUX_DESIGN_OK);
        assert!(reveal.pointer_inside && out.reveal_changed && out.has_alpha && out.is_revealed);
        assert_eq!((out.alpha, out.view_alpha), (1.0, 1.0));
        let hold = CmuxDesignHoverRevealEvent {
            kind: CMUX_DESIGN_HOVER_REVEAL_HOLD,
            ..CmuxDesignHoverRevealEvent::default()
        };
        assert_eq!(cmux_design_hover_reveal_step(&mut reveal, hold, &mut out), CMUX_DESIGN_OK);
        assert_eq!((reveal.holds, out.has_hold_generation, out.hold_generation), (1, true, 0));
        let bad = CmuxDesignHoverRevealEvent { kind: 99, ..CmuxDesignHoverRevealEvent::default() };
        assert_eq!(
            cmux_design_hover_reveal_step(&mut reveal, bad, &mut out),
            CMUX_DESIGN_ERR_INVALID
        );
        assert_eq!(
            cmux_design_hover_reveal_step(std::ptr::null_mut(), hold, &mut out),
            CMUX_DESIGN_ERR_NULL
        );
    }
}

#[test]
fn typed_thin_scroller_calls_match_the_track() {
    let track = CmuxDesignThinScrollerTrack {
        slot_start: 0.0,
        slot_length: 200.0,
        knob_start: 30.0,
        knob_length: 50.0,
    };
    assert_eq!(cmux_design_thin_scroller_part(track, 29.9), CMUX_DESIGN_THIN_SCROLLER_BEFORE);
    assert_eq!(cmux_design_thin_scroller_part(track, 30.0), CMUX_DESIGN_THIN_SCROLLER_KNOB);
    assert_eq!(cmux_design_thin_scroller_part(track, 80.0), CMUX_DESIGN_THIN_SCROLLER_AFTER);
    assert_eq!(cmux_design_thin_scroller_value(track, 75.0), 0.5);
}
