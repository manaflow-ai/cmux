use super::*;

const MIN: u64 = 60_000;

#[test]
fn three_first_turns_failing_in_a_row_mark_the_host_dying_until_one_answers() {
    let mut ft = FirstTurns::default();
    let t = 1_000 * MIN;
    ft.record(t, true);
    ft.record(t + MIN, true);
    assert!(!ft.dying(t + 2 * MIN), "two failures are not yet a run");
    ft.record(t + 2 * MIN, true);
    assert!(ft.dying(t + 3 * MIN));
    let r = ft.reading(t + 3 * MIN);
    assert_eq!((r["dying"].as_bool(), r["deathsInARow"].as_u64()), (Some(true), Some(3)));
    // One answered first turn clears it.
    ft.record(t + 4 * MIN, false);
    assert!(!ft.dying(t + 4 * MIN));
}

#[test]
fn an_old_run_of_failures_does_not_hold_a_host() {
    let mut ft = FirstTurns::default();
    for i in 0..5 {
        ft.record(i * MIN, true);
    }
    assert!(ft.dying(4 * MIN + RECENT_MS));
    assert!(!ft.dying(4 * MIN + RECENT_MS + 1));
}

#[test]
fn the_record_stays_constant_size() {
    let mut ft = FirstTurns::default();
    for i in 0..1000 {
        ft.record(i, i % 7 == 0);
    }
    assert_eq!(ft.outcomes.len(), KEPT);
}

#[test]
fn refusal_reads_the_health_reading_and_an_older_build_is_never_refused() {
    assert_eq!(refusal(&json!({})), None, "no firstTurns: an older build");
    assert_eq!(refusal(&json!({"firstTurns": {"dying": false, "deathsInARow": 1}})), None);
    let why = refusal(
        &json!({"firstTurns": {"dying": true, "deathsInARow": 4, "lastDeathAgoMs": 5 * MIN}}),
    )
    .unwrap();
    assert!(
        why.starts_with("its last 4 sessions died at their first turn, the last 5m ago"),
        "{why}"
    );
}
