use std::time::Duration;

use super::{BACKOFF_MAX, BACKOFF_MIN, REPEAT_MIN, ROUND_MIN, Round, next_wait};

/// Every wait from the first failed ask on, for `fails` asks in a row.
fn waits(fails: usize) -> Vec<Duration> {
    let mut backoff = BACKOFF_MIN;
    (0..fails)
        .map(|_| {
            let (wait, next) = next_wait(&Round::Failed, backoff);
            backoff = next;
            wait
        })
        .collect()
}

#[test]
fn a_failed_ask_waits_at_most_the_bound() {
    // The toggle has 3 s to show the tree on the machine: an assignment the store has made
    // must not wait out a long backoff once the store answers again.
    assert!(BACKOFF_MAX < Duration::from_secs(3));
    assert!(waits(40).iter().all(|wait| *wait <= BACKOFF_MAX));
    assert_eq!(waits(40).last(), Some(&BACKOFF_MAX));
}

#[test]
fn failed_asks_double_from_the_first_wait() {
    assert_eq!(waits(3), [BACKOFF_MIN, BACKOFF_MIN * 2, BACKOFF_MIN * 4]);
}

#[test]
fn a_store_down_for_a_minute_costs_about_one_ask_per_bound() {
    let mut spent = Duration::ZERO;
    let mut asks = 0u32;
    let mut backoff = BACKOFF_MIN;
    while spent < Duration::from_secs(60) {
        let (wait, next) = next_wait(&Round::Failed, backoff);
        backoff = next;
        spent += wait;
        asks += 1;
    }
    assert!(asks <= 60 / BACKOFF_MAX.as_secs() as u32 + 4, "{asks} asks in a minute");
}

#[test]
fn a_read_round_resets_the_backoff() {
    for (round, floor) in [(Round::Done, ROUND_MIN), (Round::Repeat, REPEAT_MIN)] {
        assert_eq!(next_wait(&round, BACKOFF_MAX), (floor, BACKOFF_MIN));
    }
}
