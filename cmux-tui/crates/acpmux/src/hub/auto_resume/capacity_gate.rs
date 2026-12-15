//! One host's capacity waiters go back one at a time while the outage lasts, then in a widening
//! stream once the model answers again (RFD cmuxterm-hq#24665 §3.4 and §3.5: "the fleet's resumes
//! are paced ... so they don't all hit the pool at the moment it recovers", "at most a few
//! sessions per minute per host, so recovery itself doesn't cause the next round of 529s").
//!
//! Leo, 2026-11-21: "We cannot ever afford to wait like this. We cannot ever afford to let these
//! things get away from us." Leo, 2026-11-24: "send a fella to do the deep work + design and
//! stuff to smooth over these siuations better pleaseeeeeee".
//!
//! Before this, each chat a 529 or the pool's 503 cut waited on its own timer (jittered, at most
//! 5 min) and then sent its whole context again, whatever the chats around it had just learned.
//! With 100 lanes cut on one host that is about 20 full-context resends a minute into a pool
//! that is still empty, each one a failed turn that spends the pool's quota and pushes the
//! recovery further out (RFD: "each resume re-sends the whole context into the same empty
//! pool"; lanes recover in a median of 28 min, p95 163 min).
//!
//! The gate, one per harness family on the hub:
//! - **Outage.** A capacity cut of a background chat's turn (`RetryReason::Capacity`: the 529,
//!   the pool's 503 or 502) starts one. While it lasts, a background chat whose capacity wait
//!   ended goes on only as the host's **probe**: one at a time. The others hold, their wait
//!   still theirs (Stop, close, a person's prompt still take them, as before).
//! - **A failed probe** (its turn cut on capacity again) backs the next probe off: the first
//!   configured wait, doubling, at most the last (capped at [`super::CAPACITY_MAX_WAIT_MS`]).
//!   So a host spends one full-context resend per back-off on a dead pool, not one per chat.
//!   A probe whose attempt never reached the model (Stop, close, refused) frees the slot at once.
//! - **Recovery.** The probe's own chat answering (any work it streams: a thought, a tool call;
//!   or a turn that ends well) ends the outage. Not any other chat's: on a busy host some lane
//!   always streams from a turn the model admitted before the outage, and on 2026-12-15 those
//!   streams ended every outage within seconds of its cut, so each failed probe was followed
//!   at once by the next and the back-off never ran (21 of 28 running sessions on one lane
//!   host, 14 of 22 on another, were `~resume` attempts, most after "capacity error upstream",
//!   holding both hosts past their lane cap). The holders go in a doubling stream: 1, then 2,
//!   4, 8 ... per half of the first configured wait (5 s by default), and a cut among them
//!   starts the next outage, holding the rest again. A failed probe's back-off is jittered per
//!   chat and failure, so hosts that saw the same outage do not probe in step.
//! - **Host slots.** However the gate reads, at most [`resume_slots`] background continuations
//!   (capacity and rate limit) resend their context at once on this host: a slot is taken when
//!   one goes and given back when the model answers it or its attempt ends. So N chats a 529 or
//!   429 cut together never become N simultaneous full-context resends (RFD 0205 §3.5: "at
//!   most a few sessions per minute per host"). `ACPMUX_RESUME_SLOTS` sets the number; by
//!   default a quarter of the host's cores, 2 to 16.
//! - **Who it never holds.** A person's chat, a coordinator, a leader, Chief, a priority lane
//!   (the subrouter class `interactive`, `subrouter_priority.rs`): they have the gateway's
//!   reserve, so their calls are no sign of the background pool and they never wait on it.
//!   Nor a person's own Retry (`_acpmux/retry`), nor a full disk. A rate limit keeps its own
//!   hold (`rate_hold.rs`) and waits only for a host slot.
//!
//! Each holder logs `capacity_gate_held` once ({reason, attempt, promptId, turnId, family}),
//! and `capacity_gate_released` with `heldMs` when it goes on; the probe logs
//! `capacity_gate_probe`. The gate itself is in memory: a restart restores each wait from its
//! record (`restore.rs`), and the first one due probes again.
use super::Hub;
use super::Session;
use crate::protocol::session::RetryReason;
use serde_json::json;
use std::collections::{HashMap, HashSet};
use std::sync::Mutex as StdMutex;
use std::sync::atomic::{AtomicBool, Ordering};
use std::time::{Duration, Instant};
use tokio::sync::Notify;

