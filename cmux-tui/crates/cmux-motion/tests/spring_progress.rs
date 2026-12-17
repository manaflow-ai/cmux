use cmux_motion::{MotionSpring, SpringParameters, SpringValue, spring_progress_monotone};

// The previous sampled algorithm, retained as a comparison oracle. It
// evaluates the final time as well as all earlier 240 Hz sample times.
fn sampled(time: f64, spring: SpringParameters) -> f64 {
    let mut reached: f64 = 0.;
    let mut t: f64 = 0.;
    while t < time {
        t = (t + 1. / 240.).min(time);
        let (x, _) = SpringValue::solve(-1., 0., t, spring);
        reached = reached.max((1. + x).clamp(0., 1.));
    }
    reached
}

#[test]
fn monotone_springs_match_the_sampled_reference() {
    for response in [0.02, 0.065, 0.1, 0.15, 0.2, 0.25, 2.] {
        for damping in [1., 1.00001, 1.0001, 1.001, 1.01, 1.1, 1.25, 1.5] {
            let spring = SpringParameters::new(response, damping);
            for time in (0..=240).map(|i| f64::from(i) / 480.).chain([1., 2., 5.]) {
                let got = spring_progress_monotone(time, spring);
                let expected = sampled(time, spring);
                assert!(
                    (got - expected).abs() <= 1e-12,
                    "{response} / {damping} at {time}: {got} vs {expected}",
                );
            }
        }
    }
}

#[test]
fn underdamped_springs_keep_the_sampled_reference() {
    for response in [0.02, 0.2, 2.] {
        for damping in [0.01, 0.3, 0.8, 0.9999] {
            let spring = SpringParameters::new(response, damping);
            for time in [0., 0.001, 0.01, 0.06, 0.2, 1., 5.] {
                assert_eq!(spring_progress_monotone(time, spring), sampled(time, spring));
            }
        }
    }
}

#[test]
fn invalid_tuning_keeps_the_solver_fallback() {
    for spring in [
        SpringParameters::new(f64::NAN, 1.),
        SpringParameters::new(0.2, f64::NAN),
        SpringParameters::new(-1., -1.),
        SpringParameters::new(f64::INFINITY, 1.5),
    ] {
        let fallback = spring.finite_or(MotionSpring::Move.base());
        assert_eq!(spring_progress_monotone(0.2, spring), spring_progress_monotone(0.2, fallback));
    }
}

#[test]
fn nonpositive_or_nan_elapsed_time_has_zero_progress() {
    let spring = SpringParameters::new(0.2, 1.);
    for time in [-1., -f64::INFINITY, 0., f64::NAN] {
        assert_eq!(spring_progress_monotone(time, spring), 0.);
    }
}

#[test]
fn infinite_elapsed_time_is_the_stable_limit() {
    // The previous scan could not complete for this input. Exercise only
    // the bounded implementation; do not run the old scan on infinity.
    for damping in [0.3, 1., 1.5] {
        assert_eq!(
            spring_progress_monotone(f64::INFINITY, SpringParameters::new(0.2, damping)),
            1.,
        );
    }
}
