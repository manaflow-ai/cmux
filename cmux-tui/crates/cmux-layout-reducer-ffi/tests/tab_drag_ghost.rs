//! The C ABI of the tab drag ghost (`cmux_tab_drag_ghost_*`,
//! `cmux_tab_drag_window_pick`, `cmux_tab_drag_lifecycle_step`). The rules
//! are tested in cmux-layout-reducer (src/tab_drag_ghost_tests.rs); these
//! prove the calls carry them and the state round-trips.

use cmux_layout_reducer_ffi::tab_drag_ghost::*;

fn rect(x: f64, y: f64, width: f64, height: f64) -> CmuxTabDragRect {
    CmuxTabDragRect { x, y, width, height }
}

fn params(response: f64, damping_fraction: f64) -> CmuxTabDragSpringParameters {
    CmuxTabDragSpringParameters { response, damping_fraction }
}

fn motion() -> CmuxTabDragGhostMotion {
    cmux_tab_drag_ghost_motion_new(
        rect(10.0, 20.0, 100.0, 30.0),
        0.0,
        0,
        params(0.25, 0.9),
        params(0.3, 1.0),
    )
}

#[test]
fn new_motion_rests_at_its_rect() {
    let m = motion();
    let p = cmux_tab_drag_ghost_motion_presented(m);
    assert_eq!(p.rect, rect(10.0, 20.0, 100.0, 30.0));
    assert_eq!((p.cardness, p.opacity, p.scale, p.settled), (0.0, 1.0, 1.0, 1));
    assert_eq!(m.has_preview, 1);
    assert_eq!(m, motion());
}

#[test]
fn jump_target_moves_then_settles() {
    let mut m = motion();
    let start = m;
    unsafe {
        cmux_tab_drag_ghost_motion_set_target(
            &mut m,
            rect(200.0, 220.0, 300.0, 200.0),
            1.0,
            0.9,
            1.0,
            1,
            CmuxTabDragPoint { x: 0.0, y: 0.0 },
        );
    }
    assert_ne!(m, start);
    assert_eq!(m.target_rect, rect(200.0, 220.0, 300.0, 200.0));
    let mut frames = 0;
    while unsafe { cmux_tab_drag_ghost_motion_step(&mut m, 1.0 / 120.0) } == 1 {
        frames += 1;
        assert!(frames < 2000, "never settled");
    }
    assert!(frames > 1);
    let p = cmux_tab_drag_ghost_motion_presented(m);
    assert_eq!(p.settled, 1);
    assert!((p.rect.x - 200.0).abs() < 0.5 && (p.rect.width - 300.0).abs() < 0.5);
    unsafe { cmux_tab_drag_ghost_motion_snap(&mut m) };
    assert_eq!(cmux_tab_drag_ghost_motion_presented(m).rect, rect(200.0, 220.0, 300.0, 200.0));
}

#[test]
fn null_state_is_a_no_op() {
    unsafe {
        assert_eq!(cmux_tab_drag_ghost_motion_step(std::ptr::null_mut(), 0.1), 0);
        cmux_tab_drag_ghost_motion_snap(std::ptr::null_mut());
        cmux_tab_drag_ghost_motion_set_has_preview(std::ptr::null_mut(), 0);
        assert_eq!(cmux_tab_drag_window_pick(CmuxTabDragPoint::default(), std::ptr::null(), 3), -1);
    }
}

#[test]
fn preview_toggle_round_trips() {
    let mut m = motion();
    unsafe { cmux_tab_drag_ghost_motion_set_has_preview(&mut m, 0) };
    assert_eq!(m.has_preview, 0);
}

#[test]
fn layout_matches_the_rust_rule() {
    use cmux_layout_reducer::tab_drag_ghost::{GhostLayout, GhostMotion, Point};
    let m = motion();
    let card = CmuxTabDragPoint { x: 300.0, y: 200.0 };
    let grab = CmuxTabDragPoint { x: 12.0, y: 8.0 };
    let tab = CmuxTabDragPoint { x: 100.0, y: 30.0 };
    let l = cmux_tab_drag_ghost_layout(m, card, 6.0, grab, tab);
    let want = GhostLayout::new(
        &GhostMotion::from(&m),
        Point::new(300.0, 200.0),
        6.0,
        Point::new(12.0, 8.0),
        Point::new(100.0, 30.0),
    );
    assert_eq!(l.tab, want.tab.into());
    assert_eq!(l.card, want.card.into());
    assert_eq!(l.pivot, want.pivot.into());
    let pt = CmuxTabDragPoint { x: 50.0, y: 40.0 };
    assert_eq!(
        cmux_tab_drag_ghost_on_screen_point(l, pt),
        want.on_screen_point(Point::new(50.0, 40.0)).into()
    );
    let g = cmux_tab_drag_ghost_grab_point(rect(10.0, 20.0, 100.0, 30.0), grab, tab);
    assert!((g.x - 22.0).abs() < 1e-9 && (g.y - 28.0).abs() < 1e-9);
}

#[test]
fn window_pick_takes_the_frontmost_visible_content_window() {
    let c = |x: f64, content: u8, visible: u8| CmuxTabDragWindowCandidate {
        frame: rect(x, 0.0, 100.0, 100.0),
        is_content: content,
        is_visible: visible,
    };
    let windows = [c(0.0, 0, 1), c(0.0, 1, 0), c(0.0, 1, 1), c(0.0, 1, 1)];
    let at = |x: f64| unsafe {
        cmux_tab_drag_window_pick(CmuxTabDragPoint { x, y: 50.0 }, windows.as_ptr(), windows.len())
    };
    assert_eq!(at(50.0), 2);
    assert_eq!(at(150.0), -1);
}

#[test]
fn lifecycle_steps() {
    let s = cmux_tab_drag_lifecycle_step(0, TAB_DRAG_LIFECYCLE_CANCEL, 0, 0);
    assert_eq!((s.phase, s.restore, s.release, s.begins_commit), (3, 1, 1, 0));
    let s = cmux_tab_drag_lifecycle_step(0, TAB_DRAG_LIFECYCLE_BEGIN_COMMIT, 0, 0);
    assert_eq!((s.phase, s.begins_commit), (1, 1));
    let s = cmux_tab_drag_lifecycle_step(1, TAB_DRAG_LIFECYCLE_SETTLE, 1, 1);
    assert_eq!((s.phase, s.restore, s.release), (2, 0, 1));
    let s = cmux_tab_drag_lifecycle_step(1, TAB_DRAG_LIFECYCLE_SETTLE, 1, 0);
    assert_eq!((s.phase, s.restore, s.release), (3, 1, 1));
    let s = cmux_tab_drag_lifecycle_step(1, TAB_DRAG_LIFECYCLE_SETTLE, 0, 1);
    assert_eq!(s, CmuxTabDragLifecycleStep { phase: 1, ..Default::default() });
    assert_eq!(cmux_tab_drag_lifecycle_step(9, 0, 0, 0).phase, 9);
    assert_eq!(cmux_tab_drag_lifecycle_step(0, 9, 0, 0).phase, 0);
}
