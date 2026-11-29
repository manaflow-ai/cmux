//! Parity with CmuxNextDesignTests' MotionPathValuesTests and MotionPathValueKindTests, case by
//! case (the Core Animation layer becomes the animations the app reads off it), plus golden cases
//! for the keyframe builder, the debug judges (MotionFrameProgress, MotionTravelSummary) and the
//! motion change notifications, each citing its Swift line, and the `motion.path.*` ops.

use cmux_design_core::motion::path::{
    self, Animation, AnimationKind, FrameProgress, MotionChange, MotionPath, PathSpring,
    TraceSample, TravelSummary, ValueKind,
};
use cmux_design_core::ops;
use serde_json::{Value, json};

const NOW: f64 = 1000.;
const POSITION: path::Point = [100., 10.];
const SIZE: path::Point = [50., 20.];
/// `CAMediaTimingFunction(name: .easeIn)`.
const EASE_IN: path::Ease = [0.42, 0., 1., 1.];

fn close(a: path::Point, b: path::Point, tolerance: f64) -> bool {
    (a[0] - b[0]).abs() <= tolerance && (a[1] - b[1]).abs() <= tolerance
}

fn point(x: f64, y: f64) -> Value {
    json!({"x": x, "y": y})
}

fn on(key_path: &str, animations: &[Animation]) -> MotionPath {
    on_layer(POSITION, SIZE, key_path, animations)
}

fn on_layer(
    position: path::Point,
    size: path::Point,
    key_path: &str,
    a: &[Animation],
) -> MotionPath {
    MotionPath::new(position, size, key_path, NOW, a, ValueKind::of)
}

fn basic(key_path: &str, from: Value, to: Value, duration: f64) -> Animation {
    Animation {
        kind: AnimationKind::Basic,
        key_path: key_path.into(),
        from,
        to,
        duration,
        ..Animation::default()
    }
}

fn keyframes(key_path: &str, values: Vec<Value>, duration: f64) -> Animation {
    Animation {
        kind: AnimationKind::Keyframe,
        key_path: key_path.into(),
        values: Some(values),
        duration,
        ..Animation::default()
    }
}

// MotionPathValuesTests

#[test]
fn a_linear_basic_move_is_halfway_at_half_time() {
    let path = on("position", &[basic("position", point(0., 0.), point(200., 40.), 1.)]);
    assert!(path.is_exact);
    assert_eq!(path.end(), Some(NOW + 1.));
    assert!(close(path.value(NOW + 0.5), [100., 20.], 0.01));
    // Before it starts and once it ended (no fill), the model shows.
    assert_eq!(path.value(NOW - 0.1), POSITION);
    assert_eq!(path.value(NOW + 1.5), POSITION);
}

#[test]
fn an_eased_move_follows_its_timing_function() {
    let move_x =
        Animation { timing: Some(EASE_IN), ..basic("position.x", json!(0), json!(100), 1.) };
    let value = on("position", &[move_x]).value(NOW + 0.5);
    // Ease-in (0.42, 0, 1, 1) at half time is about 31.5% of the way; y stays the model's.
    assert!(value[0] > 30. && value[0] < 33., "eased x {}", value[0]);
    assert_eq!(value[1], POSITION[1]);
}

#[test]
fn a_spring_starts_at_from_and_settles_at_to() {
    // The Swift test gives the spring its own `settlingDuration`; the app reads that off the
    // animation, here the duration field is 0 and the settling duration 1 s.
    let settling = 1.;
    let grow = Animation {
        kind: AnimationKind::Spring,
        stiffness: 300.,
        damping: 30.,
        settling_duration: settling,
        ..basic("bounds.size.width", json!(10), json!(110), 0.)
    };
    let path = on_layer(POSITION, [10., 20.], "bounds.size", &[grow]);
    assert!(close(path.value(NOW), [10., 20.], 0.01));
    let late = path.value(NOW + settling - 0.0001);
    assert!((late[0] - 110.).abs() < 1., "settled width {}", late[0]);
    assert_eq!(late[1], 20.);
    let mid = path.value(NOW + 0.05)[0];
    assert!(mid > 10. && mid < 110., "mid width {mid}");
}

