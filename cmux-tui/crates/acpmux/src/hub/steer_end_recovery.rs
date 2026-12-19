//! Adoption recovery for prompt-to-steer handoff turns (`steer_end.rs`, `hosts.rs`).
//!
//! Agents that answer an earlier prompt `end_turn` as soon as a mid-turn steer arrives (`agy acp`,
//! [`answers_earlier_prompt_early`]) can cross a daemon restart (`host_adopted`) either while a
//! steer is already in flight after an early `end_turn` handoff, or before a post-adoption steer
//! arrives. Keeping the turn's handoff generations seeded in [`HANDOFFS`] and awaiting them through
//! [`HandoffSlot`] prevents premature `turn_end` and unclosed `background_turn` brackets.

use super::*;

type AnswerRx = tokio::sync::oneshot::Receiver<Result<Value, RpcError>>;

/// RAII cleanup for a seeded `HANDOFFS` entry while `RecoveredTurnWait::Handoff` waits to be
/// awaited inside the spawned recovery task (so cancellation before awaiting cannot leak it).
pub(in crate::hub) struct RecoveredHandoffGuard {
    session_id: String,
    turn_id: String,
    armed: bool,
}

impl RecoveredHandoffGuard {
    fn new(session_id: String, turn_id: String) -> Self {
        Self { session_id, turn_id, armed: true }
    }

    fn disarm(&mut self) {
        self.armed = false;
    }
}

impl Drop for RecoveredHandoffGuard {
    fn drop(&mut self) {
        if self.armed {
            disarm_turn_handoff(&self.session_id, &self.turn_id);
        }
    }
}

/// Removes `(session_id, turn_id)` from [`HANDOFFS`] without publishing any fallback.
pub(super) fn disarm_turn_handoff(session_id: &str, turn_id: &str) {
    let mut all = handoffs();
    if all.get(session_id).is_some_and(|h| h.turn_id == turn_id) {
        all.remove(session_id);
    }
}

/// Marks [`HANDOFFS`] entries for sessions being handed off at `start_shutdown`: preserves live
/// generations so an arriving early `end_turn` before host detachment still yields to the newer
/// steer (`WaitForNewer`), while clearing any cached `fallback` so cancelled waiters cannot close
/// the turn during takeover.
pub(in crate::hub) fn mark_handoffs_for_handoff(
    session_ids: &[String],
    end_agents: bool,
    keep: &std::collections::HashSet<String>,
) {
    let mut all = handoffs();
    for id in session_ids {
        if (!end_agents || keep.contains(id))
            && let Some(h) = all.get_mut(id)
        {
            h.handed_off = true;
            h.fallback = None;
        }
    }
}

/// Clears [`HANDOFFS`] entries for handed-off sessions after host detachment and waiter teardown.
pub(in crate::hub) fn clear_handoffs_for_handoff(
    session_ids: &[String],
    end_agents: bool,
    keep: &std::collections::HashSet<String>,
) {
    let mut all = handoffs();
    for id in session_ids {
        if !end_agents || keep.contains(id) {
            all.remove(id);
        }
    }
}

fn handoff_has_live(session_id: &str, turn_id: &str) -> bool {
    let all = handoffs();
    all.get(session_id).is_some_and(|h| h.turn_id == turn_id && !h.live.is_empty())
}

fn take_handoff_fallback(session_id: &str, turn_id: &str) -> Option<Value> {
    let mut all = handoffs();
    let fb =
        all.get_mut(session_id).filter(|h| h.turn_id == turn_id).and_then(|h| h.fallback.take());
    release_idle(&mut all, session_id);
    fb
}

/// What a recovered turn awaits (`hosts.rs` `recover_work`): either an already-logged response, a
/// handoff-steering turn's live prompt/steer generations, or the standard prompt + steer waiters.
pub(in crate::hub) enum RecoveredTurnWait {
    Logged(Value),
    Handoff {
        own: Option<(u64, AnswerRx)>,
        steers: Vec<(u64, AnswerRx)>,
        guard: RecoveredHandoffGuard,
    },
    Standard {
        own: Option<AnswerRx>,
        steers: Vec<AnswerRx>,
    },
}

pub(super) struct HandoffRecoveryPlan {
    pub(super) settled: Option<Value>,
    pub(super) own_gen: Option<u64>,
    pub(super) steer_gens: Vec<(usize, u64)>,
    pub(super) fallback: Option<Value>,
}

impl HandoffRecoveryPlan {
    fn steer_gen(&self, idx: usize) -> Option<u64> {
        self.steer_gens.iter().find_map(|&(i, g)| (i == idx).then_some(g))
    }
}

