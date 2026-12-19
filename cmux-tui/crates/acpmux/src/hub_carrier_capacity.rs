//! A relay capacity refusal is not a dial's answer: every service dial
//! ([`HubCarrier::dial_service_report_early`]) rides the pair's open cheap kept circuit or waits
//! the relay out.
//!
//! Capacity refusals are shared per `(daemon, lane)` via [`CapacityCooldown`] with bounded jitter
//! so concurrent callers (`broker-forward`, `fleet-git-carrier`, `lane-gh`) do not reset to 250ms
//! in lockstep and pin the relay's circuit quota at 100%.

use std::collections::HashMap;
use std::sync::Mutex;
use std::sync::atomic::{AtomicU64, Ordering};
use std::time::{Duration, Instant};

use super::{CircuitLane, CircuitService, DialReport, HubCarrier, HubStream};

const COOLDOWN_STREAK_RESET: Duration = Duration::from_secs(30);
const COOLDOWN_IDLE: Duration = Duration::from_secs(60);
const COOLDOWN_MAX_ENTRIES: usize = 64;

#[derive(Clone, Copy, Debug)]
struct CooldownEntry {
    until: Instant,
    streak: usize,
    last_seen: Instant,
}

/// Shared per-`(daemon, lane)` cooldown for relay capacity refusals.
///
/// Never held across an `.await`. When any dial to `(daemon, lane)` receives a retryable relay
/// capacity refusal, the shared streak advances and sets a jittered cooldown deadline so new or
/// concurrent callers wait instead of immediately re-hitting the relay at `CAPACITY_WAITS[0]`.
#[derive(Default)]
pub(super) struct CapacityCooldown {
    entries: Mutex<HashMap<(String, CircuitLane), CooldownEntry>>,
    nonce: AtomicU64,
}

impl CapacityCooldown {
    pub(super) fn remaining(&self, daemon: &str, lane: CircuitLane, now: Instant) -> Option<Duration> {
        let entries = self.entries.lock().unwrap_or_else(|e| e.into_inner());
        entries
            .get(&(daemon.to_string(), lane))
            .and_then(|entry| entry.until.checked_duration_since(now))
            .filter(|d| !d.is_zero())
    }

    pub(super) fn record_refusal(
        &self,
        daemon: &str,
        lane: CircuitLane,
        waits: &[Duration],
        now: Instant,
    ) -> Duration {
        let max_wait = waits.last().copied().unwrap_or(Duration::ZERO);
        if waits.is_empty() || max_wait.is_zero() {
            return Duration::ZERO;
        }
        let mut entries = self.entries.lock().unwrap_or_else(|e| e.into_inner());
        if entries.len() >= COOLDOWN_MAX_ENTRIES {
            entries.retain(|_, e| now.saturating_duration_since(e.last_seen) < COOLDOWN_IDLE);
        }
        let key = (daemon.to_string(), lane);
        let streak = match entries.get(&key) {
            Some(prev) if now.saturating_duration_since(prev.last_seen) < COOLDOWN_STREAK_RESET => {
                (prev.streak + 1).min(waits.len().saturating_sub(1))
            }
            _ => 0,
        };
        let base = waits[streak];
        let jittered = self.jitter_wait(base, max_wait, now);
        let candidate_until = now + jittered;
        let until = entries
            .get(&key)
            .map(|prev| prev.until.max(candidate_until))
            .unwrap_or(candidate_until);
        entries.insert(key, CooldownEntry { until, streak, last_seen: now });
        until.saturating_duration_since(now)
    }

    pub(super) fn record_success(&self, daemon: &str, lane: CircuitLane) {
        let mut entries = self.entries.lock().unwrap_or_else(|e| e.into_inner());
        entries.remove(&(daemon.to_string(), lane));
    }

    fn jitter_wait(&self, base: Duration, cap: Duration, now: Instant) -> Duration {
        // Add 0..=249 permille (0..~25%) jitter so callers waking after a refusal do not hit the
        // relay in lockstep, while staying within `cap`.
        let n = self.nonce.fetch_add(1, Ordering::Relaxed);
        let mix = n
            .wrapping_mul(0x9e37_79b9_7f4a_7c15)
            .wrapping_add(now.elapsed().subsec_nanos() as u64);
        let permille = ((mix ^ (mix >> 17)) % 250) as u32;
        let extra = base.mul_f64(f64::from(permille) / 1000.0);
        base.saturating_add(extra).min(cap)
    }
}