#[test]
fn keyframes_interpolate_or_hold_each_value() {
    let linear = Animation {
        key_times: Some(vec![0., 0.5, 1.]),
        ..keyframes("position.x", vec![json!(0), json!(100), json!(0)], 1.)
    };
    assert!((on("position", &[linear]).value(NOW + 0.25)[0] - 50.).abs() < 0.01);

    let discrete = Animation {
        discrete: true,
        ..keyframes("position.y", vec![json!(5), json!(15), json!(25)], 0.9)
    };
    let path = on("position", &[discrete]);
    assert_eq!(path.value(NOW + 0.1)[1], 5.);
    assert_eq!(path.value(NOW + 0.4)[1], 15.);
    assert_eq!(path.value(NOW + 0.8)[1], 25.);
}

#[test]
fn additive_moves_sum_on_their_component() {
    let moves: Vec<Animation> = [-40., 10.]
        .iter()
        .map(|offset| Animation {
            additive: true,
            ..basic("position.x", json!(offset), json!(0), 1.)
        })
        .collect();
    let path = on("position", &moves);
    assert!(close(path.value(NOW), [70., 10.], 0.01));
    assert!(close(path.value(NOW + 0.5), [85., 10.], 0.01));
}

#[test]
fn a_fill_that_holds_keeps_the_last_value() {
    let hold = Animation { holds: true, ..basic("position", point(0., 0.), point(7., 9.), 0.2) };
    assert!(close(on("position", &[hold]).value(NOW + 5.), [7., 9.], 0.01));
}

#[test]
fn an_animation_it_cannot_read_adds_nothing() {
    let group = Animation {
        kind: AnimationKind::Other,
        key_path: String::new(),
        duration: 1.,
        ..Animation::default()
    };
    let strings = basic("position", json!("not a point"), json!("nor this"), 1.);
    let path = on("position", &[group, strings]);
    assert_eq!(path.value(NOW + 0.5), POSITION);
}

/// MotionPath.swift:79-82: an animation of another class on the key path makes the path inexact.
#[test]
fn another_animation_class_on_the_key_path_is_not_exact() {
    let other = Animation {
        kind: AnimationKind::Other,
        key_path: "position".into(),
        ..Animation::default()
    };
    let path = on("position", &[other]);
    assert!(!path.is_exact);
    assert_eq!(path.end(), None);
    assert!(!path.moves(NOW));
}

// MotionPathValueKindTests

#[test]
fn a_keyframe_path_reads_its_value_kind_once() {
    for key_path in ["position", "bounds.size", "position.x"] {
        let values: Vec<Value> = (0..240)
            .map(|i| match key_path {
                "position" => point(f64::from(i), 1.),
                "bounds.size" => json!({"width": f64::from(i), "height": 1}),
                _ => json!(f64::from(i)),
            })
            .collect();
        let frames = keyframes(key_path, values, 2.);
        let mut reads = 0;
        let read_path = if key_path == "position.x" { "position" } else { key_path };
        let path = MotionPath::new(POSITION, SIZE, read_path, 100., &[frames], |v| {
            reads += 1;
            ValueKind::of(v)
        });
        assert_eq!(reads, 1, "{reads} value-kind reads for 240 keyframes");
        assert!(path.is_exact);
        assert!((path.value(101.)[0] - 120.).abs() < 0.6, "{key_path}");
    }
}

// Golden cases from the Swift source

/// MotionPath.swift:83-86: a begin time and a time offset shift the segment; speed scales time.
#[test]
fn begin_time_offset_and_speed_shift_the_segment() {
    let a = Animation {
        begin: Some(NOW + 1.),
        time_offset: 0.5,
        speed: Some(2.),
        ..basic("position.x", json!(0), json!(100), 1.)
    };
    let path = on("position", &[a]);
    // begin = 1001 - 0.5 / 2 = 1000.75; end = begin + 1 / 2.
    assert_eq!(path.segments[0].begin, 1000.75);
    assert_eq!(path.end(), Some(1001.25));
    assert!((path.value(1001.)[0] - 50.).abs() < 1e-9);
}

