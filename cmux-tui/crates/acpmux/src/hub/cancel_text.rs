//! A local conditional text yield is separate from a person's Stop.

use super::*;

/// Local request-form session/cancel only. The caller must check this
/// feature on its connection. Older daemons ignore the condition.
pub(crate) const TEXT_FEATURE: &str = "cancelTextAtRevision";
pub(crate) const PROMPT_FEATURE: &str = "cancelRunningPrompt";
pub(crate) const STEER_FEATURE: &str = "steerRunningPrompt";
const TEXT_CONDITION: &str = "/_meta/acpmux/ifTextAtRevision";
const PROMPT_CONDITION: &str = "/_meta/acpmux/ifRunningPromptId";

pub(crate) fn conditional(params: &Value) -> bool {
    params.pointer(TEXT_CONDITION).is_some() || params.pointer(PROMPT_CONDITION).is_some()
}

fn changed_text() -> RpcError {
    RpcError::new(
        crate::hub::stop_if_idle::NOT_IDLE_CODE,
        "the turn changed or has work in flight: not interrupted",
    )
}

/// An unread-steer receipt can arrive after an unrelated turn has
/// started. Remember which turn each recent Stop fenced, including
/// the gap before the corresponding journal record is written.
#[derive(Default)]
pub(in crate::hub) struct CancelScopes {
    epochs: crate::fast_mutex::FastMutex<std::collections::VecDeque<(u64, Option<String>)>>,
    /// Keep the most recent exact Stop through turn end. Requests
    /// already read may still be waiting for the child slot.
    recovered: crate::fast_mutex::FastMutex<Option<ExactStop>>,
}

impl Session {
    pub(in crate::hub) fn record_cancel(&self, turn: Option<&str>) {
        let mut scope =
            self.cancel_scopes.epochs.lock().unwrap_or_else(std::sync::PoisonError::into_inner);
        let epoch = self.cancels.fetch_add(1, std::sync::atomic::Ordering::SeqCst) + 1;
        if scope.len() >= 64 {
            scope.pop_front();
        }
        scope.push_back((epoch, turn.map(str::to_owned)));
    }

    pub(in crate::hub) fn cancelled_since(&self, epoch: u64, turn: Option<&str>) -> bool {
        let scope =
            self.cancel_scopes.epochs.lock().unwrap_or_else(std::sync::PoisonError::into_inner);
        let mut last = epoch;
        for (n, target) in scope.iter().filter(|(n, _)| *n > epoch) {
            if *n != last + 1 || target.is_none() || turn.is_none() || target.as_deref() == turn {
                return true;
            }
            last = *n;
        }
        // Unknown or expired scope must never bring back stopped work.
        last != self.cancels.load(std::sync::atomic::Ordering::SeqCst)
    }
}

struct ExactStop {
    turn: String,
    main_only: bool,
    drained: Option<InboundFence>,
}

enum InboundFence {
    /// The reader releases its guard by dropping it at the end of replay.
    Replay(tokio::sync::oneshot::Receiver<()>),
    /// Only the FIFO consumer can release this guard. During shutdown a
    /// full queue can outlive the task waiting for a slot for the barrier.
    Barrier(tokio::sync::oneshot::Receiver<()>),
}

impl InboundFence {
    fn pending(&mut self) -> bool {
        match self {
            Self::Replay(rx) => {
                matches!(rx.try_recv(), Err(tokio::sync::oneshot::error::TryRecvError::Empty))
            }
            Self::Barrier(rx) => rx.try_recv().is_err(),
        }
    }
}

impl ExactStop {
    fn new(turn: &str, main_only: bool) -> Self {
        Self { turn: turn.to_owned(), main_only, drained: None }
    }
}

impl Session {
    pub(in crate::hub) fn recovered_stop(&self, turn: &str) -> bool {
        self.cancel_scopes
            .recovered
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .as_ref()
            .is_some_and(|stop| stop.turn == turn)
    }

    pub(super) fn main_only_stop(&self, turn: &str) -> bool {
        self.cancel_scopes
            .recovered
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .as_ref()
            .is_some_and(|stop| stop.turn == turn && stop.main_only)
    }

