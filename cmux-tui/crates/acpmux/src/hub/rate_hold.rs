//! A chat whose account hit its rate limit starts no turn until the limit resets (Leo,
//! 2026-11-17: "the old coord keeps running into these rate limit spirals" / "oh i mean not gh").
//!
//! claude-sr2-coord-old (a 323K-token context) failed 207 of its last 400 turns with "API Error:
//! Request rejected (429) · This request would exceed your account's rate limit". Each failed turn
//! sent the whole context again, against the same account limit: 49.4M input tokens in a day. The
//! 429 was retried as a 529 (`capacity`), and every message from another agent (26 of them) and
//! every background notice started a turn of its own, each with its own chain of four
//! continuations, so the retries multiplied instead of backing off.
//!
//! - A turn that fails on the account's usage or rate limit has reason `rate_limit`
//!   (`turn_errors::resume_cause`), told apart from a provider's 529 or a gateway's 503.
//! - The chat is then held ([`RateHold`]) until the reset: `retry-after` or the error's own reset
//!   (`reset_hint.rs`), else the account's `rate_limit_event` window
//!   (`claude_stdio/usage_limits.rs`), else the continuation's configured wait. One timer per chat,
//!   whatever comes in meanwhile; a later 429 moves the same hold's deadline.
//! - While held no turn starts (`queue.rs`): another agent's message, a background notice and
//!   the person's own prompt all queue. Only acpmux's own continuation of the cut turn runs, once
//!   the hold is due.
//! - At the reset the continuation decides once ([`Hub::rate_hold_due`]): when anything queued
//!   meanwhile, it is not sent; the queue's next turn carries its words instead, and the agent
//!   messages waiting join that one turn (`digest.rs`). When nothing waits, the continuation runs
//!   alone. Either way the first turn after the reset is one turn.
//! - A chat past [`COMPACT_BEFORE_TOKENS`] of context is compacted first (`compact_first.rs`),
//!   so the first turn after the reset does not send a 300K context again.
//! - The session row says so (`SessionSummary::rate_limited_until`; `acpmux ls`: "rate-limited
//!   until HH:MMZ"), and each hold and its end are logged (`rate_limit_held`, `rate_limit_lifted`).
//! - A retry (`_acpmux/retry`) while held is refused (`retry.rate_limited`); Stop parks the
//!   chat (below).
//!
//! The same loop came back on 2026-11-18 (Leo: "claude-sr2-coord fell into a weird "rate limited"
//! loop again 429 and whatever"): from 00:41Z claude-sr2-coord (a 330K-token context) started 159
//! turns and 160 failed with the 429, while no other chat on the machine got one. Each new prompt
//! started its continuation chain at attempt 1 (10 s), and a one-minute watchdog's `acpmux retry`
//! skipped the wait, so the backoff never grew. Now the backoff belongs to the chat, not to a chain:
//!
//! - Every turn that fails on the limit is a strike of the chat (`HoldState::strikes`); a turn
//!   that ends well clears them ([`Hub::rate_turn_ok`]). A continuation waits at least
//!   [`backoff_ms`] of the strikes (60 s, doubling, at most [`MAX_HOLD_MS`]), and longer when
//!   its attempt's wait, `retry-after` or the reset says so: attempt 1's 10 s no longer cuts it.
//! - After [`PARK_AFTER`] strikes in a row the chat parks: it starts nothing by itself, its
//!   continuation waits, and it tells the session it reports to in one line
//!   (`rate_limit_parked`), at most once per [`NOTICE_EVERY_MS`]. `acpmux retry` or the
//!   person's own prompt sends the continuation on (compacted first past
//!   [`COMPACT_BEFORE_TOKENS`]), with what queued as one turn ([`Hub::unpark_rate_hold`]).
//!
//! Two more gaps showed on Leo's Mac on 2026-11-18, 06:50-07:00Z (Leo: "the gui coordinators
//! keep saying stuff is rate limited and 429 and stuff :("), claude-sr2-coord at 354K context:
//!
//! - A NIGHTLY update restarted the daemon, and the chat came back with no hold: 5 more turns
//!   failed on the 429. Every hold, park, lift and unpark is a record with the chat's strikes,
//!   and a restart or a takeover reads the last one back before the queue goes on
//!   ([`Hub::restore_rate_hold`]): a hold before its `until` holds until then, a parked chat
//!   stays parked, and the strikes carry over. Its continuation is restored as before
//!   (`auto_resume/restore.rs`), also behind what queued meanwhile. A hold or park another
//!   machine wrote is not read back (each record names its `host`): the limit is that machine's
//!   login's. A chat moved from a Mac whose login was used up to a Cloud machine, which answers
//!   on the team's inference gateway, kept the Mac's hold to the weekly reset, and the far
//!   prompt queued behind it with no answer (synthetic probe cloud-session-move-to-cloud,
//!   2026-11-26 15:50Z and 21:07Z: "the turn is still running after 300s").
//! - After `acpmux session stop`, another agent's message started a turn at once. Stop (and
//!   `session stop`) of a chat that is held, parked or has a strike parks it now
//!   ([`Hub::park_at_stop`], `rate_limit_parked` with `why: "stopped"`): it starts no turn by
//!   itself; other agents' messages, notices and its continuation wait; `acpmux retry` or the
//!   person's own prompt sends it on, as above. Any other chat's Stop is as before.
//!
//! The audit after the 2026-11-18 loop found three more ways past the hold (Leo, 2026-11-18:
//! "claude-sr2-coord fell into a weird "rate limited" loop again 429 and whatever"):
//!
//! - A turn Claude Code started itself (a background task's or subagent's notice, a scheduled
//!   wakeup, a `/loop` tick) that fails on the limit is a strike and holds the chat as a
//!   prompted one does (`background_turn.rs`).
//! - A parked chat goes on at once only at the person's own retry or prompt. Any other retry
//!   (an agent's, a script's, a sub-session's `retry_session`) is refused until the park's
//!   backoff ran out ([`RateHold::retry_at`], `retry_turn.rs` `retry_rate_gate`).
//! - Only the held turn's own continuation goes past the hold ([`Hub::rate_holds`]); a stopped
//!   sub-session's resume (`subsession_resume.rs`) waits for it like any prompt, and goes
//!   through the same gate as a retry.
//!
//! A 429 storm on a long-context chat lost messages (`tests/hub_integration/auto_resume_429_storm.rs`,
//! 9 of 58): the turn a reset folded them into failed on the 429 again, and its continuation's
//! "continue" carried none of them. A 429 refuses the request before the model reads it:
//!
//! - A turn that failed on the limit with no sign of its model ([`Hub::unread_by_limit`]) puts
//!   every agent message in it back in the queue, held, the one that led it too (`digest.rs`
//!   `requeue_unread`), however often the limit refuses them; the next reset's one turn takes
//!   them in, and a turn that completes with them puts none back. The leading message's sender
//!   had the turn's error; the others' sends wait on. A turn its model began is continued as
//!   before, and its messages go back once (`requeue_joined`).
//!
//! A held chat sleeps (Leo, 2026-11-22, of ~250 awake agent sessions on the fleet: "thats
//! extremely dumb. simply clear th bullshit. theres noway tere's >100 of actually needed stuff
//! much less >400"). A hold kept the chat's harness up: its waiting continuation and the
//! messages queued behind it each made it ineligible for hibernation (`idle.rs`
//! `idle_eligible`). A Codex chat on a lane VM was held 6 days (its usage cap reset on Nov 27),
//! its last turn 19 h old, with its harness and MCP servers still running. Neither needs them:
//! the hold's timer and the continuation's wait are the hub's own tasks, and the continuation's
//! prompt, or the queue's next turn it folds into, starts its turn the normal way
//! (`turns.rs` `child_for_since`), which wakes a hibernated chat.
//!
//! - A chat held until further away than its idle period, or parked, hibernates
//!   ([`Hub::sleeps_through_hold`]) despite its queue and its continuation, while that
//!   continuation is one waiting on the hold. Its queue stays as it is, in memory and in its log.
//! - At the reset the continuation decides as before: one turn, with what queued, and that turn
//!   starts the agent again. A hold due within the idle period keeps the agent up as before.
//! - The person's own prompt queues as before; in a parked chat it sends the continuation on,
//!   and that wakes it.
//!
//! An agent process that quits on the account's limit between turns (Leo, 2026-11-21: "i dont
//! think 429 should just cause a process to just exit on its own, this is pretty weird") left the
//! chat `Disconnected` with no hold: the next message respawned it straight into the limit, and
//! with none the chat stayed down. Now ([`Hub::hold_at_exit`], `permissions.rs`):
//!
//! - The exit is a strike and holds the chat as a turn's 429 does, at least [`backoff_ms`] of
//!   its strikes: whatever is queued or comes in waits for the reset. A chat already held (its
//!   turn's 429 came first) takes no second strike for the same 429.
//! - At the reset the hold's timer starts the agent again on its conversation (`child_for`, the
//!   cold start and `session/load` every lazy start uses), with no prompt: no model request. A
//!   parked, stopped or closed chat is not started. A revived agent that quits on the limit
//!   again is the next strike, so the waits double and the sixth parks the chat.

