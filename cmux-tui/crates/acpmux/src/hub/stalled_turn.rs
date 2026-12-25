//! Part of `Hub`; see `hub/mod.rs`. A running turn whose model went quiet for good.
//!
//! On huge-blue (2026-10-25) 72 Codex chats read `running` for a day: a broadcast woke old
//! reviewers while the machine was out of processes and its network timed out, each Codex
//! sent its model request and never heard back, and its app-server lived on with the turn
//! open. Nothing ended those turns: the agent never answered, Stop could not end a turn an
//! adopted host still ran (`hosts.rs` `turn_answer` did not take the forced end), and each
//! daemon restart rebuilt the turn as just started. So the session counts and the slots were
//! wrong, and a prompt queued behind such a turn waited forever.
//!
//! A turn that has shown no sign of its model at work (`tap.rs` `from_the_model`, as
//! `silentTurnMs` counts them) for `stalledTurnEndMs` (default 6 h; 0 off; four times that while
//! one of its tool calls has not ended, so a long command that prints nothing is not cut off,
//! and a tool that never ends does not hold the turn for good) ends here as failed,
//! `detail` `stalled`, unless someone holds it: a client that shows the chat, a permission or
//! secret waiting for the person, or its recorded owner (a sub-session's parent, the session a
//! `spawnedBy` tag names) running or waiting on this daemon. The agent gets the cancel, and the
//! turn ends right after through the forced end Stop uses (`cancel.rs`), so an agent that never
//! answers still lets go of it. The session is then ready, its queue not held (the person's
//! next prompt goes in at once), its agent marked to restart at its next quiet gap
//! (`respawn_when_quiet`), and the turn goes on by itself once (`goal_watch.rs` `cut_cause`,
//! `auto_resume.rs`); clients draw it as a stopped turn, never as an error card or a paused
//! queue (Leo, 2026-11-30, on "Paused after an error: the agent showed no sign of work for
//! 10m": "I don't think we should do this, or at least we don't need to show this message").
//! Nothing is closed and nothing is decided by name.
//!
//! A harness that is alive is never cut: its own beats (`harness_beat`: Claude's `requesting`
//! status, a retry of its model request, Claude's or Codex's) start the count again, and a turn
//! waiting on a request its harness began gets [`OPEN_REQUEST_PERIOD`] of total silence, not
//! [`FIRST_SIGN_PERIOD`].
//!
//! The count starts when the prompt goes out and moves with every sign of the model. An adopted
//! turn's comes from its log (`hosts.rs` `open_work`), so a daemon restart neither restarts it
//! nor shows the turn as just started. The idle reaper's task (`idle.rs`) waits for the
//! earliest deadline; it stops with the daemon (`stop_idle_reaper`) and a deadline goes with
//! its turn. A turn held at its deadline is looked at again `RECHECK` later, never sooner.
//!
//! A hold by a viewer or a busy owner has a bound too: past [`HELD_PERIODS`] of the turn's own
//! periods with no sign of its model, it ends like a turn nobody holds (no-hangs, 2026-11-24:
//! a chat left open on a screen kept a turn whose model had died `running` for as long as the
//! screen stayed on, rechecked every 15 min forever). Only a question waiting for the person
//! (a permission, a question, a secret) holds a turn for as long as it is open: the person ends
//! it by answering or by Stop.

use super::*;

/// The deadline class of a running turn, in the order it reaches each class.
#[derive(
    Debug,
    Default,
    Clone,
    Copy,
    PartialEq,
    Eq,
    PartialOrd,
    Ord,
    serde::Serialize,
    serde::Deserialize,
)]
#[serde(rename_all = "camelCase")]
pub(super) enum TurnProgress {
    #[default]
    PromptWritten,
    RequestStarted,
    ModelAnswered,
}

/// A recovered turn needs both its last activity and the deadline class it reached.
#[derive(Debug, Default, Clone, Copy, serde::Serialize, serde::Deserialize)]
pub(super) struct TurnActivity {
    pub(super) at: u64,
    pub(super) progress: TurnProgress,
}

