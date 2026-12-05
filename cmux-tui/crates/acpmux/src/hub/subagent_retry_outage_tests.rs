use super::super::Failure;
use super::*;

#[test]
fn a_subagent_rate_hold_honors_retry_after_and_staggers_the_storm() {
    let failure = Failure {
        agent_id: "a1".into(),
        error: "API Error: 429 rate_limit_error; Retry-After: 600".into(),
        reason: "rate_limit",
        at: 1_000,
        idle: false,
        wait: None,
    };
    let waits: std::collections::HashSet<_> = (0..12)
        .map(|i| {
            let delay = attempt_delay(&failure, 9, &[10], &format!("s/helper-{i}"), 1_000)
                .expect("a rate hold must survive the configured retry count");
            assert!((600_000..=720_000).contains(&delay), "{delay}");
            delay
        })
        .collect();
    assert!(waits.len() > 1, "helpers must not all hit the pool together");
    assert!(attempt_delay(&failure, 9, &[10], "s/helper-1", 601_000).unwrap() < 600_000);
    assert!(attempt_delay(&failure, 0, &[], "s/helper-1", 1_000).is_none());
    let date = Failure {
        error: "API Error: 429; Retry-After: Thu, 01 Jan 1970 00:10:01 GMT".into(),
        ..failure
    };
    let remaining = attempt_delay(&date, 9, &[10], "s/helper-1", 301_000).unwrap();
    assert!((300_000..=360_000).contains(&remaining), "{remaining}");
    assert!(attempt_delay(&date, 9, &[10], "s/helper-1", 601_000).unwrap() < 300_000);
}

/// A subagent an outage failed waits it out past the configured attempts, with capped,
/// jittered waits; connections retain their horizon and streams their configured attempts. Before,
/// a 529 or "no non-exhausted accounts" outage longer than the four attempts (about 26 min)
/// left its helpers failed until their coordinator sent "continue" by hand.
#[test]
fn capacity_waits_for_recovery_and_transport_keeps_its_horizon() {
    let failure = |reason: &'static str, error: &str| Failure {
        agent_id: "a1".into(),
        error: error.into(),
        reason,
        at: 1_000,
        idle: false,
        wait: None,
    };
    let delays = crate::hub::auto_resume::DEFAULT_DELAYS_MS.to_vec();
    let max = crate::hub::auto_resume::CAPACITY_MAX_WAIT_MS;
    let overloaded = failure("capacity", "API Error: Repeated 529 Overloaded errors.");
    let pool = failure(
        "capacity",
        "API Error: 503 no non-exhausted claude accounts available; retry after 331s",
    );
    let refused = failure("transport", "connect ECONNREFUSED 127.0.0.1:8787");
    let rate = failure("rate_limit", "API Error: 429 rate_limit_error");
    let dropped = failure("transport", "API Error: socket hang up (ECONNRESET)");
    for f in [&overloaded, &pool, &refused, &rate] {
        assert!(waits_out(f, &delays), "{}", f.error);
        for attempt in 0..40 {
            let wait = attempt_delay(f, attempt, &delays, "s", f.at + 60_000)
                .unwrap_or_else(|| panic!("{} gave up at attempt {attempt}", f.error));
            // Jittered up to a fifth later, never past the cap by more.
            assert!(wait > 0 && wait <= max + max / 5, "{wait}");
        }
        // Capacity stays recoverable beyond the transport horizon.
        assert!(attempt_delay(f, 80, &delays, "s", f.at + OUTAGE_HORIZON_MS - 1).is_some());
        assert_eq!(
            attempt_delay(f, 80, &delays, "s", f.at + OUTAGE_HORIZON_MS).is_some(),
            f.reason != "transport"
        );
        // Off stays off.
        assert!(attempt_delay(f, 0, &[], "s", f.at).is_none());
    }
    assert!(!waits_out(&dropped, &delays));
    let last = delays.len() - 1;
    assert!(attempt_delay(&dropped, last, &delays, "s", 2_000).is_some());
    assert!(attempt_delay(&dropped, delays.len(), &delays, "s", 2_000).is_none());
}
