//! Part of `Hub`; see `hub/mod.rs`. What a chat costs its machine now (a resident harness, a
//! running turn), and the idle policy that decides when its harness hibernates.
//!
//! Lane caps counted records: NOW's `live` was every chat not closed, 84 to 413 a host, while the
//! hosts ran 12 to 32 harnesses (measured on five lane VMs, 2026-11-24,
//! `scripts/measure/idle-residents.py`). A hibernated chat holds no memory and no CPU, so this
//! module says per chat whether it is resident, busy or hibernated, as the versioned
//! `residency` record (`acpmux_list_types::residency`) on its summary, with the daemon's counts in
//! `daemon status`. [`costs_for_cap`] is the predicate a cap counts.
//!
//! The idle policy. `static` (the default) waits one idle period for every chat (`idle.rs`,
//! 2 min). `adaptive-v1` (`ACPMUX_IDLE_POLICY=adaptive-v1`) picks each chat's period from what
//! the daemon knows when its turn ends:
//! - a task of the chat runs that will bring its end to the chat (`bg_notifying_count`): its next
//!   prompt is that notice, for no person, so the harness hibernates after [`SHORT`];
//! - the chat's recent gaps between turns ([`Rhythm`], its last [`RHYTHM_GAPS`]) have a median past
//!   [`SPARSE`]: it is rarely prompted soon, so [`SHORT`];
//! - else its prompts come close together: it stays up [`LONG`], and its next prompt finds the
//!   harness up (a wake costs 409 ms p50 on lane-8 and 2 s of CPU);
//! - with no gap seen yet (a new chat), the static period. A chat's gaps are kept in its meta, so
//!   a daemon restart keeps its rhythm.
//!
//! A rate-limit hold is weighed against the same period (`rate_hold.rs` `sleeps_through_hold`).
//!
//! Replayed offline over 408 chats' turns on 7 lane hosts (`scripts/measure/idle-replay.py`), it
//! saves 253 GB-hours more than the best static period (3 min) when a wake a person waits on
//! costs 0.5 GB-hours; host pressure added nothing over it. The policy's name and each chat's
//! period are in the `residency` record and in every hibernation's log line, for the A/B.

use crate::hub::*;
use acpmux_book::index::residency::{IdlePolicy as WirePolicy, RESIDENCY_V, Residency};
use std::collections::{HashSet, VecDeque};
use std::time::Duration;

/// How many of a chat's last gaps between turns its rhythm keeps.
pub(super) const RHYTHM_GAPS: usize = 20;
/// `adaptive-v1`: the period of a chat that a notice will wake, or that is rarely prompted soon.
pub(super) const SHORT: Duration = Duration::from_secs(15);
/// `adaptive-v1`: the period of a chat whose prompts come close together.
pub(super) const LONG: Duration = Duration::from_secs(30 * 60);
/// `adaptive-v1`: a chat whose median gap is past this is rarely prompted soon.
pub(super) const SPARSE: Duration = Duration::from_secs(10 * 60);

/// Which idle policy the daemon runs (`idlePolicy` in config.json, else `ACPMUX_IDLE_POLICY`).
#[derive(Clone, Copy, Debug, Default, Eq, PartialEq)]
pub enum IdlePolicyKind {
    #[default]
    Static = 0,
    AdaptiveV1 = 1,
    /// `per-turn` (RFD 0264 E0): a chat's harness ends as soon as its turn has ended and every
    /// gate `static` keeps passes (nothing queued, asked, running or timed under it), and its
    /// next prompt resumes it (`claude --resume`, Codex's own resume). An agent between turns
    /// is its transcript, not a process.
    PerTurn = 2,
}

impl IdlePolicyKind {
    /// `adaptive-v1` (or `adaptive`), `per-turn`; anything else, or unset, is `static`.
    pub fn parse(value: Option<&str>) -> Self {
        match value.map(str::trim) {
            Some("adaptive-v1" | "adaptive") => Self::AdaptiveV1,
            Some("per-turn") => Self::PerTurn,
            _ => Self::Static,
        }
    }

    pub fn name(self) -> &'static str {
        match self {
            Self::Static => "static",
            Self::AdaptiveV1 => "adaptive-v1",
            Self::PerTurn => "per-turn",
        }
    }

    fn of(raw: u8) -> Self {
        match raw {
            r if r == Self::AdaptiveV1 as u8 => Self::AdaptiveV1,
            r if r == Self::PerTurn as u8 => Self::PerTurn,
            _ => Self::Static,
        }
    }
}

