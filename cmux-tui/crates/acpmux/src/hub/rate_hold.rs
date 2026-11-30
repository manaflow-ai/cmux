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

/// Post-reset compaction threshold: 200K+ is long-context (lower limits); none under 300K
/// got a 429 in 1,272 turns, 2026-11-16..18.
pub(super) const COMPACT_BEFORE_TOKENS: u64 = 200_000;

/// Unknown reset: one per-minute window.
pub(super) const MIN_HOLD_MS: u64 = 60_000;

/// The longest backoff when nothing says when the limit resets.
pub(super) const MAX_HOLD_MS: u64 = 30 * 60_000;

/// Limit failures in a row before parking (~30 min of backoff).
pub(super) const PARK_AFTER: u32 = 6;

/// A parked chat tells the session it reports to at most this often.
pub(super) const NOTICE_EVERY_MS: u64 = 30 * 60_000;

/// The limit is per machine's login (`restore_rate_hold`).
fn hold_host() -> String {
    crate::hand::pair::hostname()
}

/// A hostless (older) record still holds.
fn held_elsewhere(msg: &Value) -> bool {
    msg.get("host").and_then(Value::as_str).is_some_and(|host| host != hold_host())
}

/// `base` ([`backoff_base`]) doubled per strike, at most [`MAX_HOLD_MS`].
pub(super) fn backoff_ms(strikes: u32, base: u64) -> u64 {
    let doublings = strikes.saturating_sub(1).min(16);
    base.saturating_mul(1 << doublings).min(MAX_HOLD_MS.max(base))
}

/// The second wait (default 60 s, a per-minute window), else the only one.
pub(super) fn backoff_base(delays: &[u64]) -> u64 {
    delays.get(1).or(delays.first()).copied().unwrap_or(MIN_HOLD_MS)
}

/// A chat's rate-limit hold (`Session::rate_hold`).
#[derive(Default)]
pub(crate) struct RateHold {
    state: StdMutex<HoldState>,
    /// The deadline moved or the hold ended: the timer looks again.
    changed: Notify,
    /// Deadline hit ([`Hub::wait_rate_hold`]).
    due: Notify,
    /// The chat's log was read for its hold once ([`Hub::restore_rate_hold`]).
    restored: std::sync::atomic::AtomicBool,
}

/// [`Hub::unpark_rate_hold`]'s result.
pub(super) enum Unparked {
    /// The continuation of this cut turn that waited goes on now, with what queued.
    Continues(String),
    /// None waited; the next queued turn carries it.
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
    /// Parked since (Unix ms), until a retry or prompt.
    parked: Option<u64>,
    /// When the chat last told the session it reports to that it parked.
    noticed_at: Option<u64>,
    /// Strikes' park: lifts after backoff ([`Hub::spawn_park_lift`]).
    lifts_itself: bool,
    /// [`Session::stops`] at a limit quit ([`Hub::hold_at_exit`]); reset restarts the agent.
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

    /// Earliest non-person retry (`retry_turn.rs` `retry_rate_gate`): [`backoff_ms`] from
    /// [`MIN_HOLD_MS`] after parking; None unless parked.
    pub(crate) fn retry_at(&self) -> Option<u64> {
        let s = self.lock();
        let parked = s.parked?;
        Some(parked.saturating_add(backoff_ms(s.strikes, MIN_HOLD_MS)))
    }

    /// A Stop parks such a chat ([`Hub::park_at_stop`]).
    pub(super) fn limited(&self) -> bool {
        let s = self.lock();
        s.until.is_some() || s.parked.is_some() || s.strikes > 0
    }
}

impl Hub {
    /// No turn before `until` (ms); moves a held deadline. One timer per chat.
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
            // Records each strike for [`Hub::restore_rate_hold`].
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

    /// Held or parked: no turn may start.
    pub(super) fn rate_held(session: &Session) -> bool {
        let s = session.rate_hold.lock();
        s.until.is_some() || s.parked.is_some()
    }