impl CircuitLane {
    /// Pick the circuit before taking its open lock. Broker streams include whole git packs.
    /// Waiting for the receiving broker to classify them lets those bytes block a health probe
    /// on the same TCP stream. A health check opens with no bytes so it can hedge a silent dial.
    pub(super) fn for_stream(self, service: CircuitService, early: &[u8]) -> Self {
        if matches!(service, CircuitService::LaneGhBroker) && !early.is_empty() {
            let line = early.split(|b| *b == b'\n').next().unwrap_or_default();
            if super::broker::classify(line).cost == super::broker::Cost::Bulk {
                return Self::Bulk;
            }
        }
        self
    }

    /// A relay refusal must not put a bulk broker transfer back on the ping circuit.
    pub(super) fn can_borrow_cheap(self, service: CircuitService) -> bool {
        self == Self::Bulk
            && !matches!(
                service,
                CircuitService::LaneGhBroker | CircuitService::LaneGhBrokerResume { .. }
            )
    }
}

impl HubCarrier {
    /// [`Self::dial_service_report`] whose stream starts with `early` (at most
    /// [`mux::EARLY_BYTES`]): behind the OPEN on a kept circuit, else written once answered.
    /// A relay capacity refusal ([`capacity_refusal`]) is not the dial's answer: the dial rides
    /// the pair's open cheap circuit if eligible, otherwise tries its own circuit again after
    /// each of [`CAPACITY_WAITS`] coordinated via [`Self::capacity`]. The relay refuses before any
    /// of `early` leaves, so a second try sends nothing twice. Every service dial comes here: a
    /// machine call, a peer link, a move's pages, a forwarded port.
    pub(super) async fn dial_service_report_early(
        &self,
        daemon: &str,
        service: CircuitService,
        lane: CircuitLane,
        early: &[u8],
        report: &mut DialReport,
    ) -> Result<HubStream, String> {
        let lane = lane.for_stream(service, early);
        let (stream, last) = dial_past_capacity_shared(
            &self.capacity,
            daemon,
            lane,
            || self.kept_live(daemon, lane),
            || async move {
                let mut try_report = DialReport::default();
                self.dial_service_once(daemon, service, lane, early, &mut try_report)
                    .await
                    .map(|stream| (stream, try_report))
            },
            || async move {
                if !lane.can_borrow_cheap(service) || !self.kept_live(daemon, CircuitLane::Cheap) {
                    return None;
                }
                let mut try_report = DialReport::default();
                Some(
                    self.dial_service_once(
                        daemon,
                        service,
                        CircuitLane::Cheap,
                        early,
                        &mut try_report,
                    )
                    .await
                    .map(|stream| (stream, try_report)),
                )
            },
            &CAPACITY_WAITS,
        )
        .await?;
        *report = last;
        Ok(stream)
    }
}

/// How a relay words a circuit refusal it marked retryable (cmux-remote `read_until_allocation`:
/// a `retryable` relay Error is "relay allocation is temporarily unavailable (relay code CODE)").
/// Every such refusal is waited out, not only the slot's circuit quota or allocation rate
/// (`slot-circuit-capacity`) and a busy slot (`slot-busy`): the production relay worker
/// (cmux-platform `workers/cmux-remote-relay`) also marks `standby-capacity`, `daemon-offline`
/// (the far daemon is between registrations) and `internal-error` retryable, and the self-hosted
/// relay (`cmux-relay`) its slot, circuit and queue limits. Before, those failed a move at the
/// first refusal (session-move-gcp probe, 2026-11-30 13:14Z: "relay allocation is temporarily
/// unavailable" after the 503 fix). A relay's refusal of its ticket (`credential-unavailable`)
/// is not waited out: no redial renews it, and the link reports it as its offline reason.
const RETRYABLE_ALLOCATION: &str = "relay allocation is temporarily unavailable";
const NOT_CAPACITY: [&str; 1] = ["credential-unavailable"];

