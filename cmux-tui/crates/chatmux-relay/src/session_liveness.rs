//! Event- and deadline-driven suspend and read-liveness tracking for a relay
//! WebSocket connection.
//!
//! Replaces the unconditional 5 s `LIVENESS_CHECK_INTERVAL` polling timer in
//! `session.rs` (`17,280` idle wakeups/day) with:
//! - an exact read-liveness deadline (`last_inbound + read_liveness_deadline`),
//!   which never fires while heartbeats are acknowledged (`0` idle wakeups/day);
//! - wall-vs-monotonic suspend/clock-jump checks run on existing heartbeats,
//!   outbound traffic, socket closes/errors, and read-deadline expiry.

use std::time::Duration;

use tokio::time::Instant;

use crate::error::RelayError;

/// Wall clock moving more than this relative to the monotonic clock between
/// two liveness samples means the host slept under us (or the guest clock
/// was stepped); either way the peer likely closed the socket while this
/// process was not running, and no FIN/RST will ever arrive.
pub(crate) const SUSPEND_CLOCK_JUMP: Duration = Duration::from_secs(30);
/// The server answers every heartbeat with `heartbeat_ack` and marks a
/// relay stale after 3 heartbeat intervals + 10s (the Relay DO `presence()`
/// rule). Use the same budget here: a socket with no inbound traffic for
/// that long is dead, whatever the OS says about the TCP connection.
pub(crate) const READ_LIVENESS_HEARTBEATS: u32 = 3;
pub(crate) const READ_LIVENESS_GRACE: Duration = Duration::from_secs(10);
/// Before hello_accepted names the negotiated cadence, budget for the
/// server-default 20s heartbeat interval.
pub(crate) const PRE_HELLO_READ_DEADLINE: Duration = Duration::from_secs(70);

/// True when the wall clock moved more than `threshold` relative to the
/// monotonic clock between two liveness samples. Deltas, not absolutes: a
/// wall clock that is wrong but ticking (a guest that never resynced after
/// a pause) advances in step with the monotonic clock and never trips this;
/// a host suspend advances the wall clock while the monotonic clock stands
/// still, and a clock step moves it without any monotonic time passing.
pub(crate) fn clock_jumped(
    wall_delta_ms: i64,
    monotonic_delta: Duration,
    threshold: Duration,
) -> bool {
    let monotonic_ms = i64::try_from(monotonic_delta.as_millis()).unwrap_or(i64::MAX);
    let threshold_ms = i64::try_from(threshold.as_millis()).unwrap_or(i64::MAX);
    wall_delta_ms.saturating_sub(monotonic_ms).saturating_abs() > threshold_ms
}

/// How long a socket may stay silent before it is treated as dead. Follows
/// the negotiated heartbeat cadence once hello_accepted names it.
pub(crate) fn read_liveness_deadline(heartbeat_interval: Option<Duration>) -> Duration {
    match heartbeat_interval {
        Some(interval) => {
            interval.saturating_mul(READ_LIVENESS_HEARTBEATS).saturating_add(READ_LIVENESS_GRACE)
        }
        None => PRE_HELLO_READ_DEADLINE,
    }
}

/// Per-connection suspend and read-liveness tracker driven by exact deadlines
/// and existing traffic/heartbeat wakeups rather than a fixed polling interval.
pub(crate) struct SessionLiveness {
    last_inbound: Instant,
    last_wall_ms: i64,
    last_monotonic: Instant,
    heartbeat_interval: Option<Duration>,
}

impl SessionLiveness {
    pub(crate) fn new(wall_ms: i64, now: Instant) -> Self {
        Self {
            last_inbound: now,
            last_wall_ms: wall_ms,
            last_monotonic: now,
            heartbeat_interval: None,
        }
    }

    pub(crate) fn set_heartbeat_interval(&mut self, interval: Duration) {
        self.heartbeat_interval = Some(interval);
    }

    pub(crate) fn note_inbound(&mut self, now: Instant) {
        self.last_inbound = now;
    }

    pub(crate) fn read_deadline(&self) -> Instant {
        self.last_inbound
            .checked_add(read_liveness_deadline(self.heartbeat_interval))
            .unwrap_or(self.last_inbound)
    }

