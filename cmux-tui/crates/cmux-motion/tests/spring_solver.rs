use cmux_motion::{SpringParameters, SpringValue};

#[test]
fn near_critical_solver_preserves_the_requested_damping() {
    // Independent 70-digit characteristic-root solutions rounded to f64.
    // (response, damping, time, initial displacement, velocity, final displacement, velocity)
    let cases = [
        (0.2, 1.00005, 1. / 120., -800., 0., -776.9308611735198, 5064.134923589337),
        (0.2, 0.99995, 1. / 120., -800., 12000., -699.963032068231, 11882.44693796514),
        (2., 0.9999, 0.5, -800., 12000., 819.8594478227212, -603.2707420417803),
        (0.065, 1.000000000001, 0.1, 100., -2000., 0.054923675487677015, -4.8233019334961025),
        (0.25, 0.999999999999, 0.065, 0., 1000., 12.689299636697346, -123.69688973208413),
        (0.2, 1.5, 0.2, -800., 0., -84.97465847042729, 1019.6795898150885),
    ];
    for (response, damping, t, x, v, expected_x, expected_v) in cases {
        let (got_x, got_v) = SpringValue::solve(x, v, t, SpringParameters::new(response, damping));
        assert!((got_x - expected_x).abs() < 1e-8, "{damping}: {got_x} vs {expected_x}");
        assert!((got_v - expected_v).abs() < 1e-6, "{damping}: {got_v} vs {expected_v}");
    }
}

#[test]
fn solver_composes_across_frame_partitions() {
    for response in [0.02, 0.065, 0.2, 2.] {
        for damping in [0.5, 0.99995, 1. - 1e-12, 1., 1. + 1e-12, 1.00005, 1.5] {
            let spring = SpringParameters::new(response, damping);
            for (x, v) in [(-800., 0.), (-800., 12000.), (100., -2000.), (0., 1000.)] {
                let (middle_x, middle_v) = SpringValue::solve(x, v, 1. / 120., spring);
                let (split_x, split_v) = SpringValue::solve(middle_x, middle_v, 1. / 60., spring);
                let (whole_x, whole_v) = SpringValue::solve(x, v, 1. / 120. + 1. / 60., spring);
                assert!((split_x - whole_x).abs() < 1e-8, "{spring:?}");
                assert!((split_v - whole_v).abs() < 1e-6, "{spring:?}");
                let (start_x, start_v) = SpringValue::solve(x, v, 0., spring);
                assert!((start_x - x).abs() < 1e-8);
                assert!((start_v - v).abs() < 1e-6);
            }
        }
    }
}