/// The waits between a dial's tries while the relay answers with a capacity refusal: about 16 s in
/// all, inside a move's own wait (`hub/transfer_pull.rs` `MOVE_WAIT`). Before, the first refusal
/// failed the move (`transfer.unreachable: ... slot-circuit-capacity`, a lane VM's round-trip
/// probe, 2026-11-27), and after cmux#62004 every dial but the move's page dial still did (a
/// machine call, a peer link, a send).
pub(crate) const CAPACITY_WAITS: [Duration; 6] = [
    Duration::from_millis(250),
    Duration::from_millis(500),
    Duration::from_secs(1),
    Duration::from_secs(2),
    Duration::from_secs(4),
    Duration::from_secs(8),
];

/// Whether `error` is a relay refusal it marked retryable ([`RETRYABLE_ALLOCATION`]), other than
/// one [`NOT_CAPACITY`] names.
pub(crate) fn capacity_refusal(error: &str) -> bool {
    error.contains(RETRYABLE_ALLOCATION) && !NOT_CAPACITY.iter().any(|code| error.contains(code))
}

/// `dial`, and on a capacity refusal ([`capacity_refusal`]): first `kept`, a stream on a kept
/// circuit already open (None: there is none), then `dial` again after each of `waits`. Any other
/// error is the dial's answer at once. A refusal past the last wait says how long it was retried.
pub(crate) async fn dial_past_capacity<T, D, DF, K, KF>(
    mut dial: D,
    mut kept: K,
    waits: &[Duration],
) -> Result<T, String>
where
    D: FnMut() -> DF,
    DF: std::future::Future<Output = Result<T, String>>,
    K: FnMut() -> KF,
    KF: std::future::Future<Output = Option<Result<T, String>>>,
{
    let mut waited = Duration::ZERO;
    let mut waits = waits.iter();
    loop {
        let error = match dial().await {
            Ok(stream) => return Ok(stream),
            Err(error) if capacity_refusal(&error) => error,
            Err(error) => return Err(error),
        };
        match kept().await {
            Some(Ok(stream)) => {
                tracing::info!(
                    "hub carrier: the relay refused a circuit for capacity ({error}); the dial rides \
                     the kept circuit"
                );
                return Ok(stream);
            }
            Some(Err(why)) => {
                tracing::debug!("hub carrier: the kept circuit took no stream: {why}");
            }
            None => {}
        }
        let Some(wait) = waits.next() else {
            return Err(format!(
                "{error}; refused again after {} ms of retries",
                waited.as_millis()
            ));
        };
        tracing::info!("hub carrier: the relay refused a circuit for capacity; again in {wait:?}");
        tokio::time::sleep(*wait).await;
        waited += *wait;
    }
}

