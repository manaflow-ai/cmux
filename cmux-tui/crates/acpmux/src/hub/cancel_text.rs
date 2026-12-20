//! A local conditional text yield is separate from a person's Stop.

use super::*;

/// Local request-form session/cancel only. The caller must check this
/// feature on its connection. Older daemons ignore the condition.
pub(crate) const TEXT_FEATURE: &str = "cancelTextAtRevision";
pub(crate) const PROMPT_FEATURE: &str = "cancelRunningPrompt";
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

impl Hub {
    /// A recovered Stop can arrive after the session has changed hands.
    /// The first check avoids writing a retry fence for an absent prompt.
    /// cancel_prompt checks again under the turn lock before recording a
    /// cancellation, even if the journal work raced a successor.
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
                if session.turn().is_some_and(|turn| turn.prompt_id == id) {
                    self.cancel_prompt(session, id).await?;
                }
                Ok(())
            }
            _ => Err(RpcError::invalid_params("expected one cancellation condition")),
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
