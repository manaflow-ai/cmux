//! Prompt-to-steer handoff tracking for agents that resolve an earlier `session/prompt`
//! immediately with `end_turn` when a mid-turn steer arrives (`agy acp`,
//! [`super::answers_earlier_prompt_early`]).

use super::*;

const NO_HANDOFF_SEQ: u64 = u64::MAX;

pub(super) enum HandoffOutcome {
    Normal,
    WaitForNewer,
    PublishFinal(Value),
    PublishFallback(Value),
}

/// One turn's prompt-to-steer handoffs on an agent that answers the earlier prompt at once
/// ([`answers_earlier_prompt_early`]): the turn, the next prompt's number, the prompts not
/// answered yet, and the earlier prompt's `end_turn` kept for a turn that fails after it.
#[derive(Default)]
struct HandoffSteer {
    turn_id: String,
    next_gen: u64,
    live: std::collections::BTreeSet<u64>,
    /// Prompts entered for this turn whose inbound ACP response has not yet passed `tap`,
    /// mapping generation to the steer's `promptId` (`None` for the turn's opening prompt).
    tap_live: std::collections::BTreeMap<u64, Option<String>>,
    /// Steer `promptId`s already announced with `steer_read` on a handoff.
    read_emitted: std::collections::HashSet<String>,
    fallback: Option<Value>,
    handed_off: bool,
}

/// Each chat's handoffs, by its acpmux session id, kept beside the chat's `Session` (only agy
/// chats ever hold one) and let go once no prompt of the turn waits and nothing is kept.
static HANDOFFS: std::sync::LazyLock<
    std::sync::Mutex<std::collections::HashMap<String, HandoffSteer>>,
> = std::sync::LazyLock::new(Default::default);

fn handoffs() -> std::sync::MutexGuard<'static, std::collections::HashMap<String, HandoffSteer>> {
    HANDOFFS.lock().unwrap_or_else(std::sync::PoisonError::into_inner)
}

/// A guard for the opening prompt cannot follow a later AGY
/// handoff, even though both prompts share the same mux turn id.
pub(in crate::hub) fn handed_over(session: &Session, turn: &str) -> bool {
    handoffs()
        .get(&session.id)
        .is_some_and(|h| h.turn_id == turn && (h.next_gen > 1 || !h.live.contains(&0)))
}

/// Lets go of chat `id`'s handoffs once no prompt waits and nothing is kept.
fn release_idle(all: &mut std::collections::HashMap<String, HandoffSteer>, id: &str) {
    if all.get(id).is_some_and(|h| h.live.is_empty() && h.fallback.is_none()) {
        all.remove(id);
    }
}

/// Suppresses fallback publication during daemon shutdown handoff while keeping live steer
/// generations visible until the host is detached (`shutdown.rs`).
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

pub(in crate::hub) struct HandoffSlot {
    session_id: String,
    ended: tokio::sync::watch::Sender<Option<(String, Value)>>,
    turn_id: String,
    seq: std::sync::atomic::AtomicU64,
    previous: std::sync::OnceLock<Option<String>>,
}

impl HandoffSlot {
    pub(in crate::hub) fn new(session: &Session, turn_id: &str) -> Self {
        Self {
            session_id: session.id.clone(),
            ended: session.steer_end.clone(),
            turn_id: turn_id.to_owned(),
            seq: std::sync::atomic::AtomicU64::new(NO_HANDOFF_SEQ),
            previous: std::sync::OnceLock::new(),
        }
    }

    pub(in crate::hub) fn enter(&self, steer: bool, prompt_id: Option<String>) {
        self.previous.get_or_init(|| self.ended.borrow().as_ref().map(|(id, _)| id.clone()));
        let mut all = handoffs();
        let g = if !steer {
            let h = all.entry(self.session_id.clone()).or_default();
            h.turn_id.clear();
            h.turn_id.push_str(&self.turn_id);
            h.next_gen = 1;
            h.live.clear();
            h.live.insert(0);
            h.tap_live.clear();
            h.tap_live.insert(0, None);
            h.read_emitted.clear();
            h.fallback = None;
            h.handed_off = false;
            0
        } else if let Some(h) = all.get_mut(&self.session_id)
            && h.turn_id == self.turn_id
        {
            let g = h.next_gen;
            h.next_gen = g.saturating_add(1);
            h.live.insert(g);
            h.tap_live.insert(g, prompt_id);
            g
        } else {
            return;
        };
        self.seq.store(g, std::sync::atomic::Ordering::SeqCst);
    }