use super::*;
use std::sync::Mutex as StdMutex;
use std::time::Duration;

/// The context past which a chat is compacted before its first turn after a reset.
/// 200K: no chat under 300K got a 429 on 2026-11-16 to 11-18 (1,272 turns), and a request past
/// 200K input tokens is a long-context request, with the provider's lower limits.
pub(super) const COMPACT_BEFORE_TOKENS: u64 = 200_000;

/// The shortest hold when nothing says when the limit resets: a per-minute rate limit's window.
pub(super) const MIN_HOLD_MS: u64 = 60_000;

/// The longest backoff when nothing says when the limit resets.
pub(super) const MAX_HOLD_MS: u64 = 30 * 60_000;

/// Turns in a row that fail on the limit before the chat parks (1 + 2 + 4 + 8 + 16 minutes of
/// backoff before it: about half an hour).
pub(super) const PARK_AFTER: u32 = 6;

/// A parked chat tells the session it reports to at most this often.
pub(super) const NOTICE_EVERY_MS: u64 = 30 * 60_000;

/// The machine a `rate_limit_held` or `rate_limit_parked` record was written on: the limit is
/// the login's on that machine (`restore_rate_hold`).
fn hold_host() -> String {
    crate::hand::pair::hostname()
}

/// Whether a hold record names a machine other than this one. A record from before hosts were
/// written names none and holds as before.
fn held_elsewhere(msg: &Value) -> bool {
    msg.get("host").and_then(Value::as_str).is_some_and(|host| host != hold_host())
}

/// The least a chat with `strikes` turns in a row failed on the limit waits: `base` (the
/// continuation's minute, [`backoff_base`]), doubling with each strike, at most [`MAX_HOLD_MS`].
pub(super) fn backoff_ms(strikes: u32, base: u64) -> u64 {
    let doublings = strikes.saturating_sub(1).min(16);
    base.saturating_mul(1 << doublings).min(MAX_HOLD_MS.max(base))
}

/// The backoff's first wait, from the continuation's configured waits: the second (60 s by
/// default, a per-minute limit's window), else the only one.
pub(super) fn backoff_base(delays: &[u64]) -> u64 {
    delays.get(1).or(delays.first()).copied().unwrap_or(MIN_HOLD_MS)
}

/// A chat's rate-limit hold (`Session::rate_hold`).
#[derive(Default)]
pub(crate) struct RateHold {
    state: StdMutex<HoldState>,
    /// The deadline moved or the hold ended: the timer looks again.
    changed: Notify,
    /// The deadline passed while a continuation waits for it ([`Hub::wait_rate_hold`]).
    due: Notify,
    /// The chat's log was read for its hold once ([`Hub::restore_rate_hold`]).
    restored: std::sync::atomic::AtomicBool,
}

/// What a retry or the person's own prompt did to a parked chat ([`Hub::unpark_rate_hold`]).
pub(super) enum Unparked {
    /// The continuation of this cut turn that waited goes on now, with what queued.
    Continues(String),
    /// None waited: the hold ended, and the queue's next turn carries the continuation's words
    /// and what queued.
    Queue,
    /// None waited and nothing queued: the hold ended.
    Released,
}

