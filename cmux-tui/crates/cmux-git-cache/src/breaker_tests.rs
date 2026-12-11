use super::*;

#[test]
fn one_failure_opens_it_and_one_probe_follows_the_cooldown() {
    let b = Breaker::new(Duration::from_millis(50));
    assert!(b.allow() && !b.is_open());
    b.failed();
    assert!(b.is_open());
    assert!(!b.allow(), "open: no request tries upstream");
    std::thread::sleep(Duration::from_millis(60));
    assert!(b.allow(), "cooldown over: one probe");
    assert!(!b.allow(), "the probe is the only one");
    b.succeeded();
    assert!(b.allow() && b.allow() && !b.is_open());
}

#[test]
fn gateway_errors_open_it_and_other_answers_close_it() {
    let b = Breaker::new(Duration::from_secs(60));
    for status in [502, 503, 504] {
        b.record(status);
        assert!(b.is_open(), "{status}");
        b.record(401);
        assert!(!b.is_open(), "401 after {status}");
    }
    b.record(500);
    assert!(!b.is_open());
}
