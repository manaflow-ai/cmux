//! Stop: the agent gets the cancel, and the turn ends even if it never
//! answers. Claude Code idle after a local slash command takes the interrupt
//! and writes no result, so acpmux's turn stayed open, Stop did nothing and
//! the queue waited (cosmic-gray, 2026-10-14). After [`CANCEL_GRACE`] acpmux
//! ends the turn itself, as cancelled, and its `turn_result` says
//! `cancelForced`; the prompt's answer, if it ever comes, finds no turn.
//!
//! The grace is long enough for an agent that is only slow to stop: the next
//! queued prompt goes out when the turn ends, and an agent still inside the
//! stopped turn mishandles it (codex-acp folds it into that turn and answers
//! it cancelled, cx-he737). The pane stops showing the turn as working 5 s
//! after Stop on its own.
//!
//! An agent that goes on working after the cancel is stopped harder (2026-10-29: a coordinator
//! kept making tool calls after Stop, and its 319 queued agent messages started the next turn
//! behind it). The forced end used to end only acpmux's turn: the harness went on, its tool
//! calls landed in the next queued turn, and the chat read as running again. Now, when the
//! agent has not ended its turn through the grace, it gets the
//! cancel once more (the adapter's own interrupt: Claude Code's `interrupt` control request,
//! Codex's `turn/interrupt`, ACP `session/cancel`), and if the turn is still open [`INTERRUPT_GRACE`]
//! later acpmux ends its process (its own process group, `ChildAgent::kill`), ends the turn,
//! and starts it again on the same conversation before the next turn can start
//! (`turns/finish.rs` `finish_turn`). Until the turn ends the row reads `stopping`; what the ended
//! process still had in flight never reaches the next turn (`permissions.rs`).
//!
//! Stop never ends a process that runs background work (2026-10-31: a Stop for one tool call
//! killed every background shell and background subagent of a coordinator, hours of work; Leo:
//! "WELL THAT STOP BUTTON STOPPED LITERALLY EVERYTHING"). Background work sends signs of work of
//! its own after the turn stopped (a subagent's progress, its model's stream), so it reads as an
//! agent working through the cancel, and the restart took it all down with the process. While a
//! background process or background subagent runs ([`Hub::runs_background_work`]), the escalation
//! sends the second cancel and then ends only acpmux's turn (`stop_escalated` step `spared`), as
//! the process and its background work run on and report when
//! they end. Stopping them stays its own act: a process's kill (`_acpmux/process/kill`) or a
//! subagent's stop (`_acpmux/subagent_stop`). Claude Code's own interrupt spares them too once
//! acpmux says it stops tasks one by one (`claude_stdio/outbound.rs` `initialize_request`).
//!
//! A harness with unanswered agent steering messages is also spared. Their settlement needs the
//! live harness to confirm whether it dropped them unread; killing it first loses that proof
//! and can drop a message or duplicate work. The forced logical end retains that exchange.
//! Personal steers need no withdrawal proof and do not prevent recovery.
//!
//! The person's Stop also holds the other agents' messages queued behind the turn
//! ([`Hub::person_stop`]): they stay queued, held, until the person's next turn completes or the
//! queue is resumed, so they do not start a turn the moment the stopped one ends. The person's
//! own queued prompts run next as before.
//!
//! Another agent's message is never lost to a Stop (2026-11-02: a coordinator's message sent a
//! second after Stop was steered into the cancelling turn, answered by its forced end, and the
//! chat sat idle with it unread). A message that comes while a Stop ends the turn
//! ([`is_stopping`]) does not go into it, and one the turn's end answered before its agent
//! answered it is not answered when it never reached the agent (it waited behind the Stop), or
//! when it did and the agent confirms it dropped it unread (Claude Code's
//! `cancel_async_message`): it comes back (`steer_returned`, `steer_end.rs`) and starts the
//! next turn, at once when the chat is idle. One the agent may have read (codex-acp answers
//! steers only at the turn's end, a batched line stays, a dead process cannot say) ends with
//! the turn as before: a second copy could repeat its work. An inbox notice's messages are new again and go in as a turn
//! of their own (`inbox.rs` `notice_done`). After the person's Stop they wait as its hold says.
//!
//! A stopped turn always ends as stopped (`cancelled`), so clients offer Continue on it: also one
//! whose adapter answers the cancel `end_turn` (`turns.rs` `finish_turn`), and one a Stop reached
//! while the chat had no agent (it started, or a failover's fallback did): that Stop is taken, the
//! turn reads `stopping`, and its prompt never reaches the agent that comes (`turns.rs`).

use super::*;

/// An Antigravity chat's Stop stops only its main agent (`antigravity_stop.rs`).
#[path = "antigravity_stop.rs"]
pub(in crate::hub) mod antigravity_stop;
use cmux_json::JsonSet as _;
use std::sync::atomic::AtomicU64;

/// Listed in `initialize`'s features by a daemon that takes a peer's person's Stop as its own
/// person's (`server/requests/person_stop.rs`).
pub(crate) const PERSON_STOP_FEATURE: &str = "personStop";

/// Local request-form session/cancel only. The caller must check this
/// feature on its connection. Older daemons ignore the condition.
pub(crate) const TEXT_FEATURE: &str = "cancelTextAtRevision";
pub(crate) const TEXT_CONDITION: &str = "/_meta/acpmux/ifTextAtRevision";

fn changed_text() -> RpcError {
    RpcError::new(
        super::stop_if_idle::NOT_IDLE_CODE,
        "the turn changed or has work in flight: not interrupted",
    )
}

/// How long a cancelled turn waits for its agent's answer before acpmux ends it.
const CANCEL_GRACE: std::time::Duration = std::time::Duration::from_secs(10);

