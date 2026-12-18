use super::*;
use cmux_rd_proto::scroll_phase as ak;

#[test]
fn appkit_gesture_bits_map_to_cg_scroll_phases() {
    assert_eq!(cg_phase(0), cg_scroll::NONE);
    assert_eq!(cg_phase(ak::BEGAN), 1);
    assert_eq!(cg_phase(ak::CHANGED), 2);
    assert_eq!(cg_phase(ak::STATIONARY), 2);
    assert_eq!(cg_phase(ak::ENDED), 4);
    assert_eq!(cg_phase(ak::CANCELLED), 8);
    assert_eq!(cg_phase(ak::MAY_BEGIN), 128);
    // Several bits: an end wins over a start, a start over a change.
    assert_eq!(cg_phase(ak::BEGAN | ak::ENDED), cg_scroll::ENDED);
    assert_eq!(cg_phase(ak::ENDED | ak::CANCELLED), cg_scroll::CANCELLED);
    assert_eq!(cg_phase(ak::BEGAN | ak::CHANGED), cg_scroll::BEGAN);
}

#[test]
fn appkit_momentum_bits_map_to_cg_momentum_phases() {
    assert_eq!(cg_momentum(0), 0);
    assert_eq!(cg_momentum(ak::BEGAN), 1);
    assert_eq!(cg_momentum(ak::CHANGED), 2);
    assert_eq!(cg_momentum(ak::STATIONARY), 2);
    assert_eq!(cg_momentum(ak::ENDED), 3);
    assert_eq!(cg_momentum(ak::CANCELLED), 3);
    // AppKit never sends may-begin as a momentum phase: no momentum.
    assert_eq!(cg_momentum(ak::MAY_BEGIN), cg_momentum::NONE);
}

#[test]
fn whole_deltas_post_and_fractions_carry_within_a_gesture() {
    let mut s = PhasedScroll::new();
    let post = s.step(0, 250, true, ak::BEGAN, 0).expect("a begin posts");
    assert_eq!((post.x, post.y, post.scroll_phase, post.continuous), (0, 2, cg_scroll::BEGAN, 1));
    // 50 carried + 30 = 80: nothing whole, a change: not posted.
    assert_eq!(s.step(0, 30, true, ak::CHANGED, 0), None);
    // 80 + 40 = 120: one point, 20 carried.
    let post = s.step(0, 40, true, ak::CHANGED, 0).expect("whole");
    assert_eq!((post.y, post.scroll_phase, post.momentum_phase), (1, cg_scroll::CHANGED, 0));
    // Back the other way: 20 - 100 = -80 and -10 carry, nothing whole; then -110 is one point.
    assert_eq!(s.step(-10, -100, true, ak::CHANGED, 0), None);
    let post = s.step(0, -30, true, ak::CHANGED, 0).expect("whole");
    assert_eq!((post.x, post.y), (0, -1));
}

#[test]
fn phase_transitions_post_with_zero_deltas_and_changes_do_not() {
    for (phase, momentum, scroll_phase, momentum_phase) in [
        (ak::BEGAN, 0, cg_scroll::BEGAN, cg_momentum::NONE),
        (ak::MAY_BEGIN, 0, cg_scroll::MAY_BEGIN, cg_momentum::NONE),
        (ak::ENDED, 0, cg_scroll::ENDED, cg_momentum::NONE),
        (ak::CANCELLED, 0, cg_scroll::CANCELLED, cg_momentum::NONE),
        (0, ak::BEGAN, cg_scroll::NONE, cg_momentum::BEGIN),
        (0, ak::ENDED, cg_scroll::NONE, cg_momentum::END),
        (0, ak::CANCELLED, cg_scroll::NONE, cg_momentum::END),
    ] {
        let post = PhasedScroll::new().step(0, 0, true, phase, momentum);
        assert_eq!(
            post,
            Some(ScrollPost { x: 0, y: 0, scroll_phase, momentum_phase, continuous: 1 }),
            "phase {phase} momentum {momentum}"
        );
    }
    for (phase, momentum) in [(ak::CHANGED, 0), (ak::STATIONARY, 0), (0, ak::CHANGED), (0, 0)] {
        assert_eq!(PhasedScroll::new().step(0, 99, true, phase, momentum), None);
    }
}

