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