/// How long an agent that did not answer within [`CANCEL_GRACE`] gets after its second cancel before
/// acpmux ends its process.
const INTERRUPT_GRACE: std::time::Duration = std::time::Duration::from_secs(5);

/// How long a Stop waits for the chat's agent slot (`session.child`). Another operation can hold
/// it without bound: an agent's start or kill, a write to a harness that stopped reading
/// (`tools.rs`), the end of a hosted agent whose link does not answer. A Stop that waited on it
/// never answered and its turn never ended (freeze map, ask-bb427cbcae). Past this the Stop is
/// taken all the same and its escalation ends the turn itself (`stop_escalated` `slot_held`).
// timeout: past it the Stop is taken anyway and its escalation ends the turn (slot_held).
const SLOT_WAIT: std::time::Duration = std::time::Duration::from_secs(2);

/// Another operation held the agent slot through [`SLOT_WAIT`].
struct SlotHeld;

/// What a Stop actually delivered to the agent for a turn.
#[derive(Clone, Debug)]
pub(super) struct CancelDelivered {
    pub(super) turn_id: String,
    pub(super) kind: CancelKind,
    pub(super) at: tokio::time::Instant,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub(super) enum CancelKind {
    /// Antigravity accepted `CancelCascadeInvocation` (`antigravity_stop.rs`).
    MainOnly,
    /// ACP `session/cancel` (or adapter interrupt) was written to the agent.
    SessionCancel,
}

/// Sleeps until `target`, granting one extra `grace` window if the daemon's runtime stalled
/// while waiting (or the wakeup overshot `target` by at least `runtime_stall::STALL`), so a
/// stalled runtime that could not read the agent's cancel reply does not kill a healthy agent
/// the instant tasks resume.
async fn sleep_grace_until_with(
    started: tokio::time::Instant,
    target: tokio::time::Instant,
    grace: std::time::Duration,
    stalled_since: impl Fn(std::time::Instant) -> bool,
) {
    tokio::time::sleep_until(target).await;
    let now = tokio::time::Instant::now();
    let stalled = stalled_since(started.into_std())
        || now.saturating_duration_since(target) >= crate::daemon::runtime_stall::STALL;
    if stalled {
        tokio::time::sleep(grace).await;
    }
}

async fn sleep_grace_until(
    started: tokio::time::Instant,
    target: tokio::time::Instant,
    grace: std::time::Duration,
) {
    sleep_grace_until_with(started, target, grace, crate::daemon::runtime_stall::stalled_since)
        .await;
}

async fn sleep_grace(grace: std::time::Duration) {
    let started = tokio::time::Instant::now();
    sleep_grace_until(started, started + grace, grace).await;
}

/// The agent in the chat's slot now, waiting at most [`SLOT_WAIT`] for the slot.
async fn slot_agent(session: &Session) -> Result<Option<Arc<ChildAgent>>, SlotHeld> {
    match tokio::time::timeout(SLOT_WAIT, session.child.lock()).await {
        Ok(slot) => Ok(slot.clone()),
        Err(_) => Err(SlotHeld),
    }
}

/// The answer acpmux gives a turn it ended itself; `restarted` when it ended the agent's
/// process for it too.
pub(super) fn forced_answer(restarted: bool) -> Value {
    let mut mux = json!({"cancelForced": true});
    if restarted {
        mux.set("restarted", json!(true));
    }
    json!({"stopReason": "cancelled", "_meta": {"acpmux": mux}})
}

/// Whether a Stop is ending turn `turn_id` (it reads `stopping`, or acpmux ended it already):
/// another agent's message does not go into it (`steer_end.rs` `steer_turn`, `inbox.rs`).
pub(super) fn is_stopping(session: &Session, turn_id: &str) -> bool {
    session.stopping.lock().unwrap_or_else(|e| e.into_inner()).as_deref() == Some(turn_id)
        || forced_turn(session, turn_id)
}

/// Whether acpmux ended turn `turn_id` itself, its agent never answering the Stop.
pub(super) fn forced_turn(session: &Session, turn_id: &str) -> bool {
    session.cancel_forced_turn.lock().unwrap_or_else(|e| e.into_inner()).as_deref() == Some(turn_id)
}

impl Hub {
    /// Publish one forced answer for a turn. Multiple Stop presses can race
    /// their timers, but a turn has one and only one forced settlement.
    fn force_cancel(session: &Session, turn: &TurnInfo) {
        // The cancel may have waited for the child writer. If that turn ended
        // while the request was in flight, never publish a stale answer into
        // the next turn; the turn its agent ran on into after it ended is the
        // work the Stop was for (`carried_turn.rs`).
        let Some(turn) = Self::carried_on(session, turn) else { return };
        let turn = &turn;
        let already_forced = {
            let mut forced = session.cancel_forced_turn.lock().unwrap_or_else(|e| e.into_inner());
            if forced.as_deref() == Some(turn.turn_id.as_str()) {
                true
            } else {
                *forced = Some(turn.turn_id.clone());
                false
            }
        };
        if already_forced {
            return;
        }
        tracing::warn!(session = %session.id, turn_id = %turn.turn_id, "the agent did not answer the cancel: ending its turn");
        session.steer_end.send_replace(Some((turn.turn_id.clone(), forced_answer(false))));
    }

    /// The person's Stop (`session/cancel` from the person's connection): the running turn's
    /// cancel, and the other agents' messages queued behind it are held (`hold_agent_messages`).
    /// Also with no turn running while anything waits in the queue: the turn may have just ended
    /// and the next one be about to start. A Stop of an idle chat with nothing queued holds nothing.
    pub async fn person_stop(self: &Arc<Self>, session: &Arc<Session>) -> Result<(), RpcError> {
        let turn = session.turn().map(|t| t.turn_id);
        if turn.is_some() || session.queued() > 0 {
            self.hold_agent_messages(session, turn.as_deref().unwrap_or_default());
        }
        self.cancel(session).await
    }

