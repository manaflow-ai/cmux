//! Event-driven reconnect wait for [`Peer`] (`Peer::await_reconnect`).

use super::*;

#[cfg(all(test, acpmux_tests_rest))]
#[path = "peer_reconnect_wait_tests.rs"]
mod reconnect_wait_tests;

/// Remaining duration until `Link::coming_back` expires solely from `last_seen` age, if applicable.
fn coming_back_remaining(link: &Link, now: u64) -> Option<Duration> {
    if link.open || link.restarting || (link.attempts == 0 && link.down_since.is_none()) {
        return None;
    }
    let at = link.last_seen?;
    let remaining_ms =
        crate::peer_link::COMING_BACK_MS.saturating_sub(now.saturating_sub(at)).max(1);
    Some(Duration::from_millis(remaining_ms))
}

impl Peer {
    /// Wakes callers in `await_reconnect` whenever readiness or link state changes.
    pub(super) fn notify_ready(&self) {
        let _ = self.ready_changed.send_replace(self.takes_requests());
    }

    /// A link that is coming up or went down moments ago (a network blip, a path switch, the
    /// peer's daemon restarting) is usually back within seconds: a request waits that out
    /// (`LinkTimings::reconnect_wait`) instead of refusing the person at once. A link that has
    /// been down longer, or whose attempt failed while it waited, refuses now as before
    /// (`peer_unreachable`, retryable: the request was not sent).
    pub(crate) async fn await_reconnect(&self) -> Result<(), RpcError> {
        let wait = self.timings.reconnect_wait;
        if wait.is_zero() || !self.link().coming_back(crate::store::now_ms()) {
            return Err(self.unreachable_error());
        }
        // Subscribe before reading state so a readiness/link transition cannot be missed.
        let mut ready = self.ready_changed.subscribe();
        let deadline = tokio::time::Instant::now() + wait;
        loop {
            if self.takes_requests() {
                return Ok(());
            }
            let now = crate::store::now_ms();
            let link = self.link();
            if !link.coming_back(now) || self.stop.load(Ordering::SeqCst) {
                return Err(self.unreachable_error());
            }
            let wake_at = coming_back_remaining(&link, now)
                .map(|rem| tokio::time::Instant::now() + rem)
                .map_or(deadline, |at| at.min(deadline));
            match tokio::time::timeout_at(wake_at, ready.changed()).await {
                Ok(Ok(())) => continue,
                Ok(Err(_)) => return Err(self.unreachable_error()),
                Err(_) => {
                    if self.takes_requests() {
                        return Ok(());
                    }
                    if tokio::time::Instant::now() >= deadline {
                        return Err(self.unreachable_error());
                    }
                }
            }
        }
    }
}