#[derive(Default)]
struct HoldState {
    /// Absolute ms; `None` when the chat is not held.
    until: Option<u64>,
    /// The cut turn the hold is for.
    turn: Option<String>,
    /// The hold's timer task runs.
    timer: bool,
    /// A continuation waits for the deadline and ends the hold itself.
    continuation: bool,
    /// Turns in a row that failed on the limit; a turn that ends well clears them.
    strikes: u32,
    /// Since when the chat is parked (Unix ms): held with no deadline until a retry or the
    /// person's own prompt.
    parked: Option<u64>,
    /// When the chat last told the session it reports to that it parked.
    noticed_at: Option<u64>,
    /// The park lifts itself once its backoff ran out ([`Hub::spawn_park_lift`]): a strikes'
    /// park ([`Hub::park_rate_hold`]) and a Stop's ([`Hub::park_at_stop`]) both do. False once
    /// a retry or the person's prompt took it back.
    lifts_itself: bool,
    /// When the park lifts itself (Unix ms), once known: a retry that is not the person's
    /// waits no longer than that for a Stop's park ([`RateHold::retry_at`]).
    lifts_at: Option<u64>,
    /// A Stop parked it, or stopped it while parked: its lift lets the queue go on, never the
    /// cut turn's continuation (the Stop was of that work).
    by_stop: bool,
    /// The agent process quit on the limit between turns ([`Hub::hold_at_exit`]): the chat's
    /// stop count then ([`Session::stops`]). The timer's lift at the reset starts the agent again.
    revive: Option<u64>,
}

impl RateHold {
    fn lock(&self) -> std::sync::MutexGuard<'_, HoldState> {
        self.state.lock().unwrap_or_else(std::sync::PoisonError::into_inner)
    }

    /// The deadline while the chat is held; none while it is parked (it has none).
    pub(crate) fn until(&self) -> Option<u64> {
        let s = self.lock();
        s.until.filter(|_| s.parked.is_none())
    }

    /// Since when the chat is parked (Unix ms), if it is.
    pub(crate) fn parked(&self) -> Option<u64> {
        self.lock().parked
    }

    /// The chat's strikes: turns in a row that failed on the limit.
    pub(crate) fn strikes(&self) -> u32 {
        self.lock().strikes
    }

    /// When a parked chat may be taken back by a retry that is not the person's own
    /// (`retry_turn.rs` `retry_rate_gate`): its backoff of its strikes ([`backoff_ms`] from
    /// [`MIN_HOLD_MS`], at most [`MAX_HOLD_MS`]) after it parked. None when it is not parked.
    pub(crate) fn retry_at(&self) -> Option<u64> {
        let s = self.lock();
        let parked = s.parked?;
        let backoff = parked.saturating_add(backoff_ms(s.strikes, MIN_HOLD_MS));
        // A Stop's park lifts itself at its own time (`park_at_stop`): no later than that.
        Some(s.lifts_at.filter(|_| s.by_stop).map_or(backoff, |at| at.min(backoff)))
    }

    /// Whether the limit has the chat: held, parked, or with a strike. A Stop parks such a chat
    /// ([`Hub::park_at_stop`]).
    pub(super) fn limited(&self) -> bool {
        let s = self.lock();
        s.until.is_some() || s.parked.is_some() || s.strikes > 0
    }
}

impl Hub {
    /// Holds `session` until `until` (absolute ms) for its cut turn `turn`: no turn starts
    /// before. A held chat's deadline moves to `until`. One timer per chat.
    pub(super) fn hold_for_rate_limit(
        self: &Arc<Self>,
        session: &Arc<Session>,
        turn: &str,
        until: u64,
        continuation: bool,
    ) {
        let hold = &session.rate_hold;
        let spawn = {
            let mut s = hold.lock();
            s.turn = Some(turn.to_owned());
            s.continuation = continuation;
            // Parked: no deadline, no timer, until a retry or the person's own prompt.
            if s.parked.is_some() {
                return;
            }
            // Each failure is recorded, a strike with it: a restart reads the hold and the
            // strikes back from the last record ([`Hub::restore_rate_hold`]).
            let changed = s.until != Some(until) || !continuation;
            s.until = Some(until);
            if changed {
                self.append(
                    session,
                    "mux",
                    "rate_limit_held",
                    json!({"turnId": turn, "until": until, "strikes": s.strikes, "host": hold_host()}),
                );
            }
            !std::mem::replace(&mut s.timer, true)
        };
        hold.changed.notify_waiters();
        if spawn {
            self.spawn_rate_hold_timer(session);
        }
    }

    fn spawn_rate_hold_timer(self: &Arc<Self>, session: &Arc<Session>) {
        let (hub, session) = (self.clone(), session.clone());
        // One per held chat; it ends with the hold, or with the hub.
        self.scope.spawn_until_cancelled("rate-hold-timer", async move {
            hub.rate_hold_timer(&session).await;
        });
    }

    async fn rate_hold_timer(self: &Arc<Self>, session: &Arc<Session>) {
        let hold = &session.rate_hold;
        loop {
            let changed = hold.changed.notified();
            tokio::pin!(changed);
            changed.as_mut().enable();
            let until = {
                let mut s = hold.lock();
                match s.until {
                    Some(until) if s.parked.is_none() => until,
                    _ => {
                        s.timer = false;
                        return;
                    }
                }
            };
            let now = now_ms();
            if now < until {
                tokio::select! {
                    () = tokio::time::sleep(Duration::from_millis(until - now)) => {}
                    () = changed.as_mut() => {}
                }
                continue;
            }
            let mut s = hold.lock();
            if s.until != Some(until) {
                continue;
            }
            s.timer = false;
            if s.continuation {
                // The continuation ends the hold once it decided (`rate_hold_due`).
                drop(s);
                hold.due.notify_one();
            } else {
                let revive = s.revive.take();
                drop(s);
                self.lift_rate_hold(session, "reset");
                if let Some(stops) = revive {
                    self.revive_at_reset(session, stops);
                }
            }
            return;
        }
    }