fn response_is_end_turn(msg: &Value) -> bool {
    msg.get("error").is_none_or(Value::is_null)
        && msg.pointer("/result/stopReason").and_then(Value::as_str) == Some("end_turn")
}

fn response_ends_turn(msg: &Value) -> bool {
    msg.get("error").is_none_or(Value::is_null)
        && msg.pointer("/result/stopReason").and_then(Value::as_str).is_some_and(|r| r != "steered")
}

pub(super) fn plan_handoff_recovery(
    prompt_response: Option<&Value>,
    steers: &[(Value, Option<Value>)],
) -> HandoffRecoveryPlan {
    let total = 1 + steers.len();
    let mut live: std::collections::BTreeSet<u64> = (0..total as u64).collect();
    let mut fallback_msg: Option<Value> = None;
    let mut settled: Option<Value> = None;

    for g in 0..total {
        let resp =
            if g == 0 { prompt_response } else { steers.get(g - 1).and_then(|(_, r)| r.as_ref()) };
        let Some(msg) = resp else { continue };
        let g_u64 = g as u64;
        live.remove(&g_u64);
        let has_newer = live.iter().any(|&other| other > g_u64);
        if has_newer && response_is_end_turn(msg) {
            fallback_msg = Some(msg.clone());
        } else if response_ends_turn(msg) {
            // Either a non-`end_turn` terminal stop reason (e.g. `cancelled` / `max_tokens`) on an
            // earlier prompt, or the newest prompt's terminal response: settles the turn.
            settled = Some(msg.clone());
            break;
        } else if !has_newer && live.is_empty() {
            settled = Some(fallback_msg.take().unwrap_or_else(|| msg.clone()));
        }
    }

    if settled.is_some() {
        return HandoffRecoveryPlan {
            settled,
            own_gen: None,
            steer_gens: Vec::new(),
            fallback: None,
        };
    }
    let own_gen = live.contains(&0).then_some(0);
    let steer_gens = (0..steers.len())
        .filter_map(|i| {
            let g = (i + 1) as u64;
            live.contains(&g).then_some((i, g))
        })
        .collect();
    let fallback = fallback_msg.and_then(|m| m.get("result").cloned());
    HandoffRecoveryPlan { settled: None, own_gen, steer_gens, fallback }
}

impl Hub {
    /// Prepares the response waiters for an adopted turn (`hosts.rs` `recover_work`). For
    /// handoff-steering agents (`answers_earlier_prompt_early`), seeds [`HANDOFFS`] synchronously
    /// before the recovered turn's task is spawned so post-adoption steers join the active turn.
    #[allow(clippy::too_many_arguments)]
    pub(in crate::hub) async fn prepare_recovered_turn_wait(
        self: &Arc<Self>,
        session: &Arc<Session>,
        child: &Arc<ChildAgent>,
        turn_id: &str,
        request_id: Value,
        prompt_response: Option<&Value>,
        steers: &[(Value, Option<Value>)],
        steer_prompts: &std::collections::HashMap<String, String>,
    ) -> RecoveredTurnWait {
        let is_handoff = child.translator.is_none()
            && session.read_meta(|m| answers_earlier_prompt_early(m.agent_info.as_ref()));
        let handoff = is_handoff.then(|| {
            let plan = plan_handoff_recovery(prompt_response, steers);
            if plan.settled.is_none() {
                let mut live = std::collections::BTreeSet::new();
                if let Some(g) = plan.own_gen {
                    live.insert(g);
                }
                for &(_, g) in &plan.steer_gens {
                    live.insert(g);
                }
                let mut all = handoffs();
                let h = all.entry(session.id.clone()).or_default();
                h.turn_id.clear();
                h.turn_id.push_str(turn_id);
                h.next_gen = (1 + steers.len()) as u64;
                h.live = live;
                h.fallback = plan.fallback.clone();
            }
            plan
        });
        let logged_answer = match &handoff {
            Some(plan) => plan.settled.clone(),
            None => prompt_response
                .cloned()
                .or_else(|| steers.iter().find_map(|(_, a)| a.clone().filter(response_ends_turn))),
        };
        let await_own =
            logged_answer.is_none() && handoff.as_ref().is_none_or(|h| h.own_gen.is_some());
        let own_rx = if await_own { Some(child.await_response(request_id).await) } else { None };
        let (mut std_steers, mut handoff_steers) = (Vec::new(), Vec::new());
        for (idx, (id, logged)) in steers.iter().enumerate() {
            let prompt = steer_prompts.get(&id.to_string()).cloned();
            if let Some(logged) = logged {
                self.steer_answered_unread(session, prompt.as_deref(), logged);
                continue;
            }
            let rx = self.unread_steer_runs_next(
                session,
                prompt,
                child.await_response(id.clone()).await,
            );
            if let Some(g) = handoff.as_ref().and_then(|h| h.steer_gen(idx)) {
                handoff_steers.push((g, rx));
            } else if own_rx.is_some() {
                std_steers.push(rx);
            }
        }
        if let Some(msg) = logged_answer {
            return RecoveredTurnWait::Logged(msg);
        }
        if let Some(plan) = handoff {
            return RecoveredTurnWait::Handoff {
                own: plan.own_gen.zip(own_rx),
                steers: handoff_steers,
                guard: RecoveredHandoffGuard::new(session.id.clone(), turn_id.to_owned()),
            };
        }
        RecoveredTurnWait::Standard { own: own_rx, steers: std_steers }
    }
}