    /// A forced Stop can wake both requests together. Dropping the newer one must
    /// never replace that Stop with the earlier prompt's provisional end_turn.
    pub(super) fn publish(&self, value: Value) {
        let Some(previous) = self.previous.get() else { return };
        self.ended.send_if_modified(|current| {
            // Compare and publish together. Even a stale callback from an
            // older turn cannot replace a new turn's Stop.
            if current
                .as_ref()
                .is_some_and(|(turn, _)| turn == &self.turn_id || previous.as_ref() != Some(turn))
            {
                return false;
            }
            *current = Some((self.turn_id.to_owned(), value));
            true
        });
    }

    pub(super) fn finish(&self, answer: &Result<Value, RpcError>) -> HandoffOutcome {
        let g = self.seq.swap(NO_HANDOFF_SEQ, std::sync::atomic::Ordering::SeqCst);
        if g == NO_HANDOFF_SEQ {
            return HandoffOutcome::Normal;
        }
        let mut all = handoffs();
        let Some(h) = all.get_mut(&self.session_id).filter(|h| h.turn_id == self.turn_id) else {
            return HandoffOutcome::Normal;
        };
        h.live.remove(&g);
        h.tap_live.remove(&g);
        let has_newer = h.live.iter().any(|&other| other > g);
        let outcome = if has_newer
            && let Ok(value) = answer
            && value.get("stopReason").and_then(Value::as_str) == Some("end_turn")
        {
            h.fallback = Some(value.clone());
            HandoffOutcome::WaitForNewer
        } else if !has_newer && h.live.is_empty() {
            if let Ok(value) = answer
                && ends_turn(value)
                && h.fallback.take().is_some()
            {
                HandoffOutcome::PublishFinal(value.clone())
            } else if answer.is_err()
                && let Some(fallback) = h.fallback.take()
            {
                HandoffOutcome::PublishFallback(fallback)
            } else {
                HandoffOutcome::Normal
            }
        } else {
            HandoffOutcome::Normal
        };
        release_idle(&mut all, &self.session_id);
        outcome
    }
}

impl Drop for HandoffSlot {
    fn drop(&mut self) {
        let g = self.seq.swap(NO_HANDOFF_SEQ, std::sync::atomic::Ordering::SeqCst);
        if g == NO_HANDOFF_SEQ {
            return;
        }
        let fallback = {
            let mut all = handoffs();
            let Some(h) = all.get_mut(&self.session_id).filter(|h| h.turn_id == self.turn_id)
            else {
                return;
            };
            h.live.remove(&g);
            h.tap_live.remove(&g);
            let fallback =
                if !h.handed_off && h.live.is_empty() { h.fallback.take() } else { None };
            release_idle(&mut all, &self.session_id);
            fallback
        };
        if let Some(fallback) = fallback {
            self.publish(fallback);
        }
    }
}

/// Replay handoffs in wire order before the restored turn accepts a new
/// steer. An earlier end_turn is provisional while a later prompt runs.
/// Each adopted steer carries its recorded `promptId` and whether its response
/// was already logged before restart so `tap_live` tracks only unanswered
/// requests that will still arrive through `tap.rs`.
pub(in crate::hub) fn adopt_handoffs(
    session: &Session,
    turn_id: &str,
    prompt_logged: bool,
    steers: &[(Option<String>, bool)],
) -> Vec<HandoffSlot> {
    let slots: Vec<HandoffSlot> = std::iter::once(None)
        .chain(steers.iter().map(|(prompt_id, _)| prompt_id.clone()))
        .enumerate()
        .map(|(index, prompt_id)| {
            let slot = HandoffSlot::new(session, turn_id);
            slot.enter(index != 0, prompt_id);
            slot
        })
        .collect();
    if prompt_logged || steers.iter().any(|(_, logged)| *logged) {
        let mut all = handoffs();
        if let Some(h) = all.get_mut(&session.id).filter(|h| h.turn_id == turn_id) {
            if prompt_logged {
                h.tap_live.remove(&0);
            }
            for (index, (_, logged)) in steers.iter().enumerate() {
                if *logged {
                    h.tap_live.remove(&((index as u64) + 1));
                }
            }
        }
    }
    slots
}