    /// The prompt response can pass requests still waiting for the
    /// inbound loop. Retain their owner through the loop's FIFO barrier.
    pub(in crate::hub) fn inbound_request_turn(&self) -> Option<String> {
        let current = self.turn.lock().unwrap_or_else(|e| e.into_inner());
        let mut stop = self.cancel_scopes.recovered.lock().unwrap_or_else(|e| e.into_inner());
        if let Some(stop) = stop.as_mut()
            && let Some(drained) = stop.drained.as_mut()
        {
            if drained.pending() {
                return Some(stop.turn.clone());
            }
            // Reading the Ack consumes it. Do not poll it again as Closed.
            stop.drained = None;
        }
        current.as_ref().map(|turn| turn.turn_id.clone())
    }

    /// Stamp requests already queued at an answer before releasing
    /// that turn. A rejected, never-written prompt has no answer and
    /// installs no fence on the next prompt.
    pub(in crate::hub) fn take_answered_turn(
        &self,
        owner: &cmux_scope::Scope,
        turn_id: &str,
        next: Option<TurnInfo>,
    ) -> Option<TurnInfo> {
        let mut running = self.turn.lock().unwrap_or_else(|e| e.into_inner());
        // A detached agent's answer cannot release the next prompt.
        if running.as_ref().is_none_or(|t| t.turn_id != turn_id) {
            return None;
        }
        if let Some(channel) = self.inbound.get()
            && let Some(stop) = self
                .cancel_scopes
                .recovered
                .lock()
                .unwrap_or_else(|e| e.into_inner())
                .as_mut()
                .filter(|stop| stop.turn == turn_id)
        {
            let (done, drained) = tokio::sync::oneshot::channel();
            stop.drained = Some(InboundFence::Barrier(drained));
            if let Err(tokio::sync::mpsc::error::TrySendError::Full(barrier)) =
                channel.tx.try_send(crate::agent::Inbound::Barrier(done))
            {
                let tx = channel.tx.clone();
                owner.spawn_until_cancelled("stop-inbound-barrier", async move {
                    let _ = tx.send(barrier).await;
                });
            }
        }
        std::mem::replace(&mut *running, next)
    }

    /// Before installing an adopted turn, the reader may already have
    /// replayed writes. Hold their owner until installation or detach.
    pub(in crate::hub) fn replay_stopped_turn(
        &self,
        turn: String,
        main_only: bool,
    ) -> tokio::sync::oneshot::Sender<()> {
        let (done, drained) = tokio::sync::oneshot::channel();
        *self.cancel_scopes.recovered.lock().unwrap_or_else(|e| e.into_inner()) =
            Some(ExactStop { turn, main_only, drained: Some(InboundFence::Replay(drained)) });
        done
    }

    // Freeze the matching turn id before prompt preparation can yield.
    // correction_target and the input handoff recheck this same turn.
    pub(crate) fn guarded_steer(&self, params: &Value) -> Result<Option<String>, RpcError> {
        let Some(value) = params.pointer(PROMPT_CONDITION) else { return Ok(None) };
        let id = value
            .as_str()
            .filter(|v| !v.trim().is_empty())
            .ok_or_else(|| RpcError::invalid_params("ifRunningPromptId needs a prompt id"))?;
        self.turn()
            .filter(|t| t.prompt_id == id && self.steer_can_reach_prompt(&t.turn_id, None))
            .map(|t| Some(t.turn_id))
            .ok_or_else(|| super::super::turn_cap::steer_unavailable(false))
    }

    // Recheck at the writer as well as admission. An early steer
    // cannot take the opening prompt's place, or address the agent
    // after its attention has moved to a previous correction.
    pub(in crate::hub) fn steer_can_reach_prompt(&self, turn: &str, own: Option<&str>) -> bool {
        if self
            .unwritten_prompt
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .as_ref()
            .is_some_and(|(id, _)| id == turn)
            || self.marked_stopping(turn)
            || self.has_pending_permissions()
            || super::super::steer_end::handed_over(self, turn)
        {
            return false;
        }
        let now = self.steer_now.lock().unwrap_or_else(|e| e.into_inner());
        !now.adopted_steer.as_ref().is_some_and(|(owner, ids)| owner == turn && !ids.is_empty())
            && !now.successors.iter().any(|(from, _)| from == turn)
            && now.sent.keys().chain(now.waiting.keys()).all(|p| Some(p.as_str()) == own)
    }

