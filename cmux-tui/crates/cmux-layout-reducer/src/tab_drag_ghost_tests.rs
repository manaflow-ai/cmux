//! Parity tests for the tab drag ghost, window pick and lifecycle, ported from
//! the app's Swift (`NoBounceCarryTests`, `TabDropRollbackTests`,
//! `DragGlassTests`) plus the rules each Swift type documented.

use super::*;
use cmux_motion::{MotionPolicy, MotionSpeed, MotionSpring};

const REST_SNAP: f64 = 0.25;
const SPEEDS: [MotionSpeed; 3] = [MotionSpeed::Fast, MotionSpeed::Normal, MotionSpeed::Off];

fn ghost(rect: Rect, cardness: f64, policy: &MotionPolicy) -> GhostMotion {
    GhostMotion::new(
        rect,
        cardness,
        false,
        policy.spring(MotionSpring::Track),
        policy.spring(MotionSpring::Appear),
    )
}

fn edges(r: Rect) -> [f64; 4] {
    [r.x, r.x + r.width, r.y, r.y + r.height]
}

/// How far any edge went past its place, and away from it.
fn worst(from: Rect, to: Rect, rects: &[Rect]) -> (f64, f64) {
    let (from, to) = (edges(from), edges(to));
    let (mut past, mut away) = (0f64, 0f64);
    for r in rects {
        let now = edges(*r);
        for e in 0..4 {
            let dir = if to[e] >= from[e] { 1. } else { -1. };
            past = past.max((now[e] - to[e]) * dir);
            away = away.max((from[e] - now[e]) * dir);
        }
    }
    (past, away)
}

fn run(g: &mut GhostMotion, frames: usize) -> Vec<Rect> {
    (0..frames)
        .map(|_| {
            g.step(1.0 / 120.);
            g.presented_rect()
        })
        .collect()
}

#[test]
fn a_dropped_ghost_never_passes_its_landing() {
    for speed in SPEEDS {
        let policy = MotionPolicy::new(speed, false);
        let held = Rect::new(400., 300., 220., 140.);
        let landing = Rect::new(120., 40., 160., 28.);
        for v in [(-4000., -4000.), (4000., 4000.), (-40000., 3000.), (0., -900.), (0., 0.)] {
            let mut g = ghost(held, 1., &policy);
            g.rect_spring = policy.spring(MotionSpring::Settle);
            g.set_target(landing, 0., 1., 1., true, Point::new(v.0, v.1));
            let start = g.presented_rect();
            let rects = run(&mut g, 360);
            let (past, away) = worst(start, landing, &rects);
            assert!(past <= REST_SNAP, "{speed:?} {v:?}: passes by {past}");
            assert!(away <= REST_SNAP, "{speed:?} {v:?}: moves away {away}");
            assert!((rects.last().unwrap().x - landing.x).abs() < 0.5, "did not land");
        }
    }
}

#[test]
fn a_ghost_retargeted_in_flight_never_passes_its_slot() {
    for speed in SPEEDS {
        let policy = MotionPolicy::new(speed, false);
        let first = Rect::new(0., 0., 200., 30.);
        let second = Rect::new(300., 0., 160., 30.);
        for frames in [1, 2, 4, 8] {
            for third in [Rect::new(40., 0., 180., 30.), Rect::new(310., 0., 120., 30.)] {
                let mut g = ghost(first, 0., &policy);
                g.set_target(second, 0., 1., 1., true, Point::default());
                run(&mut g, frames);
                g.set_target(third, 0., 1., 1., true, Point::default());
                let start = g.presented_rect();
                let rects = run(&mut g, 360);
                let (past, away) = worst(start, third, &rects);
                assert!(past <= REST_SNAP, "{speed:?} after {frames}: passes by {past}");
                assert!(away <= REST_SNAP, "{speed:?} after {frames}: away {away}");
            }
        }
    }
}

#[test]
fn without_a_jump_the_ghost_follows_the_target_exactly() {
    let policy = MotionPolicy::default();
    let mut g = ghost(Rect::new(10., 10., 100., 20.), 0., &policy);
    let next = Rect::new(55.5, -3., 100., 20.);
    g.set_target(next, 0., 1., 1., false, Point::default());
    assert_eq!(g.presented_rect(), next);
    assert!(!g.step(1. / 60.));
    assert!(g.is_settled());
}

