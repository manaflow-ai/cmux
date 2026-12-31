//! Punch holdoff, churn bounding, and terminal offer classification (child of
//! `hub_carrier_punch.rs`).

use std::time::{Duration, Instant};

use super::{CircuitLane, PUNCH_HOLD, PUNCH_HOLD_MAX, PUNCH_STABLE, Punches};

/// One machine's hold off the punch: until when, and the misses in a row that set it.
#[derive(Clone, Copy, Debug)]
pub(crate) struct PunchHold {
    pub(crate) until: Instant,
    pub(crate) misses: u32,
}

/// The hold after `misses` misses in a row: `PUNCH_HOLD` doubled per miss after the first,
/// never past `PUNCH_HOLD_MAX`, spread by `jitter` (0 to 1) over 75% to 125% so 200 peers'
/// holds do not end together.
pub(crate) fn hold_for(misses: u32, jitter: f64) -> Duration {
    let doubled = PUNCH_HOLD.saturating_mul(1u32 << misses.saturating_sub(1).min(16));
    let base = doubled.min(PUNCH_HOLD_MAX);
    base.mul_f64(0.75 + 0.5 * jitter.clamp(0.0, 1.0)).min(PUNCH_HOLD_MAX)
}

/// Whether an offer-stream dial failure indicates the far machine is persistently off or not
/// joined (so punch retries should back off exponentially rather than hammering every
/// `PUNCH_HOLD`).
pub(crate) fn is_terminal_offer_failure(why: &str) -> bool {
    why.contains("carrier.not_serving")
        || why.contains("machine.not_joined")
        || why.contains("machine.unknown")
}

impl Punches {
    pub(super) fn held_off(&self, daemon: &str) -> bool {
        self.held_off_at(daemon, Instant::now())
    }

    /// An ended hold keeps its count, so the next miss holds longer; only a punched link that
    /// lasted (`may_start`) forgets it.
    pub(crate) fn held_off_at(&self, daemon: &str, now: Instant) -> bool {
        let held = self.held.lock().unwrap_or_else(|e| e.into_inner());
        held.get(daemon).is_some_and(|h| now < h.until)
    }

    /// A punch to `daemon` failed (or its punched path did): hold it off, longer for each miss
    /// in a row.
    pub(crate) fn miss(&self, daemon: &str) {
        self.miss_at(daemon, Instant::now(), crate::peer_link::jitter());
    }

    /// A punch to `daemon` whose offer went unanswered: hold it off for one `PUNCH_HOLD`
    /// (jittered) without counting a miss, so a relay hiccup does not grow the hold the way a
    /// network that refuses every SYN does.
    pub(crate) fn pause(&self, daemon: &str) {
        self.pause_at(daemon, Instant::now(), crate::peer_link::jitter());
    }

    pub(crate) fn pause_at(&self, daemon: &str, now: Instant, jitter: f64) -> PunchHold {
        let mut held = self.held.lock().unwrap_or_else(|e| e.into_inner());
        let misses = held.get(daemon).map_or(0, |h| h.misses);
        let until = now + hold_for(1, jitter);
        let hold = match held.get(daemon) {
            Some(h) if h.until > until => *h,
            _ => PunchHold { until, misses },
        };
        held.insert(daemon.to_owned(), hold);
        hold
    }

    pub(crate) fn miss_at(&self, daemon: &str, now: Instant, jitter: f64) -> PunchHold {
        let mut held = self.held.lock().unwrap_or_else(|e| e.into_inner());
        let misses = held.get(daemon).map_or(0, |h| h.misses).saturating_add(1);
        let hold = PunchHold { until: now + hold_for(misses, jitter), misses };
        held.insert(daemon.to_owned(), hold);
        hold
    }

    /// The hold on `daemon` now, if any (tests).
    #[cfg(test)]
    pub(crate) fn hold(&self, daemon: &str) -> Option<PunchHold> {
        self.held.lock().unwrap_or_else(|e| e.into_inner()).get(daemon).copied()
    }

    /// A punch to `daemon` on `lane` connected at `now`.
    pub(crate) fn connected_at(&self, daemon: &str, lane: CircuitLane, now: Instant) {
        self.punched_at
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .insert((daemon.to_owned(), lane), now);
    }

    /// The punched circuit to `daemon` on `lane` ended because the far machine closed it (its
    /// acpmux restarted, as a self-update does). An occasional far close within `PUNCH_STABLE`
    /// is forgiven once so a single restart does not count as churn; repeated short-lived far
    /// closes within `PUNCH_STABLE` keep the churn record so the hold backs off instead of
    /// ping-ponging direct punches forever.
    pub(crate) fn far_closed(&self, daemon: &str, lane: CircuitLane) {
        self.far_closed_at(daemon, lane, Instant::now());
    }

    pub(crate) fn far_closed_at(&self, daemon: &str, lane: CircuitLane, now: Instant) {
        let key = (daemon.to_owned(), lane);
        let mut punched_at = self.punched_at.lock().unwrap_or_else(|e| e.into_inner());
        let Some(&at) = punched_at.get(&key) else {
            return;
        };
        if now.saturating_duration_since(at) >= PUNCH_STABLE {
            // The link lasted past the stability window: clear misses and any prior grace.
            punched_at.remove(&key);
            drop(punched_at);
            self.held.lock().unwrap_or_else(|e| e.into_inner()).remove(daemon);
            self.far_close_forgiven.lock().unwrap_or_else(|e| e.into_inner()).remove(&key);
            return;
        }
        let mut forgiven = self.far_close_forgiven.lock().unwrap_or_else(|e| e.into_inner());
        let already_forgiven = forgiven
            .get(&key)
            .is_some_and(|prev| now.saturating_duration_since(*prev) < PUNCH_STABLE);
        if already_forgiven {
            tracing::info!(
                "hub carrier punch: {daemon}'s punched {} circuit was closed by the far machine                  again within {:?}; counting as churn",
                lane.name(),
                PUNCH_STABLE
            );
            return;
        }
        punched_at.remove(&key);
        forgiven.insert(key, now);
        tracing::info!(
            "hub carrier punch: {daemon}'s punched {} circuit was closed by the far machine;              the next punch is not churn",
            lane.name()
        );
    }

    /// A punch to `daemon` on `lane` is wanted at `now`: whether it may start. One asked for
    /// within `PUNCH_STABLE` of the last that connected is churn (that link did not last): a
    /// miss, and no punch. One after a link that lasted forgets the misses.
    pub(crate) fn may_start(&self, daemon: &str, lane: CircuitLane, now: Instant) -> bool {
        let key = (daemon.to_owned(), lane);
        let last = self.punched_at.lock().unwrap_or_else(|e| e.into_inner()).remove(&key);
        match last {
            Some(at) if now.saturating_duration_since(at) < PUNCH_STABLE => {
                self.stats.churned.fetch_add(1, std::sync::atomic::Ordering::Relaxed);
                self.miss_at(daemon, now, crate::peer_link::jitter());
                false
            }
            Some(_) => {
                self.held.lock().unwrap_or_else(|e| e.into_inner()).remove(daemon);
                self.far_close_forgiven.lock().unwrap_or_else(|e| e.into_inner()).remove(&key);
                true
            }
            None => true,
        }
    }
}