    pub(crate) fn check_clock_jump(
        &mut self,
        wall_ms: i64,
        now: Instant,
    ) -> Result<(), RelayError> {
        let wall_delta_ms = wall_ms.saturating_sub(self.last_wall_ms);
        let monotonic_delta = now.saturating_duration_since(self.last_monotonic);
        self.last_wall_ms = wall_ms;
        self.last_monotonic = now;
        if clock_jumped(wall_delta_ms, monotonic_delta, SUSPEND_CLOCK_JUMP) {
            return Err(RelayError::wake_redial(format!(
                "the host slept or its clock jumped ({wall_delta_ms}ms of wall time \
                 across {}ms of run time); the socket peer is presumed gone",
                monotonic_delta.as_millis()
            )));
        }
        Ok(())
    }

    pub(crate) fn check_read_deadline(
        &mut self,
        wall_ms: i64,
        now: Instant,
    ) -> Result<(), RelayError> {
        self.check_clock_jump(wall_ms, now)?;
        let idle = now.saturating_duration_since(self.last_inbound);
        let deadline = read_liveness_deadline(self.heartbeat_interval);
        if idle >= deadline {
            return Err(RelayError::wake_redial(format!(
                "no server traffic for {}s (deadline {}s); the socket is presumed dead",
                idle.as_secs(),
                deadline.as_secs()
            )));
        }
        Ok(())
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn healthy_heartbeats_push_read_deadline_forward_without_triggering() {
        let t0 = Instant::now();
        let wall0 = 1_700_000_000_000_i64;
        let mut liveness = SessionLiveness::new(wall0, t0);
        assert_eq!(liveness.read_deadline(), t0.checked_add(PRE_HELLO_READ_DEADLINE).unwrap_or(t0));

        liveness.set_heartbeat_interval(Duration::from_secs(20));
        assert_eq!(liveness.read_deadline(), t0.checked_add(Duration::from_secs(70)).unwrap_or(t0));

        // Each 20 s heartbeat + ack advances last_inbound and stays well ahead of the 70 s deadline.
        let mut now = t0;
        let mut wall = wall0;
        for _ in 0..10 {
            now = now.checked_add(Duration::from_secs(20)).unwrap_or(now);
            wall = wall.saturating_add(20_000);
            assert!(now < liveness.read_deadline());
            assert!(liveness.check_clock_jump(wall, now).is_ok());
            liveness.note_inbound(now);
            assert_eq!(
                liveness.read_deadline(),
                now.checked_add(Duration::from_secs(70)).unwrap_or(now)
            );
        }
    }

    #[test]
    fn clock_jump_triggers_wake_redial_on_next_heartbeat_check() {
        let t0 = Instant::now();
        let wall0 = 1_700_000_000_000_i64;
        let mut liveness = SessionLiveness::new(wall0, t0);
        liveness.set_heartbeat_interval(Duration::from_secs(20));

        // Host paused 90 s: wall advances 110 s across 20 s of monotonic time.
        let t1 = t0.checked_add(Duration::from_secs(20)).unwrap_or(t0);
        assert!(matches!(
            liveness.check_clock_jump(wall0.saturating_add(110_000), t1),
            Err(ref err) if err.message().contains("host slept or its clock jumped")
        ));
    }

    #[test]
    fn silent_peer_triggers_wake_redial_at_exact_read_deadline() {
        let t0 = Instant::now();
        let wall0 = 1_700_000_000_000_i64;
        let mut liveness = SessionLiveness::new(wall0, t0);
        liveness.set_heartbeat_interval(Duration::from_secs(15));
        let deadline = read_liveness_deadline(Some(Duration::from_secs(15)));
        assert_eq!(deadline, Duration::from_secs(55));

        let before = t0.checked_add(Duration::from_secs(54)).unwrap_or(t0);
        assert!(liveness.check_read_deadline(wall0.saturating_add(54_000), before).is_ok());

        let at = t0.checked_add(deadline).unwrap_or(t0);
        assert!(matches!(
            liveness.check_read_deadline(wall0.saturating_add(55_000), at),
            Err(ref err) if err.message().contains("no server traffic for 55s (deadline 55s)")
        ));
    }
}