    /// Whether no turn may start in `session` now: it is held, or its continuation decides.
    pub(super) fn rate_held(session: &Session) -> bool {
        let s = session.rate_hold.lock();
        s.until.is_some() || s.parked.is_some()
    }

    /// Whether `session` hibernates through its hold although its queue and its continuation
    /// wait (`idle.rs` `idle_eligible`): parked, or held until further away than its idle
    /// period, and no continuation is pending but one waiting on the hold. The hold's timer (or
    /// the retry or prompt that unparks it) sends the continuation, or lets the queue's next
    /// turn go, and that turn starts the agent again. False while hibernation is off.
    pub(super) fn sleeps_through_hold(&self, session: &Session) -> bool {
        let Some(idle) = *self.idle_child.lock().unwrap_or_else(|e| e.into_inner()) else {
            return false;
        };
        let until = {
            let s = session.rate_hold.lock();
            match (s.parked, s.until) {
                (Some(_), _) => u64::MAX,
                (None, Some(until)) => until,
                (None, None) => return false,
            }
        };
        // The chat's period under the daemon's idle policy (`residency.rs`): under `adaptive-v1` a
        // hold longer than its period hibernates it, as its idle timer does.
        let idle =
            u64::try_from(self.idle_period_for(session, idle).as_millis()).unwrap_or(u64::MAX);
        until > now_ms().saturating_add(idle) && self.continuation_waits_on_hold(session)
    }

    /// Ends `session`'s hold, if it has one, and lets its queue go on.
    pub(super) fn lift_rate_hold(&self, session: &Session, why: &str) {
        self.lift_hold(session, None, why);
    }

    /// Ends `session`'s hold only while it is still the one for cut turn `turn`: a continuation
    /// whose own turn hit the limit again left a newer hold, which stays.
    pub(super) fn lift_rate_hold_of(&self, session: &Session, turn: &str, why: &str) {
        self.lift_hold(session, Some(turn), why);
    }

    /// A parked chat's hold ends only by [`Hub::unpark_rate_hold`]: a continuation that Stop or
    /// close woke, or that skipped, leaves it parked.
    fn lift_hold(&self, session: &Session, of: Option<&str>, why: &str) {
        let hold = &session.rate_hold;
        let (turn, strikes) = {
            let mut s = hold.lock();
            if s.until.is_none()
                || s.parked.is_some()
                || of.is_some_and(|t| s.turn.as_deref() != Some(t))
            {
                return;
            }
            s.until = None;
            s.continuation = false;
            s.revive = None;
            (s.turn.take(), s.strikes)
        };
        hold.changed.notify_waiters();
        let msg = json!({"turnId": turn, "why": why, "strikes": strikes});
        self.append(session, "mux", "rate_limit_lifted", msg);
        session.queue_moved.notify_waiters();
    }

    /// Holds `session` the moment its turn `turn` failed on the rate limit, before its
    /// continuation's wait is known: until the error's reset, else the account window's, else
    /// the turn's `retry-after` (`not_before`), else [`MIN_HOLD_MS`] from now. Whatever comes in
    /// meanwhile queues.
    ///
    /// It is a strike of the chat: its continuation waits at least [`backoff_ms`] of the
    /// strikes (`auto_resume.rs`), and the [`PARK_AFTER`]th parks it. True when it parked.
    pub(super) fn hold_at_failure(
        self: &Arc<Self>,
        session: &Arc<Session>,
        turn: &str,
        error: &str,
        not_before: Option<u64>,
    ) -> bool {
        let now = now_ms();
        let strikes = {
            let mut s = session.rate_hold.lock();
            s.strikes = s.strikes.saturating_add(1);
            s.strikes
        };
        if strikes >= PARK_AFTER {
            self.park_rate_hold(session, turn, strikes, now);
            return true;
        }
        let limits = session.read_meta(|m| m.usage_limits.clone());
        let reset = super::auto_resume::reset_hint::reset_at(error, limits.as_ref(), now);
        let until = reset.max(not_before).unwrap_or(now + MIN_HOLD_MS);
        self.hold_for_rate_limit(session, turn, until, false);
        false
    }

    /// `session`'s agent process quit between turns on the account's limit, saying `error`
    /// (`permissions.rs`, its `exited` record's `reason: "rate_limit"`): a strike that holds the
    /// chat as a turn's 429 does ([`Hub::hold_at_failure`]), at least [`backoff_ms`] of its
    /// strikes, and the hold's lift at the reset starts the agent again ([`Hub::revive_at_reset`]).
    /// A turn that runs or was cut by this exit is the turn's to hold (`auto_resume.rs`); a chat
    /// already held for the same 429 takes no second strike, and a parked one stays parked.
    pub(super) async fn hold_at_exit(self: &Arc<Self>, session: &Arc<Session>, error: &str) {
        if session.turn().is_some() || session.turn_claimed() {
            return;
        }
        let stops = session.stops.load(std::sync::atomic::Ordering::SeqCst);
        let strikes = {
            let mut s = session.rate_hold.lock();
            if s.parked.is_some() {
                return;
            }
            s.revive = Some(stops);
            if s.until.is_some() {
                return;
            }
            s.strikes.saturating_add(1)
        };
        let configured = self.config.read().await.auto_resume_delays_ms.clone();
        let base = backoff_base(&super::auto_resume::effective_delays(configured));
        let now = now_ms();
        let exit = format!("exit-{now}");
        let parked =
            self.hold_at_failure(session, &exit, error, Some(now + backoff_ms(strikes, base)));
        if parked {
            session.rate_hold.lock().revive = None;
        }
    }