/// Doublings of the recovery stream after which the gate is fully open again (2^10 = 1024
/// chats in that step, more than any host runs).
const OPEN_AFTER_STEPS: u32 = 10;

/// How the gate paces, from the configured continuation waits.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub(in crate::hub) struct Timing {
    /// The first back-off after a failed probe.
    pub probe_base: Duration,
    /// The longest back-off between probes.
    pub probe_max: Duration,
    /// How long each width of the recovery stream lasts.
    pub ramp_step: Duration,
}

impl Timing {
    /// From `delays` (`autoResumeDelaysMs`, or the defaults): the first wait is the probe's
    /// first back-off and twice the ramp's step; the last, at most the capacity cap, its
    /// longest. Scaled delays (tests) scale the gate with them.
    pub(in crate::hub) fn from_delays(delays: &[u64]) -> Self {
        let first = delays.first().copied().unwrap_or(super::DEFAULT_DELAYS_MS[0]).max(2);
        let last = delays.last().copied().unwrap_or(first).max(first);
        let last =
            last.min(super::CAPACITY_MAX_WAIT_MS).max(first.min(super::CAPACITY_MAX_WAIT_MS));
        Self {
            probe_base: Duration::from_millis(first.min(super::CAPACITY_MAX_WAIT_MS)),
            probe_max: Duration::from_millis(last),
            ramp_step: Duration::from_millis((first / 2).max(1)),
        }
    }

    /// The back-off after `failed` probes in a row (from 1).
    fn backoff(&self, failed: u32) -> Duration {
        let shift = failed.saturating_sub(1).min(20);
        self.probe_base.saturating_mul(1u32 << shift).min(self.probe_max)
    }

    /// [`Timing::backoff`], up to a fifth later, by `session` and `failed`.
    fn jittered_backoff(&self, failed: u32, session: &str) -> Duration {
        let ms = u64::try_from(self.backoff(failed).as_millis()).unwrap_or(u64::MAX);
        Duration::from_millis(super::staggered(ms, &format!("{session}#probe{failed}")))
    }
}

/// How many background continuations may resend at once on this host: `ACPMUX_RESUME_SLOTS`,
/// else a quarter of its cores, 2 to 16.
pub(in crate::hub) fn resume_slots() -> usize {
    std::env::var("ACPMUX_RESUME_SLOTS")
        .ok()
        .and_then(|v| v.trim().parse::<usize>().ok())
        .filter(|n| *n > 0)
        .unwrap_or_else(|| {
            let cores = std::thread::available_parallelism().map_or(8, std::num::NonZeroUsize::get);
            (cores / 4).clamp(2, 16)
        })
}

/// The host's resend slots: which chats' continuations resend now.
#[derive(Debug)]
pub(in crate::hub) struct Slots {
    cap: usize,
    held: HashSet<String>,
}

impl Default for Slots {
    fn default() -> Self {
        Self::with_cap(resume_slots())
    }
}

impl Slots {
    pub(in crate::hub) fn with_cap(cap: usize) -> Self {
        Self { cap: cap.max(1), held: HashSet::new() }
    }

    /// Whether `session` holds a slot or one is free.
    fn has_room(&self, session: &str) -> bool {
        self.held.contains(session) || self.held.len() < self.cap
    }

    fn take(&mut self, session: &str) {
        self.held.insert(session.to_owned());
    }

    /// Gives back `session`'s slot. True when it held one.
    pub(in crate::hub) fn release(&mut self, session: &str) -> bool {
        self.held.remove(session)
    }

    fn busy(&self) -> bool {
        !self.held.is_empty()
    }
}

/// One decision for a background continuation whose wait ended at `now`: a host slot first,
/// then (for a capacity cut, `gate`) its family's gate. A slot is taken only when it goes.
pub(in crate::hub) fn admit(
    slots: &mut Slots,
    gate: Option<&mut State>,
    session: &str,
    now: Instant,
    t: &Timing,
) -> Verdict {
    if !slots.has_room(session) {
        return Verdict::Hold(None);
    }
    let verdict = gate.map_or(Verdict::Go(None), |s| s.decide(session, now, t));
    if matches!(verdict, Verdict::Go(_)) {
        slots.take(session);
    }
    verdict
}

