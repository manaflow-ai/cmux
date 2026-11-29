use super::*;

#[test]
fn a_warm_up_wants_video_until_it_runs_out() {
    let now = Instant::now();
    let demand = Demand { users: 0, warm_until: Some(now + WARM_FOR) };
    assert!(demand.wanted(now));
    assert!(!demand.wanted(now + WARM_FOR));
    assert!(Demand { users: 1, warm_until: None }.wanted(now));
    assert!(!Demand::default().wanted(now));
}