    /// The hold an agent's limit exit set lifted at its reset ([`Hub::hold_at_exit`]): the agent
    /// starts again on its conversation by the lazy start every warm, model or mode change uses
    /// (`child_for_since`: its cold start and `session/load`), and no prompt goes to it. Only a
    /// chat still down since the exit: not one stopped, closed or deleted since (its stop count
    /// moved, or it is not `Disconnected`), nor one a prompt started meanwhile.
    fn revive_at_reset(self: &Arc<Self>, session: &Arc<Session>, stops: u64) {
        let (hub, session) = (self.clone(), session.clone());
        // One per lifted hold; the start is bounded by `ensure_child`'s own limits.
        self.scope.spawn_until_cancelled("rate-limit-revive", async move {
            let down = session.status() == SessionStatus::Disconnected
                && session.stops.load(std::sync::atomic::Ordering::SeqCst) == stops
                && !session.purging.load(std::sync::atomic::Ordering::SeqCst);
            if !down {
                return;
            }
            let strikes = session.rate_hold.strikes();
            match hub.child_for_since(&session, stops).await {
                Ok(_) => {
                    hub.append(&session, "mux", "rate_limit_revived", json!({"strikes": strikes}));
                }
                Err(e) => {
                    tracing::warn!(session = %session.id, "rate limit: not revived at the reset: {}", e.message);
                }
            }
        });
    }

    /// Whether the turn of `session` that started at `turn_seq` failed with `error` on the
    /// account's limit before its model read a word: the limit's error, and no record since its
    /// start shows the model at work (`tap.rs` `logged_from_the_model`) but Claude Code's own line
    /// of that error (`model: "<synthetic>"`). Read back from the log's end to the first sign.
    pub(super) fn unread_by_limit(&self, session: &Session, turn_seq: u64, error: &str) -> bool {
        if super::turn_errors::resume_cause(error, error) != Some("rate_limit") {
            return false;
        }
        let mut heard = false;
        let scanned = self.store.scan_back(
            &session.id,
            turn_seq,
            u64::MAX,
            &|dir, _| dir != b"in",
            &mut |e: EventRecord| {
                let synthetic =
                    e.msg.pointer("/message/model").and_then(Value::as_str) == Some("<synthetic>");
                heard = super::tap::logged_from_the_model(&e) && !synthetic;
                !heard
            },
        );
        scanned.is_ok() && !heard
    }

    /// A turn of `session` ended well: its strikes are cleared.
    pub(super) fn rate_turn_ok(&self, session: &Session) {
        session.rate_hold.lock().strikes = 0;
    }

    /// Parks `session` after `strikes` turns in a row failed on the limit: held with no
    /// deadline, its continuation waits for a retry or the person's prompt, and the session it
    /// reports to gets
    /// one line (at most once per [`NOTICE_EVERY_MS`]).
    fn park_rate_hold(
        self: &Arc<Self>,
        session: &Arc<Session>,
        turn: &str,
        strikes: u32,
        now: u64,
    ) {
        let (notice, parked_at) = {
            let mut s = session.rate_hold.lock();
            if s.parked.is_none() {
                s.by_stop = false;
            }
            let parked_at = *s.parked.get_or_insert(now);
            s.lifts_itself = true;
            s.lifts_at = None;
            s.until = Some(u64::MAX);
            s.turn = Some(turn.to_owned());
            let due = s.noticed_at.is_none_or(|at| now.saturating_sub(at) >= NOTICE_EVERY_MS);
            if due {
                s.noticed_at = Some(now);
            }
            (due, parked_at)
        };
        session.rate_hold.changed.notify_waiters();
        self.spawn_park_lift(session, parked_at, None);
        let context = self.usage_stats_of(session, &session.meta()).and_then(|s| s.context_tokens);
        self.append(
            session,
            "mux",
            "rate_limit_parked",
            json!({"turnId": turn, "strikes": strikes, "contextTokens": context, "noticed": notice, "why": "strikes", "host": hold_host()}),
        );
        if notice {
            self.tell_rate_park(session, strikes, context, now);
        }
    }

    /// A Stop of a chat the limit has ([`RateHold::limited`]) parks it instead of releasing it:
    /// it starts nothing by itself, and what comes in queues. With `keeps_continuation`, the
    /// continuation that waits stays and goes on with `acpmux retry` or the person's own prompt;
    /// without, the Stop took it. Recorded once, with no notice: the person stopped it.
    ///
    /// The park lifts itself, as a strikes' park does ([`Hub::spawn_park_lift`]): at the hold's
    /// own deadline when the chat was held until one, else once the backoff of its strikes ran
    /// out (at least [`MIN_HOLD_MS`]). A Stop never holds the chat longer than its limit did. Its lift lets what queued go
    /// on as the next turn, without the cut turn's continuation. Before, a Stop's park waited for
    /// the person alone: another agent's `cmux agents chat interrupt` of an idle chat held for 17
    /// minutes parked it for good, and its `send` and `continue` queued behind the park with the
    /// chat idle (https://github.com/manaflow-ai/cmux/issues/67900).
    pub(super) fn park_at_stop(&self, session: &Session, keeps_continuation: bool) {
        let now = now_ms();
        let (turn, strikes, parked_at, lifts_at) = {
            let mut s = session.rate_hold.lock();
            s.continuation &= keeps_continuation;
            s.by_stop = true;
            if s.parked.is_some() {
                // Parked already (its strikes, or an earlier Stop): its lift stays as it was.
                return;
            }
            let held_until = s.until.filter(|until| *until != u64::MAX && *until > now);
            let lifts_at = held_until.unwrap_or_else(|| {
                let configured =
                    self.config.try_read().ok().and_then(|c| c.auto_resume_delays_ms.clone());
                // Never sooner than a per-minute limit's window: the Stop was the person's.
                let base = backoff_base(&super::auto_resume::effective_delays(configured))
                    .max(MIN_HOLD_MS);
                now.saturating_add(backoff_ms(s.strikes.max(1), base))
            });
            s.parked = Some(now);
            s.until = Some(u64::MAX);
            s.lifts_itself = true;
            s.lifts_at = Some(lifts_at);
            (s.turn.clone(), s.strikes, now, lifts_at)
        };
        session.rate_hold.changed.notify_waiters();
        self.append(
            session,
            "mux",
            "rate_limit_parked",
            json!({"turnId": turn, "strikes": strikes, "noticed": false, "why": "stopped", "liftsAt": lifts_at, "host": hold_host()}),
        );
        if let Some(hub) = self.hub_ref.get().and_then(std::sync::Weak::upgrade) {
            hub.spawn_park_lift_of(session.id.clone(), parked_at, lifts_at);
        }
    }