#[test]
fn a_jump_keeps_the_presented_rect_then_settles_on_the_target() {
    let policy = MotionPolicy::default();
    let start = Rect::new(0., 0., 200., 30.);
    let mut g = ghost(start, 0., &policy);
    let next = Rect::new(300., 50., 160., 28.);
    g.set_target(next, 0., 1., 1., true, Point::default());
    assert_eq!(g.presented_rect(), start);
    assert!(!g.is_settled());
    let mut frames = 0;
    while g.step(1. / 120.) {
        frames += 1;
        assert!(frames < 2000, "never settles");
    }
    assert!(g.is_settled());
    assert_eq!(g.presented_rect(), next);
}

#[test]
fn reduce_motion_snaps_every_change() {
    let policy = MotionPolicy::default();
    let mut g = GhostMotion::new(
        Rect::new(0., 0., 200., 30.),
        1.,
        true,
        policy.spring(MotionSpring::Track),
        policy.spring(MotionSpring::Appear),
    );
    let next = Rect::new(300., 50., 160., 28.);
    g.set_target(next, 0., 0.5, 0.9, true, Point::new(900., 0.));
    assert_eq!(g.presented_rect(), next);
    assert_eq!(g.presented_cardness(), 0.);
    assert_eq!(g.presented_opacity(), 0.5);
    assert_eq!(g.presented_scale(), 0.9);
    assert!(!g.step(1. / 60.));
}

#[test]
fn without_a_preview_the_card_stays_folded_until_one_arrives() {
    let policy = MotionPolicy::default();
    let mut g = GhostMotion::new(
        Rect::new(0., 0., 200., 30.),
        0.,
        true,
        policy.spring(MotionSpring::Track),
        policy.spring(MotionSpring::Appear),
    );
    g.set_has_preview(false);
    g.set_target(Rect::new(0., 0., 200., 30.), 1., 1., 1., false, Point::default());
    assert_eq!(g.presented_cardness(), 0.);
    assert_eq!(g.requested_cardness, 1.);
    g.set_has_preview(true);
    assert_eq!(g.presented_cardness(), 1.);
    // Setting the same value again is no change.
    g.cardness.value = 0.4;
    g.set_has_preview(true);
    assert_eq!(g.cardness.value, 0.4);
}

#[test]
fn presented_values_clamp_as_the_app_drew_them() {
    let policy = MotionPolicy::default();
    let mut g = ghost(Rect::new(0., 0., 10., 10.), 0., &policy);
    g.cardness.value = 1.7;
    g.opacity.value = -0.3;
    g.scale.value = 0.;
    g.dw.value = -50.;
    g.dh.value = -50.;
    assert_eq!(g.presented_cardness(), 1.);
    assert_eq!(g.presented_opacity(), 0.);
    assert_eq!(g.presented_scale(), 0.01);
    let r = g.presented_rect();
    assert_eq!((r.width, r.height), (1., 1.));
    // Swift's max(scale, 0.01) keeps a NaN scale.
    g.scale.value = f64::NAN;
    assert!(g.presented_scale().is_nan());
}

#[test]
fn admitted_drops_velocity_away_and_caps_it_toward_the_target() {
    let p = SpringParameters::new(0.5, 1.);
    let omega = 2. * std::f64::consts::PI / 0.5;
    assert_eq!(admitted(p, 0., 10.), 0.);
    assert_eq!(admitted(p, -5., 10.), 0.);
    assert_eq!(admitted(p, 5., 10.), 5.);
    assert_eq!(admitted(p, 1e9, 10.), omega * 10.);
    assert_eq!(admitted(p, -1e9, -10.), -omega * 10.);
    assert_eq!(admitted(p, 7., 0.), 0.);
}

#[test]
fn admit_edges_limits_both_edges_of_an_axis() {
    let p = SpringParameters::new(0.5, 1.);
    let mut start = Spring { value: -10., velocity: 1e6, target: 0. };
    let mut extent = Spring { value: 0., velocity: 0., target: 0. };
    admit_edges(p, &mut start, &mut extent);
    let omega = 2. * std::f64::consts::PI / 0.5;
    assert_eq!(start.velocity, omega * 10.);
    assert_eq!(start.velocity + extent.velocity, omega * 10.);
    // Inside the limit: untouched.
    let mut s = Spring { value: -10., velocity: 1., target: 0. };
    let mut e = Spring { value: 0., velocity: 0., target: 0. };
    admit_edges(p, &mut s, &mut e);
    assert_eq!((s.velocity, e.velocity), (1., 0.));
}

