use super::*;

const RECENT: Option<Duration> = Some(Duration::from_secs(5));
const LONG_AGO: Option<Duration> = Some(Duration::from_secs(600));

#[test]
fn a_finished_turn_stays_on_a_mac_in_use() {
    for kind in ["completed", "failed", "chief", "terminal"] {
        assert!(stays_on_mac(true, kind, RECENT), "{kind}");
    }
}

#[test]
fn an_ask_always_reaches_the_phone() {
    for kind in ["question", "permission"] {
        assert!(!stays_on_mac(true, kind, RECENT), "{kind}");
    }
}

#[test]
fn an_idle_mac_sends_everything() {
    assert!(!stays_on_mac(true, "completed", LONG_AGO));
    assert!(!stays_on_mac(true, "completed", Some(PRESENT_WITHIN)));
}

#[test]
fn an_unreadable_clock_counts_as_away() {
    assert!(!stays_on_mac(true, "completed", None));
}

#[test]
fn off_by_default_changes_nothing() {
    assert!(!stays_on_mac(false, "completed", RECENT));
}

#[test]
fn an_unknown_kind_is_sent() {
    assert!(!stays_on_mac(true, "review", RECENT));
}
