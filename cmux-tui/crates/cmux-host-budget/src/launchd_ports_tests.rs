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
fn only_rows_under_the_header_count() {
    assert_eq!(parse_top("1 2 3\nPID #PORTS\n1   5891\n"), Some(5891));
    assert_eq!(parse_top("1   5891\n"), None);
}

#[test]
fn a_shortened_count_reads_as_its_lowest() {
    assert_eq!(parse_top("PID #PORTS\n1   302K+\n"), Some(302_000));
    assert_eq!(parse_top("PID #PORTS\n1   1M\n"), Some(1_000_000));
    assert_eq!(parse_top("PID #PORTS\n1   K\n"), None);
}

#[test]
fn the_first_read_is_due_and_claims_the_slot() {
    let cache = Cache::new();
    let now = Instant::now();
    assert_eq!(cache.value(now), None);
    assert!(cache.claim(now).is_some());
    assert_eq!(cache.claim(now), None, "one read at a time");
}

#[test]
fn a_stored_reading_holds_for_the_read_interval() {
    let cache = Cache::new();
    let t0 = Instant::now();
    let ticket = cache.claim(t0).expect("due");
    cache.store(ticket, Some(5_891), t0);
    assert_eq!(cache.value(t0), Some(5_891));
    assert_eq!(cache.claim(t0 + READ_EVERY - Duration::from_secs(1)), None);
    assert!(cache.claim(t0 + READ_EVERY).is_some());
}

#[test]
fn a_failed_read_keeps_the_last_value_and_waits_the_interval() {
    let cache = Cache::new();
    let t0 = Instant::now();
    let first = cache.claim(t0).expect("due");
    cache.store(first, Some(60_000), t0);
    let t1 = t0 + READ_EVERY;
    let second = cache.claim(t1).expect("due");
    cache.store(second, None, t1);
    assert_eq!(cache.value(t1), Some(60_000));
    assert_eq!(cache.claim(t1 + Duration::from_secs(1)), None);
}

#[test]
fn a_value_with_no_good_read_since_goes_stale() {
    let cache = Cache::new();
    let t0 = Instant::now();
    let ticket = cache.claim(t0).expect("due");
    cache.store(ticket, Some(60_000), t0);
    assert_eq!(cache.value(t0 + STALE_AFTER - Duration::from_secs(1)), Some(60_000));
    assert_eq!(cache.value(t0 + STALE_AFTER), None);
}

#[test]
fn a_hung_read_is_given_up_and_the_next_read_waits_the_interval() {
    let cache = Cache::new();
    let t0 = Instant::now();
    let hung = cache.claim(t0).expect("due");
    assert_eq!(cache.claim(t0 + READ_TIMEOUT - Duration::from_secs(1)), None);
    // Given up at the timeout: it counts as a failed read at t0, so no read starts yet.
    assert_eq!(cache.claim(t0 + READ_TIMEOUT), None);
    // Its late answer changes nothing; the next read starts on time.
    cache.store(hung, Some(1), t0 + READ_TIMEOUT);
    assert_eq!(cache.value(t0 + READ_TIMEOUT), None);
    let next = cache.claim(t0 + READ_EVERY).expect("due");
    cache.store(next, Some(5_900), t0 + READ_EVERY);
    assert_eq!(cache.value(t0 + READ_EVERY), Some(5_900));
}

#[test]
fn a_late_answer_never_ends_the_read_after_it() {
    let cache = Cache::new();
    let t0 = Instant::now();
    let hung = cache.claim(t0).expect("due");
    let t1 = t0 + READ_EVERY;
    assert_eq!(cache.claim(t1), Some(hung + 1));
    cache.store(hung, Some(1), t1);
    assert_eq!(cache.claim(t1), None, "the newer read still runs");
}

#[cfg(target_os = "macos")]
#[test]
fn top_reads_launchds_count_on_this_mac() {
    let ports = read_top().expect("top answers for pid 1");
    assert!(ports > 0 && ports < PORT_CAP, "{ports}");
}

#[test]
fn the_reason_names_the_count_and_the_cap() {
    // 2026-12-05 03:10 PT: launchd's highest port name, 3 minutes before the panic.
    let text = reason(302_795);
    assert!(text.contains("302795"), "{text}");
    assert!(text.contains("305834"), "{text}");
}
