//! Product-code regressions for the exact-real tween contracts.
//! The SMT model describes common progress; these tests exercise the actual
//! f64 TweenValue implementation, including interrupting a running segment.

use cmux_motion::{TweenCurve, TweenValue};

#[test]
fn nonfinite_retargets_leave_the_entire_state_unchanged() {
    let mut tween = TweenValue::new(10.0);
    for target in [f64::NAN, f64::INFINITY, f64::NEG_INFINITY] {
        let before = tween;
        assert!(!tween.retarget(target, 0.2));
        assert_eq!(tween, before);
    }

    assert!(tween.retarget(100.0, 0.2));
    assert!(tween.step(0.03, TweenCurve::EaseOutQuad));
    let before = tween;
    for target in [f64::NAN, f64::INFINITY, f64::NEG_INFINITY] {
        for duration in [0.0, 0.2] {
            assert!(!tween.retarget(target, duration));
            assert_eq!(tween, before);
        }
    }
    for _ in 0..20 {
        tween.step(1.0 / 60.0, TweenCurve::EaseOutQuad);
        assert!(tween.value.is_finite());
    }
    assert_eq!(tween.value, 100.0);
    assert!(!tween.is_moving());
}

fn positions(edges: &[TweenValue; 3]) -> [f64; 3] {
    edges.map(|edge| edge.value)
}

fn assert_geometry(edges: &[TweenValue; 3]) {
    let [left, right, next_left] = positions(edges);
    assert!(left.is_finite() && right.is_finite() && next_left.is_finite());
    assert!(right >= left - 1e-9, "negative width: {left}, {right}");
    assert!(
        (next_left - right - 12.0).abs() < 1e-9,
        "gap changed: {right}, {next_left}"
    );
}

#[test]
fn synchronized_edges_keep_width_and_gap_across_interrupted_moves() {
    let mut edges = [0.0, 100.0, 112.0].map(TweenValue::new);

    // Every edge changes destination and starts the same positive-duration
    // tween, satisfying the common-progress precondition. Use uneven frame
    // intervals and interrupt before either of the first two moves settles.
    for (target, frame_count) in [
        ([200.0, 260.0, 272.0], 3),
        ([-80.0, 10.0, 22.0], 4),
        ([20.0, 20.0, 32.0], 24),
    ] {
        let presented = positions(&edges);
        for (edge, destination) in edges.iter_mut().zip(target) {
            assert!(edge.retarget(destination, 0.2));
        }
        assert_eq!(positions(&edges), presented, "retarget jumped");
        for frame in 0..frame_count {
            let dt = [1.0 / 120.0, 1.0 / 30.0, 1.0 / 60.0][frame % 3];
            for edge in &mut edges {
                edge.step(dt, TweenCurve::EaseOutQuad);
            }
            assert_geometry(&edges);
        }
    }
    assert_eq!(positions(&edges), [20.0, 20.0, 32.0]);
    assert!(edges.iter().all(|edge| !edge.is_moving()));
}