    /// Whether `session` hibernates through its hold (`idle.rs` `idle_eligible`): parked, or
    /// held past its idle period with only the hold's continuation pending; the lift restarts
    /// the agent. False with hibernation off.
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
        // `adaptive-v1` (`residency.rs`): a hold past the period hibernates.
        let idle =
            u64::try_from(self.idle_period_for(session, idle).as_millis()).unwrap_or(u64::MAX);
        until > now_ms().saturating_add(idle) && self.continuation_waits_on_hold(session)
    }

    /// Ends `session`'s hold, if it has one, and lets its queue go on.
    pub(super) fn lift_rate_hold(&self, session: &Session, why: &str) {
        self.lift_hold(session, None, why);
    }

    /// Only if still `turn`'s hold: a re-limited continuation's newer hold stays.
    pub(super) fn lift_rate_hold_of(&self, session: &Session, turn: &str, why: &str) {
        self.lift_hold(session, Some(turn), why);
    }

    /// A park ends only by [`Hub::unpark_rate_hold`].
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

    /// Holds `session` on a limit failure: until the error's reset, else the account window's,
    /// `retry-after` (`not_before`), or [`MIN_HOLD_MS`]. A strike ([`backoff_ms`],
    /// `auto_resume.rs`); the [`PARK_AFTER`]th parks: true.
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

    /// Agent quit on the limit between turns (`permissions.rs`, `reason: "rate_limit"`): a strike
    /// as [`Hub::hold_at_failure`]; reset restarts it ([`Hub::revive_at_reset`]). A live or cut
    /// turn holds itself (`auto_resume.rs`); a same-429 hold adds no strike; parked stays.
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

    /// The reset of a limit exit's hold: lazy restart (`child_for_since`: cold start,
    /// `session/load`), no prompt. Skipped if since stopped, closed, deleted (stop count moved,
    /// not `Disconnected`) or started by a prompt.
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

    /// Limit error before the model read a word: no record since `turn_seq` but Claude Code's
    /// synthetic error line (`tap.rs` `logged_from_the_model`). Scans back from the log's end.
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

    /// Holds until retry or prompt; tells the reporting session once per [`NOTICE_EVERY_MS`].
    fn park_rate_hold(
        self: &Arc<Self>,
        session: &Arc<Session>,
        turn: &str,
        strikes: u32,
        now: u64,
    ) {
        let (notice, parked_at) = {
            let mut s = session.rate_hold.lock();
            let parked_at = *s.parked.get_or_insert(now);
            s.lifts_itself = true;
            s.until = Some(u64::MAX);
            s.turn = Some(turn.to_owned());
            let due = s.noticed_at.is_none_or(|at| now.saturating_sub(at) >= NOTICE_EVERY_MS);
            if due {
                s.noticed_at = Some(now);
            }
            (due, parked_at)
        };
        session.rate_hold.changed.notify_waiters();
        self.spawn_park_lift(session, parked_at);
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

    /// A Stop of a [`RateHold::limited`] chat parks it: input queues until `acpmux retry` or the
    /// person's prompt. `keeps_continuation` keeps the waiting continuation for the retry.
    /// Recorded once, no notice.
    pub(super) fn park_at_stop(&self, session: &Session, keeps_continuation: bool) {
        let (turn, strikes) = {
            let mut s = session.rate_hold.lock();
            s.continuation &= keeps_continuation;
            // The person stopped it: it waits for them, whatever parked it first.
            s.lifts_itself = false;
            if s.parked.is_some() {
                return;
            }
            s.parked = Some(now_ms());
            s.until = Some(u64::MAX);
            (s.turn.clone(), s.strikes)
        };
        session.rate_hold.changed.notify_waiters();
        self.append(
            session,
            "mux",
            "rate_limit_parked",
            json!({"turnId": turn, "strikes": strikes, "noticed": false, "why": "stopped", "host": hold_host()}),
        );
    }

    /// Tells the lane's parent, else the starter. None: record and row suffice.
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

    /// Retry (`why` "retry") or prompt ("prompt") unparks, strikes one short of parking, and
    /// frees a Stop's hold. A waiting continuation runs now (compacted past
    /// [`COMPACT_BEFORE_TOKENS`]) folding the queue ([`Hub::rate_hold_due`]). None unless parked.
    pub(super) fn unpark_rate_hold(&self, session: &Arc<Session>, why: &str) -> Option<Unparked> {
        let (turn, waits, strikes) = {
            let mut s = session.rate_hold.lock();
            s.parked?;
            s.parked = None;
            s.lifts_itself = false;
            s.strikes = s.strikes.min(PARK_AFTER - 1);
            if s.continuation {
                s.until = Some(now_ms());
            }
            (s.turn.clone(), s.continuation, s.strikes)
        };
        self.append(
            session,
            "mux",
            "rate_limit_unparked",
            json!({"turnId": turn, "why": why, "continues": waits, "strikes": strikes}),
        );
        // Ends a Stop's message hold (`cancel.rs`); the limit still holds them.
        let stop_hold = session.stop_hold.load(std::sync::atomic::Ordering::SeqCst);
        self.release_held_agent_messages(session, stop_hold);
        if waits {
            session.rate_hold.due.notify_one();
            return Some(Unparked::Continues(turn.unwrap_or_default()));
        }
        let queued = session.queue().iter().any(|q| !q.aside());
        if queued {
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

    /// A person's queued prompt (`inbox::persons_prompt`) unparks.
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

    /// After a restart or takeover, restores hold, park and strikes from the log before the
    /// queue goes on (`queue.rs` `resume_restored_as`); a 2026-11-18 NIGHTLY restart lost one and
    /// failed 5 more turns. The last `rate_limit_*` since a good turn decides; strikes carry:
    /// - `rate_limit_held`: held to `until`, if ahead.
    /// - `rate_limit_parked`: parked, notice sent.
    /// - `rate_limit_lifted`/`rate_limit_unparked`: free.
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
        // Kinds indexed (`store/kind_index.rs`): no whole-log scan at each start when no turn
        // completed lately (ask-5136ca7948).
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
        // Another machine's hold is its login's (a Cloud chat uses the team gateway).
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
                    // Its strikes parked it, not a person's Stop: it lifts itself as before.
                    s.lifts_itself = last.msg.get("why").and_then(Value::as_str) != Some("stopped");
                    lift = s.lifts_itself.then_some(last.at);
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
        if let Some(parked_at) = lift {
            self.spawn_park_lift(session, parked_at);
        }
    }

    /// Lifts a strike park after [`backoff_ms`] from [`backoff_base`] (30 min by default), as a
    /// retry ([`Hub::unpark_rate_hold`]); a 429 re-parks: one request per half hour, never a dead
    /// chat (Leo, 2026-11-24: "didn't we build auto retries for this? why do they fail instead of
    /// waiting it out?"). Stop, retry, prompt, new park or close cancels it.
    fn spawn_park_lift(self: &Arc<Self>, session: &Arc<Session>, parked_at: u64) {
        let hub = self.clone();
        let weak = Arc::downgrade(session);
        self.scope.spawn_until_cancelled("rate-park-lift", async move {
            let configured = hub.config.read().await.auto_resume_delays_ms.clone();
            let base = backoff_base(&super::auto_resume::effective_delays(configured));
            let Some(strikes) = weak.upgrade().map(|s| s.rate_hold.strikes()) else { return };
            let at = parked_at.saturating_add(backoff_ms(strikes, base));
            tokio::time::sleep(Duration::from_millis(at.saturating_sub(now_ms()))).await;
            let Some(session) = weak.upgrade() else { return };
            let ours = {
                let s = session.rate_hold.lock();
                s.parked == Some(parked_at) && s.lifts_itself
            };
            if ours && session.status() != SessionStatus::Closed {
                hub.unpark_rate_hold(&session, "backoff");
            }
        });
    }

    /// Waits for `until` or `wake` (Stop, close, takeover: ends the hold unless parked). True at
    /// the deadline ([`Hub::rate_hold_due`] decides).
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
            // Stale permits ignored; parked waits until `unpark_rate_hold` sets now.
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

    /// At the reset: if anything queued, the cut turn's held prompts go on, the next turn carries
    /// the words (`rate_note`) and the continuation is not sent; else it runs alone.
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
        // The cut turn's and failed turns' held messages go in as one turn.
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

    /// Takes a folded continuation's words.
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
    /// All prompts wait but the held turn's own `auto_resume` (its `turnId`): others, like
    /// `subsession_resume.rs` or a restart's, sent full context into the limit.
    pub(super) fn rate_holds(session: &Session, provenance: Option<&Value>) -> bool {
        Self::rate_held(session) && !Self::held_turns_own(session, provenance)
    }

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
    /// `rate_limit`: the hold ([`Hub::wait_rate_hold`]); else the delay. `Wake` (Stop, close,
    /// takeover) ends it early.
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

/// "rate-limited until 04:30Z" (`acpmux ls`, rows, retries).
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