/// A chat's recent gaps between one turn's end and the next one's start, on the hub clock.
/// Its gaps are kept in the chat's meta (`idle_gaps_ms`) at each turn's end, so a daemon restart
/// keeps them ([`Rhythm::restored`]).
#[derive(Debug, Default)]
pub(super) struct Rhythm {
    /// When its last turn ended (hub clock ns), 0 while one runs or before the first.
    ended_at: u64,
    /// Time of the gap under way that passed before `ended_at` (ms): a restored chat's, from its
    /// last turn's end (unix time) to the restart.
    carried_ms: u64,
    /// Its last gaps, in ms, oldest first.
    gaps: VecDeque<u64>,
    /// Duration (ms) of its latest successful wake/resume, or 0 before any (`idle_governor.rs`).
    last_resume_ms: u64,
}

impl Rhythm {
    /// A chat's rhythm after a daemon restart at hub clock `now`: its saved gaps (the last
    /// [`RHYTHM_GAPS`]), and, when its last turn ended `ended_ago_ms` before the restart, the gap
    /// under way, so its next turn's start adds the whole gap.
    pub(super) fn restored(gaps: &[u64], ended_ago_ms: Option<u64>, now: u64) -> Self {
        let keep = gaps.len().saturating_sub(RHYTHM_GAPS);
        Self {
            ended_at: if ended_ago_ms.is_some() { now.max(1) } else { 0 },
            carried_ms: ended_ago_ms.unwrap_or(0),
            gaps: gaps.iter().skip(keep).copied().collect(),
            last_resume_ms: 0,
        }
    }

    pub(super) fn record_resume_ms(&mut self, ms: u64) {
        self.last_resume_ms = ms;
    }

    pub(super) fn last_resume_ms(&self) -> u64 {
        self.last_resume_ms
    }

    pub(super) fn ended(&mut self, now: u64) {
        self.ended_at = now.max(1);
        self.carried_ms = 0;
    }

    pub(super) fn began(&mut self, now: u64) {
        if self.ended_at != 0 && now >= self.ended_at {
            if self.gaps.len() == RHYTHM_GAPS {
                self.gaps.pop_front();
            }
            self.gaps.push_back((now - self.ended_at) / 1_000_000 + self.carried_ms);
        }
        self.ended_at = 0;
        self.carried_ms = 0;
    }

    /// Its gaps, oldest first, as the chat's meta keeps them.
    pub(super) fn gaps(&self) -> Vec<u64> {
        self.gaps.iter().copied().collect()
    }

    /// The median of its gaps (the lower middle one of an even count), None before any.
    pub(super) fn median(&self) -> Option<Duration> {
        let mut g: Vec<u64> = self.gaps.iter().copied().collect();
        g.sort_unstable();
        g.get(g.len().checked_sub(1)? / 2).copied().map(Duration::from_millis)
    }
}

/// `adaptive-v1`'s period for a chat (module docs). `base`: the static period.
pub(super) fn adaptive_period(
    median: Option<Duration>,
    notice_pending: bool,
    base: Duration,
) -> Duration {
    if notice_pending {
        return SHORT;
    }
    match median {
        None => base,
        Some(m) if m > SPARSE => SHORT,
        Some(_) => LONG,
    }
}

/// How long a resident chat that does no work stays in admission's count (`parked`).
pub(super) const PARKED_AFTER: Duration = Duration::from_secs(15 * 60);

/// Whether a resident chat is parked: no work runs in it and none has for [`PARKED_AFTER`], so
/// admission counts it no more than a hibernated one, whether or not its harness has exited yet.
/// Running: never. Waiting on the person's answer (`Waiting`, `input_since`): once it has waited
/// that long. Ready or Idle: no turn open, nothing queued, no work below it (`holds_work_below_read`),
/// and its last turn ended (or, with none, it was made) that long ago. `quiet_since_ms` 0 or
/// unknown: not parked. Before, admission counted every resident harness: 41 on one Mac against
/// a cap of 16, 30 of them done for 7 to 20 hours and one waiting on a permission for 77 hours, so
/// every new session was refused while the machine had room (2026-12-12).
pub(super) fn parked(
    status: SessionStatus,
    turn_open: bool,
    queued: u64,
    works_below: bool,
    quiet_since_ms: Option<u64>,
    now_ms: u64,
) -> bool {
    let quiet_long = quiet_since_ms
        .filter(|ms| *ms != 0)
        .is_some_and(|ms| now_ms.saturating_sub(ms) >= PARKED_AFTER.as_millis() as u64);
    match status {
        SessionStatus::Waiting => quiet_long,
        SessionStatus::Ready | SessionStatus::Idle => {
            !turn_open && queued == 0 && !works_below && quiet_long
        }
        _ => false,
    }
}

