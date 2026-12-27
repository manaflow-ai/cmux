//! Exact-deadline watch scheduling for `inference_gateway`.
//!
//! Replaces the unconditional 10 s `watch` interval (`8,640` wakeups/day) with
//! the next exact silence (`heard + silent_for`) or pending-body
//! (`min(pending_at) + pending_for`) deadline.

use std::collections::HashMap;
use std::time::Duration;

use tokio::time::Instant;

/// Request ids whose incomplete chunked body has been pending for at least `limit`.
pub(super) fn expired(
    since: &HashMap<String, Instant>,
    now: Instant,
    limit: Duration,
) -> Vec<String> {
    since
        .iter()
        .filter(|(_, at)| now.duration_since(**at) >= limit)
        .map(|(id, _)| id.clone())
        .collect()
}

/// Next instant when either the socket has been silent for `silent_for` or the
/// oldest incomplete chunked request body in `pending_at` reaches `pending_for`.
pub(super) fn next_watch_deadline(
    heard: Instant,
    pending_at: &HashMap<String, Instant>,
    silent_for: Duration,
    pending_for: Duration,
) -> Instant {
    let silent_at = heard.checked_add(silent_for).unwrap_or(heard);
    let oldest_pending_at = pending_at
        .values()
        .min()
        .copied()
        .map(|started| started.checked_add(pending_for).unwrap_or(started));
    match oldest_pending_at {
        Some(pending_deadline) => silent_at.min(pending_deadline),
        None => silent_at,
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn idle_watch_deadline_tracks_silence_budget_with_zero_intermediate_ticks() {
        let t0 = Instant::now();
        let pending = HashMap::new();
        let silent = Duration::from_secs(70);
        let pending_limit = Duration::from_secs(120);

        assert_eq!(
            next_watch_deadline(t0, &pending, silent, pending_limit),
            t0.checked_add(silent).unwrap_or(t0)
        );

        // Each 20 s pong pushes `heard` forward, so the deadline stays 70 s ahead and never fires.
        let t1 = t0.checked_add(Duration::from_secs(20)).unwrap_or(t0);
        let next = next_watch_deadline(t1, &pending, silent, pending_limit);
        assert_eq!(next, t1.checked_add(silent).unwrap_or(t1));
        assert!(next > t0.checked_add(silent).unwrap_or(t0));
    }

    #[test]
    fn pending_body_older_than_silence_deadline_wakes_at_exact_pending_expiry() {
        let t0 = Instant::now();
        let heard = t0.checked_add(Duration::from_secs(100)).unwrap_or(t0);
        let mut pending = HashMap::new();
        pending.insert("older".to_owned(), t0);
        pending.insert("newer".to_owned(), t0.checked_add(Duration::from_secs(40)).unwrap_or(t0));

        let silent = Duration::from_secs(70);
        let pending_limit = Duration::from_secs(120);
        // `older` expires at t0 + 120s, which is earlier than `heard + 70s` (t0 + 170s).
        let wake_at = next_watch_deadline(heard, &pending, silent, pending_limit);
        assert_eq!(wake_at, t0.checked_add(pending_limit).unwrap_or(t0));
        assert_eq!(expired(&pending, wake_at, pending_limit), vec!["older".to_owned()]);
    }
}
