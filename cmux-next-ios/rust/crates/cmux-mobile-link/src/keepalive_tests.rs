use super::*;

#[tokio::test(start_paused = true)]
async fn beats_of_every_period_fall_on_the_ten_second_grid() {
    let anchor = Instant::now();
    let at = |ms: u64| anchor + Duration::from_millis(ms);
    assert_eq!(next_beat_from(anchor, at(0), BEAT), at(10_000));
    assert_eq!(next_beat_from(anchor, at(9_999), BEAT), at(10_000));
    // Strictly after: a timer that fires on a beat waits for the next one.
    assert_eq!(next_beat_from(anchor, at(10_000), BEAT), at(20_000));
    assert_eq!(next_beat_from(anchor, at(10_001), CHIEF_PERIOD), at(20_000));
    assert_eq!(next_beat_from(anchor, at(1_000), Duration::from_millis(2500)), at(2_500));
    // Before the anchor the grid runs backwards from it.
    let later = at(20_000);
    assert_eq!(next_beat_from(later, at(0), BEAT), at(10_000));
    assert_eq!(next_beat_from(later, at(1), BEAT), at(10_000));
    assert_eq!(next_beat_from(later, at(10_000), BEAT), at(20_000));
    assert_eq!(next_beat_from(later, at(19_999), BEAT), at(20_000));
    // A Chief beat is always a link beat.
    for ms in (0..600_000).step_by(1_250) {
        let chief = next_beat_from(anchor, at(ms), CHIEF_PERIOD);
        assert_eq!(chief.duration_since(anchor).as_millis() % 10_000, 0);
    }
}

#[tokio::test(start_paused = true)]
async fn next_tick_is_todays_period_unless_aligned() {
    let now = Instant::now();
    assert_eq!(next_tick(now, BEAT, false), now + BEAT);
    let aligned = next_tick(now, BEAT, true);
    assert!(aligned > now && aligned <= now + BEAT);
    assert_eq!(next_beat(aligned - Duration::from_millis(1), BEAT), aligned);
}