    /// Holds the other agents' messages queued now, and those that come until the hold ends: the
    /// person's next completed turn (`release_held_agent_messages`) or a resume of the queue.
    /// Nothing releases them by a timer (a person's Stop stops the chat until the person acts):
    /// a failed turn's retry wait and a continuation's end leave them held (`resume_held`).
    /// A daemon restart forgets the hold. None is dropped: each stays queued, as `held`, and is
    /// logged so (`queue_paused` with `reason: "stop"`).
    pub(super) fn hold_agent_messages(&self, session: &Arc<Session>, turn_id: &str) {
        static HOLDS: AtomicU64 = AtomicU64::new(0);
        // Begun under the queue lock, where a release checks and ends it (`digest.rs`), and
        // logged under it (`queue.rs` `QUEUE_KINDS`: a change and its record are one step).
        let mut queue = session.queue.lock().unwrap_or_else(|e| e.into_inner());
        session.stop_hold.store(HOLDS.fetch_add(1, Ordering::SeqCst) + 1, Ordering::SeqCst);
        // Named with those a failed turn held already: the Stop holds them too, and a pane
        // shows each as held by it (`views.rs` `held_by_stop`).
        let held: Vec<String> = queue
            .iter_mut()
            .filter(|q| q.goes_in_by_itself())
            .map(|q| {
                // One sent now waits too: the Stop came after it.
                (q.held, q.sent_now) = (true, false);
                q.prompt_id.clone()
            })
            .collect();
        if !held.is_empty() {
            self.append(
                session,
                "mux",
                "queue_paused",
                json!({"stoppedTurnId": turn_id, "held": held, "reason": "stop"}),
            );
        }
    }

    /// The turn this Stop stops reads `stopping` until it ends (`views.rs`); true for the first
    /// Stop of the turn, which runs its escalation (`escalate_stop`).
    fn mark_stopping(&self, session: &Session, turn: &TurnInfo) -> bool {
        let first = {
            let mut stopping = session.stopping.lock().unwrap_or_else(|e| e.into_inner());
            let first = stopping.as_deref() != Some(turn.turn_id.as_str());
            *stopping = Some(turn.turn_id.clone());
            first
        };
        if first {
            self.append(session, "mux", "stopping", json!({"turnId": turn.turn_id}));
        }
        first
    }

    /// The Stop's turn ends without its agent: another operation holds the agent slot, so
    /// neither a second cancel nor a restart can reach the agent. Only acpmux's turn ends, as a
    /// spared one does; the agent and whatever holds its slot run on.
    fn end_past_held_slot(&self, session: &Session, turn: &TurnInfo) {
        tracing::warn!(session = %session.id, turn_id = %turn.turn_id, "the agent slot stayed held through the Stop: ending only its turn");
        self.append(
            session,
            "mux",
            "stop_escalated",
            json!({"turnId": turn.turn_id, "step": "slot_held"}),
        );
        Self::force_cancel(session, turn);
    }

    /// The turn reads `stopping`; its first Stop starts the escalation that ends it.
    fn take_stop(self: &Arc<Self>, session: &Arc<Session>, turn: &TurnInfo) {
        if self.mark_stopping(session, turn) {
            tokio::spawn(self.clone().escalate_stop(session.clone(), turn.clone()));
        }
    }

    fn record_cancel_delivered(session: &Session, turn: &TurnInfo, kind: CancelKind) {
        let turn_id = Self::carried_on(session, turn)
            .map(|current| current.turn_id)
            .unwrap_or_else(|| turn.turn_id.clone());
        let prior = session.cancel_delivered.lock().unwrap_or_else(|e| e.into_inner()).clone();
        let prior_matches = prior
            .as_ref()
            .is_some_and(|e| e.turn_id == turn_id || Self::succeeds(session, &e.turn_id, &turn_id));
        let mut slot = session.cancel_delivered.lock().unwrap_or_else(|e| e.into_inner());
        if let Some(existing) = slot.as_ref()
            && (existing.turn_id == turn_id
                || (prior_matches && prior.as_ref().is_some_and(|e| e.turn_id == existing.turn_id)))
            && (existing.kind == CancelKind::MainOnly || existing.kind == kind)
        {
            return;
        }
        *slot = Some(CancelDelivered { turn_id, kind, at: tokio::time::Instant::now() });
    }

    fn cancel_delivered_for(session: &Session, turn: &TurnInfo) -> Option<CancelDelivered> {
        let current_id = Self::carried_on(session, turn)
            .map(|current| current.turn_id)
            .unwrap_or_else(|| turn.turn_id.clone());
        let delivered =
            session.cancel_delivered.lock().unwrap_or_else(|e| e.into_inner()).clone()?;
        (delivered.turn_id == current_id
            || delivered.turn_id == turn.turn_id
            || Self::succeeds(session, &delivered.turn_id, &current_id))
        .then_some(delivered)
    }

    fn spare_stopped_agent(
        &self,
        session: &Session,
        turn: &TurnInfo,
        current: &TurnInfo,
        reason: &str,
    ) {
        tracing::warn!(session = %session.id, turn_id = %turn.turn_id, reason, "the agent has work to preserve after Stop: ending only its turn");
        self.append(
            session,
            "mux",
            "stop_escalated",
            json!({"turnId": turn.turn_id, "step": "spared", "reason": reason}),
        );
        Self::force_cancel(session, current);
    }