async fn dial_past_capacity_shared<T, H, D, DF, K, KF>(
    cooldown: &CapacityCooldown,
    daemon: &str,
    lane: CircuitLane,
    mut has_kept: H,
    mut dial: D,
    mut kept: K,
    waits: &[Duration],
) -> Result<T, String>
where
    H: FnMut() -> bool,
    D: FnMut() -> DF,
    DF: std::future::Future<Output = Result<T, String>>,
    K: FnMut() -> KF,
    KF: std::future::Future<Output = Option<Result<T, String>>>,
{
    let budget: Duration = waits.iter().copied().sum();
    let max_retries = waits.len();
    let mut retries = 0usize;
    let mut waited = Duration::ZERO;
    loop {
        if !has_kept()
            && let Some(wait) = cooldown.remaining(daemon, lane, Instant::now())
            && waited < budget
        {
            let sleep_for = wait.min(budget.saturating_sub(waited));
            if !sleep_for.is_zero() {
                tokio::time::sleep(sleep_for).await;
                waited += sleep_for;
            }
        }
        let error = match dial().await {
            Ok(stream) => {
                cooldown.record_success(daemon, lane);
                return Ok(stream);
            }
            Err(error) if capacity_refusal(&error) => error,
            Err(error) => return Err(error),
        };
        match kept().await {
            Some(Ok(stream)) => {
                tracing::info!(
                    "hub carrier: the relay refused a circuit for capacity ({error}); the dial rides \
                     the kept circuit"
                );
                return Ok(stream);
            }
            Some(Err(why)) => {
                tracing::debug!("hub carrier: the kept circuit took no stream: {why}");
            }
            None => {}
        }
        if retries >= max_retries || waited >= budget {
            return Err(format!(
                "{error}; refused again after {} ms of retries",
                waited.as_millis()
            ));
        }
        retries += 1;
        let wait = cooldown
            .record_refusal(daemon, lane, waits, Instant::now())
            .min(budget.saturating_sub(waited));
        if wait.is_zero() {
            return Err(format!(
                "{error}; refused again after {} ms of retries",
                waited.as_millis()
            ));
        }
        tracing::info!("hub carrier: the relay refused a circuit for capacity; again in {wait:?}");
        tokio::time::sleep(wait).await;
        waited += wait;
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn shared_cooldown_escalates_across_callers_isolates_peers_and_clears_on_success() {
        let cooldown = CapacityCooldown::default();
        let waits = [
            Duration::from_millis(250),
            Duration::from_millis(500),
            Duration::from_secs(1),
        ];
        let t0 = Instant::now();

        let w1 = cooldown.record_refusal("peer-a", CircuitLane::Cheap, &waits, t0);
        assert!(w1 >= Duration::from_millis(250) && w1 <= Duration::from_millis(313), "{w1:?}");
        assert!(cooldown.remaining("peer-a", CircuitLane::Cheap, t0).is_some());
        assert!(cooldown.remaining("peer-b", CircuitLane::Cheap, t0).is_none());
        assert!(cooldown.remaining("peer-a", CircuitLane::Bulk, t0).is_none());

        // A second caller hitting a refusal shortly after advances the shared streak instead of
        // restarting at 250ms.
        let t1 = t0 + Duration::from_millis(50);
        let w2 = cooldown.record_refusal("peer-a", CircuitLane::Cheap, &waits, t1);
        assert!(w2 >= Duration::from_millis(500) && w2 <= Duration::from_millis(625), "{w2:?}");

        // Third refusal caps at waits.last() (1s).
        let t2 = t1 + Duration::from_millis(50);
        let w3 = cooldown.record_refusal("peer-a", CircuitLane::Cheap, &waits, t2);
        assert_eq!(w3, Duration::from_secs(1), "jitter never exceeds the max wait cap");

        // Success clears the cooldown immediately.
        cooldown.record_success("peer-a", CircuitLane::Cheap);
        assert!(cooldown.remaining("peer-a", CircuitLane::Cheap, t2).is_none());
    }

    #[tokio::test]
    async fn shared_dial_waits_out_existing_cooldown_before_dialing_relay() {
        let cooldown = CapacityCooldown::default();
        let waits = [Duration::from_millis(40), Duration::from_millis(80)];
        let start = Instant::now();
        cooldown.record_refusal("peer-a", CircuitLane::Cheap, &waits, start);

        let mut tries = 0usize;
        let out = dial_past_capacity_shared(
            &cooldown,
            "peer-a",
            CircuitLane::Cheap,
            || false,
            || {
                tries += 1;
                async { Ok::<_, String>("connected") }
            },
            || async { None },
            &waits,
        )
        .await;
        assert_eq!(out.as_deref(), Ok("connected"));
        assert_eq!(tries, 1);
        assert!(start.elapsed() >= Duration::from_millis(35), "caller waited out shared cooldown");
        assert!(
            cooldown.remaining("peer-a", CircuitLane::Cheap, Instant::now()).is_none(),
            "successful dial clears shared cooldown"
        );
    }

    #[tokio::test]
    async fn shared_dial_skips_cooldown_when_kept_circuit_is_already_live() {
        let cooldown = CapacityCooldown::default();
        let waits = [Duration::from_secs(4)];
        let start = Instant::now();
        cooldown.record_refusal("peer-a", CircuitLane::Cheap, &waits, start);

        let out = dial_past_capacity_shared(
            &cooldown,
            "peer-a",
            CircuitLane::Cheap,
            || true,
            || async { Ok::<_, String>("rode-kept") },
            || async { None },
            &waits,
        )
        .await;
        assert_eq!(out.as_deref(), Ok("rode-kept"));
        assert!(start.elapsed() < Duration::from_millis(500));
    }
}