/// MotionPath.swift:238-255: no function is linear, and t is clamped.
#[test]
fn ease_is_linear_without_a_function_and_clamps() {
    assert_eq!(path::ease(None, 0.3), 0.3);
    assert_eq!(path::ease(None, -1.), 0.);
    assert_eq!(path::ease(None, 2.), 1.);
    assert!((path::ease(Some([0.25, 0.25, 0.75, 0.75]), 0.4) - 0.4).abs() < 1e-6);
    assert!((path::ease(Some(EASE_IN), 1.) - 1.).abs() < 1e-6);
}

/// MotionPath.swift:264-284: every damping regime starts at 0 and ends near 1.
#[test]
fn spring_progress_covers_each_damping_regime() {
    for damping in [10., 2. * 300f64.sqrt(), 60.] {
        let spring = PathSpring { mass: 1., stiffness: 300., damping, velocity: 0. };
        assert!(path::spring_progress(spring, 0.).abs() < 1e-12, "{damping}");
        assert!(path::spring_progress(spring, -1.).abs() < 1e-12, "{damping}");
        assert!((path::spring_progress(spring, 5.) - 1.).abs() < 1e-3, "{damping}");
    }
}

/// MotionPath.swift:130-138.
#[test]
fn times_and_sample_count() {
    assert_eq!(path::times(0., 1., 4), vec![0., 0.25, 0.5, 0.75, 1.]);
    assert_eq!(path::times(2., 4., 0), vec![2., 4.]);
    assert_eq!(path::sample_count(0.25, 120.), 30);
    assert_eq!(path::sample_count(0.251, 120.), 31);
    assert_eq!(path::sample_count(0., 120.), 1);
}

/// MotionPath.swift:145-180.
#[test]
fn keyframes_builder_linear_discrete_and_steps() {
    assert_eq!(path::keyframes(1, &[0.], false, &[]), None);
    assert_eq!(path::keyframes(2, &[1., 1.], false, &[]), None);
    assert_eq!(path::keyframes(3, &[0., 1.], false, &[]), None);

    let linear = path::keyframes(3, &[10., 11., 12.], false, &[]).unwrap();
    assert_eq!(linear.values, vec![0, 1, 2]);
    assert_eq!(linear.key_times, vec![0., 0.5, 1.]);
    assert_eq!(linear.calculation_mode, "linear");
    assert_eq!((linear.begin_time, linear.duration), (10., 2.));

    let discrete = path::keyframes(3, &[10., 11., 12.], true, &[0]).unwrap();
    assert_eq!(discrete.values, vec![0, 1]);
    assert_eq!(discrete.key_times, vec![0., 0.5, 1.]);
    assert_eq!(discrete.calculation_mode, "discrete");

    let stepped = path::keyframes(3, &[10., 11., 12.], false, &[0, 2]).unwrap();
    assert_eq!(stepped.values, vec![0, 0, 1, 2]);
    assert_eq!(stepped.key_times, vec![0., 0.5, 0.5, 1.]);
}

/// MotionFrameProgress.swift:24-42.
#[test]
fn frame_progress_counts_jumps_reversals_and_steps() {
    let mut p = FrameProgress::new(None);
    p.add(0., 1.); // 0
    p.add(0.7, 0.3); // 0.7: a jump from below 0.05
    p.add(0.5, 0.5); // 0.5: a reversal under the 0.7 peak
    p.add(0., 0.); // no pixels: 0, another reversal
    p.add(1., 0.); // 1
    assert_eq!((p.jumps, p.reversals), (2, 2));
    assert!((p.max_step - 1.).abs() < 1e-12);
    let tabs = TravelSummary { moving_frames: 3, restarts: 1, peak: 12.4 };
    let fields = p.fields(5, &tabs);
    assert_eq!(fields["moving"], 5.);
    assert_eq!(fields["max_step"], 1.);
    assert_eq!(fields["tabs_peak_travel"], 12.);
    assert_eq!(fields.len(), 7);

    let mut loose = FrameProgress::new(Some(0.9));
    loose.add(0., 1.);
    loose.add(0.7, 0.3);
    assert_eq!(loose.jumps, 0);
    assert!((loose.max_step - 0.7).abs() < 1e-12);
}