    /// The one line a parked chat sends the session it reports to (its lane's parent, else the
    /// session that started it). None to tell: the record and the row say it.
    fn tell_rate_park(
        self: &Arc<Self>,
        session: &Arc<Session>,
        strikes: u32,
        context: Option<u64>,
        now: u64,
    ) {
        let lane_parent = self.lane_links(|links| links.get(&session.id).map(|l| l.parent.clone()));
        let parent = lane_parent
            .or_else(|| self.spawned_by_session(session))
            .and_then(|p| self.resolve(&p).ok())
            .filter(|p| p.id != session.id);
        let name = session.read_meta(|m| m.name.clone());
        let Some(parent) = parent else {
            tracing::warn!(session = %session.id, strikes, "rate limit: parked, no session to tell");
            return;
        };
        let text = park_line(&name, strikes, context);
        let provenance = json!({"kind": "rate_limit_parked", "from": session.id, "fromName": name});
        let opts = PromptOptions {
            prompt_id: Some(format!("{}~rate-parked-{now}", session.id)),
            provenance: Some(provenance),
            agent: Some(name),
            ..PromptOptions::default()
        };
        let hub = self.clone();
        // One line, queued like any agent message; never waited for here.
        self.scope.spawn_until_cancelled("rate-park-notice", async move {
            let blocks = vec![json!({"type": "text", "text": text})];
            if let Err(e) = hub.prompt_with(&parent, blocks, "acpmux", false, opts).await {
                tracing::warn!(session = %parent.id, "rate limit park notice: {}", e.message);
            }
        });
    }

    /// A retry (`why` "retry") or the person's own prompt ("prompt") of a parked `session`:
    /// unparked, its strikes at most one short of parking again. Whatever a person's Stop held
    /// goes in now: the person acted. Its waiting continuation goes on now (compacted first
    /// past [`COMPACT_BEFORE_TOKENS`]) and folds what queued into its one turn
    /// ([`Hub::rate_hold_due`]). With none waiting the hold ends, and when anything queued the
    /// queue's next turn carries the continuation's words. None when the chat is not parked.
    pub(super) fn unpark_rate_hold(&self, session: &Arc<Session>, why: &str) -> Option<Unparked> {
        let (turn, waits, strikes, by_stop) = {
            let mut s = session.rate_hold.lock();
            s.parked?;
            s.parked = None;
            s.lifts_itself = false;
            s.lifts_at = None;
            let by_stop = std::mem::take(&mut s.by_stop);
            s.strikes = s.strikes.min(PARK_AFTER - 1);
            if s.continuation {
                s.until = Some(now_ms());
            }
            (s.turn.clone(), s.continuation, s.strikes, by_stop)
        };
        self.append(
            session,
            "mux",
            "rate_limit_unparked",
            json!({"turnId": turn, "why": why, "continues": waits, "strikes": strikes}),
        );
        // The person acted: a person's Stop's hold of other agents' messages ends (`cancel.rs`).
        // The limit still holds them until the continuation folds them, or the lift below.
        let stop_hold = session.stop_hold.load(std::sync::atomic::Ordering::SeqCst);
        self.release_held_agent_messages(session, stop_hold);
        if waits {
            session.rate_hold.due.notify_one();
            return Some(Unparked::Continues(turn.unwrap_or_default()));
        }
        let queued = session.queue().iter().any(|q| !q.aside());
        // A Stop's park that lifted itself carries no continuation's words: the Stop was of
        // that work, and only what queued since goes on.
        if queued && !(by_stop && why == "backoff") {
            let error = session
                .meta()
                .last_turn
                .and_then(|t| t.get("errorText").and_then(Value::as_str).map(str::to_owned))
                .unwrap_or_else(|| "HTTP 429".into());
            let note = super::auto_resume::continue_text_for(session, &error, "rate_limit");
            session.rate_note.lock().unwrap_or_else(|e| e.into_inner()).get_or_insert(note);
        }
        self.lift_rate_hold(session, why);
        Some(if queued { Unparked::Queue } else { Unparked::Released })
    }

    /// The person's own prompt (`inbox::persons_prompt`), queued in a parked chat, takes it
    /// back as a retry does ([`Hub::unpark_rate_hold`]).
    pub(super) fn persons_prompt_unparks(
        &self,
        session: &Arc<Session>,
        agent: Option<&str>,
        provenance: Option<&Value>,
    ) {
        if session.rate_hold.parked().is_some() && super::inbox::persons_prompt(agent, provenance) {
            let _ = self.unpark_rate_hold(session, "prompt");
        }
    }