    // Publish after appending turn_started. A resumed Claude is
    // executing the turn already, before the synthetic prompt.
    pub(in crate::hub) fn publish_started_prompt(&self, id: &str, seq: u64, resumed: bool) {
        let mut current = self.turn.lock().unwrap_or_else(|e| e.into_inner());
        if let Some(turn) = current.as_mut().filter(|t| t.turn_id == id) {
            if resumed {
                let mut pending = self.unwritten_prompt.lock().unwrap_or_else(|e| e.into_inner());
                if pending.as_ref().is_some_and(|(t, _)| t == id) {
                    *pending = None;
                    self.queue_moved.notify_waiters();
                }
            }
            turn.turn_seq = seq;
        }
    }

    pub(in crate::hub) fn marked_stopping(&self, turn: &str) -> bool {
        self.recovered_stop(turn)
            || self.stopping.lock().unwrap_or_else(|e| e.into_inner()).as_deref() == Some(turn)
    }
}

impl Hub {
    /// A recovered Stop can arrive after the session has changed hands.
    /// A missing host during adoption is not proof the target ended.
    pub(crate) async fn conditional_cancel(
        self: &Arc<Self>,
        session: &Arc<Session>,
        params: &Value,
    ) -> Result<(), RpcError> {
        match (params.pointer(TEXT_CONDITION), params.pointer(PROMPT_CONDITION)) {
            (Some(value), None) => {
                let revision = value.as_u64().ok_or_else(|| {
                    RpcError::invalid_params("ifTextAtRevision needs an unsigned revision")
                })?;
                self.interrupt_text(session, revision).await
            }
            (None, Some(value)) => {
                let id = value.as_str().filter(|v| !v.trim().is_empty()).ok_or_else(|| {
                    RpcError::invalid_params("ifRunningPromptId needs a prompt id")
                })?;
                self.stop_running_prompt(session, id).await
            }
            _ => Err(RpcError::invalid_params("expected one cancellation condition")),
        }
    }