/// One family's gate.
#[derive(Debug, Default)]
pub(in crate::hub) struct State {
    /// Since when the background pool reads as out; None while it answers.
    outage_since: Option<Instant>,
    /// The chat whose attempt probes the pool now, and its permit's number.
    probe: Option<(String, u64)>,
    /// Probes cut on capacity in a row this outage.
    failed_probes: u32,
    /// No probe goes before this.
    next_probe_at: Option<Instant>,
    /// When the last outage ended: the recovery stream widens from here.
    ramp_from: Option<Instant>,
    /// Chats the recovery stream let go since `ramp_from`.
    released: u64,
    /// Permit numbers.
    issued: u64,
}

/// What a waiter does now.
#[derive(Debug, PartialEq, Eq)]
pub(in crate::hub) enum Verdict {
    /// Go on; `Some(n)` as the probe with permit `n`.
    Go(Option<u64>),
    /// Hold until the gate changes, or until this time.
    Hold(Option<Instant>),
}

impl State {
    /// Whether an outage holds background capacity continuations now.
    pub(in crate::hub) fn in_outage(&self) -> bool {
        self.outage_since.is_some()
    }

    /// The decision for one background chat whose capacity wait ended at `now`.
    pub(in crate::hub) fn decide(&mut self, session: &str, now: Instant, t: &Timing) -> Verdict {
        if self.outage_since.is_some() {
            if self.probe.is_some() {
                return Verdict::Hold(None);
            }
            if let Some(at) = self.next_probe_at.filter(|at| now < *at) {
                return Verdict::Hold(Some(at));
            }
            self.issued += 1;
            self.probe = Some((session.to_owned(), self.issued));
            return Verdict::Go(Some(self.issued));
        }
        let Some(from) = self.ramp_from else {
            return Verdict::Go(None);
        };
        let step = t.ramp_step.max(Duration::from_millis(1));
        let steps = (now.saturating_duration_since(from).as_millis() / step.as_millis()) as u32;
        if steps >= OPEN_AFTER_STEPS {
            self.ramp_from = None;
            return Verdict::Go(None);
        }
        // Cumulative: the probe's own chat, then 1, 2, 4 ... more per step.
        let allowed = (1u64 << (steps + 1)) - 1;
        if self.released < allowed {
            self.released += 1;
            return Verdict::Go(None);
        }
        Verdict::Hold(Some(from + step * (steps + 1)))
    }

    /// A background chat's turn was cut on capacity at `now`.
    pub(in crate::hub) fn cut(&mut self, session: &str, now: Instant, t: &Timing) {
        let probing = self.probe.as_ref().is_some_and(|(s, _)| s == session);
        if self.outage_since.is_none() {
            self.outage_since = Some(now);
            self.failed_probes = 0;
            self.ramp_from = None;
            self.released = 0;
            // Cut while the stream widened: the next probe waits one back-off.
            self.next_probe_at = None;
        }
        if probing {
            self.probe = None;
            self.failed_probes += 1;
            self.next_probe_at = Some(now + t.jittered_backoff(self.failed_probes, session));
        }
    }

    /// The model answered background chat `session` at `now`. True when that ended an outage:
    /// only the probe's answer does. Another chat's stream may come from a turn the model
    /// admitted before the outage, and says nothing about whether a resend gets in now.
    pub(in crate::hub) fn answered(&mut self, session: &str, now: Instant) -> bool {
        if self.outage_since.is_none() || !self.probe.as_ref().is_some_and(|(s, _)| s == session)
        {
            return false;
        }
        self.outage_since = None;
        self.probe = None;
        self.failed_probes = 0;
        self.next_probe_at = None;
        self.ramp_from = Some(now);
        self.released = 0;
        true
    }

    /// Probe permit `n` ended. True when it still held the slot (its attempt told the gate
    /// nothing: it never reached the model, or ended without a word).
    pub(in crate::hub) fn probe_done(&mut self, n: u64) -> bool {
        if self.probe.as_ref().is_some_and(|(_, held)| *held == n) {
            self.probe = None;
            return true;
        }
        false
    }
}

/// The hub's gates, one per harness family.
#[derive(Default)]
pub(crate) struct CapacityGate {
    families: StdMutex<HashMap<String, State>>,
    /// The host's resend slots, across families. Taken before `families` when both are.
    slots: StdMutex<Slots>,
    changed: Notify,
    /// Any family in an outage: the hot path (every streamed update) reads only this.
    any_outage: AtomicBool,
    /// Any slot held: the hot path reads only this too.
    any_slot: AtomicBool,
    /// The pacing the last admitted waiter read from the config, for a cut, which runs on the
    /// turn's path and must land before the probe's permit drops.
    timing: StdMutex<Option<Timing>>,
}