type PromptAnswer = tokio::sync::oneshot::Receiver<Result<Value, RpcError>>;

pub(in crate::hub) async fn adopted_handoff_answer(
    slots: Vec<HandoffSlot>,
    own: PromptAnswer,
    steers: Vec<PromptAnswer>,
) -> Result<Value, RpcError> {
    use futures::StreamExt;
    let mut pending = slots
        .into_iter()
        .zip(std::iter::once(own).chain(steers))
        .enumerate()
        .map(|(index, (slot, response))| async move {
            let result = response
                .await
                .unwrap_or_else(|_| Err(RpcError::internal("agent response channel dropped")));
            (index, slot, result)
        })
        .collect::<futures::stream::FuturesUnordered<_>>();
    while let Some((index, slot, result)) = pending.next().await {
        match slot.finish(&result) {
            HandoffOutcome::WaitForNewer => continue,
            HandoffOutcome::PublishFinal(value) | HandoffOutcome::PublishFallback(value) => {
                return Ok(value);
            }
            HandoffOutcome::Normal if index == 0 || result.as_ref().is_ok_and(ends_turn) => {
                return result;
            }
            HandoffOutcome::Normal => {}
        }
    }
    // A new live steer took over while these replies were in flight. Its
    // final answer (or a forced Stop) is published on session.steer_end.
    std::future::pending().await
}

impl Hub {
    /// Called synchronously from `tap.rs` when an inbound ACP response arrives, before the next
    /// stdout line (`agent_message_chunk`) is parsed. On an agent that resolves the earlier prompt
    /// `end_turn` immediately on steer handoff (`answers_earlier_prompt_early`, i.e. `agy acp`),
    /// cuts the open reply segment and emits `steer_read` for the handed-off steer(s) so chunks
    /// answering the steer start a new assistant bubble below the steer instead of gluing onto
    /// the pre-steer bubble and reordering the steer above it at turn end.
    pub(in crate::hub) fn on_steer_handoff_response(&self, session: &Arc<Session>, result: &Value) {
        let Some(stop_reason) = result.get("stopReason").and_then(Value::as_str) else {
            return;
        };
        let handoff = {
            let mut all = handoffs();
            let Some(h) = all.get_mut(&session.id) else {
                return;
            };
            let Some((earliest, _)) = h.tap_live.pop_first() else {
                return;
            };
            let Some((&next_gen, next_pid)) = h.tap_live.first_key_value() else {
                return;
            };
            if stop_reason != "end_turn" || next_gen <= earliest {
                return;
            }
            let newly_read =
                next_pid.as_ref().filter(|pid| h.read_emitted.insert((*pid).clone())).cloned();
            Some((h.turn_id.clone(), newly_read))
        };
        if let Some((turn_id, newly_read)) = handoff {
            let emit_now = {
                let mut st =
                    session.stream.lock().unwrap_or_else(std::sync::PoisonError::into_inner);
                if st.is_reply_streaming_actively() {
                    // `agy acp` resolves the earlier prompt `end_turn` immediately on RPC handoff
                    // even while Gemini is still mid-sentence streaming text. Keep `reply_segment`
                    // intact so the rest of the sentence stays in one bubble, and defer `steer_read`
                    // until `cuts_reply` or a step-boundary `usage_update` ends the streaming reply.
                    if let Some(prompt_id) = newly_read {
                        st.deferred_handoff_steer_reads.push((turn_id.clone(), prompt_id));
                    }
                    None
                } else {
                    st.reply_segment = None;
                    st.reply_streaming_active = false;
                    st.last_reply_chunk_at = None;
                    st.open_message = None;
                    newly_read
                }
            };
            if let Some(prompt_id) = emit_now {
                let msg = json!({"promptId": prompt_id, "turnId": turn_id});
                self.append(session, "mux", "steer_read", msg);
            }
        }
    }
}