    /// After a restart or a takeover: the hold, the park and the strikes `session`'s log says it
    /// had, before its queue and its continuation go on (`queue.rs` `resume_restored_as`). A
    /// NIGHTLY update's restart came back with no hold on 2026-11-18, and the chat failed 5 more
    /// turns on the 429. The last of its `rate_limit_*` records says it, read back no further
    /// than a turn that ended well, which cleared them all:
    ///
    /// - `rate_limit_held` before its `until`: held until then, with its own timer; the
    ///   continuation the restore arms takes the hold over. Past it, nothing holds.
    /// - `rate_limit_parked`: parked, no timer and no turn, until a retry or the person's own
    ///   prompt; its notice counts as sent then.
    /// - `rate_limit_lifted`, `rate_limit_unparked`: nothing holds.
    ///
    /// Each carries the strikes, which carry over.
    pub(super) fn restore_rate_hold(self: &Arc<Self>, session: &Arc<Session>) {
        let hold = &session.rate_hold;
        if hold.restored.swap(true, std::sync::atomic::Ordering::SeqCst) {
            return;
        }
        let kinds: [&[u8]; 5] = [
            b"rate_limit_held",
            b"rate_limit_parked",
            b"rate_limit_lifted",
            b"rate_limit_unparked",
            b"turn_result",
        ];
        let mut last = None;
        // Every kind it reads is in the log's kind copies (`store/kind_index.rs`): a chat with no
        // completed turn near its end reads its copies, not its whole log back from the end, at
        // every start (ask-5136ca7948).
        let scanned = self.store.scan_back_indexed(
            &session.id,
            0,
            u64::MAX,
            &|_, kind| !kinds.contains(&kind),
            &mut |e: EventRecord| {
                if e.kind == "turn_result" {
                    return e.msg.get("status").and_then(Value::as_str) != Some("completed");
                }
                last = Some(e);
                false
            },
        );
        let (Ok(()), Some(last)) = (scanned, last) else { return };
        // A hold another machine wrote is its login's limit, not this machine's: a chat moved
        // to a Cloud machine answers on the team's gateway there, so it starts unheld.
        if held_elsewhere(&last.msg) {
            tracing::info!(session = %session.id, kind = %last.kind, "rate hold of another machine not restored");
            return;
        }
        let strikes = |default: u32| {
            last.msg
                .get("strikes")
                .and_then(Value::as_u64)
                .map_or(default, |n| u32::try_from(n).unwrap_or(u32::MAX))
        };
        let turn = last.msg.get("turnId").and_then(Value::as_str).map(str::to_owned);
        let mut lift = None;
        let spawn = {
            let mut s = hold.lock();
            // Live since: a hold this daemon set already is newer than its log.
            if s.until.is_some() || s.parked.is_some() || s.strikes > 0 {
                return;
            }
            match last.kind.as_str() {
                "rate_limit_parked" => {
                    s.strikes = strikes(PARK_AFTER);
                    s.parked = Some(last.at);
                    s.noticed_at = Some(last.at);
                    s.until = Some(u64::MAX);
                    s.turn = turn;
                    // Its strikes' park and a Stop's both lift themselves (`park_at_stop`); a
                    // Stop's names its time, and one from before it did lifts at its backoff.
                    s.lifts_itself = true;
                    s.by_stop = last.msg.get("why").and_then(Value::as_str) == Some("stopped");
                    let at = last.msg.get("liftsAt").and_then(Value::as_u64);
                    s.lifts_at = at;
                    lift = Some((last.at, at));
                    false
                }
                "rate_limit_held" => {
                    s.strikes = strikes(0);
                    let until = last.msg.get("until").and_then(Value::as_u64);
                    match until.filter(|u| *u > now_ms()) {
                        Some(until) => {
                            s.until = Some(until);
                            s.turn = turn;
                            !std::mem::replace(&mut s.timer, true)
                        }
                        None => false,
                    }
                }
                _ => {
                    s.strikes = strikes(0);
                    false
                }
            }
        };
        if spawn {
            self.spawn_rate_hold_timer(session);
        }
        if let Some((parked_at, at)) = lift {
            self.spawn_park_lift(session, parked_at, at);
        }
    }

    /// A chat its strikes parked at `parked_at` takes itself back once its backoff ran out:
    /// [`backoff_ms`] of its strikes from the continuation's minute ([`backoff_base`]), so half
    /// an hour with the default waits. Its continuation then goes on as at a retry
    /// ([`Hub::unpark_rate_hold`]: compacted first past [`COMPACT_BEFORE_TOKENS`], with what
    /// queued as one turn), and a 429 again is the next strike, which parks it again: one request
    /// per half hour, never a dead chat (Leo, 2026-11-24: "didn't we build auto retries for
    /// this? why do they fail instead of waiting it out?"). Until then the park stays: a person's
    /// Stop, retry or prompt, or a new park, ends this lift, and a closed chat is not lifted.
    ///
    /// `at`: when it lifts, when the park named it (a Stop's, `park_at_stop`); else the backoff
    /// of its strikes from `parked_at`.
    fn spawn_park_lift(self: &Arc<Self>, session: &Arc<Session>, parked_at: u64, at: Option<u64>) {
        let hub = self.clone();
        let weak = Arc::downgrade(session);
        // One per park; it ends at the lift, with the chat, or with the hub.
        self.scope.spawn_until_cancelled("rate-park-lift", async move {
            hub.park_lift(weak, parked_at, at).await;
        });
    }

    /// [`Hub::spawn_park_lift`] for a chat known by its id (`park_at_stop` holds no `Arc`).
    fn spawn_park_lift_of(self: &Arc<Self>, session: String, parked_at: u64, at: u64) {
        let hub = self.clone();
        self.scope.spawn_until_cancelled("rate-park-lift", async move {
            let found =
                hub.sessions.lock().unwrap_or_else(|e| e.into_inner()).get(&session).cloned();
            let Some(found) = found else { return };
            hub.park_lift(Arc::downgrade(&found), parked_at, Some(at)).await;
        });
    }

    async fn park_lift(
        self: &Arc<Self>,
        weak: std::sync::Weak<Session>,
        parked_at: u64,
        at: Option<u64>,
    ) {
        let at = match at {
            Some(at) => at,
            None => {
                let configured = self.config.read().await.auto_resume_delays_ms.clone();
                let base = backoff_base(&super::auto_resume::effective_delays(configured));
                let Some(session) = weak.upgrade() else { return };
                let mut s = session.rate_hold.lock();
                let at = parked_at.saturating_add(backoff_ms(s.strikes, base));
                if s.parked == Some(parked_at) {
                    s.lifts_at = Some(at);
                }
                at
            }
        };
        tokio::time::sleep(Duration::from_millis(at.saturating_sub(now_ms()))).await;
        let Some(session) = weak.upgrade() else { return };
        let (ours, by_stop) = {
            let mut s = session.rate_hold.lock();
            let ours = s.parked == Some(parked_at) && s.lifts_itself;
            // A Stop's park goes on without the cut turn's continuation: the Stop was of it.
            if ours && s.by_stop {
                s.continuation = false;
            }
            (ours, s.by_stop)
        };
        if !ours || session.status() == SessionStatus::Closed {
            return;
        }
        if by_stop {
            self.stop_auto_resume_quietly(&session);
        }
        self.unpark_rate_hold(&session, "backoff");
    }