impl CapacityGate {
    fn with<R>(&self, family: &str, f: impl FnOnce(&mut State) -> R) -> R {
        let mut families = self.families.lock().unwrap_or_else(|e| e.into_inner());
        let r = f(families.entry(family.to_owned()).or_default());
        let any = families.values().any(State::in_outage);
        self.any_outage.store(any, Ordering::Release);
        r
    }

    fn any_outage(&self) -> bool {
        self.any_outage.load(Ordering::Acquire)
    }

    /// Gives back `session`'s slot. True when it held one.
    fn release_slot(&self, session: &str) -> bool {
        if !self.any_slot.load(Ordering::Acquire) {
            return false;
        }
        let mut slots = self.slots.lock().unwrap_or_else(|e| e.into_inner());
        let released = slots.release(session);
        self.any_slot.store(slots.busy(), Ordering::Release);
        released
    }

    /// [`admit`] under both locks: slots, then the family's gate (`gated`: a capacity cut).
    fn admit(&self, family: &str, gated: bool, session: &str, t: &Timing) -> Verdict {
        let mut slots = self.slots.lock().unwrap_or_else(|e| e.into_inner());
        let verdict = if gated {
            self.with(family, |s| admit(&mut slots, Some(s), session, Instant::now(), t))
        } else {
            admit(&mut slots, None, session, Instant::now(), t)
        };
        self.any_slot.store(slots.busy(), Ordering::Release);
        verdict
    }

    fn timing(&self) -> Timing {
        let cached = *self.timing.lock().unwrap_or_else(|e| e.into_inner());
        cached.unwrap_or_else(|| Timing::from_delays(&super::DEFAULT_DELAYS_MS))
    }
}

/// A capacity continuation the gate let go. Dropped when its attempt ends: a probe's slot goes
/// back unless the attempt's own outcome already decided it, and so does its host slot unless
/// the model's answer already gave it back.
pub(in crate::hub) struct Permit {
    hub: std::sync::Weak<Hub>,
    family: String,
    probe: Option<u64>,
    /// The chat whose host slot this holds.
    slot: Option<String>,
}

impl Drop for Permit {
    fn drop(&mut self) {
        let Some(hub) = self.hub.upgrade() else {
            return;
        };
        let mut changed = false;
        if let Some(session) = &self.slot {
            changed |= hub.capacity_gate.release_slot(session);
        }
        if let Some(n) = self.probe {
            changed |= hub.capacity_gate.with(&self.family, |s| s.probe_done(n));
        }
        if changed {
            hub.capacity_gate.changed.notify_waiters();
        }
    }
}

fn family_of(session: &Session) -> String {
    session.read_meta(|m| m.family.clone()).unwrap_or_default()
}

impl Hub {
    /// Whether `session`'s capacity waits go through the gate: a background chat's only, by the
    /// class its agent's requests carry to the gateway (`lifecycle.rs` `cold_start`), not by who
    /// sent the last prompt: a lane a coordinator made stays background when a person prompts it.
    fn gated(&self, session: &Session) -> bool {
        let meta = session.meta();
        let for_person = super::super::host_level::starts_as_persons(
            meta.created_by.as_ref(),
            session.person.load(Ordering::SeqCst),
            meta.opened_for_person,
        );
        self.subrouter_priority(session, &meta, for_person) == crate::subrouter_priority::BACKGROUND
    }

    async fn gate_timing(&self) -> Timing {
        let configured = self.config.read().await.auto_resume_delays_ms.clone();
        Timing::from_delays(&super::effective_delays(configured))
    }

    /// A turn of `session` ended cut for `reason` (`schedule_auto_resume`).
    /// Synchronous: the probe's permit drops once its turn returns, and its cut must count
    /// as a failed probe before that.
    pub(in crate::hub) fn capacity_gate_cut(&self, session: &Session, reason: Option<RetryReason>) {
        if reason != Some(RetryReason::Capacity) || !self.gated(session) {
            return;
        }
        let t = self.capacity_gate.timing();
        self.capacity_gate.with(&family_of(session), |s| s.cut(&session.id, Instant::now(), &t));
        self.capacity_gate.changed.notify_waiters();
    }