/// Waits for a recovered handoff-steering turn (`RecoveredTurnWait::Handoff`), honoring early
/// `end_turn` handoffs to both recovered and post-adoption steers until the final live prompt
/// settles, graceful shutdown hands off the session, or `ended` forces the turn closed.
pub(in crate::hub) async fn await_recovered_handoff(
    hub: &Hub,
    session: &Session,
    turn_id: &str,
    own: Option<(u64, AnswerRx)>,
    steers: Vec<(u64, AnswerRx)>,
    mut guard: RecoveredHandoffGuard,
    mut ended: tokio::sync::watch::Receiver<Option<(String, Value)>>,
) -> Result<Value, RpcError> {
    use futures::StreamExt;
    // Ownership of cleanup transfers to the per-generation `HandoffSlot`s and exit disarm below.
    guard.disarm();
    let mut pending: futures::stream::FuturesUnordered<_> = own
        .into_iter()
        .chain(steers)
        .map(|(g, rx)| {
            let slot = HandoffSlot::recovered(session, turn_id, g);
            async move {
                let res = rx
                    .await
                    .unwrap_or_else(|_| Err(RpcError::internal("agent response channel dropped")));
                (slot, res)
            }
        })
        .collect();
    let finish_disarmed = |result: Result<Value, RpcError>| {
        // Clear any remaining HANDOFFS state before dropping remaining `pending` slots so their
        // `Drop` impls cannot publish a stale `end_turn` fallback onto `session.steer_end`.
        disarm_turn_handoff(&session.id, turn_id);
        result
    };
    loop {
        if let Some((turn, answer)) = ended.borrow_and_update().clone()
            && turn == turn_id
        {
            return finish_disarmed(Ok(answer));
        }
        tokio::select! {
            Some((slot, res)) = pending.next(), if !pending.is_empty() => {
                // During graceful daemon handoff, never convert a cancelled waiter into a fallback
                // `Ok(end_turn)` (which would bypass `finish_turn`'s `result.is_err() && hands_off`
                // guard and prematurely close the turn before the store seals).
                if hub.hands_off(session) {
                    return finish_disarmed(Err(RpcError::internal("daemon handoff")));
                }
                match slot.finish(&res) {
                    HandoffOutcome::WaitForNewer => {}
                    HandoffOutcome::PublishFinal(value) => {
                        session.steer_end.send_replace(Some((turn_id.to_owned(), value.clone())));
                        return finish_disarmed(Ok(value));
                    }
                    HandoffOutcome::PublishFallback(fallback) => {
                        session
                            .steer_end
                            .send_replace(Some((turn_id.to_owned(), fallback.clone())));
                        return finish_disarmed(Ok(fallback));
                    }
                    HandoffOutcome::Normal => {
                        if res.is_err() && handoff_has_live(&session.id, turn_id) {
                            // Another prompt/steer in this turn is still live (or buffered in
                            // `pending`): do not let an individual steer error abort it.
                            continue;
                        }
                        if let Ok(value) = &res && !ends_turn(value) {
                            if !pending.is_empty() || handoff_has_live(&session.id, turn_id) {
                                continue;
                            }
                            let settled =
                                take_handoff_fallback(&session.id, turn_id).unwrap_or_else(|| value.clone());
                            session
                                .steer_end
                                .send_replace(Some((turn_id.to_owned(), settled.clone())));
                            return finish_disarmed(Ok(settled));
                        }
                        if let Ok(value) = &res {
                            session
                                .steer_end
                                .send_replace(Some((turn_id.to_owned(), value.clone())));
                        }
                        return finish_disarmed(res);
                    }
                }
            }
            changed = ended.changed() => {
                if changed.is_err() {
                    return finish_disarmed(Err(RpcError::internal("turn settlement channel closed")));
                }
            }
        }
    }
}
