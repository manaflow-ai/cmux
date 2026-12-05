use super::*;
use std::time::{Duration, Instant};

#[test]
fn reads_launchds_row_from_top() {
    let text = "Processes: 2250 total\nLoad Avg: 34.08\n\nPID #PORTS\n1   5891  \n";
    assert_eq!(parse_top(text), Some(5891));
}

#[test]
fn drops_tops_growth_mark() {
    assert_eq!(parse_top("PID #PORTS\n1   302795+ \n"), Some(302_795));
    assert_eq!(parse_top("PID #PORTS\n1   4297- \n"), Some(4297));
}

#[test]
fn no_launchd_row_is_no_reading() {
    assert_eq!(parse_top("PID #PORTS\n435  8491\n"), None);
    assert_eq!(parse_top(""), None);
}

#[test]
fn the_first_read_is_due_and_claims_the_slot() {
    let cache = Cache::new();
    let now = Instant::now();
    assert_eq!(cache.value(), None);
    assert!(cache.claim(now), "nothing read yet");
    assert!(!cache.claim(now), "one read at a time");
}

#[test]
fn a_stored_reading_holds_for_the_read_interval() {
    let cache = Cache::new();
    let t0 = Instant::now();
    assert!(cache.claim(t0));
    cache.store(Some(5_891), t0);
    assert_eq!(cache.value(), Some(5_891));
    assert!(!cache.claim(t0 + READ_EVERY - Duration::from_secs(1)));
    assert!(cache.claim(t0 + READ_EVERY));
}

#[test]
fn a_failed_read_keeps_the_last_value_and_waits_the_interval() {
    let cache = Cache::new();
    let t0 = Instant::now();
    assert!(cache.claim(t0));
    cache.store(Some(60_000), t0);
    let t1 = t0 + READ_EVERY;
    assert!(cache.claim(t1));
    cache.store(None, t1);
    assert_eq!(cache.value(), Some(60_000));
    assert!(!cache.claim(t1 + Duration::from_secs(1)));
}

#[test]
fn the_reason_names_the_count_and_the_cap() {
    // 2026-12-05 03:10 PT: launchd's highest port name, 3 minutes before the panic.
    let text = reason(302_795);
    assert!(text.contains("302795"), "{text}");
    assert!(text.contains("305834"), "{text}");
}
