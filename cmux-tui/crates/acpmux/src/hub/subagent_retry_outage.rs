//! A subagent an outage failed waits it out (`subagent_retry.rs`), as a cut turn does.

/// How long a refused connection is retried (6 h). Explicit capacity and rate holds have no
/// exhaustion deadline: lack of available quota is not an unrecoverable failure. They wait
/// until recovery or Stop, with capped, jittered backoff and a longer upstream Retry-After.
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
/// the automatic attempts are used up: connection outages at [`OUTAGE_HORIZON_MS`], other
/// transport errors after the configured waits. Capacity/rate holds wait out the provider.
/// Off (`[]`) stays off.
pub(super) fn attempt_delay(
    failure: &super::Failure,
    attempts: usize,
    delays: &[u64],
    helper_id: &str,
    now: u64,
) -> Option<u64> {
    if waits_out(failure, delays) {
        (matches!(failure.reason, "capacity" | "rate_limit")
            || now.saturating_sub(failure.at) < OUTAGE_HORIZON_MS)
            .then(|| {
                let backoff = super::super::auto_resume::capacity_wait(attempts, delays, helper_id);
                // The upstream's deadline is a minimum, even beyond our backoff cap. Measure it
                // from this failure, not each scheduling attempt, and stagger each helper so a
                // pool returning at once does not receive another synchronized storm.
                let reset = super::super::auto_resume::reset_hint::reset_at(
                    &failure.error,
                    None,
                    failure.at,
                );
                let remaining = reset.unwrap_or(now).saturating_sub(now);
                backoff.max(super::super::auto_resume::staggered(
                    remaining,
                    &format!("{helper_id}#{attempts}"),
                ))
            })
    } else {
        delays.get(attempts).map(|&delay| super::super::auto_resume::staggered(delay, helper_id))
    }
}

#[cfg(all(test, acpmux_tests_hub))]
#[path = "subagent_retry_outage_tests.rs"]
mod tests;