/// A harness runs for the chat: its status says one is up, it holds one, or its agent host runs.
/// Never a closed chat's.
pub(super) fn costs_for_cap(session: &Session, status: SessionStatus, hosted: bool) -> bool {
    status != SessionStatus::Closed
        && !super::app_exit::gone(&session.id)
        && (matches!(
            status,
            SessionStatus::Ready | SessionStatus::Running | SessionStatus::Waiting
        ) || hosted
            || session.child.try_lock().map(|c| c.is_some()).unwrap_or(true))
}

impl Hub {
    pub fn set_idle_policy(&self, policy: IdlePolicyKind) {
        self.idle_policy.store(policy as u8, Ordering::Relaxed);
    }

    /// [`parked`] for `session`: since it began waiting on the person, or since its last turn
    /// ended (its creation before any).
    pub(super) fn parked(&self, session: &Session, status: SessionStatus, now_ms: u64) -> bool {
        let since = match status {
            SessionStatus::Waiting => session.input_since.load(Ordering::SeqCst),
            _ => session.read_meta(|m| {
                m.last_turn
                    .as_ref()
                    .and_then(|t| t.get("endedAt"))
                    .and_then(Value::as_u64)
                    .filter(|ms| *ms != 0)
                    .unwrap_or(m.created_at)
            }),
        };
        parked(
            status,
            session.turn().is_some(),
            session.queued(),
            self.holds_work_below_read(session),
            Some(since),
            now_ms,
        )
    }

    pub(super) fn idle_policy(&self) -> IdlePolicyKind {
        IdlePolicyKind::of(self.idle_policy.load(Ordering::Relaxed))
    }

    /// The idle period of `session` under the daemon's policy: a moving host's stays
    /// `host_level.rs`'s, `static` is `idle` for every chat, `per-turn` none.
    pub(super) fn idle_period_for(&self, session: &Session, idle: Duration) -> Duration {
        if self.idle_policy() == IdlePolicyKind::Static
            || self.host_moves(session)
            || self.rss_recycle_armed(session)
        {
            return self.idle_period(session, idle);
        }
        if self.idle_policy() == IdlePolicyKind::PerTurn {
            return Duration::ZERO;
        }
        let median = session.idle_rhythm.lock().unwrap_or_else(|e| e.into_inner()).median();
        adaptive_period(median, self.bg_notifying_count(session) > 0, idle)
    }

    /// A turn of `session` began: the gap since its last one ended joins its rhythm.
    pub(super) fn rhythm_turn_began(&self, session: &Session) {
        let now = self.clock_now();
        session.idle_rhythm.lock().unwrap_or_else(|e| e.into_inner()).began(now);
    }

    /// A turn of `session` ended: its next gap starts, and its gaps go to its meta, saved with
    /// the turn's end (`record_last_turn`), so a restart keeps them.
    pub(super) fn rhythm_turn_ended(&self, session: &Session) {
        let now = self.clock_now();
        let gaps = {
            let mut rhythm = session.idle_rhythm.lock().unwrap_or_else(|e| e.into_inner());
            rhythm.ended(now);
            rhythm.gaps()
        };
        session.meta.lock().unwrap_or_else(|e| e.into_inner()).idle_gaps_ms = gaps;
    }

    /// The rhythm `make_session` gives a chat loaded from `meta`: its saved gaps, and the gap
    /// since its last turn's end (`lastTurn.endedAt`).
    pub(super) fn restored_rhythm(&self, meta: &crate::store::SessionMeta) -> Rhythm {
        let ended = meta
            .last_turn
            .as_ref()
            .and_then(|t| t.get("endedAt"))
            .and_then(Value::as_u64)
            .filter(|ms| *ms != 0);
        let ago = ended.map(|ms| crate::store::now_ms().saturating_sub(ms));
        Rhythm::restored(&meta.idle_gaps_ms, ago, self.clock_now())
    }