#[test]
fn a_new_gesture_or_momentum_and_an_end_drop_the_remainder() {
    // An end drops what it carried: the next change starts from zero.
    let mut s = PhasedScroll::new();
    assert_eq!(s.step(0, 90, true, ak::CHANGED, 0), None);
    assert!(s.step(0, 0, true, ak::ENDED, 0).is_some());
    assert_eq!(s.step(0, 20, true, ak::CHANGED, 0), None, "90 was dropped at the end");
    // A begin, a may-begin and a momentum begin drop the previous remainder before adding.
    for (phase, momentum) in [(ak::BEGAN, 0), (ak::MAY_BEGIN, 0), (0, ak::BEGAN)] {
        let mut s = PhasedScroll::new();
        assert_eq!(s.step(0, 90, true, ak::CHANGED, 0), None);
        let post = s.step(0, 20, true, phase, momentum).expect("a start posts");
        assert_eq!(post.y, 0, "90 + 20 would have made one point");
        assert_eq!(s.step(0, 79, true, ak::CHANGED, 0), None, "20 + 79 is not whole");
        assert_eq!(s.step(0, 1, true, ak::CHANGED, 0).map(|p| p.y), Some(1));
    }
}

#[test]
fn a_whole_trackpad_flick_posts_begin_changes_end_and_momentum() {
    let mut s = PhasedScroll::new();
    let flick = [
        (0, ak::MAY_BEGIN, 0),
        (120, ak::BEGAN, 0),
        (330, ak::CHANGED, 0),
        (40, ak::CHANGED, 0),
        (0, ak::ENDED, 0),
        (500, 0, ak::BEGAN),
        (250, 0, ak::CHANGED),
        (30, 0, ak::CHANGED),
        (0, 0, ak::ENDED),
    ];
    let posted: Vec<(i32, i64, i64)> = flick
        .iter()
        .filter_map(|&(dy, phase, momentum)| s.step(0, dy, true, phase, momentum))
        .map(|p| (p.y, p.scroll_phase, p.momentum_phase))
        .collect();
    assert_eq!(
        posted,
        vec![
            (0, cg_scroll::MAY_BEGIN, cg_momentum::NONE),
            (1, cg_scroll::BEGAN, cg_momentum::NONE),
            (3, cg_scroll::CHANGED, cg_momentum::NONE),
            // 20 + 30 + 40 = 90 carried: the 40 alone posts nothing.
            (0, cg_scroll::ENDED, cg_momentum::NONE),
            (5, cg_scroll::NONE, cg_momentum::BEGIN),
            (2, cg_scroll::NONE, cg_momentum::CONTINUE),
            // 50 + 30 = 80: nothing whole until the end, which drops it.
            (0, cg_scroll::NONE, cg_momentum::END),
        ]
    );
}

#[test]
fn a_wheel_without_phases_scrolls_lines_like_a_plain_scroll() {
    let mut s = PhasedScroll::new();
    let post = s.step(-300, 100, false, 0, 0).expect("whole lines");
    assert_eq!(
        post,
        ScrollPost {
            x: -3,
            y: 1,
            scroll_phase: cg_scroll::NONE,
            momentum_phase: cg_momentum::NONE,
            continuous: 0
        }
    );
    assert_eq!(s.step(0, 50, false, 0, 0), None);
}

#[test]
fn starts_and_ends_name_the_transitions() {
    assert!(starts(ak::BEGAN, 0) && starts(ak::MAY_BEGIN, 0) && starts(0, ak::BEGAN));
    assert!(!starts(ak::CHANGED, ak::CHANGED) && !starts(0, ak::MAY_BEGIN));
    assert!(
        ends(ak::ENDED, 0)
            && ends(ak::CANCELLED, 0)
            && ends(0, ak::ENDED)
            && ends(0, ak::CANCELLED)
    );
    assert!(!ends(ak::CHANGED, ak::CHANGED) && !ends(ak::BEGAN, ak::BEGAN));
}