/// How soon a turn held at its deadline (a client shows it, its owner is busy) is looked at again.
/// How often a heard turn logs `turn_alive` (`log_alive`): well under the shortest stalled bound
/// (10 min), so a daemon that restarts reads a count at most this old.
pub(super) const ALIVE_EVERY: std::time::Duration = std::time::Duration::from_secs(120);
/// Shorter `turn_alive` throttle when a live model update is dropped before reaching clients
/// (for example, `plan` or checklist tool calls dropped by `todo_tools.rs`), so clients still
/// see the model working without timing out into a false wait state.
pub(super) const DROPPED_MODEL_ALIVE_EVERY: std::time::Duration = std::time::Duration::from_secs(5);
const RECHECK: std::time::Duration = std::time::Duration::from_secs(15 * 60);

/// How many periods a turn quiet inside a tool call that has not ended gets: a long command
/// that prints nothing is work, but a tool that never ends does not hold the turn for good.
const OPEN_TOOL_PERIODS: u64 = 4;

/// How many of its own periods a turn a viewer or a busy owner holds may stay quiet before it
/// ends anyway (24 h at the default 6 h): the hold is a reason to wait, not a reason to wait
/// forever.
const HELD_PERIODS: u64 = 4;

/// The longest period of a chat whose stop condition's goal is still open
/// (`stop_condition::goal_open`): its owner is waiting for the result, and its turn goes on by
/// itself once ended (`auto_resume.rs`), so a model that died mid-turn costs 20 minutes, not
/// `stalledTurnEndMs` (acp-chief-issues 2026-11-27 08:25: a Codex chat read `running` for 4.5 h
/// after its model went quiet behind a completed tool call). Four times that inside a tool call
/// that has not ended, as for any turn.
pub(super) const GOAL_PERIOD: std::time::Duration = std::time::Duration::from_secs(20 * 60);

/// The longest a turn may go without a first sign of its model after its prompt was written
/// (no model event, no tool call yet): a harness that took the prompt and never began a model
/// call (a first prompt of a fresh chat read `running` with no model and no tokens for 2 h, the
/// next prompt queued behind it) costs 10 minutes, not `stalledTurnEndMs`. The first sign of
/// the model moves the turn to its own period.
pub(super) const FIRST_SIGN_PERIOD: std::time::Duration = std::time::Duration::from_secs(10 * 60);

/// How long a turn adopted across a daemon restart is not judged (`watch_stalled_turn`, at most
/// `stalledTurnEndMs`): its
/// holds are not known at the new daemon's start, since the client that shows it has not
/// attached again and its owner's turn may not be adopted yet. On 2026-11-30 the first pass
/// after each daemon swap ended at once every overdue turn the old daemon held (up to 16 in
/// one second), none between swaps.
pub(super) const ADOPTED_HOLDS_KNOWN: std::time::Duration = std::time::Duration::from_secs(2 * 60);

/// The longest a turn whose harness began its model request (`harness_beat`) may wait on that
/// request with no word at all from its harness: no model sign, no retry, no new request. The
/// request is open upstream (a provider or gateway slow to answer, Claude Code's own 10 minute
/// request timeout and its retries), so it is work; only a harness that says nothing for this
/// long is hung. 2026-11-30: every turn one Mac's chats ended at [`FIRST_SIGN_PERIOD`] in a day
/// had its Claude Code alive and retrying a 409 or 429 or waiting on a slow gateway ("Paused
/// after an error: the agent showed no sign of work for 10m"); Leo: "I don't think we should do
/// this, or at least we don't need to show this message".
pub(super) const OPEN_REQUEST_PERIOD: std::time::Duration = std::time::Duration::from_secs(40 * 60);

/// The turn whose harness began its model request, by session id (`harness_beat`): it said so
/// (Claude's `system/status` `requesting`) or is retrying it (`turn_retrying`). Until the model
/// answers, that request is open upstream: the turn is alive, not one whose harness never began
/// ([`FIRST_SIGN_PERIOD`]). Kept by turn id, so a new turn has begun nothing; one entry per chat.
static BEGAN: std::sync::LazyLock<StdMutex<std::collections::HashMap<String, String>>> =
    std::sync::LazyLock::new(Default::default);

/// Whether `session`'s counted turn's harness began its model request ([`BEGAN`]).
fn harness_began(session: &Session) -> bool {
    let counted = session.stalled_counted.lock().unwrap_or_else(|e| e.into_inner()).clone();
    let began = BEGAN.lock().unwrap_or_else(|e| e.into_inner());
    counted.is_some_and(|turn| began.get(&session.id) == Some(&turn))
}

