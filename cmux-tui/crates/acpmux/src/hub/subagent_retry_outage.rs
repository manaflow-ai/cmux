//! A subagent an outage failed waits it out (`subagent_retry.rs`), as a cut turn does.

/// A refused-connection outage's attempts go on for 6 h. Capacity and HTTP 429 failures have no
/// horizon, so their subagent waits it out as a cut turn does (`auto_resume::waits_it_out`): one
/// attempt every `auto_resume::capacity_wait` (backing off to 5 min, jittered per chat and
/// attempt), so it never hammers the upstream. A refused connection keeps a bounded horizon.
pub(in crate::hub) const OUTAGE_HORIZON_MS: u64 = 6 * 60 * 60 * 1000;

/// Whether `failure`'s retries wait out an outage instead of running out with the configured
/// attempts: what a cut turn's continuation does for the same error.
pub(super) fn waits_out(failure: &super::Failure, delays: &[u64]) -> bool {
    use crate::protocol::session::RetryReason;
    let reason = match failure.reason {
        "capacity" => RetryReason::Capacity,
        "rate_limit" => RetryReason::RateLimit,
        "transport" => RetryReason::Transport,
        _ => return false,
    };
    super::super::auto_resume::waits_it_out(reason, &failure.error, delays)
}

/// The wait before attempt `attempts` (from 0) at `failure`, at `now` (Unix ms), or None once
/// the automatic attempts are used up. Capacity and rate-limit outages never return None.
/// Refused connections stop at [`OUTAGE_HORIZON_MS`], and other errors use configured waits.
/// Off (`[]`) stays off.
pub(super) fn attempt_delay(
    failure: &super::Failure,
    attempts: usize,
    delays: &[u64],
    session_id: &str,
    now: u64,
) -> Option<u64> {
    if waits_out(failure, delays) {
        let indefinite = matches!(failure.reason, "capacity" | "rate_limit");
        (indefinite || now.saturating_sub(failure.at) < OUTAGE_HORIZON_MS)
            .then(|| super::super::auto_resume::capacity_wait(attempts, delays, session_id))
    } else {
        delays.get(attempts).map(|&delay| super::super::auto_resume::staggered(delay, session_id))
    }
}

#[cfg(all(test, acpmux_tests_hub))]
#[path = "subagent_retry_outage_tests.rs"]
mod tests;
