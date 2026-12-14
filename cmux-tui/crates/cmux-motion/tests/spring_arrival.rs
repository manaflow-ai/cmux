use cmux_motion::{MotionSpring, SpringParameters, SpringValue, spring_arrival};

const STEP: f64 = 1. / 240.;

// Linear search on the nominal display grid, independent of the binary
// search. Returning 5 seconds also represents a crossing beyond the cap.
fn reference(spring: SpringParameters) -> f64 {
    for frame in 1..=1200 {
        let t = f64::from(frame) * STEP;
        if 1. + SpringValue::solve(-1., 0., t, spring).0 >= 0.995 {
            return t;
        }
    }
    5.
}

#[test]
fn spring_arrival_matches_the_first_reached_grid_sample() {
    for response in [0.02, 0.065, 0.1, 0.15, 0.2, 0.25, 0.5, 1., 2.] {
        for damping in [1., 1.00001, 1.0001, 1.001, 1.01, 1.1, 1.25, 1.5] {
            let spring = SpringParameters::new(response, damping);
            let got = spring_arrival(spring);
            assert!((got - reference(spring)).abs() < 1e-10, "{spring:?}: {got}");
            assert!((0. ..=5.).contains(&got));
            assert!((got / STEP - (got / STEP).round()).abs() < 1e-10);
        }
    }
}

#[test]
fn spring_arrival_preserves_underdamped_first_crossings() {
    for response in [0.02, 0.2, 2.] {
        for damping in [0.01, 0.3, 0.8, 0.9999] {
            let spring = SpringParameters::new(response, damping);
            assert!((spring_arrival(spring) - reference(spring)).abs() < 1e-10);
        }
    }
}

#[test]
fn spring_arrival_preserves_invalid_tuning_fallback_and_cap() {
    for spring in [
        SpringParameters::new(f64::NAN, 1.),
        SpringParameters::new(0.2, f64::NAN),
        SpringParameters::new(-1., -1.),
    ] {
        let fallback = spring.finite_or(MotionSpring::Move.base());
        assert_eq!(spring_arrival(spring), spring_arrival(fallback));
    }
    assert_eq!(spring_arrival(SpringParameters::new(100., 1.5)), 5.);
}