const MAX_BEGAN: usize = 4096;

/// Notes that `session`'s turn `turn_id` began its model request ([`BEGAN`]).
pub(super) fn note_began(session: &Session, turn_id: &str) {
    let mut began = BEGAN.lock().unwrap_or_else(|e| e.into_inner());
    if began.len() >= MAX_BEGAN && !began.contains_key(&session.id) {
        began.clear();
    }
    began.insert(session.id.clone(), turn_id.to_owned());
}

/// Drops `session`'s [`BEGAN`] entry when the session closes or is evicted.
pub(super) fn forget(session: &str) {
    BEGAN.lock().unwrap_or_else(|e| e.into_inner()).remove(session);
}

/// Who holds a running turn past its stalled deadline.
#[derive(Clone, Copy, PartialEq, Eq, Debug)]
enum Hold {
    /// A permission, question or secret waits for the person: held until they answer.
    Person,
    /// A client shows the chat, or its owner is busy: held up to [`HELD_PERIODS`].
    Watched,
}

/// How long the stalled end waits for the agent to take the cancel before ending the turn anyway.
pub(super) const CANCEL_SEND: std::time::Duration = std::time::Duration::from_secs(5);

/// Notes in `open` what one `session/update` says of the turn's tool calls: one starts, or ends
/// (`completed`, `failed`).
pub(super) fn track_tool(open: &mut std::collections::HashSet<String>, update: &Value) {
    let kind = update.get("sessionUpdate").and_then(Value::as_str);
    if !matches!(kind, Some("tool_call" | "tool_call_update")) {
        return;
    }
    let Some(id) = update.get("toolCallId").and_then(Value::as_str) else { return };
    match update.get("status").and_then(Value::as_str) {
        Some("completed" | "failed") => {
            open.remove(id);
        }
        // A call starts pending when it says nothing; an update without a status changes none.
        None if kind == Some("tool_call_update") => {}
        _ => {
            open.insert(id.to_owned());
        }
    }
}

impl Hub {
    /// A `session/update` from `session`'s agent (`tap.rs`): its open tool calls follow it. The
    /// last one ending brings the turn's deadline nearer: the reaper looks again.
    pub(super) fn note_tool_update(&self, session: &Session, update: &Value) {
        if !matches!(
            update.get("sessionUpdate").and_then(Value::as_str),
            Some("tool_call" | "tool_call_update")
        ) {
            return;
        }
        // Before its prompt is written the tools are not this turn's: a failover's old agent
        // still sending, the new agent's history replayed on load.
        if session.stalled_counted.lock().unwrap_or_else(|e| e.into_inner()).is_none() {
            return;
        }
        self.note_harness_sandbox(session, update);
        self.note_claim_run(session, update);
        self.note_prefetch_read(session, update);
        self.surgery_note_tool(session, update);
        self.turn_rules_tool(session, update);
        self.sidecars_tool(session, update);
        // RFD 0144's command placer, in shadow behind `cloud.autoCloud`: records only.
        crate::placement::command_sampler::note_update(
            &session.id,
            || session.read_meta(|m| m.cwd.to_string_lossy().into_owned()),
            || session.child.try_lock().ok().and_then(|c| c.as_ref().and_then(|c| c.pid)),
            update,
        );
        // Release the detector before appending: summary readers hold meta before the
        // detector, while append takes meta to publish the record.
        let event = session.loop_detector.lock().unwrap_or_else(|e| e.into_inner()).observe(update);
        if let Some(event) = event {
            match event {
                super::loop_detector::LoopEvent::Detected(episode) => self.append(
                    session,
                    "mux",
                    "loop_detected",
                    serde_json::json!({
                        "episodeId": episode.episode_id,
                        "count": episode.count,
                        "diagnosis": episode.diagnosis,
                        "hint": episode.hint,
                    }),
                ),
                super::loop_detector::LoopEvent::Cleared { episode_id } => self.append(
                    session,
                    "mux",
                    "loop_cleared",
                    serde_json::json!({"episodeId": episode_id}),
                ),
            };
        }
        let mut open = session.open_tools.lock().unwrap_or_else(|e| e.into_inner());
        let was_open = !open.is_empty();
        track_tool(&mut open, update);
        if was_open && open.is_empty() {
            drop(open);
            // A tool call's end is a sign of work: stamped (again) before the reaper looks, so
            // the nearer deadline counts from now, whatever order the tap ran in.
            self.heard_now(session);
            self.idle_wake.notify_one();
        }
    }