#[test]
fn layout_unfolds_the_card_around_the_tab_and_scales_about_the_grab() {
    let policy = MotionPolicy::default();
    let mut g = ghost(Rect::new(100., 100., 160., 28.), 0., &policy);
    let card = Point::new(400., 300.);
    let l = GhostLayout::new(&g, card, 8., Point::new(40., 14.), Point::new(160., 28.));
    assert_eq!(l.card, l.tab);
    assert_eq!(l.pivot, Point::new(140., 114.));
    g.cardness.value = 1.;
    g.scale.value = 0.5;
    let l = GhostLayout::new(&g, card, 8., Point::new(40., 14.), Point::new(160., 28.));
    assert_eq!(l.card, Rect::new(92., 100. + 28. + 8. - 300., 400., 300.));
    assert_eq!(l.scale, 0.5);
    assert_eq!(l.on_screen_point(l.pivot), l.pivot);
    assert_eq!(l.on_screen_point(Point::new(160., 134.)), Point::new(150., 124.));
    assert_eq!(l.on_screen_rect(Rect::new(140., 114., 20., 10.)), Rect::new(140., 114., 10., 5.));
}

#[test]
fn grab_point_is_the_same_fraction_of_a_wider_slot() {
    let tab = Rect::new(0., 0., 320., 28.);
    assert_eq!(grab_point(tab, Point::new(40., 7.), Point::new(160., 28.)), Point::new(80., 7.));
    assert_eq!(grab_point(tab, Point::new(-5., 99.), Point::new(160., 28.)), Point::new(0., 28.));
    assert_eq!(grab_point(tab, Point::new(40., 7.), Point::new(0., 0.)), Point::new(160., 14.));
}

#[test]
fn window_pick_looks_through_every_non_content_window() {
    let frame = Rect::new(0., 0., 800., 600.);
    let page = WindowCandidate { frame, is_content: false, is_visible: true };
    let hidden = WindowCandidate { frame, is_content: true, is_visible: false };
    let content = WindowCandidate { frame, is_content: true, is_visible: true };
    let other = WindowCandidate { frame: Rect::new(900., 0., 100., 100.), ..content };
    let p = Point::new(10., 10.);
    assert_eq!(frontmost_window(p, &[page, hidden, other, content]), Some(3));
    assert_eq!(frontmost_window(p, &[page, hidden]), None);
    assert_eq!(frontmost_window(Point::new(800., 10.), &[content]), None, "max edge is outside");
    assert_eq!(frontmost_window(Point::new(0., 0.), &[content]), Some(0), "min edge is inside");
    assert_eq!(frontmost_window(p, &[]), None);
}

#[test]
fn a_cancelled_drag_restores_and_releases_once() {
    let s = lifecycle_step(Phase::Dragging, LifecycleEvent::Cancel);
    assert_eq!(
        s,
        LifecycleStep {
            phase: Phase::Restored,
            begins_commit: false,
            restore: true,
            release: true
        }
    );
    let again = lifecycle_step(s.phase, LifecycleEvent::Cancel);
    assert_eq!((again.restore, again.release, again.phase), (false, false, Phase::Restored));
}

#[test]
fn a_commit_settles_once_and_a_rejected_one_restores() {
    let c = lifecycle_step(Phase::Dragging, LifecycleEvent::BeginCommit);
    assert!(c.begins_commit && c.phase == Phase::Committing && !c.restore && !c.release);
    assert!(!lifecycle_step(c.phase, LifecycleEvent::BeginCommit).begins_commit);
    assert!(
        !lifecycle_step(c.phase, LifecycleEvent::Cancel).release,
        "cancel after commit is a no-op"
    );
    let foreign = lifecycle_step(c.phase, LifecycleEvent::Settle { current: false, ok: true });
    assert_eq!((foreign.phase, foreign.release), (Phase::Committing, false));
    let ok = lifecycle_step(c.phase, LifecycleEvent::Settle { current: true, ok: true });
    assert_eq!(
        ok,
        LifecycleStep {
            phase: Phase::Settled,
            begins_commit: false,
            restore: false,
            release: true
        }
    );
    assert!(!lifecycle_step(ok.phase, LifecycleEvent::Settle { current: true, ok: true }).release);
    let rejected = lifecycle_step(c.phase, LifecycleEvent::Settle { current: true, ok: false });
    assert_eq!(
        rejected,
        LifecycleStep {
            phase: Phase::Restored,
            begins_commit: false,
            restore: true,
            release: true
        }
    );
    assert!(Phase::Settled.is_ended() && Phase::Restored.is_ended());
    assert!(!Phase::Dragging.is_ended() && !Phase::Committing.is_ended());
    for v in 0..=3 {
        assert_eq!(Phase::from_u8(v).map(|p| p as u8), Some(v));
    }
    assert_eq!(Phase::from_u8(4), None);
}
