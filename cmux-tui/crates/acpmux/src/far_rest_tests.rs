//! A far machine's rest (`far_rest.rs`), in ticked time.

use super::*;

/// The answers to pings already on their way as the machine pauses do not end its rest, whatever
/// their number; a record long after does, and so does the machine's own word.
#[tokio::test(start_paused = true)]
async fn records_on_the_way_into_the_pause_do_not_end_the_rest() {
    let rest = FarRest::default();
    assert!(!rest.heard(), "a machine that never says it pauses never rests");
    assert!(!rest.resting());
    rest.pausing();
    for _ in 0..8 {
        assert!(!rest.heard());
        tokio::time::advance(Duration::from_millis(500)).await;
    }
    assert!(rest.resting());
    tokio::time::advance(Duration::from_secs(600)).await;
    assert!(rest.resting(), "a pause has no bound");
    assert!(rest.heard(), "a record from it long after: it runs");
    assert!(!rest.resting());
    rest.pausing();
    assert!(rest.end());
    assert!(!rest.resting() && !rest.end());
}

/// Every circuit and the peer link of one daemon read one rest; another daemon has its own.
#[tokio::test(start_paused = true)]
async fn one_rest_per_daemon() {
    let rests = FarRests::default();
    rests.of("a").pausing();
    assert!(rests.of("a").resting());
    assert!(!rests.of("b").resting());
}

/// The note arrives after a person's dial began and before its circuit opens: the dial still opens
/// it. This daemon's own opens do not.
#[tokio::test(start_paused = true)]
async fn a_dial_opens_its_circuit_though_the_note_comes_first() {
    let rest = FarRest::default();
    assert!(rest.admits(Opens::Own));
    rest.end();
    rest.pausing();
    assert!(!rest.admits(Opens::Own), "a hold or a reopen waits");
    assert!(rest.resting());
    assert!(rest.admits(Opens::Use), "what a person asked for goes through");
    assert!(!rest.resting(), "and it is the wake");
}

/// The hub as each daemon sees it: a machine that runs is heard every 10 s, the book it serves is
/// up to 5 s old, and this daemon reads it every 10 s.
async fn book_until_back(rest: &FarRests, heard: impl Fn(u64) -> u64, most: u64) -> Option<u64> {
    let started = Instant::now();
    for _ in 0..most {
        tokio::time::advance(Duration::from_secs(1)).await;
        let at = started.elapsed().as_secs();
        if at % 10 == 0 {
            let read = BTreeMap::from([("m".to_owned(), heard(at / 5 * 5))]);
            rest.book(&read);
        }
        if !rest.of("m").resting() {
            return Some(at);
        }
    }
    None
}

/// No circuit is left to hear the machine on. Its last heartbeats before the pause, read after it,
/// are no sign of life in 10 minutes; one from after another device woke it is, within 25 s.
#[tokio::test(start_paused = true)]
async fn the_hubs_book_says_a_machine_is_back_that_another_device_woke() {
    const WOKEN: u64 = 600;
    for beats_after in 0..=10 {
        let rests = FarRests::default();
        rests.book(&BTreeMap::from([("m".to_owned(), 1_000)]));
        rests.of("m").pausing();
        // It beat 1 s before the pause, which no read here had seen yet.
        let heard = |at: u64| match at.checked_sub(WOKEN + beats_after) {
            Some(late) => 2_000_000 + late / 10 * 10_000,
            None => 1_999,
        };
        let back = book_until_back(&rests, heard, 700).await.expect("it is back");
        assert!(back > WOKEN, "read as back at {back} s, asleep until {WOKEN} s");
        assert!(back <= WOKEN + 25, "{} s after it woke", back - WOKEN);
    }
}