    /// `session` showed a sign of work now: its count starts again, and a
    /// stalled end decided before it is not carried out (`stalled_gen`).
    pub(super) fn heard_now(&self, session: &Session) {
        self.record_turn_activity(session, false);
    }

    pub(super) fn model_heard_now(self: &Arc<Self>, session: &Arc<Session>) {
        let before = session.heard.fetch_add(1, Ordering::SeqCst);
        let first_answer = before == session.prompt_heard.load(Ordering::SeqCst);
        if first_answer {
            self.model_answered(session);
        }
        self.record_turn_activity(session, first_answer);
    }

    fn record_turn_activity(&self, session: &Session, first_answer: bool) {
        let now = self.clock_now() as i64;
        session.heard_at.store(now, Ordering::Relaxed);
        session.stalled_gen.fetch_add(1, Ordering::SeqCst);
        self.log_alive(session, now, first_answer);
    }

    /// A running turn logs `turn_alive` on its first model answer and otherwise at most
    /// once an [`ALIVE_EVERY`]. Most of what the tap hears (raw stream lines, a 429
    /// retry) is never a record a restarted daemon reads back (`hosts/journal.rs`), so an
    /// adopted turn's count started from its last logged chunk, minutes stale. One host,
    /// 2026-11-30/12-01: 377 of 447 stalled ends came 4-10 s after an acpmux exe swap (04:48:20:
    /// 26 turns heard 04:46:02, ended "no sign of work for 15m"). With this the count it
    /// rebuilds is at most `ALIVE_EVERY` old.
    /// Logs a throttled `turn_alive` when a live model update was dropped before reaching clients
    /// (`tap.rs` / `todo_tools.rs`), using [`DROPPED_MODEL_ALIVE_EVERY`] so UI silence timers stay
    /// accurate while avoiding per-update log spam.
    pub(super) fn dropped_model_update_alive(&self, session: &Session) {
        let now = self.clock_now() as i64;
        self.log_alive_with_period(session, now, false, DROPPED_MODEL_ALIVE_EVERY);
    }

    fn log_alive(&self, session: &Session, now: i64, first_answer: bool) {
        self.log_alive_with_period(session, now, first_answer, ALIVE_EVERY);
    }

    fn log_alive_with_period(
        &self,
        session: &Session,
        now: i64,
        first_answer: bool,
        period: std::time::Duration,
    ) {
        let every = period.as_nanos() as i64;
        let last = session.alive_logged_at.load(Ordering::Relaxed);
        if !first_answer && last != 0 && now.saturating_sub(last) < every {
            return;
        }
        let Some(turn) = session.turn() else {
            return;
        };
        if session
            .alive_logged_at
            .compare_exchange(last, now, Ordering::Relaxed, Ordering::Relaxed)
            .is_ok()
        {
            let progress = if session.heard.load(Ordering::SeqCst)
                != session.prompt_heard.load(Ordering::SeqCst)
            {
                TurnProgress::ModelAnswered
            } else if harness_began(session) {
                TurnProgress::RequestStarted
            } else {
                TurnProgress::PromptWritten
            };
            self.append(
                session,
                "mux",
                "turn_alive",
                json!({
                    "turnId": turn.turn_id,
                    "progress": progress,
                }),
            );
        }
    }

    /// `session`'s harness is alive and working on its turn's model request (`tap.rs`: Claude's
    /// `system/status` `requesting`; `turn_retry.rs`: a retry of that request, Claude's or
    /// Codex's): not a sign of the model, so the turn is still unanswered (`silent_turn.rs`), but
    /// its stalled count starts again, and the turn waits on an open request
    /// ([`OPEN_REQUEST_PERIOD`]), not on a harness that never began ([`FIRST_SIGN_PERIOD`]).
    pub(super) fn harness_beat(&self, session: &Session) {
        let Some(turn) = Self::counted_turn(session) else { return };
        note_began(session, &turn.turn_id);
        self.heard_now(session);
    }

