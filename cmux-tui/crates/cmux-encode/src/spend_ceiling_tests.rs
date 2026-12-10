use super::*;

/// A frame of an encoder whose own choice is `own` QP, under `ceiling`: about `k * 2^(-qp/6)`.
fn frame_bytes(k: f64, own: u8, ceiling: Option<u8>) -> usize {
    let qp = ceiling.map_or(own, |c| own.min(c));
    (k * 2f64.powf(-f64::from(qp) / 6.0)) as usize
}

/// A ceiling past a new session's settling frames.
fn settled() -> SpendCeiling {
    let mut s = SpendCeiling::default();
    for _ in 0..SETTLE {
        assert!(!s.observe(1, 1_000, false), "a new session's first frames are not measured");
    }
    s
}

/// One window; a changed ceiling goes on a new session at once (the encoder waits for
/// [`SpendCeiling::due`]), which then settles.
fn window(s: &mut SpendCeiling, bytes: usize, budget: usize, slow: bool) -> bool {
    let mut changed = false;
    for _ in 0..WINDOW {
        changed |= s.observe(bytes, budget, slow);
    }
    if changed {
        s.rebuilt();
        for _ in 0..SETTLE {
            s.observe(bytes, budget, slow);
        }
    }
    changed
}

#[test]
fn under_target_it_steps_down_to_its_lowest() {
    let mut s = settled();
    assert_eq!(s.ceiling(), None, "none until a window has been seen");
    for _ in 0..WINDOW - 1 {
        assert!(!s.observe(40_000, 312_500, false), "no decision before a full window");
    }
    // 20 Mbps against 150 Mbps at 60 fps: far under, so from none to the start.
    assert!(s.observe(40_000, 312_500, false));
    assert_eq!(s.ceiling(), Some(START));
    s.rebuilt();
    for _ in 0..SETTLE {
        s.observe(40_000, 312_500, false);
    }
    // Far under (under half of UNDER): two steps a window.
    window(&mut s, 40_000, 312_500, false);
    assert_eq!(s.ceiling(), Some(START - 2));
    // A little under: one step.
    window(&mut s, 220_000, 312_500, false);
    assert_eq!(s.ceiling(), Some(START - 3));
    for _ in 0..40 {
        window(&mut s, 40_000, 312_500, false);
    }
    assert_eq!(s.ceiling(), Some(LOWEST), "never under the lowest");
}

#[test]
fn over_target_or_slow_it_steps_up_and_then_lifts() {
    let mut s = settled();
    window(&mut s, 1, 1_000, false);
    for _ in 0..40 {
        window(&mut s, 1, 1_000, false);
    }
    assert_eq!(s.ceiling(), Some(LOWEST));
    // QP 8's 535 Mbps against a 150 Mbps budget: up a step a window.
    window(&mut s, 1_100_000, 312_500, false);
    assert_eq!(s.ceiling(), Some(LOWEST + 1));
    // On target but slower than a frame interval (frame rate first): up as well.
    window(&mut s, 312_500, 312_500, true);
    assert_eq!(s.ceiling(), Some(LOWEST + 2));
    // A quarter slow is not too slow.
    for i in 0..WINDOW {
        s.observe(312_500, 312_500, i < WINDOW / 4);
    }
    assert_eq!(s.ceiling(), Some(LOWEST + 2));
    for _ in 0..40 {
        window(&mut s, 1_100_000, 312_500, false);
    }
    assert_eq!(s.ceiling(), None, "past the start the ceiling is lifted");
    assert!(!window(&mut s, 1_100_000, 312_500, false), "no ceiling stays none");
}

#[test]
fn at_target_it_settles_and_holds_within_one_step() {
    // An encoder that would code churn at QP 34 on its own (about 20 Mbps at 1080p60) and
    // 150 Mbps at about QP 16.6, under a 150 Mbps budget.
    let budget = 312_500;
    let k = budget as f64 * 2f64.powf(16.6 / 6.0);
    let own = 34;
    let mut s = SpendCeiling::default();
    let mut seen = Vec::new();
    let mut sessions = 0;
    for frame in 0..(MIN_GAP * 60) {
        if s.due() {
            s.rebuilt();
            sessions += 1;
        }
        s.observe(frame_bytes(k, own, s.on_session()), budget, false);
        if frame >= MIN_GAP * 20 {
            seen.push(s.on_session().expect("a ceiling while under its own choice"));
        }
    }
    let (lo, hi) = (*seen.iter().min().unwrap(), *seen.iter().max().unwrap());
    assert!(hi - lo <= 1, "settled ceilings {lo}-{hi} hunt more than one step");
    // From none to the target in a handful of new sessions, then none.
    assert!(sessions <= 12, "{sessions} new sessions");
    let spent = frame_bytes(k, own, Some(hi)) as f64 / budget as f64;
    assert!((UNDER..=OVER).contains(&spent), "settled at {spent} of the budget");
}

#[test]
fn reset_forgets_the_ceiling_and_the_window() {
    let mut s = settled();
    window(&mut s, 1, 1_000, false);
    s.observe(1, 1_000, false);
    s.reset();
    assert_eq!(s, SpendCeiling::default());
}

#[test]
fn a_changed_ceiling_waits_for_a_new_session_and_is_not_measured_meanwhile() {
    // From a fresh session: a change decided, not in effect until the next session.
    let mut s = settled();
    for _ in 0..WINDOW {
        s.observe(40_000, 312_500, false);
    }
    assert_eq!((s.ceiling(), s.on_session()), (Some(START), None));
    assert!(!s.due(), "not before MIN_GAP frames of the session");
    // Frames under the old ceiling say nothing about the new one: no further step.
    while !s.due() {
        assert!(!s.observe(40_000, 312_500, false));
    }
    assert_eq!(s.ceiling(), Some(START));
    s.rebuilt();
    assert_eq!(s.on_session(), Some(START));
    assert!(!s.due());
    // The new session's first frames (several times the steady size) are not measured.
    for _ in 0..SETTLE {
        assert!(!s.observe(5_000_000, 312_500, false));
    }
    assert_eq!(s.ceiling(), Some(START));
}

#[test]
fn a_step_up_that_underspends_goes_back_and_holds() {
    // An encoder that spends 175 Mbps at QP 20 and 85 at QP 21 against a 150 Mbps budget.
    let budget = 312_500;
    let at = |c: Option<u8>| match c {
        Some(c) if c <= 20 => 365_000,
        _ => 177_000,
    };
    let mut s = SpendCeiling::default();
    let mut sessions = 0;
    let mut seen = Vec::new();
    for frame in 0..(MIN_GAP * 40) {
        if s.due() {
            s.rebuilt();
            sessions += 1;
        }
        s.observe(at(s.on_session()), budget, false);
        if frame >= MIN_GAP * 20 {
            seen.push(s.on_session());
        }
    }
    assert!(seen.iter().all(|&c| c == Some(20)), "held at 20: {:?}", &seen[..8]);
    assert!(sessions <= 14, "{sessions} new sessions");
    // A larger overshoot (the budget fell) still raises it, and slow frames do, each from a
    // whole window of its own.
    s.rebuilt();
    for _ in 0..SETTLE {
        s.observe(1, budget, false);
    }
    let mut held = s.clone();
    window(&mut held, (budget as f64 * 1.4) as usize, budget, false);
    assert_eq!(held.ceiling(), Some(21));
    let mut slow = s.clone();
    window(&mut slow, budget, budget, true);
    assert_eq!(slow.ceiling(), Some(21));
}