    /// The model answered `session` (a streamed update of work, or a turn that ended well): its
    /// host slot goes back, and its answer as the probe ends an outage. Costs two atomic reads
    /// unless a slot is held or an outage is on.
    pub(in crate::hub) fn capacity_gate_answered(&self, session: &Session) {
        if self.capacity_gate.release_slot(&session.id) {
            self.capacity_gate.changed.notify_waiters();
        }
        if !self.capacity_gate.any_outage() || !self.gated(session) {
            return;
        }
        let family = family_of(session);
        if self.capacity_gate.with(&family, |s| s.answered(&session.id, Instant::now())) {
            tracing::info!(session = %session.id, family, "capacity gate: the model answers again");
            self.capacity_gate.changed.notify_waiters();
        }
    }

    /// A capacity continuation of `session`, fired as generation `fired_gen`, waits for the gate.
    /// None once it is no longer current (Stop, close, a turn that took the chat: the caller's
    /// finish records the skip). It waits after the fire (#58307), so the waiting mark's wake is
    /// gone: its drop left a stored permit that ended every hold at once as superseded. The
    /// continuation's release watch, and the cut rechecked, say when it was let go.
    pub(in crate::hub) async fn capacity_gate_admit(
        self: &std::sync::Arc<Self>,
        session: &Session,
        turn: &str,
        reason: RetryReason,
        fired_gen: u64,
    ) -> Option<Permit> {
        let family = family_of(session);
        let permit = |probe, slot: Option<String>| {
            Some(Permit {
                hub: std::sync::Arc::downgrade(self),
                family: family.clone(),
                probe,
                slot,
            })
        };
        // A person's chat, a coordinator, Chief and a priority lane go first: no slot, no gate.
        let paced = matches!(reason, RetryReason::Capacity | RetryReason::RateLimit);
        if !paced || !self.gated(session) {
            return permit(None, None);
        }
        let capacity = reason == RetryReason::Capacity;
        let t = self.gate_timing().await;
        *self.capacity_gate.timing.lock().unwrap_or_else(|e| e.into_inner()) = Some(t);
        let mut held_at: Option<Instant> = None;
        let mut released = session.auto_resume.released();
        let let_go = || {
            !session.auto_resume.current(fired_gen)
                || !super::still_cut(session, turn)
                || session.status() == super::SessionStatus::Closed
        };
        loop {
            if let_go() {
                return None;
            }
            // Registered before the decision, so a change between the two is not lost.
            let changed = self.capacity_gate.changed.notified();
            tokio::pin!(changed);
            changed.as_mut().enable();
            let verdict = self.capacity_gate.admit(&family, capacity, &session.id, &t);
            let until = match verdict {
                Verdict::Go(probe) => {
                    let msg = |extra: serde_json::Value| {
                        let mut m = json!({"turnId": turn, "family": family});
                        if let (Some(m), Some(extra)) = (m.as_object_mut(), extra.as_object()) {
                            m.extend(extra.clone());
                        }
                        m
                    };
                    if let Some(at) = held_at {
                        let held = at.elapsed().as_millis() as u64;
                        self.append(
                            session,
                            "mux",
                            "capacity_gate_released",
                            msg(json!({"heldMs": held})),
                        );
                    }
                    if probe.is_some() {
                        self.append(session, "mux", "capacity_gate_probe", msg(json!({})));
                    }
                    return permit(probe, Some(session.id.clone()));
                }
                Verdict::Hold(until) => until,
            };
            if held_at.is_none() {
                held_at = Some(Instant::now());
                self.append(
                    session,
                    "mux",
                    "capacity_gate_held",
                    json!({"turnId": turn, "family": family, "reason": reason.as_str()}),
                );
            }
            let sleep = async {
                match until {
                    Some(at) => tokio::time::sleep_until(at.into()).await,
                    None => std::future::pending().await,
                }
            };
            // A turn that took the chat changes no mark: read the cut again now and then.
            tokio::select! {
                _ = released.changed() => {}
                () = changed => {}
                () = sleep => {}
                () = tokio::time::sleep(Duration::from_secs(5)) => {}
            }
        }
    }
}

#[cfg(all(test, acpmux_tests_hub))]
#[path = "capacity_gate_tests.rs"]
mod tests;