    async fn stop_running_prompt(
        self: &Arc<Self>,
        session: &Arc<Session>,
        prompt: &str,
    ) -> Result<(), RpcError> {
        let busy = || {
            RpcError::new(
                crate::hub::stop_if_idle::NOT_IDLE_CODE,
                "the running prompt is still changing",
            )
        };
        let _spawn = session.spawn_lock.try_lock().map_err(|_| busy())?;
        let child = session.child.try_lock().map_err(|_| busy())?.clone();
        let Some(turn) = session.turn() else {
            if session.status() != SessionStatus::Closed
                && (!*self.startup_work_done.borrow()
                    || (child.is_none()
                        && Self::read_live_host_sessions()
                            .is_none_or(|live| live.contains(&session.id))))
            {
                return Err(busy());
            }
            return Ok(());
        };
        if turn.prompt_id != prompt {
            return Ok(());
        }
        let child = child.ok_or_else(busy)?;
        let _link = child.try_hold_host_link().map_err(|_| busy())?;
        let _input = session.input_handoff.try_lock().map_err(|_| busy())?;
        let _delivery =
            session.delivery_gate(&turn.turn_id).try_write_owned().map_err(|_| busy())?;
        let sid = session.meta().agent_session_id.ok_or_else(busy)?;
        #[cfg(test)]
        {
            let seam = self.cancel_write_seam.lock().unwrap_or_else(|e| e.into_inner()).take();
            if let Some((arrived, release)) = seam {
                let _ = arrived.send(());
                let _ = release.await;
            }
        }
        if session.turn().is_none_or(|t| t.turn_id != turn.turn_id || t.prompt_id != prompt) {
            return Ok(());
        }
        if !child.is_alive().await
            || session
                .child
                .try_lock()
                .map_err(|_| busy())?
                .as_ref()
                .is_none_or(|c| !Arc::ptr_eq(c, &child))
        {
            return Err(busy());
        }
        let before_send = session
            .unwritten_prompt
            .try_lock()
            .map_err(|_| busy())?
            .as_ref()
            .is_some_and(|(t, _)| t == &turn.turn_id);
        if before_send && turn.turn_seq == 0 {
            // Even on a warm agent, a prompt can be accepted before
            // its start is durable. No orphan stop before that start.
            return Err(busy());
        }
        let main_only = Self::may_stop_main_only(session);
        // Do not drain the whole session: it can include background
        // work. A pending card or an unscoped write needs to finish first.
        if session.status() == SessionStatus::Waiting || session.has_pending_permissions() {
            return Err(busy());
        }
        {
            // Live steers register before the handoff. Restored wire
            // steers may already own the host while the opening prompt
            // still names the mux turn. Never cancel through either.
            let now = session.steer_now.try_lock().map_err(|_| busy())?;
            let current = session.turn.try_lock().map_err(|_| busy())?;
            if current.as_ref().is_none_or(|t| t.turn_id != turn.turn_id || t.prompt_id != prompt) {
                return Ok(());
            }
            if session.marked_stopping(&turn.turn_id) {
                return Ok(());
            }
            let mut recovered = session.cancel_scopes.recovered.try_lock().map_err(|_| busy())?;
            if !now.waiting.is_empty()
                || !now.sent.is_empty()
                || now
                    .adopted_steer
                    .as_ref()
                    .is_some_and(|(t, ids)| t == &turn.turn_id && !ids.is_empty())
                // The predecessor is still ending. The successor has
                // no durable start to which a Stop can belong yet.
                || now.successors.iter().any(|(from, to)| from == &turn.turn_id
                    || (turn.turn_seq==0 && to==&turn.turn_id))
                || session.agent_requests.load(std::sync::atomic::Ordering::SeqCst) > 0
                || session.asks_in_flight.load(std::sync::atomic::Ordering::SeqCst) > 0
                || session.compacting.load(std::sync::atomic::Ordering::SeqCst)
            {
                return Err(busy());
            }
            // Reserve under the turn lock. New writers cannot pass
            // input_handoff. No retryable refusal after this point.
            use crate::hub::stop_cause::{self, StopCause};
            stop_cause::note_locked(session, &turn.turn_id, StopCause::Requested);
            *recovered = Some(ExactStop::new(&turn.turn_id, main_only));
        }
        if let Err(error) = self.persist_prompt_stop(session, &turn, main_only, before_send) {
            let mut recovered =
                session.cancel_scopes.recovered.lock().unwrap_or_else(|e| e.into_inner());
            if recovered.as_ref().is_some_and(|stop| stop.turn == turn.turn_id) {
                *recovered = None;
            }
            return Err(error);
        }
        let unwritten = {
            let current = session.turn.lock().unwrap_or_else(|e| e.into_inner());
            if current.as_ref().is_none_or(|t| t.turn_id != turn.turn_id || t.prompt_id != prompt) {
                return Ok(());
            }
            session.record_cancel(Some(&turn.turn_id));
            let mut pending = session.unwritten_prompt.lock().unwrap_or_else(|e| e.into_inner());
            pending.as_mut().is_some_and(|(id, fenced)| {
                if *id != turn.turn_id {
                    return false;
                }
                *fenced = true;
                true
            })
        };
        session.start_retry_wake.notify_waiters();
        if unwritten {
            // A cancel delivered to an idle harness could be retained
            // and applied to the next prompt.
            return Ok(());
        }
        // Main-only is bounded. Keep its acknowledgement both for a
        // repeated ordinary Stop and for our own escalation timer.
        // A refused or unavailable main-only endpoint is not authority
        // to stop the whole Antigravity tree.
        if main_only && self.cancel_main_only(session, &child, &sid).await {
            self.main_stop_delivered(session, &turn, true);
        }
        // The durable Stop is rearmed on adoption. Its grace timer
        // must never consume the daemon's quit or restart budget.
        self.scope.spawn_until_cancelled(
            "escalate-recovered-stop",
            self.clone().escalate_recovered_stop(
                session.clone(),
                child.clone(),
                turn.clone(),
                main_only,
            ),
        );
        if !main_only && session.turn().is_some_and(|t| t.turn_id == turn.turn_id) {
            // timeout: fallback owns the same prompt even on a stalled writer.
            let _ = tokio::time::timeout(
                CANCEL_GRACE,
                child.notify(method::SESSION_CANCEL, json!({"sessionId":sid})),
            )
            .await;
        }
        Ok(())
    }

    fn main_stop_delivered(&self, session: &Session, turn: &TurnInfo, log: bool) {
        {
            let current = session.turn.lock().unwrap_or_else(|e| e.into_inner());
            if current.as_ref().is_none_or(|t| t.turn_id != turn.turn_id) {
                return;
            }
            *session.cancel_delivered.lock().unwrap_or_else(|e| e.into_inner()) =
                Some(CancelDelivered {
                    turn_id: turn.turn_id.clone(),
                    kind: CancelKind::MainOnly,
                    at: tokio::time::Instant::now(),
                });
        }
        if log {
            self.append(
                session,
                "mux",
                "main_only_delivered",
                json!({"turnId":turn.turn_id,"promptId":turn.prompt_id}),
            );
        }
    }