    /// A new turn, or a new agent for it, whose prompt is not written yet: no count runs and no
    /// tool call of it is open.
    pub(super) fn hold_stalled_count(&self, session: &Session) {
        *session.stalled_counted.lock().unwrap_or_else(|e| e.into_inner()) = None;
        session.open_tools.lock().unwrap_or_else(|e| e.into_inner()).clear();
        self.reset_loop_detector(session);
        self.reset_claim_runs(session);
        session.stalled_gen.fetch_add(1, Ordering::SeqCst);
    }

    /// Clear detector state at a turn/agent boundary and publish the clear so clients drop
    /// attention immediately instead of retaining the previous episode into the next turn.
    fn reset_loop_detector(&self, session: &Session) {
        let episode_id = {
            let mut detector = session.loop_detector.lock().unwrap_or_else(|e| e.into_inner());
            let episode_id = detector.active().map(|episode| episode.episode_id);
            detector.reset();
            episode_id
        };
        if let Some(episode_id) = episode_id {
            self.append(
                session,
                "mux",
                "loop_cleared",
                serde_json::json!({"episodeId": episode_id}),
            );
        }
    }

    /// `session`'s running turn starts its stalled count, its prompt written: now, or at
    /// the last activity in an adopted host's log (`hosts.rs` `recover_work`).
    pub(super) fn watch_stalled_turn(&self, session: &Session, adopted: Option<TurnActivity>) {
        let now = self.clock_now() as i64;
        let at = match adopted {
            Some(activity) => {
                let ago = crate::store::now_ms().saturating_sub(activity.at) as i64;
                now.saturating_sub(ago.saturating_mul(1_000_000))
            }
            None => now,
        };
        // A prompt just written starts with no tool call open; an adopted turn keeps the ones
        // its log holds (`recover_work` set them).
        if adopted.is_none() {
            // Its prompt line, which Claude Code may hold behind its own work (`queued_turn.rs`).
            self.prompt_line_written(session);
            session.open_tools.lock().unwrap_or_else(|e| e.into_inner()).clear();
            self.reset_loop_detector(session);
            self.reset_claim_runs(session);
        }
        session.heard_at.store(at, Ordering::Relaxed);
        // The model has not answered this prompt until its next sign (`inbox_admit.rs`
        // `codex_unanswered`); an adopted turn whose log shows its model after its start has
        // answered, so it keeps its own period, not [`FIRST_SIGN_PERIOD`].
        let heard = session.heard.load(Ordering::SeqCst);
        let progress = adopted.map_or(TurnProgress::PromptWritten, |activity| activity.progress);
        let answered = progress == TurnProgress::ModelAnswered;
        session.prompt_heard.store(heard.wrapping_sub(u64::from(answered)), Ordering::SeqCst);
        // An adopted turn is judged once its holds are known again ([`ADOPTED_HOLDS_KNOWN`], at
        // most the configured period, as a held turn's `RECHECK`).
        let configured = self.config.try_read().ok().and_then(|c| c.stalled_turn_end());
        let wait = configured.map_or(ADOPTED_HOLDS_KNOWN, |p| ADOPTED_HOLDS_KNOWN.min(p));
        let settle = (now.max(0) as u64).saturating_add(wait.as_nanos() as u64);
        session.stalled_recheck.store(adopted.map_or(0, |_| settle), Ordering::Relaxed);
        let turn_id = session.turn().map(|turn| turn.turn_id);
        if progress == TurnProgress::RequestStarted
            && let Some(turn_id) = &turn_id
        {
            note_began(session, turn_id);
        }
        *session.stalled_counted.lock().unwrap_or_else(|e| e.into_inner()) = turn_id;
        session.stalled_gen.fetch_add(1, Ordering::SeqCst);
        self.idle_wake.notify_one();
    }

    /// The turn whose stalled count runs: `session`'s running turn, once its prompt was written.
    pub(super) fn counted_turn(session: &Session) -> Option<TurnInfo> {
        let counted = session.stalled_counted.lock().unwrap_or_else(|e| e.into_inner()).clone();
        session.turn().filter(|t| counted.as_ref() == Some(&t.turn_id))
    }