    async fn send_session_cancel_and_wait(
        session: &Session,
        child: &ChildAgent,
        sid: Option<&str>,
        grace: std::time::Duration,
        label: &str,
    ) -> bool {
        let started = tokio::time::Instant::now();
        let deadline = started + grace;
        let mut written = false;
        if let Some(sid) = sid {
            let cancel = child.notify(method::SESSION_CANCEL, json!({"sessionId": sid}));
            match tokio::time::timeout_at(deadline, cancel).await {
                Ok(Ok(())) => written = true,
                Ok(Err(e)) => tracing::debug!(session = %session.id, "{label}: {e}"),
                Err(_) => tracing::debug!(session = %session.id, "{label}: not written"),
            }
        }
        sleep_grace_until(started, deadline, grace).await;
        written
    }

    /// An open turn gets a second cancel, then recovery if it still has not ended.
    /// Silence is not an acknowledgement: a wedged harness can stop producing events
    /// while its process remains alive. Background work still prevents a process restart.
    async fn escalate_stop(self: Arc<Self>, session: Arc<Session>, turn: TurnInfo) {
        sleep_grace(CANCEL_GRACE).await;
        // The turn, or the turn its agent ran on into meanwhile (`carried_turn.rs`).
        let open = || Self::carried_on(&session, &turn);
        let Some(current) = open() else { return };
        // If the first cancel finished delivering after `take_stop` spawned us (e.g. an
        // Antigravity main-only probe took up to MAIN_ONLY_BUDGET before falling back to
        // `session/cancel`, or waited on `input_handoff`), honor the full `CANCEL_GRACE` from
        // when it was actually delivered.
        if let Some(delivered) = Self::cancel_delivered_for(&session, &current) {
            let until = delivered.at + CANCEL_GRACE;
            let now = tokio::time::Instant::now();
            if until > now {
                sleep_grace(until.saturating_duration_since(now)).await;
            }
        }
        let Some(current) = open() else { return };
        let delivered = Self::cancel_delivered_for(&session, &current);
        // A writer still preparing the turn has nothing in the harness to interrupt.
        // Fence it before settling, so it cannot deliver that prompt after this Stop.
        let unwritten = {
            let mut unwritten = session.unwritten_prompt.lock().unwrap_or_else(|e| e.into_inner());
            match unwritten.as_mut() {
                Some((id, fenced)) if *id == current.turn_id => {
                    *fenced = true;
                    true
                }
                _ => false,
            }
        };
        if unwritten {
            Self::force_cancel(&session, &current);
            return;
        }
        // The agent that runs the turn now: a failover may have replaced the one the Stop saw.
        let child = match slot_agent(&session).await {
            Ok(Some(child)) => child,
            Ok(None) => {
                Self::force_cancel(&session, &current);
                return;
            }
            Err(SlotHeld) => {
                self.end_past_held_slot(&session, &current);
                return;
            }
        };
        // Antigravity already took a main-only stop for this turn: do not call
        // `CancelCascadeInvocation` a second time (agy refuses with "executor is already
        // canceling"), do not fall back to `session/cancel` (`ForceStopCascadeTree`, which
        // kills its subagents), and never restart its process. End only acpmux's turn.
        if delivered.as_ref().is_some_and(|d| d.kind == CancelKind::MainOnly) {
            self.spare_stopped_agent(&session, &turn, &current, "main_only");
            return;
        }
        tracing::warn!(session = %session.id, turn_id = %turn.turn_id, "the agent has not answered Stop: cancelling again");
        self.append(
            &session,
            "mux",
            "stop_escalated",
            json!({"turnId": turn.turn_id, "step": "interrupt"}),
        );
        // Antigravity takes a cancel of its main agent only (`antigravity_stop.rs`), bounded by
        // its own MAIN_ONLY_BUDGET: only probe it when no cancel was delivered yet for this turn.
        // Once `session/cancel` was already delivered, never re-probe `cancel_main_only` (an agent
        // hung in canceling state would answer "executor is already canceling" and be spared
        // forever). Run before starting the `session/cancel` timer so the probe never steals
        // time from `session/cancel`.
        let sid = session.read_meta(|m| m.agent_session_id.clone());
        if delivered.is_none()
            && let Some(sid) = sid.as_deref()
            && self.cancel_main_only(&session, &child, sid).await
        {
            Self::record_cancel_delivered(&session, &current, CancelKind::MainOnly);
            self.spare_stopped_agent(&session, &turn, &current, "main_only");
            return;
        }
        // When an Antigravity chat falls back to `session/cancel` here and no `session/cancel`
        // was sent earlier for this turn, this is the agent's FIRST real ACP `session/cancel`:
        // give it a full `CANCEL_GRACE` before sending a second `session/cancel` +
        // `INTERRUPT_GRACE`, instead of killing a healthy harness mid-unwind seconds later.
        let first_fallback_cancel = Self::may_stop_main_only(&session)
            && !delivered.as_ref().is_some_and(|d| d.kind == CancelKind::SessionCancel);
        if first_fallback_cancel {
            if Self::send_session_cancel_and_wait(
                &session,
                &child,
                sid.as_deref(),
                CANCEL_GRACE,
                "fallback cancel",
            )
            .await
            {
                Self::record_cancel_delivered(&session, &current, CancelKind::SessionCancel);
            }
            let Some(current) = open() else { return };
            let child = match slot_agent(&session).await {
                Ok(Some(child)) => child,
                Ok(None) => {
                    Self::force_cancel(&session, &current);
                    return;
                }
                Err(SlotHeld) => {
                    self.end_past_held_slot(&session, &current);
                    return;
                }
            };
            tracing::warn!(session = %session.id, turn_id = %turn.turn_id, "the agent has not answered fallback session/cancel: cancelling again");
            let sid = session.read_meta(|m| m.agent_session_id.clone());
            Self::send_session_cancel_and_wait(
                &session,
                &child,
                sid.as_deref(),
                INTERRUPT_GRACE,
                "second cancel",
            )
            .await;
        } else {
            Self::send_session_cancel_and_wait(
                &session,
                &child,
                sid.as_deref(),
                INTERRUPT_GRACE,
                "second cancel",
            )
            .await;
        }
        let Some(current) = open() else { return };
        let child = match slot_agent(&session).await {
            Ok(Some(child)) => child,
            Ok(None) => {
                Self::force_cancel(&session, &current);
                return;
            }
            Err(SlotHeld) => {
                self.end_past_held_slot(&session, &current);
                return;
            }
        };
        // Keep the harness while unread steering messages still need its acknowledgement.
        // Killing it first loses the proof needed to return an unread message without
        // replaying one it may have acted on (steer_end.rs::steer_taken_back).
        let pending_steers = session
            .steer_now
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .sent
            .values()
            .any(|steer| steer.needs_withdrawal);
        let spare = if self.runs_background_work(&session) {
            Some("background_work")
        } else if pending_steers {
            Some("pending_steers")
        } else {
            None
        };
        // Background work and unacknowledged messages outlive this logical turn.
        if let Some(reason) = spare {
            self.spare_stopped_agent(&session, &turn, &current, reason);
            return;
        }
        self.restart_stopped_agent(&session, &child, &current).await;
    }