    /// `session`'s `residency` record (module docs).
    pub(super) fn residency_of(&self, session: &Session, status: SessionStatus) -> Residency {
        let hosts = self.residency_hosts();
        self.residency_with_host(session, status, hosts.contains(&session.id))
    }

    /// The chats whose agent host may run, from memory: a row build reads no file and waits
    /// for no other row (`host_view.rs` says when the set is read again).
    fn residency_hosts(&self) -> Arc<HashSet<String>> {
        self.store_load.hosts.live()
    }

    fn residency_with_host(
        &self,
        session: &Session,
        status: SessionStatus,
        hosted: bool,
    ) -> Residency {
        let resident = costs_for_cap(session, status, hosted);
        let hibernated = session.hibernated_at.load(Ordering::Relaxed) != 0;
        let idle = *self.idle_child.lock().unwrap_or_else(|e| e.into_inner());
        Residency {
            v: RESIDENCY_V,
            resident,
            busy: resident && matches!(status, SessionStatus::Running | SessionStatus::Waiting),
            hibernated_at: (hibernated && !resident)
                .then(|| session.read_meta(|m| m.hibernated_ms))
                .filter(|ms| *ms != 0),
            policy: Some(WirePolicy {
                name: self.idle_policy().name().to_owned(),
                idle_secs: idle
                    .filter(|_| resident)
                    .map(|idle| self.idle_period_for(session, idle).as_secs()),
            }),
        }
    }

    /// `daemon status`'s `residency`: the policy and how many chats are resident, busy, counted
    /// by a cap, and hibernated.
    pub(super) fn residency_status(&self, sessions: &[Arc<Session>]) -> Value {
        let (mut resident, mut busy, mut counted, mut hibernated, mut parked) = (0, 0, 0, 0, 0);
        let now_ms = crate::store::now_ms();
        let hosts = self.residency_hosts();
        for s in sessions {
            let status = s.status();
            if status == SessionStatus::Closed {
                continue;
            }
            let r = self.residency_with_host(s, status, hosts.contains(&s.id));
            resident += usize::from(r.resident);
            busy += usize::from(r.resident && r.busy);
            counted += usize::from(r.counts_for_cap());
            hibernated += usize::from(r.hibernated_at.is_some());
            parked += usize::from(r.resident && self.parked(s, status, now_ms));
        }
        let idle = *self.idle_child.lock().unwrap_or_else(|e| e.into_inner());
        json!({
            "v": RESIDENCY_V,
            "policy": {"name": self.idle_policy().name(), "idleSecs": idle.map(|d| d.as_secs())},
            "resident": resident,
            "busy": busy,
            "countsForCap": counted,
            "hibernated": hibernated,
            // Resident but parked (`parked`): admission does not count these.
            "parked": parked,
        })
    }
}

#[cfg(all(test, acpmux_tests_hub))]
#[path = "residency_tests.rs"]
mod tests;

#[cfg(all(test, acpmux_tests_hub))]
mod parked_tests {
    use super::*;

    #[test]
    fn only_a_chat_quiet_past_the_bound_with_nothing_below_it_is_parked() {
        let now = 10 * 60 * 60 * 1000;
        let hours_ago = Some(now - 3 * 60 * 60 * 1000);
        let just_now = Some(now - PARKED_AFTER.as_millis() as u64 + 1);
        // Nothing that works is parked: a turn open, a queued prompt, work below it, or never quiet.
        assert!(!parked(SessionStatus::Running, true, 0, false, hours_ago, now));
        assert!(!parked(SessionStatus::Ready, false, 1, false, hours_ago, now));
        assert!(!parked(SessionStatus::Ready, false, 0, true, hours_ago, now));
        assert!(!parked(SessionStatus::Ready, false, 0, false, None, now));
        assert!(!parked(SessionStatus::Ready, false, 0, false, just_now, now));
        // Ready, Idle or Waiting with nothing below it for hours is parked.
        assert!(parked(SessionStatus::Ready, false, 0, false, hours_ago, now));
        assert!(parked(SessionStatus::Idle, false, 0, false, hours_ago, now));
        assert!(parked(SessionStatus::Waiting, false, 0, false, hours_ago, now));
    }
}