    /// When the first running turn's stalled period ends, on the hub clock.
    pub(super) fn next_stalled_deadline(
        &self,
        stalled: std::time::Duration,
    ) -> Option<std::time::Duration> {
        if self.stopping.load(Ordering::SeqCst) {
            return None;
        }
        let period = stalled.as_nanos() as u64;
        // The live sessions, unsorted (`Hub::next_idle_deadline`): a closed one runs no turn.
        self.live_session_handles()
            .iter()
            .filter(|s| Self::counted_turn(s).is_some())
            .map(|s| Self::stalled_due(s, period))
            .min()
            .map(std::time::Duration::from_nanos)
    }

    /// When `session`'s turn is due, on the hub clock (ns): a period after its model's last
    /// sign (`OPEN_TOOL_PERIODS` inside a tool call that has not ended), and not before a
    /// recheck. The sign may be from before this daemon started (negative): the period is added
    /// first, so a turn quiet for longer than the daemon has run is due at once.
    fn stalled_due(session: &Session, period: u64) -> u64 {
        let due = session
            .heard_at
            .load(Ordering::Relaxed)
            .saturating_add(Self::own_period(session, period) as i64);
        (due.max(0) as u64).max(session.stalled_recheck.load(Ordering::Relaxed))
    }

    /// Whether `session` has live subagents running: e.g. an Antigravity chat waiting quietly
    /// after `invoke_subagent` returned while its children work in parallel.
    fn has_running_subagents(session: &Session) -> bool {
        session.subagents.lock().unwrap_or_else(|e| e.into_inner()).running_count() > 0
    }

    /// `session`'s own period: `OPEN_TOOL_PERIODS` of `period` inside a tool call that has not
    /// ended or while live subagents run, else `period`; `period` is at most [`GOAL_PERIOD`] for
    /// a chat whose goal is open.
    fn own_period(session: &Session, period: u64) -> u64 {
        let period = if session.read_meta(super::stop_condition::goal_open) {
            period.min(u64::try_from(GOAL_PERIOD.as_nanos()).unwrap_or(u64::MAX))
        } else {
            period
        };
        let in_tool = !session.open_tools.lock().unwrap_or_else(|e| e.into_inner()).is_empty();
        let in_work = in_tool || Self::has_running_subagents(session);
        // The model has not answered this prompt yet (`prompt_heard`): a harness that never
        // began its model call is cut after [`FIRST_SIGN_PERIOD`], one waiting on the request it
        // began after [`OPEN_REQUEST_PERIOD`] of silence (each retry starts it again), not the
        // configured period.
        let unanswered =
            session.heard.load(Ordering::SeqCst) == session.prompt_heard.load(Ordering::SeqCst);
        let first = if harness_began(session) { OPEN_REQUEST_PERIOD } else { FIRST_SIGN_PERIOD };
        let period = if unanswered && !in_work {
            period.min(u64::try_from(first.as_nanos()).unwrap_or(u64::MAX))
        } else {
            period
        };
        if in_work { period.saturating_mul(OPEN_TOOL_PERIODS) } else { period }
    }

    /// When a viewer's or an owner's hold on `session`'s turn runs out, on the hub clock (ns):
    /// [`HELD_PERIODS`] of its own periods after its model's last sign.
    fn hold_ends(session: &Session, period: u64) -> u64 {
        let held = Self::own_period(session, period).saturating_mul(HELD_PERIODS);
        session.heard_at.load(Ordering::Relaxed).saturating_add(held as i64).max(0) as u64
    }