    /// A background process (`processes.rs`) or a background subagent (`subagents.rs`) of the
    /// session still runs: work that outlives the turn and ends with the agent's process.
    pub(super) fn runs_background_work(&self, session: &Session) -> bool {
        self.any_process_running(session)
            || session.subagents.lock().unwrap_or_else(|e| e.into_inner()).background_running() > 0
    }

    /// After a turn ends, with its turn lock still held: starts the agent a Stop ended
    /// (`restart_stopped_agent`) again on the same conversation, so the next queued turn finds
    /// it running. Run by a prompt's turn (`turns.rs`) and by a carried turn
    /// (`carried_turn.rs`). A close (`kill`) since the turn's request came (`stops`) starts
    /// nothing (`child_for_since`), nor does another Stop since the restart was marked.
    ///
    /// This start decides nothing about what runs next: every queued turn starts its agent
    /// itself (`run_prompt`'s `child_for_since`), and after the person's Stop the hold
    /// (`hold_agent_messages`), not the agent, keeps the other agents' messages from running.
    /// The Stop count read here only saves a start nobody may need; a Stop that lands while the
    /// agent starts finds no turn to stop and leaves it idle, as a Stop of an idle chat does.
    pub(super) async fn respawn_stopped_agent(
        self: &Arc<Self>,
        session: &Arc<Session>,
        turn_id: &str,
        stops: u64,
    ) {
        let respawn = session.stop_respawn.swap(0, Ordering::SeqCst);
        if respawn == 0
            || respawn != session.cancels.load(Ordering::SeqCst) + 1
            || session.status() == SessionStatus::Closed
        {
            return;
        }
        match self.child_for_since(session, stops).await {
            Ok(_) => {
                self.append(session, "mux", "stop_restarted", json!({"turnId": turn_id}));
            }
            Err(e) => {
                tracing::warn!(session = %session.id, "the agent a Stop ended did not start again: {}", e.message);
            }
        }
    }

    /// Ends the process of an agent that worked through both cancels, then its turn. Its prompt
    /// fails as the process ends and answers as the forced cancel; the agent starts again on the
    /// same conversation as the turn ends, before the next one (`finish_turn`).
    async fn restart_stopped_agent(
        &self,
        session: &Arc<Session>,
        child: &Arc<ChildAgent>,
        turn: &TurnInfo,
    ) {
        {
            // Under the agent slot: it is still this agent's, and the turn still runs, as the
            // marks are set, so the turn's end (`finish_turn`) reads them, whenever it comes.
            let Ok(mut slot) = tokio::time::timeout(SLOT_WAIT, session.child.lock()).await else {
                self.end_past_held_slot(session, turn);
                return;
            };
            if slot.as_ref().is_none_or(|c| c.generation != child.generation) {
                return;
            }
            *session.stop_restart.lock().unwrap_or_else(|e| e.into_inner()) =
                Some(turn.turn_id.clone());
            // With the Stop count now: a Stop after this one starts nothing (`turns.rs`).
            let cancels = session.cancels.load(Ordering::SeqCst);
            session.stop_respawn.store(cancels + 1, Ordering::SeqCst);
            if session.turn().is_none_or(|t| t.turn_id != turn.turn_id) {
                // It ended by itself just now: nothing to stop, and nothing marked stays.
                session.stop_respawn.store(0, Ordering::SeqCst);
                session.stop_restart.lock().unwrap_or_else(|e| e.into_inner()).take();
                return;
            }
            // No other Stop's timer settles this turn now: this one does, once the process ended.
            *session.cancel_forced_turn.lock().unwrap_or_else(|e| e.into_inner()) =
                Some(turn.turn_id.clone());
            session.stopped_agent.store(child.generation, Ordering::SeqCst);
            // Its tap and every older one no longer count signs of work (`tap.rs`).
            session.muted_taps.store(session.taps.load(Ordering::SeqCst), Ordering::SeqCst);
            // Ended on purpose: no failover and no continuation starts it again for this turn.
            child.end_on_purpose();
            *slot = None;
        }
        tracing::warn!(session = %session.id, turn_id = %turn.turn_id, pid = ?child.pid, "the agent has not answered two cancels: restarting it");
        self.append(
            session,
            "mux",
            "stop_escalated",
            json!({"turnId": turn.turn_id, "step": "restart", "pid": child.pid}),
        );
        self.cancel_pending_permissions(session);
        // Its own process group only (`ChildAgent::kill`), and it waits for the process to end.
        child.kill().await;
        // A host that did not take the terminate still runs the stopped agent, and the agent
        // that starts again would be that same host adopted.
        if child.host_unended() {
            self.end_unadopted_host(session).await;
        }
        if session.turn().is_some_and(|t| t.turn_id == turn.turn_id) {
            session.steer_end.send_replace(Some((turn.turn_id.clone(), forced_answer(true))));
        }
    }