    /// A `rate_limit` continuation of `turn` waits here for the hold's deadline `until`, or for
    /// `wake` (Stop, close, a turn that took the chat: the hold then ends, unless the chat is
    /// parked). True when the deadline came: the continuation then decides
    /// ([`Hub::rate_hold_due`]).
    pub(super) async fn wait_rate_hold(
        self: &Arc<Self>,
        session: &Arc<Session>,
        turn: &str,
        until: u64,
        wake: &Notify,
    ) -> bool {
        self.hold_for_rate_limit(session, turn, until, true);
        let came = loop {
            tokio::select! {
                () = session.rate_hold.due.notified() => {}
                () = wake.notified() => break false,
            }
            // A permit an earlier hold's timer left is no deadline of this one; a parked chat
            // has none, and waits for its retry (`unpark_rate_hold` sets the deadline to now).
            let deadline = session.rate_hold.lock().until;
            if deadline.is_none_or(|until| now_ms() >= until) {
                break true;
            }
        };
        if !came {
            self.lift_rate_hold(session, "stopped");
        }
        came
    }

    /// At the reset: whether `session`'s continuation folds into the queue's next turn. When
    /// anything waits in the queue (a message, a notice, the person's prompt), the continuation
    /// is not sent: the held prompts of the cut turn go on, the next turn carries the
    /// continuation's words (`rate_note`), and the hold ends. Otherwise the hold ends and the
    /// continuation runs alone.
    pub(super) fn rate_hold_due(
        &self,
        session: &Arc<Session>,
        held: &[String],
        note: String,
    ) -> bool {
        let waiting: Vec<String> = session.queue().iter().map(|q| q.prompt_id.clone()).collect();
        if waiting.is_empty() {
            self.lift_rate_hold(session, "reset");
            return false;
        }
        *session.rate_note.lock().unwrap_or_else(|e| e.into_inner()) = Some(note);
        // What the cut turn held, and every agent message a failed turn held: they waited only
        // for the limit, and go in together as one turn.
        let mut release: Vec<String> = held.to_vec();
        release.extend(
            session
                .queue()
                .iter()
                .filter(|q| q.held && q.run.agent.is_some())
                .map(|q| q.prompt_id.clone()),
        );
        self.resume_held(session, &release);
        self.lift_rate_hold(session, "folded");
        true
    }

    /// The continuation's words a folded continuation left for the chat's next turn, taken.
    pub(super) fn take_rate_note(session: &Session) -> Option<String> {
        session.rate_note.lock().unwrap_or_else(|e| e.into_inner()).take()
    }

    /// Whether `session`'s context is past [`COMPACT_BEFORE_TOKENS`].
    pub(super) fn context_past_compact_line(&self, session: &Session) -> bool {
        let m = session.meta();
        self.usage_stats_of(session, &m)
            .and_then(|s| s.context_tokens)
            .is_some_and(|n| n > COMPACT_BEFORE_TOKENS)
    }
}

impl Hub {
    /// Whether a prompt with `provenance` waits for `session`'s hold: every one but acpmux's own
    /// continuation of the held turn (`auto_resume` provenance whose `turnId` is the hold's turn),
    /// which runs once the hold is due. Before, every `auto_resume` prompt went past it: a
    /// stopped sub-session's resume (`reason: "stopped"`, `subsession_resume.rs`) and a restart's
    /// continuation of another turn too, each a full-context request into the limit.
    pub(super) fn rate_holds(session: &Session, provenance: Option<&Value>) -> bool {
        Self::rate_held(session) && !Self::held_turns_own(session, provenance)
    }

    /// Whether `provenance` is acpmux's own continuation of the turn `session` is held for.
    fn held_turns_own(session: &Session, provenance: Option<&Value>) -> bool {
        let Some(p) = provenance else { return false };
        let field = |k: &str| p.get(k).and_then(Value::as_str);
        if field("kind") != Some("auto_resume")
            || field("reason") == Some(super::subsession_resume::STOPPED_REASON)
        {
            return false;
        }
        let held = session.rate_hold.lock();
        field("turnId").is_some_and(|t| held.turn.as_deref() == Some(t))
    }
}

impl Hub {
    /// A continuation's wait for its attempt at `next_at`: a `rate_limit` one waits for the chat's
    /// hold ([`Hub::wait_rate_hold`]), any other for its delay. Either ends early when its mark
    /// goes (`Wake`): Stop, close, a turn that took the chat.
    pub(super) async fn wait_retry(
        self: &Arc<Self>,
        session: &Arc<Session>,
        turn: &str,
        reason: crate::protocol::session::RetryReason,
        next_at: u64,
        wake: &Notify,
    ) {
        if reason == crate::protocol::session::RetryReason::RateLimit {
            self.wait_rate_hold(session, turn, next_at, wake).await;
            return;
        }
        let delay = next_at.saturating_sub(now_ms());
        tokio::select! {
            () = tokio::time::sleep(Duration::from_millis(delay)) => {}
            () = wake.notified() => return,
        }
        if reason == crate::protocol::session::RetryReason::Disk {
            self.wait_disk_free(session, wake).await;
        }
    }
}

impl Session {
    /// The chat's rate-limit strikes (`rate_hold.rs`), for tests.
    #[doc(hidden)]
    pub fn rate_hold_strikes(&self) -> u32 {
        self.rate_hold.strikes()
    }
}

/// The line a parked chat sends the session it reports to.
pub(crate) fn park_line(name: &str, strikes: u32, context: Option<u64>) -> String {
    let context = context.map_or(String::new(), |n| format!(", context {}K tokens", n / 1000));
    format!(
        "acpmux: {name} is waiting out the rate limit: its last {strikes} turns failed on it \
         (HTTP 429){context}. It is parked with its queue kept and tries again by itself every \
         half hour (compacted first); `acpmux retry {name}` or the person's own prompt sends it \
         on now."
    )
}

/// "rate-limited until 04:30Z": a hold's deadline `until` (Unix ms), in UTC (`acpmux ls`, the
/// session row, a refused retry).
pub(crate) fn until_line(until: u64) -> String {
    let at = i64::try_from(until).ok().and_then(chrono::DateTime::from_timestamp_millis);
    match at {
        Some(at) => format!("rate-limited until {}", at.format("%H:%MZ")),
        None => "rate-limited".into(),
    }
}

#[cfg(test)]
#[path = "rate_hold_sleep_tests.rs"]
mod sleep_tests;

#[cfg(test)]
#[path = "rate_hold_moved_tests.rs"]
mod moved_tests;

#[cfg(test)]
#[path = "rate_hold_tests.rs"]
mod tests;