/// MotionTravelSummary.swift:16-29.
#[test]
fn travel_summary_counts_moving_frames_and_restarts() {
    let samples: Vec<TraceSample> =
        [(0., 0.2), (1., 20.), (2., 10.), (3., 15.), (4., 0.4), (5., 30.)]
            .iter()
            .map(|(time, value)| TraceSample {
                name: "tabs.travel".into(),
                time: *time,
                value: *value,
            })
            .chain([TraceSample { name: "other".into(), time: 3.5, value: 99. }])
            .collect();
    let s = TravelSummary::new(&samples, "tabs.travel", 0.);
    assert_eq!(s, TravelSummary { moving_frames: 4, restarts: 2, peak: 30. });
    let late = TravelSummary::new(&samples, "tabs.travel", 2.5);
    // From 15: falls to 0.4, then 30 is a restart.
    assert_eq!(late, TravelSummary { moving_frames: 2, restarts: 1, peak: 30. });
}

/// MotionChanges.swift:54-61.
#[test]
fn each_change_posts_its_notification() {
    assert_eq!(
        path::change_notification(MotionChange::ReduceMotion),
        Some("Motion.reduceMotionDidChange")
    );
    assert_eq!(path::change_notification(MotionChange::Speed), Some("Motion.speedDidChange"));
    assert_eq!(path::change_notification(MotionChange::SystemReduceMotion), None);
}

// The ops

#[test]
fn path_ops_answer_through_call() {
    let r = ops::call(
        "motion.path.values",
        &json!({
            "position": [100, 10], "size": [50, 20], "keyPath": "position", "now": NOW,
            "animations": [{"kind": "basic", "keyPath": "position", "from": {"x": 0, "y": 0},
                            "to": {"x": 200, "y": 40}, "duration": 1}],
            "times": [NOW + 0.5, NOW + 2.]
        }),
    )
    .unwrap();
    assert_eq!(r["isExact"], json!(true));
    assert_eq!(r["end"], json!(NOW + 1.));
    assert_eq!(r["movesAfterNow"], json!(true));
    assert_eq!(r["values"], json!([[100., 20.], [100., 10.]]));

    let offsets = ops::call(
        "motion.path.offsets",
        &json!({"position": [100, 10], "keyPath": "position", "now": NOW,
                "animations": [{"kind": "basic", "keyPath": "position.x", "additive": true,
                                "from": -40, "to": 0, "duration": 1}],
                "times": [NOW]}),
    )
    .unwrap();
    assert_eq!(offsets["values"], json!([[-40., 0.]]));

    assert_eq!(ops::call("motion.path.kind", &json!({"width": 1, "height": 2})), Ok(json!("size")));
    assert_eq!(ops::call("motion.path.kind", &json!("x")), Ok(Value::Null));
    assert_eq!(
        ops::call("motion.path.times", &json!({"start": 0, "end": 1, "count": 2})),
        Ok(json!([0., 0.5, 1.]))
    );
    assert_eq!(ops::call("motion.path.sampleCount", &json!({"seconds": 0.25})), Ok(json!(30)));
    let k =
        ops::call("motion.path.keyframes", &json!({"count": 2, "times": [0, 1], "discrete": true}))
            .unwrap();
    assert_eq!(k["values"], json!([0]));
    assert_eq!(k["calculationMode"], json!("discrete"));
    let f = ops::call(
        "motion.path.frameProgress",
        &json!({"frames": [[0, 1], [0.7, 0.3]], "moving": 2}),
    )
    .unwrap();
    assert_eq!(f["progress"]["jumps"], json!(1));
    assert_eq!(f["fields"]["moving"], json!(2.));
    let t = ops::call(
        "motion.path.travelSummary",
        &json!({"name": "a", "samples": [{"name": "a", "time": 0, "value": 3}]}),
    )
    .unwrap();
    assert_eq!(t, json!({"movingFrames": 1, "restarts": 0, "peak": 3.}));
    assert_eq!(
        ops::call("motion.path.changeNotification", &json!({"change": "speed"})),
        Ok(json!("Motion.speedDidChange"))
    );
    assert_eq!(ops::call("motion.path.nope", &json!({})), Err(ops::OpError::Unknown));
}