    pub async fn cancel(self: &Arc<Self>, session: &Arc<Session>) -> Result<(), RpcError> {
        // A chat a cmux terminal drives stops that terminal's turn (`terminal_input.rs`).
        if let Some(stopped) = self.stop_in_terminal(session).await {
            return stopped;
        }
        self.cancel_preserving_queued(session, None).await
    }

    /// Cancel exactly a workflow's accepted prompt. A completed prompt never retargets the
    /// next turn, including its pending permissions and automatic continuation state.
    pub(super) async fn cancel_prompt(
        self: &Arc<Self>,
        session: &Arc<Session>,
        prompt_id: &str,
    ) -> Result<(), RpcError> {
        let running = self.stop_prompt_retry(session, prompt_id)?;
        self.cancel_matching(session, None, Some(running.as_deref().unwrap_or(prompt_id))).await
    }

    /// A `session/prompt` its client cancelled with `$/cancel_request` (`server/prompt_cancel.rs`):
    /// out of the queue while it waits, else exactly its turn stopped, as a workflow's prompt is
    /// (`cancel_prompt`). Its request runs on, so the turn ends as any other (`finish_turn`).
    pub(crate) async fn stop_cancelled_prompt(
        self: &Arc<Self>,
        session: &Arc<Session>,
        prompt: &str,
    ) {
        if self.remove_queued(session, prompt) {
            return;
        }
        if let Err(e) = self.cancel_prompt(session, prompt).await {
            tracing::debug!(
                target: crate::request_cancel::LOG_TARGET,
                session = %session.id,
                prompt,
                "a cancelled prompt's stop: {}",
                e.message
            );
        }
    }

    /// A Stop while Claude compacts ends the turn at once and withdraws the person's queued
    /// prompts, a prompt promoted with Send now included, except `replacement` (an interrupt's
    /// own prompt); other agents' messages are held, never dropped (`hold_agent_messages`).
    /// Any other Stop withdraws nothing: the queue runs on once the turn ends.
    pub(super) async fn cancel_preserving_queued(
        self: &Arc<Self>,
        session: &Arc<Session>,
        replacement: Option<&str>,
    ) -> Result<(), RpcError> {
        self.cancel_matching(session, replacement, None).await
    }

    /// A cooperative yield for an observed text turn, never a general Stop.
    /// No delayed escalation, permission denial or following a carried
    /// successor. A retry has to present the new revision and pass again.
    pub(crate) async fn interrupt_text(
        self: &Arc<Self>,
        session: &Arc<Session>,
        revision: u64,
    ) -> Result<(), RpcError> {
        let _adoption = session.spawn_lock.try_lock().map_err(|_| changed_text())?;
        let child =
            session.child.try_lock().ok().and_then(|slot| slot.clone()).ok_or_else(changed_text)?;
        // A generation can outlive a broken host connection. Pin the
        // link while checking both the journal prefix and the reader.
        let _link = child.try_hold_host_link().map_err(|_| changed_text())?;
        let logged = child.logged_for_interrupt();
        let ready = || child.can_interrupt();
        if !ready()
            || !matches!(
                tokio::time::timeout(std::time::Duration::from_millis(500), async {
                    child.is_alive().await
                        && Self::drain_inbound(session).await
                        && child.is_alive().await
                })
                .await,
                Ok(true)
            )
            || !ready()
        {
            return Err(changed_text());
        }
        let _input = session.input_handoff.try_lock().map_err(|_| changed_text())?;
        let sid = session.meta().agent_session_id.ok_or_else(changed_text)?;
        if child.translator.as_ref().is_some_and(|t| t.is_compacting())
            || self.holds_work_below(session)
            || session.has_pending_permissions()
            || self.secrets.waiting_in(&session.id)
        {
            return Err(changed_text());
        }
        let target = {
            use std::sync::atomic::Ordering::SeqCst;
            // The tap sees a command before it acquires append_lock. A
            // command behind the inbound barrier might not be in TurnInfo
            // yet. Take all these locks without waiting or lock inversion.
            let _append = session.append_lock.try_lock().ok_or_else(changed_text)?;
            let slot = session.child.try_lock().map_err(|_| changed_text())?;
            let active = session.turn.try_lock().map_err(|_| changed_text())?;
            let turn = active.as_ref().ok_or_else(changed_text)?;
            let tools = session.open_tools.try_lock().map_err(|_| changed_text())?;
            let subagents = session.subagents.try_lock().map_err(|_| changed_text())?;
            let unwritten = session.unwritten_prompt.try_lock().map_err(|_| changed_text())?;
            let live = session.unclosed_tools.try_lock().map_err(|_| changed_text())?;
            if slot.as_ref().is_none_or(|c| !Arc::ptr_eq(c, &child))
                || !turn.accepted
                || turn.turn_seq == 0
                || turn.turn_seq > revision
                // Only after the writer installed tool tracking for this prompt.
                || !session.stalled_counted.try_lock().is_ok_and(|seen|seen.as_ref()==Some(&turn.turn_id))
                || unwritten.as_ref().is_some_and(|(id, _)| *id == turn.turn_id)
                || !session
                    .stopping
                    .try_lock()
                    .is_ok_and(|stop| stop.as_deref() != Some(&turn.turn_id))
                || !session.queue.try_lock().is_ok_and(|q| q.is_empty())
                || !session.work_below_since.try_lock().is_ok_and(|since| *since == 0)
                || !tools.is_empty()
                // Also covers tools tapped between folding the adoption
                // checkpoint and installing the recovered TurnInfo.
                || !live.is_empty()
                || subagents.running_count() != 0
                || turn.doing.tool_in_flight()
                || session.agent_requests.load(SeqCst) > 0
                || session.asks_in_flight.load(SeqCst) > 0
                || session.compacting.load(SeqCst)
                || session.seq.load(SeqCst) != revision
                || !session.meta.at_revision(revision)
                || !ready()
            {
                return Err(changed_text());
            }
            turn.turn_id.clone()
        };
        // Unlike Stop, yielding must never advance the session's cancel
        // epoch. A newer concurrent steer still belongs to its sender.
        if !child
            .interrupt_text(sid, logged, std::time::Duration::from_millis(500))
            .await
            .map_err(|e| RpcError::internal(e.to_string()))?
        {
            return Err(changed_text());
        }
        // Attribute only the accepted turn. A fast reply can already
        // have ended it, or the person may have sent an explicit Stop.
        if let Ok(mut cause) = session.stop_cause.try_lock()
            && session
                .turn
                .try_lock()
                .is_ok_and(|live| live.as_ref().is_some_and(|t| t.turn_id == target))
            && cause.as_ref().is_none_or(|(id, _)| *id != target)
        {
            *cause = Some((target, super::stop_cause::StopCause::Requested));
        }
        Ok(())
    }