    fn persist_prompt_stop(
        &self,
        session: &Session,
        turn: &TurnInfo,
        main_only: bool,
        before_send: bool,
    ) -> Result<(), RpcError> {
        self.stop_prompt_retry(session, &turn.prompt_id)?;
        {
            // take_turn uses the same lock. An ordinary completion during
            // the retry scan cannot leave a late stopping event behind it.
            let _order = session.append_lock.lock().unwrap_or_else(|e| e.into_inner());
            self.catch_up_locked(session, false);
            if session
                .turn()
                .is_none_or(|t| t.turn_id != turn.turn_id || t.prompt_id != turn.prompt_id)
            {
                return Ok(());
            }
            let receipt = json!({
                "turnId":turn.turn_id, "promptId":turn.prompt_id,
                "promptScoped":true, "mainOnly":main_only,"fencedBeforeSend":before_send
            });
            if !self.append_at_locked(session, "mux", "stopping", receipt, None, None, true, true).1
            {
                return Err(RpcError::internal("cannot persist running prompt stop"));
            }
        }
        self.store
            .flush_session(&session.id)
            .map_err(|e| RpcError::internal(format!("cannot flush running prompt stop: {e}")))
    }

    /// A second daemon can inherit the same unanswered prompt. Restore
    /// both the write fence and its bounded escalation on the adopted host.
    pub(in crate::hub) fn resume_prompt_stop(
        self: &Arc<Self>,
        session: &Arc<Session>,
        child: &Arc<ChildAgent>,
        turn_id: &str,
        main_only: bool,
        delivered: bool,
    ) {
        let Some(turn) = session.turn().filter(|t| t.turn_id == turn_id) else { return };
        let main_only = main_only || Self::may_stop_main_only(session);
        if delivered {
            self.main_stop_delivered(session, &turn, false);
        }
        *session.cancel_scopes.recovered.lock().unwrap_or_else(|e| e.into_inner()) =
            Some(ExactStop::new(turn_id, main_only));
        self.scope.spawn_until_cancelled(
            "escalate-recovered-stop",
            self.clone().escalate_recovered_stop(session.clone(), child.clone(), turn, main_only),
        );
    }