    /// Ends every turn whose model has said nothing for `stalled` and that nobody holds.
    pub(super) fn settle_stalled_turns(self: &Arc<Self>, stalled: std::time::Duration) {
        if self.stopping.load(Ordering::SeqCst) {
            return;
        }
        // A deadline that passed while this daemon did not run is no stall: the gap starts every
        // count again first (`resume.rs`), whichever timer fired first after it.
        self.check_resume();
        let now = self.clock_now();
        let period = stalled.as_nanos() as u64;
        for session in self.live_session_handles() {
            // Read first: anything that moves the count after it bumps it (`stalled_gen`).
            let generation = session.stalled_gen.load(Ordering::SeqCst);
            let Some(turn) = Self::counted_turn(&session) else { continue };
            if Self::stalled_due(&session, period) > now {
                continue;
            }
            match self.turn_held(&session) {
                Some(Hold::Person) => {
                    let recheck = RECHECK.min(stalled).as_nanos() as u64;
                    session.stalled_recheck.store(now.saturating_add(recheck), Ordering::Relaxed);
                    continue;
                }
                Some(Hold::Watched) if Self::hold_ends(&session, period) > now => {
                    let recheck = RECHECK.min(stalled).as_nanos() as u64;
                    let at = now.saturating_add(recheck).min(Self::hold_ends(&session, period));
                    session.stalled_recheck.store(at.max(now.saturating_add(1)), Ordering::Relaxed);
                    continue;
                }
                Some(Hold::Watched) => {
                    tracing::warn!(session = %session.id, turn = %turn.turn_id, "a viewer or a busy owner held a stalled turn for HELD_PERIODS: ending it anyway");
                }
                None => {}
            }
            let heard = session.heard_at.load(Ordering::Relaxed);
            let silent_ms = (now as i64).saturating_sub(heard).max(0) as u64 / 1_000_000;
            tracing::warn!(session = %session.id, turn = %turn.turn_id, silent_ms, "the agent has shown no sign of work for stalledTurnEndMs: ending its turn");
            // Its harness said nothing for the whole period: it is hung, not working. It restarts
            // at its next quiet gap (`idle.rs` `quiet_respawn`, every idle gate and the census),
            // and the turn goes on by itself once (`goal_watch.rs` `cut_cause`); nothing waits
            // for the person (no paused queue, `turns/finish.rs`).
            // Antigravity waiting on its subagents is silent too: its main agent is stopped alone
            // and, when agy takes that, it is not restarted, which would end them
            // (`antigravity_stop.rs`). It restarts once quiet only when that stop was not taken.
            let main_only = Self::may_stop_main_only(&session);
            if !main_only && !session.respawn_when_quiet.swap(true, Ordering::SeqCst) {
                session.state_seq.fetch_add(1, Ordering::SeqCst);
                self.events.row_changed(&session);
            }
            // A turn nothing took the end of (no task waits on it) is tried again a period later.
            session.stalled_recheck.store(now.saturating_add(period), Ordering::Relaxed);
            let answer =
                json!({"stopReason": "cancelled", "_meta": {"acpmux": {"stalledMs": silent_ms}}});
            // Off this pass, so a wedged host never holds the reaper: the agent of this very
            // turn gets the cancel (bounded), then the turn ends whether it answered or not.
            // Both only while nothing moved its count since (`stalled_gen`): no sign of its
            // model, no new agent (a failover keeps the turn id but starts the count again), no
            // other turn.
            let (hub, session) = (self.clone(), session.clone());
            let turn_id = turn.turn_id;
            tokio::spawn(async move {
                let ours = |s: &Session| {
                    s.stalled_gen.load(Ordering::SeqCst) == generation
                        && Self::counted_turn(s).is_some_and(|t| t.turn_id == turn_id)
                };
                let _ = tokio::time::timeout(CANCEL_SEND, async {
                    let child = session.child.lock().await.clone();
                    if ours(&session)
                        && let (Some(child), Some(sid)) =
                            (child, session.read_meta(|m| m.agent_session_id.clone()))
                    {
                        // Before the cancel: the agent may answer it before the forced answer
                        // below is posted, and that answer ends this turn as stalled too.
                        *session.stalled_cut.lock().unwrap_or_else(|e| e.into_inner()) =
                            Some((turn_id.clone(), silent_ms));
                        super::cut_cause::set(&session, super::cut_cause::stalled(silent_ms));
                        if !(main_only && hub.cancel_main_only(&session, &child, &sid).await) {
                            if main_only && !session.respawn_when_quiet.swap(true, Ordering::SeqCst)
                            {
                                session.state_seq.fetch_add(1, Ordering::SeqCst);
                            }
                            let _ = child
                                .notify(method::SESSION_CANCEL, json!({"sessionId": sid}))
                                .await;
                        }
                    }
                })
                .await;
                if ours(&session) {
                    session.steer_end.send_replace(Some((turn_id, answer)));
                }
            });
        }
    }