    async fn cancel_matching(
        self: &Arc<Self>,
        session: &Arc<Session>,
        replacement: Option<&str>,
        expected_prompt: Option<&str>,
    ) -> Result<(), RpcError> {
        // Match and fence while holding the turn identity lock. A workflow's stale
        // child record must not cancel a queued/person turn that replaced its prompt.
        let turn = {
            let turn = session.turn.lock().unwrap_or_else(|e| e.into_inner());
            if expected_prompt
                .is_some_and(|expected| turn.as_ref().is_none_or(|turn| turn.prompt_id != expected))
            {
                return Ok(());
            }
            // First: a prompt about to be written sees it (`turns.rs`).
            session.cancels.fetch_add(1, std::sync::atomic::Ordering::SeqCst);
            // Asked for: the newest stop is this one, not one acpmux made (`cut_cause.rs`).
            super::cut_cause::clear(session);
            // A start that waits to be tried again ends its wait (`start_retry.rs`).
            session.start_retry_wake.notify_waiters();
            turn.clone()
        };
        // Stop also stops an automatic continuation that has not fired yet, and the running
        // turn gets none (`auto_resume.rs`).
        if expected_prompt.is_none() {
            self.stop_auto_resume(session);
            self.stop_subagent_retries(session, false);
            if turn.is_none() && !self.continuation_pending(session) {
                self.restore_after_capacity(session, false);
            }
        }
        // The exact prompt path already fenced only its own continuation before matching.
        // The turn was captured with its fence before waiting for the child writer.
        // A second Stop must not retarget a queued or auto-resumed next turn.
        let slot = match slot_agent(session).await {
            Ok(slot) => slot,
            // Another operation holds the agent slot: the Stop is taken, and its escalation
            // ends the turn if the slot stays held (`end_past_held_slot`).
            Err(SlotHeld) => {
                if let Some(turn) = turn.and_then(|turn| Self::carried_on(session, &turn)) {
                    self.take_stop(session, &turn);
                }
                return Ok(());
            }
        };
        let Some(child) = slot else {
            // No agent runs the turn right now: it starts, or a failover's fallback does
            // (`turns.rs`). The Stop counted above keeps the turn's prompt from that agent, and the
            // turn then ends as cancelled; until then it reads `stopping`, so the Stop shows.
            // With no turn there is nothing it reached: a turn a restart still recovers may be
            // about to run, and the client keeps its Stop for it.
            return match turn.and_then(|turn| Self::carried_on(session, &turn)) {
                Some(turn) => {
                    self.mark_stopping(session, &turn);
                    Ok(())
                }
                None => Err(RpcError::invalid_params("session has no live agent")),
            };
        };
        let compacting = session.compacting.load(std::sync::atomic::Ordering::SeqCst)
            || child.translator.as_ref().is_some_and(|t| t.is_compacting());
        let sid = session
            .meta()
            .agent_session_id
            .ok_or_else(|| RpcError::internal("no agent session"))?;
        self.cancel_pending_permissions(session);
        // Reserve our FIFO place before ending the logical turn, without waiting for a
        // backpressured prompt writer. Tokio mutexes queue only when polled; constructing the
        // future alone would let the next prompt overtake the session-wide cancellation.
        // Disable cooperative yielding for this first poll so Pending means a registered
        // mutex waiter, rather than an exhausted task budget before queue registration.
        let input_handoff = tokio::task::unconstrained(session.input_handoff.clone().lock_owned());
        tokio::pin!(input_handoff);
        let acquired = std::future::poll_fn(|cx| {
            std::task::Poll::Ready(std::future::Future::poll(input_handoff.as_mut(), cx))
        })
        .await;
        // Another Stop or a natural result may have ended the captured turn while this
        // caller prepared. Never settle or send its session-wide interrupt into a different turn,
        // except the turn its agent runs on into after it ended (`carried_turn.rs`): that is
        // the work the Stop was for.
        let turn = match turn {
            Some(turn) => match Self::carried_on(session, &turn) {
                Some(current) => Some(current),
                None => return Ok(()),
            },
            None if session.turn().is_some() => return Ok(()),
            None => None,
        };
        // Show Stop and start recovery before any writer wait. A full pipe or a
        // stalled handoff must not prevent the cancellation deadline from running.
        let write_deadline = if !compacting && let Some(turn) = turn.as_ref() {
            self.take_stop(session, turn);
            Some(tokio::time::Instant::now() + CANCEL_GRACE)
        } else {
            None
        };
        // End the logical turn before waiting on a hosted writer. A compacting
        // Claude process can ignore the interrupt, and the first Stop must
        // still settle the UI immediately.
        if compacting && let Some(turn) = turn.as_ref() {
            // Fence inbound metadata before publishing the forced end. The cancel
            // writer can be delayed while Claude continues emitting its old tail.
            session.fence_compaction_metadata();
            if let Some(translator) = child.translator.as_ref() {
                translator.fence_compaction_metadata();
            }
            self.hold_agent_messages(session, &turn.turn_id);
            let queued: Vec<String> = session
                .queue
                .lock()
                .unwrap_or_else(|e| e.into_inner())
                .iter()
                .filter(|q| {
                    expected_prompt.is_none()
                        && replacement != Some(q.prompt_id.as_str())
                        && q.run.agent.is_none()
                })
                .map(|q| q.prompt_id.clone())
                .collect();
            for prompt_id in queued {
                self.remove_queued_because(session, &prompt_id, Some("cancel_forced"));
            }
            Self::force_cancel(session, turn);
        }
        // The reservation precedes any next turn's transport handoff, even if that turn
        // starts logically while this Stop waits. Do not reject our own forced settlement:
        // its interrupt must still reach the harness before the replacement prompt.
        let input_handoff = match acquired {
            std::task::Poll::Ready(guard) => guard,
            std::task::Poll::Pending => match write_deadline {
                Some(deadline) => match tokio::time::timeout_at(deadline, input_handoff).await {
                    Ok(guard) => guard,
                    // Stop was accepted; the independent escalation owns recovery.
                    Err(_) => return Ok(()),
                },
                None => input_handoff.await,
            },
        };
        #[cfg(test)]
        {
            let seam = self.cancel_write_seam.lock().unwrap_or_else(|e| e.into_inner()).take();
            if let Some((arrived, release)) = seam {
                let _ = arrived.send(());
                let _ = release.await;
            }
        }
        // Recovery or a natural result may have ended the turn during the writer wait.
        // Its delayed session-wide cancel must not reach a new turn or generation.
        if write_deadline.is_some() {
            if turn.as_ref().is_some_and(|turn| Self::carried_on(session, turn).is_none()) {
                return Ok(());
            }
            let same = match tokio::time::timeout(SLOT_WAIT, session.child.lock()).await {
                Ok(slot) => slot.as_ref().is_some_and(|c| c.generation == child.generation),
                // Held: the escalation owns recovery, as for a writer that does not take it.
                Err(_) => false,
            };
            if !same {
                return Ok(());
            }
        }
        // A turn whose own prompt is not written yet: fenced under the handoff, so its writer
        // never sends it (`steer_end.rs`). The agent runs no prompt of it to cancel, and a
        // harness that keeps a cancel would end the next turn with this one.
        let unwritten = turn.as_ref().is_some_and(|turn| {
            let mut unwritten = session.unwritten_prompt.lock().unwrap_or_else(|e| e.into_inner());
            match unwritten.as_mut() {
                Some((id, fenced)) if *id == turn.turn_id => {
                    *fenced = true;
                    true
                }
                _ => false,
            }
        });
        // A duplicate Stop on a turn whose Antigravity main-only stop already succeeded must not
        // re-probe `cancel_main_only` or risk falling back to `session/cancel` (`ForceStopCascadeTree`).
        let already_main_only = !compacting
            && turn.as_ref().is_some_and(|turn| {
                Self::cancel_delivered_for(session, turn)
                    .is_some_and(|d| d.kind == CancelKind::MainOnly)
            });
        let sent = if unwritten || already_main_only {
            Ok(())
        } else if !compacting && self.cancel_main_only(session, &child, &sid).await {
            // Antigravity: its main agent stops, its subagents run on (`antigravity_stop.rs`).
            if let Some(turn) = turn.as_ref() {
                Self::record_cancel_delivered(session, turn, CancelKind::MainOnly);
            }
            Ok(())
        } else {
            // Preserve the compaction snapshot even if the old boundary clears while
            // waiting. Ordinary Stop writes share the handoff's absolute deadline.
            let cancel = child.notify(
                method::SESSION_CANCEL,
                json!({"sessionId": sid, "_meta": {"acpmux": {"compactionCancelled": compacting}}}),
            );
            let written = match write_deadline {
                Some(deadline) => match tokio::time::timeout_at(deadline, cancel).await {
                    Ok(Ok(())) => Ok(true),
                    Ok(Err(e)) => Err(RpcError::internal(e.to_string())),
                    Err(_) => Ok(false), // accepted; escalation continues independently
                },
                None => cancel.await.map(|()| true).map_err(|e| RpcError::internal(e.to_string())),
            };
            if matches!(written, Ok(true))
                && let Some(turn) = turn.as_ref()
            {
                Self::record_cancel_delivered(session, turn, CancelKind::SessionCancel);
            }
            written.map(|_| ())
        };
        drop(input_handoff);
        // Stop always ends the turn: an agent that does not answer the cancel
        // (Claude Code idle after a local slash command, while acpmux still
        // waits on the prompt) gets its turn ended here, as cancelled and
        // marked forced. The prompt's answer, if it ever comes, finds no turn.
        if let Some(turn) = turn {
            // Claude Code can report a compaction while it is running, but its
            // interrupt is not guaranteed to end that internal operation. End
            // the acpmux turn now; a later Claude result is stale and cannot
            // reopen it. Other harnesses retain the normal grace period.
            if compacting {
                Self::force_cancel(session, &turn);
            }
        }
        sent
    }
}