    /// Even the second write to an unresponsive harness must be reserved
    /// against the original host and turn. Never consult carried_on.
    async fn escalate_recovered_stop(
        self: Arc<Self>,
        session: Arc<Session>,
        child: Arc<ChildAgent>,
        turn: TurnInfo,
        main_only: bool,
    ) {
        let current = || {
            session
                .turn()
                .is_some_and(|t| t.turn_id == turn.turn_id && t.prompt_id == turn.prompt_id)
        };
        let end_exact = || {
            if current() {
                session.steer_end.send_replace(Some((turn.turn_id.clone(), forced_answer(false))));
            }
        };
        // Never abandon an accepted Stop because the ordinary Stop
        // path is holding the writer or child slot. End only this turn.
        for (grace, retry) in [(CANCEL_GRACE, true), (INTERRUPT_GRACE, false)] {
            sleep_grace(grace).await;
            if !current() {
                return;
            }
            let Ok(_input) = tokio::time::timeout(SLOT_WAIT, session.input_handoff.lock()).await
            else {
                return end_exact();
            };
            let Ok(Some(slot)) = slot_agent(&session).await else { return end_exact() };
            if !current() || !Arc::ptr_eq(&slot, &child) {
                return;
            }
            if session
                .cancel_delivered
                .lock()
                .unwrap_or_else(|e| e.into_inner())
                .as_ref()
                .is_some_and(|d| d.turn_id == turn.turn_id && d.kind == CancelKind::MainOnly)
            {
                return end_exact();
            }
            if main_only {
                // Intent is not delivery: the host may have died just
                // before the main-only call. Retry that endpoint only.
                if retry {
                    if let Some(sid) = session.meta().agent_session_id
                        && self.cancel_main_only(&session, &child, &sid).await
                    {
                        self.main_stop_delivered(&session, &turn, true);
                    }
                    continue;
                }
                self.append(
                    &session,
                    "mux",
                    "main_only_unconfirmed",
                    json!({"turnId":turn.turn_id,"promptId":turn.prompt_id}),
                );
                return end_exact();
            }
            if retry {
                if let Some(sid) = session.meta().agent_session_id {
                    // timeout: an unresponsive harness needs a bounded second attempt.
                    let _ = tokio::time::timeout(
                        INTERRUPT_GRACE,
                        child.notify(method::SESSION_CANCEL, json!({"sessionId":sid})),
                    )
                    .await;
                }
            } else if self.runs_background_work(&session) {
                end_exact();
            } else {
                self.restart_stopped_agent(&session, &child, &turn).await;
            }
        }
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
                // timeout: Bound the initial readiness check on a stalled
                // link. A slow check leaves the turn running.
                tokio::time::timeout(std::time::Duration::from_millis(500), async {
                    child.is_alive().await
                        && Self::drain_inbound(session).await
                        && child.is_alive().await
                        && child.prompt_pending().await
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
            || !session.permissions.try_lock().is_ok_and(|state| {
                self.open_ask(session, &state).is_none()
                    && state.active_requests.is_empty()
                    && state.recovering == 0
            })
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
                || !(child.recovery_replay_complete()
                    || child.recovery_replay_retryable()
                    || session.interrupt_after.try_lock().is_ok_and(|floor| {
                        floor.is_some_and(|(owner, through)| owner == child.generation && turn.turn_seq > through)
                    }))
                // Only after the writer installed tool tracking for this prompt.
                || !session.stalled_counted.try_lock().is_ok_and(|seen|seen.as_ref()==Some(&turn.turn_id))
                || unwritten.as_ref().is_some_and(|(id, _)| *id == turn.turn_id)
                || !session
                    .stopping
                    .try_lock()
                    .is_ok_and(|stop| stop.as_deref() != Some(&turn.turn_id))
                || !session.cancel_scopes.recovered.try_lock().is_ok_and(|stop|stop.as_ref().is_none_or(|s|s.turn!=turn.turn_id))
                // Restoring the cause must not mark a restarted daemon
                // as already running the old daemon's Stop escalation.
                || !session.stop_cause.try_lock().is_ok_and(|cause| {
                    cause.as_ref().is_none_or(|(id, _)| id != &turn.turn_id)
                })
                || !session.queue.try_lock().is_ok_and(|q| q.is_empty())
                || !session.work_below_since.try_lock().is_ok_and(|since| *since == 0)
                || !Self::text_tools_clear(&tools, &live, turn.turn_seq)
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
        // While an ordinary correction is crossing acceptance, a
        // restart may not yet have a durable delivery or refusal.
        // Never create a local no-turn result in that interval. If
        // the yield wins, the next correction queues before its ack.
        let _delivery =
            session.delivery_gate(&target).try_write_owned().map_err(|_| changed_text())?;
        // Unlike Stop, yielding must never advance the session's cancel
        // epoch. A newer concurrent steer still belongs to its sender.
        // timeout: The host gets a separate budget to confirm this exact
        // turn. An unanswered request is never evidence of a yield.
        let accepted = child
            .interrupt_text(sid, target.clone(), logged, std::time::Duration::from_millis(500))
            .await
            .map_err(|e| RpcError::internal(e.to_string()))?;
        Self::confirm_text_yield(session, &target, accepted)
    }

    pub(in crate::hub) fn confirm_text_yield(
        session: &Session,
        target: &str,
        accepted: bool,
    ) -> Result<(), RpcError> {
        if !accepted {
            return Err(changed_text());
        }
        // A host can acknowledge before our tap consumer runs. Mark
        // this exact prompt before a waiting steer acquires input.
        // The tap remains the durable receipt across reconnects.
        super::stop_cause::note_interrupt(session, target, super::stop_cause::StopCause::TextYield);
        Ok(())
    }

    /// A command can reach the tap before publication, or land after the
    /// recovery fold but before installation of the adopted turn.
    pub(in crate::hub) fn text_tools_clear(
        open: &std::collections::HashSet<String>,
        live: &std::collections::HashMap<String, u64>,
        turn_seq: u64,
    ) -> bool {
        open.is_empty() && !live.values().any(|before| *before >= turn_seq)
    }
}