    /// Who still holds `session`'s turn: a question for the person ([`Hold::Person`]), live
    /// subagents still running under it, or a client that shows the chat or its recorded owner
    /// busy here ([`Hold::Watched`]).
    fn turn_held(&self, session: &Session) -> Option<Hold> {
        if session.status() == SessionStatus::Waiting
            || !session.pending_permissions().is_empty()
            || self.secrets.waiting_in(&session.id)
        {
            return Some(Hold::Person);
        }
        // A turn waiting on live subagents (such as Antigravity after `invoke_subagent` returns)
        // is quiet on its main stream while child work runs: hold it boundedly (`HELD_PERIODS`)
        // so the watchdog does not prematurely cut the parent turn, even with an open goal.
        if Self::has_running_subagents(session) {
            return Some(Hold::Watched);
        }
        // A chat whose goal is open goes on by itself once its turn ends (`auto_resume.rs`): a
        // viewer or a busy owner (a Chief waiting for its result) is no reason to wait.
        if session.read_meta(super::stop_condition::goal_open) {
            return None;
        }
        let shown = session.attached.load(Ordering::SeqCst) > session.hidden.load(Ordering::SeqCst);
        (shown || self.owner_busy(session)).then_some(Hold::Watched)
    }

    /// The session that started `session` (a sub-session's parent, its `spawnedBy` tag) is on
    /// this daemon and running or waiting: it may be waiting on this turn.
    fn owner_busy(&self, session: &Session) -> bool {
        let m = session.meta();
        let owner = match &m.subsession {
            Some(link) => Some(link.started_by.clone()),
            None => live_tags(&m)
                .get(super::views::SPAWNED_BY_TAG)
                .and_then(Value::as_str)
                .map(str::to_owned),
        };
        let Some(owner) = owner.filter(|o| *o != m.id) else { return false };
        let owner = self.session_get(&owner);
        owner.is_some_and(|o| matches!(o.status(), SessionStatus::Running | SessionStatus::Waiting))
    }

    /// Whether `error` is the one a stalled turn failed with ([`Hub::stalled_error`]).
    pub(super) fn is_stalled_error(error: &str) -> bool {
        error.contains(STALLED_MARK)
    }

    /// The error a stalled turn fails with (`finish_turn`), from its forced answer.
    pub(super) fn stalled_error(answer: &Value) -> Option<RpcError> {
        let ms = answer.pointer("/_meta/acpmux/stalledMs").and_then(Value::as_u64)?;
        let text =
            format!("the agent showed no sign of work for {}; {STALLED_MARK}", quiet_for(ms));
        Some(RpcError::new(-32000, text).with_data(json!({"detail": "stalled", "stalledMs": ms})))
    }
}

/// The chat's last turn's status as its tab shows it (`views.rs` `status_indicator`): a turn
/// acpmux ended because its agent stopped answering goes on by itself and asks nothing of the
/// person, so it reads `cancelled`, never `failed` (Leo, 2026-11-30, on "Paused after an error:
/// the agent showed no sign of work for 10m").
pub(super) fn shown_last_status(summary: &Value) -> Option<&str> {
    let last = &summary["lastTurn"];
    match last["status"].as_str() {
        Some("failed") if last["detail"] == "stalled" => Some("cancelled"),
        status => status,
    }
}

/// The end of a stalled turn's error text ([`Hub::is_stalled_error`]).
const STALLED_MARK: &str = "acpmux ended the turn (stalledTurnEndMs)";

/// `ms` as a person says it: `6h 0m`, `12m`, `40s`.
fn quiet_for(ms: u64) -> String {
    let s = ms / 1000;
    match s {
        3600.. => format!("{}h {}m", s / 3600, s % 3600 / 60),
        60.. => format!("{}m", s / 60),
        _ => format!("{s}s"),
    }
}

#[cfg(all(test, acpmux_tests_hub))]
#[path = "stalled_turn_loop_episode_tests.rs"]
mod loop_episode_tests;

#[cfg(all(test, acpmux_tests_hub))]
#[path = "stalled_turn_first_sign_tests.rs"]
mod first_sign_tests;

#[cfg(all(test, acpmux_tests_hub))]
#[path = "stalled_turn_goal_tests.rs"]
mod goal_tests;

#[cfg(all(test, acpmux_tests_hub))]
#[path = "stalled_turn_alive_tests.rs"]
mod alive_tests;

#[cfg(all(test, acpmux_tests_hub))]
#[path = "stalled_turn_subagents_tests.rs"]
mod subagents_tests;
