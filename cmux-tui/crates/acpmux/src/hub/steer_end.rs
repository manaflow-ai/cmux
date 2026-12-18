//! The answer of a turn that took steers (E19, 2026-10-09).
//!
//! codex-acp folds a steered `session/prompt` into the running turn and, at
//! the turn's end, answers only the last prompt it got: the turn's own
//! prompt and the earlier steers never get an answer, so their callers (the
//! Chief's turn) waited forever. A steer whose answer ends the turn (any
//! stop reason but Claude Code's `steered`, which it gives when it read the
//! steer and the turn runs on) answers every other prompt of that turn with
//! the same answer. Claude Code's steers are answered `steered` and change
//! nothing here.
//!
//! Also the steer itself (`Hub::steer_turn`): a prompt sent into a running turn.

#[path = "antigravity_steer.rs"]
pub(in crate::hub) mod antigravity_steer;

use super::*;

/// The ACP agents (by `initialize`'s `agentInfo.name`) that steer a running turn when another
/// `session/prompt` arrives but do not say so with `_meta.steering.supported`. One list for every
/// harness, so a mid-turn message reaches the running turn wherever the agent can take it (Leo,
/// 2026-12-16: "we need them for ALL agents honestly"). Each was checked live with a prompt sent
/// five seconds into a turn running `sleep 8` (2026-12-16):
///
/// - `agy acp` ("Antigravity ACP Server" 1.5.32): resolves the earlier prompt at once with
///   `end_turn`, keeps the running tools and subagents, reads the new prompt in the same turn and
///   answers it when the combined turn ends.
/// - `opencode acp` ("OpenCode" 1.19.6): stores the new prompt, reads it at the running turn's
///   next step and answers both prompts with the same `end_turn` when the turn ends.
///
/// Not here: Claude Code (acpmux's own adapter says `steering.supported`), codex-acp (says it
/// too), and Gemini CLI ("gemini-cli"), whose ACP server aborts the running prompt when a new one
/// arrives, so a message sent mid-turn waits in acpmux's queue for the next turn.
const STEERS_UNADVERTISED: [&str; 2] = ["Antigravity ACP Server", "OpenCode"];

/// Whether the agent of `agentInfo` `info` steers without saying so ([`STEERS_UNADVERTISED`]).
pub(super) fn steers_unadvertised(info: Option<&Value>) -> bool {
    info.and_then(|i| i.get("name"))
        .and_then(Value::as_str)
        .is_some_and(|name| STEERS_UNADVERTISED.contains(&name))
}

/// Whether the agent of `agentInfo` `info` answers a turn's earlier prompt `end_turn` as soon as a
/// steer arrives while the turn runs on (`agy acp`): that answer is a handoff, not the turn's end
/// (`HandoffSlot`). OpenCode and codex-acp answer every prompt when the turn really ends.
fn answers_earlier_prompt_early(info: Option<&Value>) -> bool {
    info.and_then(|i| i.get("name")).and_then(Value::as_str) == Some("Antigravity ACP Server")
}

/// Whether an ACP `initialize` result's agent steers mid-turn: it says so with
/// `_meta.steering.supported`, or is one of [`STEERS_UNADVERTISED`].
pub(super) fn init_supports_steering(init: &Value) -> bool {
    init.pointer("/_meta/steering/supported").and_then(Value::as_bool).unwrap_or(false)
        || steers_unadvertised(init.get("agentInfo"))
}

const NO_HANDOFF_SEQ: u64 = u64::MAX;

enum HandoffOutcome {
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
    fallback: Option<Value>,
}

/// Each chat's handoffs, by its acpmux session id, kept beside the chat's `Session` (only agy
/// chats ever hold one) and let go once no prompt of the turn waits and nothing is kept.
static HANDOFFS: std::sync::LazyLock<
    std::sync::Mutex<std::collections::HashMap<String, HandoffSteer>>,
> = std::sync::LazyLock::new(Default::default);

fn handoffs() -> std::sync::MutexGuard<'static, std::collections::HashMap<String, HandoffSteer>> {
    HANDOFFS.lock().unwrap_or_else(std::sync::PoisonError::into_inner)
}

/// Lets go of chat `id`'s handoffs once no prompt waits and nothing is kept.
fn release_idle(all: &mut std::collections::HashMap<String, HandoffSteer>, id: &str) {
    if all.get(id).is_some_and(|h| h.live.is_empty() && h.fallback.is_none()) {
        all.remove(id);
    }
}

fn finish_handoff(
    session_id: &str,
    turn_id: &str,
    g: u64,
    answer: &Result<Value, RpcError>,
) -> HandoffOutcome {
    if g == NO_HANDOFF_SEQ {
        return HandoffOutcome::Normal;
    }
    let mut all = handoffs();
    let Some(h) = all.get_mut(session_id).filter(|h| h.turn_id == turn_id) else {
        return HandoffOutcome::Normal;
    };
    h.live.remove(&g);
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
    release_idle(&mut all, session_id);
    outcome
}

fn drop_handoff(session: &Session, turn_id: &str, g: u64) {
    if g == NO_HANDOFF_SEQ {
        return;
    }
    let fallback = {
        let mut all = handoffs();
        let Some(h) = all.get_mut(&session.id).filter(|h| h.turn_id == turn_id) else {
            return;
        };
        h.live.remove(&g);
        let fallback = if h.live.is_empty() { h.fallback.take() } else { None };
        release_idle(&mut all, &session.id);
        fallback
    };
    if let Some(fallback) = fallback {
        session.steer_end.send_replace(Some((turn_id.to_owned(), fallback)));
    }
}

struct HandoffSlot<'a> {
    session: &'a Session,
    turn_id: &'a str,
    seq: std::sync::atomic::AtomicU64,
}

impl<'a> HandoffSlot<'a> {
    fn new(session: &'a Session, turn_id: &'a str) -> Self {
        Self { session, turn_id, seq: std::sync::atomic::AtomicU64::new(NO_HANDOFF_SEQ) }
    }

    fn enter(&self, steer: bool) {
        let mut all = handoffs();
        let g = if !steer {
            let h = all.entry(self.session.id.clone()).or_default();
            h.turn_id.clear();
            h.turn_id.push_str(self.turn_id);
            h.next_gen = 1;
            h.live.clear();
            h.live.insert(0);
            h.fallback = None;
            0
        } else if let Some(h) = all.get_mut(&self.session.id)
            && h.turn_id == self.turn_id
        {
            let g = h.next_gen;
            h.next_gen = g.saturating_add(1);
            h.live.insert(g);
            g
        } else {
            return;
        };
        self.seq.store(g, std::sync::atomic::Ordering::SeqCst);
    }

    fn finish(&self, answer: &Result<Value, RpcError>) -> HandoffOutcome {
        let g = self.seq.swap(NO_HANDOFF_SEQ, std::sync::atomic::Ordering::SeqCst);
        finish_handoff(&self.session.id, self.turn_id, g, answer)
    }

    /// Transfers ownership of this live slot to an [`OwnedHandoffSlot`] so a withdrawn Antigravity
    /// steer can detach its open `session/prompt` request without closing the running turn early.
    fn into_owned(&self, session: Arc<Session>, turn_id: String) -> OwnedHandoffSlot {
        let g = self.seq.swap(NO_HANDOFF_SEQ, std::sync::atomic::Ordering::SeqCst);
        OwnedHandoffSlot { session, turn_id, seq: std::sync::atomic::AtomicU64::new(g) }
    }
}

impl Drop for HandoffSlot<'_> {
    fn drop(&mut self) {
        let g = self.seq.swap(NO_HANDOFF_SEQ, std::sync::atomic::Ordering::SeqCst);
        drop_handoff(self.session, self.turn_id, g);
    }
}

struct OwnedHandoffSlot {
    session: Arc<Session>,
    turn_id: String,
    seq: std::sync::atomic::AtomicU64,
}

impl OwnedHandoffSlot {
    fn finish(&self, answer: &Result<Value, RpcError>) -> HandoffOutcome {
        let g = self.seq.swap(NO_HANDOFF_SEQ, std::sync::atomic::Ordering::SeqCst);
        finish_handoff(&self.session.id, &self.turn_id, g, answer)
    }

    /// Disarms the slot when the turn was already settled externally (e.g. Stop), without
    /// publishing a stale `end_turn` fallback over `cancelled`.
    fn disarm(&self) {
        let g = self.seq.swap(NO_HANDOFF_SEQ, std::sync::atomic::Ordering::SeqCst);
        if g == NO_HANDOFF_SEQ {
            return;
        }
        let mut all = handoffs();
        if let Some(h) = all.get_mut(&self.session.id).filter(|h| h.turn_id == self.turn_id) {
            h.live.remove(&g);
            if h.live.is_empty() {
                h.fallback = None;
            }
            release_idle(&mut all, &self.session.id);
        }
    }
}

impl Drop for OwnedHandoffSlot {
    fn drop(&mut self) {
        let g = self.seq.swap(NO_HANDOFF_SEQ, std::sync::atomic::Ordering::SeqCst);
        drop_handoff(&self.session, &self.turn_id, g);
    }
}

/// Keeps a withdrawn Antigravity steer's open ACP `session/prompt` request alive until the
/// underlying turn ends (or a newer steer takes over, or Stop settles the turn), publishing the
/// turn's final answer to `session.steer_end` so the base prompt closes cleanly.
fn spawn_detached_handoff(
    session: Arc<Session>,
    turn_id: String,
    mut pending: crate::agent::PendingRequest,
    slot: OwnedHandoffSlot,
) {
    tokio::spawn(async move {
        let mut ended = session.steer_end.subscribe();
        let settles = |turn: &str| turn == turn_id || Hub::succeeds(&session, &turn_id, turn);
        loop {
            tokio::select! {
                answer = pending.recv() => {
                    match slot.finish(&answer) {
                        HandoffOutcome::PublishFinal(value) => {
                            session.steer_end.send_replace(Some((turn_id, value)));
                        }
                        HandoffOutcome::PublishFallback(fallback) => {
                            session.steer_end.send_replace(Some((turn_id, fallback)));
                        }
                        HandoffOutcome::Normal => {
                            if let Ok(value) = answer && ends_turn(&value) {
                                session.steer_end.send_replace(Some((turn_id, value)));
                            }
                        }
                        HandoffOutcome::WaitForNewer => {}
                    }
                    return;
                }
                changed = ended.changed() => {
                    if changed.is_err() {
                        slot.disarm();
                        return;
                    }
                    if let Some((turn, _)) = ended.borrow_and_update().clone()
                        && settles(&turn)
                    {
                        slot.disarm();
                        return;
                    }
                }
            }
        }
    });
}

/// Whether an agent's answer to a steer says that the turn ended.
fn ends_turn(answer: &Value) -> bool {
    answer.get("stopReason").and_then(Value::as_str).is_some_and(|reason| reason != "steered")
}

/// The refusal [`agent_prompt_hook`] gives a steer a Stop ended the turn of before the agent
/// read it (its `data.answer` is the turn's answer).
const STEER_STOPPED_UNREAD: &str = "steer: the turn was stopped before the agent read it";

/// Whether `answer` is the end acpmux gave a turn whose agent never answered its Stop
/// (`cancel.rs` `forced_answer`).
fn forced(answer: &Value) -> bool {
    answer.pointer("/_meta/acpmux/cancelForced") == Some(&Value::Bool(true))
}

/// `sent`: the steer was written to the agent (it may hold it unread, or have read it).
fn stopped_unread(answer: Value, sent: bool) -> RpcError {
    RpcError::invalid_params(STEER_STOPPED_UNREAD)
        .with_data(json!({"reason": "stopped_unread", "answer": answer, "sent": sent}))
}

/// The turn's answer, and whether the steer was written, if `answer` is [`stopped_unread`]'s
/// refusal.
fn stopped_unread_answer(answer: &Result<Value, RpcError>) -> Option<(Value, bool)> {
    match answer {
        Err(e) if e.message.starts_with(STEER_STOPPED_UNREAD) => {
            let data = e.data.as_ref();
            let turn = data.and_then(|d| d.get("answer")).cloned().unwrap_or(Value::Null);
            Some((turn, data.and_then(|d| d.get("sent")) != Some(&Value::Bool(false))))
        }
        _ => None,
    }
}

/// The refusal of another agent's steer a Stop kept out of the turn it stops: it goes in as a
/// turn of its own instead, with no backoff (`inbox.rs` `notice_done`).
pub(super) fn stopped_steer_refused() -> RpcError {
    RpcError::invalid_params(crate::claude_stdio::STEER_NO_TURN)
        .with_data(json!({"reason": "stopped"}))
}

/// Whether `result` is [`stopped_steer_refused`]'s refusal.
pub(super) fn is_stopped_steer_refused(result: &Result<Value, RpcError>) -> bool {
    matches!(result, Err(e) if e.data.as_ref().and_then(|d| d.get("reason")) == Some(&json!("stopped"))
        && e.message.starts_with(crate::claude_stdio::STEER_NO_TURN))
}

/// The agent's `session/prompt` for a prompt of turn `turn_id` (its own, or
/// a `steer` into it): the agent's answer, or the answer of a steer that
/// ended this turn first. With `confirm_written`, `on_sent` requires the harness writer
/// receipt; otherwise it runs when the transport accepts the prompt. Before its answer is awaited, the first-message title path uses this gap so a harness title update can
/// win without waiting for the whole turn, and a family message lets go of its gate there
/// (`full_access_bound.rs` `family_gate`). A `bound` steer goes only into turn `turn_id`: checked
/// while it holds the input handoff, which no other prompt is written past, so no later turn's
/// prompt can come between the check and its write (the turn cap's notice, `turn_cap.rs`).
struct SteerWithdraw<'a> {
    session: Arc<Session>,
    rx: antigravity_steer::WithdrawRx,
    ack: &'a std::sync::Mutex<Option<tokio::sync::oneshot::Sender<()>>>,
}

#[allow(clippy::too_many_arguments)]
pub(super) async fn agent_prompt_hook<F: FnOnce()>(
    session: &Session,
    child: &ChildAgent,
    params: Value,
    turn_id: &str,
    steer: bool,
    bound: bool,
    fence: Option<&crate::agent::Fence>,
    confirm_written: bool,
    held: Option<&(dyn Fn() -> bool + Send + Sync)>,
    on_sent: F,
) -> Result<Value, RpcError> {
    agent_prompt_hook_inner(
        session,
        child,
        params,
        turn_id,
        steer,
        bound,
        fence,
        confirm_written,
        held,
        None,
        on_sent,
    )
    .await
}

#[allow(clippy::too_many_arguments)]
async fn agent_prompt_hook_inner<F: FnOnce()>(
    session: &Session,
    child: &ChildAgent,
    mut params: Value,
    turn_id: &str,
    steer: bool,
    bound: bool,
    fence: Option<&crate::agent::Fence>,
    confirm_written: bool,
    held: Option<&(dyn Fn() -> bool + Send + Sync)>,
    mut withdraw: Option<SteerWithdraw<'_>>,
    on_sent: F,
) -> Result<Value, RpcError> {
    let mut ended = session.steer_end.subscribe();
    let handoff_steer = child.translator.is_none()
        && session.read_meta(|m| answers_earlier_prompt_early(m.agent_info.as_ref()));
    let handoff_slot = HandoffSlot::new(session, turn_id);
    // Before transport handoff, an ordinary completion belongs only to prompts the old
    // turn actually received. An unsent steer must take the existing no-turn fallback.
    // Once delivery begins it may already have reached a translator, so do not retry it.
    let delivery_started = std::sync::atomic::AtomicBool::new(false);
    // A steer may be read in a turn its agent ran on into after `turn_id` ended
    // (`carried_turn.rs`): that turn's forced end settles it too.
    let settles = |turn: &str| turn == turn_id || (steer && Hub::succeeds(session, turn_id, turn));
    // The answer is a settlement acpmux published already, not the agent's: never published
    // again, under this prompt's turn (a carried turn's forced end, review 5 of #27536).
    let published = std::sync::atomic::AtomicBool::new(false);
    let settled = |answer: Value| {
        let sent = delivery_started.load(std::sync::atomic::Ordering::SeqCst);
        if steer && !sent && answer.get("stopReason").and_then(|v| v.as_str()) != Some("cancelled")
        {
            Err(RpcError::invalid_params(crate::claude_stdio::STEER_NO_TURN))
        } else if steer && (!sent || forced(&answer)) {
            // A Stop ended the turn before the agent answered this steer: never written, or
            // written and the agent, which answers a steer as it reads it, never did
            // (`steer_turn` decides what becomes of it).
            Err(stopped_unread(answer, sent))
        } else {
            Ok(answer)
        }
    };
    // A turn acpmux ended already (a Stop the agent never answered, `cancel.rs`) gets no prompt.
    if !steer
        && let Some((turn, answer)) = ended.borrow_and_update().clone()
        && turn == turn_id
    {
        return Ok(answer);
    }
    // A session-wide cancel has no turn id. Keep the next prompt behind the current prompt's
    // handoff so a delayed Stop cannot overtake it (or be overtaken by it) at the child writer.
    // The guard is released by `on_sent`, once `write_fenced` has handed the frame to the child;
    // it is also dropped if the request is cut before it is written.
    enum EitherAnswer {
        Done(Value),
        Pending(crate::agent::PendingRequest),
    }
    let has_withdraw = withdraw.is_some();
    let request = async {
        let input_handoff = session.input_handoff.clone().lock_owned().await;
        // The turn can settle while this prompt waits behind a Stop's handoff.
        if let Some((turn, answer)) = session.steer_end.borrow().clone()
            && settles(&turn)
        {
            published.store(true, std::sync::atomic::Ordering::SeqCst);
            return settled(answer).map(EitherAnswer::Done);
        }
        if bound && session.turn().is_none_or(|t| t.turn_id != turn_id) {
            return Err(RpcError::invalid_params(crate::claude_stdio::STEER_NO_TURN));
        }
        // A steer that may not go in now (an inbox notice behind a waiting prompt or past the
        // turn's cap, `inbox.rs`), checked while it holds the handoff no prompt is written past.
        if held.is_some_and(|held| held()) {
            return Err(RpcError::invalid_params(crate::claude_stdio::STEER_NO_TURN));
        }
        // The turn's own prompt, fenced by a Stop that took the handoff first and so told the
        // agent nothing (`cancel.rs`): never written. Otherwise it is written from here on.
        if !steer {
            let mut unwritten = session.unwritten_prompt.lock().unwrap_or_else(|e| e.into_inner());
            if let Some((turn, fenced)) = unwritten.as_ref()
                && turn == turn_id
            {
                if *fenced {
                    return Err(super::turns::stopped_before_prompt());
                }
                *unwritten = None;
                drop(unwritten);
                // The person's steer that queued while this turn was starting goes in now
                // (`queue.rs` `QueuedPrompt::steer_on_start`): it waits for the handoff this
                // prompt holds, so it reaches the agent after it.
                session.queue_moved.notify_waiters();
            }
        }
        delivery_started.store(true, std::sync::atomic::Ordering::SeqCst);
        if handoff_steer {
            handoff_slot.enter(steer);
        }
        // A turn acpmux ended on its own says why here, after the stop's text the harness wrote
        // as the person's (`cut_cause.rs`).
        super::cut_cause::add_note(session, &mut params);
        let callback = move || {
            // Tests only: the prompt is written and its `on_sent` has not run yet.
            #[cfg(test)]
            if let Some((arrived, release)) =
                session.sent_seam.lock().unwrap_or_else(|e| e.into_inner()).take()
            {
                let _ = arrived.send(());
                let _ = release.recv();
            }
            // What the written prompt records (the rules it carried, `turns.rs`) is recorded
            // before the handoff is let go: a fork, which takes the handoff for its copy and
            // cut (`fork.rs`), sees a written prompt with its record.
            on_sent();
            drop(input_handoff);
        };
        if handoff_steer && steer && has_withdraw && fence.is_none() && !confirm_written {
            return match child
                .start_request_with_hook(method::SESSION_PROMPT, params, callback)
                .await
            {
                Ok(pending) => Ok(EitherAnswer::Pending(pending)),
                Err(e) => Err(e),
            };
        }
        let res = if confirm_written {
            child.request_with_confirmed_hook(method::SESSION_PROMPT, params, fence, callback).await
        } else {
            child.request_with_hook(method::SESSION_PROMPT, params, fence, callback).await
        };
        res.map(EitherAnswer::Done)
    };
    let answer = {
        tokio::pin!(request);
        let started = loop {
            tokio::select! {
                res = &mut request => break res,
                changed = ended.changed() => {
                    if changed.is_err() {
                        break request.await;
                    }
                    let by_steer = ended.borrow_and_update().clone();
                    if let Some((turn, answer)) = by_steer
                        && settles(&turn)
                    {
                        return settled(answer);
                    }
                }
            }
        };
        match started {
            Ok(EitherAnswer::Done(v)) => Ok(v),
            Err(e) => Err(e),
            Ok(EitherAnswer::Pending(mut pending)) => loop {
                tokio::select! {
                    answer = pending.recv() => break answer,
                    Ok(ack_tx) = async {
                        match withdraw.as_mut() {
                            Some(w) => (&mut w.rx).await,
                            None => std::future::pending().await,
                        }
                    } => {
                        if let Some(w) = withdraw.take() {
                            spawn_detached_handoff(
                                w.session.clone(),
                                turn_id.to_owned(),
                                pending,
                                handoff_slot.into_owned(w.session, turn_id.to_owned()),
                            );
                            *w.ack.lock().unwrap_or_else(std::sync::PoisonError::into_inner) =
                                Some(ack_tx);
                        }
                        return Err(RpcError::internal(crate::claude_stdio::STEER_WITHDRAWN));
                    }
                    changed = ended.changed() => {
                        if changed.is_err() {
                            break pending.recv().await;
                        }
                        let by_steer = ended.borrow_and_update().clone();
                        if let Some((turn, answer)) = by_steer
                            && settles(&turn)
                        {
                            return settled(answer);
                        }
                    }
                }
            },
        }
    };
    match handoff_slot.finish(&answer) {
        HandoffOutcome::WaitForNewer => {
            // Antigravity (`agy acp`) answered this earlier prompt immediately to hand
            // the running turn to a newer mid-turn steer. Wait until that steer ends
            // the turn (or a Stop settles it, or this unread steer is withdrawn) instead
            // of closing the turn early.
            loop {
                if let Some((turn, final_answer)) = ended.borrow_and_update().clone()
                    && settles(&turn)
                {
                    return settled(final_answer);
                }
                tokio::select! {
                    changed = ended.changed() => {
                        if changed.is_err() {
                            return answer;
                        }
                    }
                    Ok(ack_tx) = async {
                        match withdraw.as_mut() {
                            Some(w) => (&mut w.rx).await,
                            None => std::future::pending().await,
                        }
                    } => {
                        if let Some(w) = withdraw.take() {
                            *w.ack.lock().unwrap_or_else(std::sync::PoisonError::into_inner) =
                                Some(ack_tx);
                        }
                        return Err(RpcError::internal(crate::claude_stdio::STEER_WITHDRAWN));
                    }
                }
            }
        }
        HandoffOutcome::PublishFinal(value) => {
            if !published.load(std::sync::atomic::Ordering::SeqCst) {
                session.steer_end.send_replace(Some((turn_id.to_owned(), value)));
            }
            answer
        }
        HandoffOutcome::PublishFallback(fallback) => {
            if !published.load(std::sync::atomic::Ordering::SeqCst) {
                session.steer_end.send_replace(Some((turn_id.to_owned(), fallback)));
            }
            answer
        }
        HandoffOutcome::Normal => {
            if steer
                && !published.load(std::sync::atomic::Ordering::SeqCst)
                && let Ok(value) = &answer
                && ends_turn(value)
            {
                session.steer_end.send_replace(Some((turn_id.to_owned(), value.clone())));
            }
            answer
        }
    }
}

impl Hub {
    /// Sends a prompt into the running turn `turn_id` of an agent that steers. The turn may end
    /// between the check and the agent: without `steer_only` the prompt then becomes the next one.
    pub(super) async fn steer_turn(
        self: &Arc<Self>,
        session: &Arc<Session>,
        blocks: Vec<Value>,
        client: &str,
        turn_id: &str,
        opts: PromptOptions,
        accept: &mut impl FnMut(Value),
    ) -> Result<Value, RpcError> {
        let (control, trust_gate) = (opts.control, opts.trust_gate);
        // A Stop from here on ends the turn this steer is for: it is not written (below).
        let cancels = session.cancels.load(std::sync::atomic::Ordering::SeqCst);
        let prompt_id = opts.prompt_id.unwrap_or_default();
        self.check_steer(session, control, opts.full_access_device.as_deref())?;
        if !super::turn_cap::notice_reaches(session, opts.provenance.as_ref(), turn_id) {
            return Err(RpcError::invalid_params(crate::claude_stdio::STEER_NO_TURN));
        }
        // A running turn has a live agent.
        let child = self.child_for(session).await?;
        // A family message is checked again here, as a dispatched one is, and the gate held
        // until it is written: it was checked before an MDM off push may have come
        // (`family_gate`).
        let family_gate = self.family_gate(session, opts.provenance.as_ref()).await?;
        // A goal's continuation whose goal moved on is refused here, past the last await before
        // the steer is recorded and accepted (`goal_tools.rs` `check_goal_mark`). A Send now of it
        // leaves no mark behind (`steer_now.step`).
        if let Err(e) = super::goal_tools::check_goal_mark(session, opts.provenance.as_ref()) {
            session
                .steer_now
                .lock()
                .unwrap_or_else(std::sync::PoisonError::into_inner)
                .step
                .remove(&prompt_id);
            return Err(e);
        }
        let agent_sid = session
            .meta()
            .agent_session_id
            .ok_or_else(|| RpcError::internal("no agent session"))?;
        let text = prompt_text(&blocks);
        // With what a run of it checks again, as a turn's prompt records it (`turns.rs`): a restart
        // that finds it unread runs it next under the same rules (`unread_steer.rs`).
        let mut msg = json!({"text": text, "steer": true, "client": client, "promptId": prompt_id, "turnId": turn_id,
                             "control": control.as_str(), "cloudMobile": opts.cloud_mobile, "trustGate": trust_gate,
                             "phoneAsApp": self.phone_record(control, opts.full_access_device.as_deref())});
        // Into this turn or nowhere: a restart that finds it unread does not run it next
        // (`unread_steer.rs`).
        if opts.steer_only {
            crate::no_panic::JsonExt::set(&mut msg, "steerOnly", json!(true));
        }
        let msg = crate::prompt_provenance::marked(msg, opts.provenance.as_ref());
        self.append_prompt(session, msg, &blocks, opts.display_parts.as_ref());
        let mut accepted = json!({"sessionId": session.id, "promptId": prompt_id, "turnId": turn_id, "queued": false, "state": "steered", "steer": true});
        // Steered in: the sender's prompts still queued under its key are replaced (`supersede.rs`).
        if let Some(key) = opts.supersede.as_deref() {
            let sender =
                super::digest::agent_sender(opts.provenance.as_ref(), opts.agent.as_deref());
            let gone = self.supersede_queued(session, key, sender.as_deref(), &prompt_id);
            super::queue::supersede::mark(&mut accepted, Some(&gone));
        }
        accept(accepted);
        let fallback = (!opts.steer_only).then(|| blocks.clone());
        // A person's steer tells the agent who sent it (`author::agent_label`), as a turn's
        // prompt does; the record above and the fallback keep their words alone.
        let labeled = match crate::author::agent_label(opts.provenance.as_ref()) {
            Some(label) if super::forum::slash_command(&blocks).is_none() => {
                std::iter::once(label).chain(blocks.iter().cloned()).collect()
            }
            _ => blocks.clone(),
        };
        let wire_blocks = super::turns::agent_blocks(self, session, &labeled).await?;
        // Stopped while its copies were made: written now, it would reach no turn, and its
        // fallback would start one after the Stop. Another agent's message goes on: it is kept
        // out of the stopping turn, or comes back if that turn ends before its agent read it
        // (below), and starts the next turn.
        let from_agent = super::inbox::is_notice(opts.provenance.as_ref())
            || (!opts.send_now
                && super::digest::agent_sender(opts.provenance.as_ref(), opts.agent.as_deref())
                    .is_some());
        if !from_agent && session.cancels.load(std::sync::atomic::Ordering::SeqCst) != cancels {
            return Err(super::turns::stopped_before_prompt());
        }
        let mut params = json!({"sessionId": agent_sid, "prompt": wire_blocks});
        // Its promptId names it to a withdraw (`queue_edit.rs` `withdraw`).
        if let Some(o) = params.as_object_mut() {
            o.insert(("_meta").to_string(), json!({"steer": true, "promptId": prompt_id}));
        }
        // Until the agent answers it, Send now can stop the agent's step for it
        // (`queue_edit.rs`); a queued prompt sent now stops it right away.
        // The person's own words: a stop of the agent's step for them is the person's
        // (`claude_stdio/steer_batch.rs` `STEP_STOPPED_NOTE`, only for an agent's or acpmux's
        // message).
        let persons_words =
            super::inbox::persons_prompt(opts.agent.as_deref(), opts.provenance.as_ref())
                && !crate::prompt_provenance::is_trigger(opts.provenance.as_ref());
        // The person's Send now on this queued prompt (`queue_edit.rs` marks it in `steer_now.step`).
        let clicked;
        let step_now = {
            let mut now =
                session.steer_now.lock().unwrap_or_else(std::sync::PoisonError::into_inner);
            let author = crate::author::of_provenance(opts.provenance.as_ref());
            now.waiting.insert(prompt_id.clone(), author.map(str::to_owned));
            if persons_words {
                now.persons.insert(prompt_id.clone());
            }
            // The turn it starts if its agent reads it after this one ended (`carried_turn.rs`).
            // A family message's continuation speaks for its sender (`turns.rs`).
            let from = opts
                .provenance
                .as_ref()
                .filter(|p| super::subsession_guard::is_family(Some(p)))
                .and_then(|p| p.get("from")?.as_str())
                .map(str::to_owned);
            let sent = super::carried_turn::SteerSent {
                client: client.to_owned(),
                text: text.clone(),
                line: super::prompt_line::prompt_line(&text, client, opts.provenance.as_ref()),
                control,
                needs_withdrawal: from_agent,
                continues: super::carried_turn::Continues {
                    from,
                    trust_gate,
                    reports: super::lane_reports::reports_only(opts.provenance.as_ref()),
                    trigger: crate::prompt_provenance::is_trigger(opts.provenance.as_ref()),
                    asked: opts.provenance.clone(),
                },
                // A Web steer's machine, or the phone served as the app (`Hub::turn_device`):
                // a turn it starts once read late holds to that phone's Full access.
                device: self.turn_device(control, opts.full_access_device.as_deref()),
            };
            now.sent.insert(prompt_id.clone(), sent);
            clicked = now.step.remove(&prompt_id);
            clicked || opts.steer_now
        };
        if step_now {
            if let Some(o) = params.get_mut("_meta").and_then(|m| m.as_object_mut()) {
                o.insert(("steerNow").to_string(), json!(true));
            }
            // The person's own words stop the step: no line after them may say no one asked
            // for the stop (`claude_stdio/steer_batch.rs` `STEP_STOPPED_NOTE`, only for an
            // agent's or acpmux's message sent now).
            if persons_words
                && let Some(meta) = params.get_mut("_meta").and_then(Value::as_object_mut)
            {
                meta.insert(crate::claude_stdio::PERSON_STEER_NOW.into(), json!(true));
            }
        }
        // Another session's plain message goes in with the other agents' messages waiting for
        // this step, as one message (claude_stdio `steer_batch.rs`). One read now goes alone at
        // once, and so do a family message (its gate holds until it is written), a slash command
        // (only a line's first words run one), one with uploaded files and an inbox digest (one
        // steer, `inbox_digest.rs`).
        let sender = super::digest::agent_sender(opts.provenance.as_ref(), opts.agent.as_deref());
        let (class, provenance) = (opts.class, opts.provenance.as_ref());
        super::prompt_sender::add_steer_sender(&mut params, sender.as_deref(), class, provenance);
        if let Some(from) = sender
            && !step_now
            && !super::subsession_guard::is_family_prompt(opts.provenance.as_ref())
            && super::forum::slash_command(&blocks).is_none()
            && !crate::prompt_uploads::any(&blocks)
            && !super::digest::inbox_digest::is_digest(opts.provenance.as_ref())
        {
            if let Some(o) = params.get_mut("_meta").and_then(|m| m.as_object_mut()) {
                o.insert(("batch").to_string(), json!({"from": from}));
            }
        } else if !step_now
            && super::inbox::persons_prompt(opts.agent.as_deref(), opts.provenance.as_ref())
            && !crate::prompt_provenance::is_trigger(opts.provenance.as_ref())
            && !super::subsession_guard::is_family_prompt(opts.provenance.as_ref())
            && super::forum::slash_command(&blocks).is_none()
            && !crate::prompt_uploads::any(&blocks)
        {
            // The person's plain steer goes in with their others waiting for this step, as one
            // message, so one message sent in pieces reads and carries as one (`steer_batch.rs`).
            // Keyed by its author: two people of a shared chat never share a line.
            let author = crate::author::of_provenance(opts.provenance.as_ref()).unwrap_or("");
            if let Some(meta) = params.get_mut("_meta").and_then(Value::as_object_mut) {
                meta.insert("batch".to_owned(), json!({"person": author}));
            }
        }
        // Counted in the turn before the agent can read it (`lane_reports.rs`).
        let count = self.lane_steer_in(session, opts.provenance.as_ref());
        let fence = family_gate.map(|hold| self.hold_until_written(session, hold));
        // A fence no writer took is cut (review 86 of #23322).
        let _unsent = crate::agent::CutOnDrop(fence.as_ref());
        // The turn cap's notice goes into the turn it names or nowhere (`turn_cap.rs`).
        let bound = super::turn_cap::is_notice(opts.provenance.as_ref());
        // An inbox notice (`inbox.rs`): only while no prompt waits and the turn is under its cap,
        // and in once the agent's writer took it.
        let inbox_notice = super::inbox::is_notice(opts.provenance.as_ref());
        // Another agent's steer, checked again as it is written: a chat that became a review box
        // since (a `review.` tag) takes it as a turn of its own after the review, and one where
        // the person's prompt waits behind the running turn now as one after it (`inbox.rs`).
        let agent_steer = !opts.send_now
            && super::digest::agent_sender(opts.provenance.as_ref(), opts.agent.as_deref())
                .is_some();
        // A digest its drain asked to steer still goes into the person's own turn (`turns.rs`
        // `persons_held`), but never ahead of the person's waiting prompt.
        let digest = super::digest::inbox_digest::is_digest(opts.provenance.as_ref());
        // A sub-session family message, and a report of the chat's own lane, still go into the
        // person's own turn (`turns.rs`).
        let family = super::subsession_guard::is_family_prompt(opts.provenance.as_ref())
            || self.own_lane_report(session, opts.provenance.as_ref());
        // Set when the person's waiting prompt is what held it, so a steer-only one says so.
        let prompt_held = std::sync::atomic::AtomicBool::new(false);
        // Another agent's message (an inbox notice too) never goes into a turn a Stop is ending:
        // its agent may never read it, and the forced end would answer it unread. It starts the
        // next turn instead (2026-11-02: a coordinator's message sent a second after Stop went
        // into the cancelling turn and was answered by its forced end; the chat sat idle).
        let agent_message = agent_steer || inbox_notice;
        let stop_held = std::sync::atomic::AtomicBool::new(false);
        let trigger = crate::prompt_provenance::is_trigger(opts.provenance.as_ref());
        let held = || {
            if agent_message && super::cancel::is_stopping(session, turn_id) {
                stop_held.store(true, std::sync::atomic::Ordering::SeqCst);
                true
            } else if trigger
                || session.turn().is_some_and(|t| t.trigger)
                || (agent_message && session.rate_hold.limited())
            {
                true
            } else if inbox_notice {
                super::inbox::notice_held(session)
            } else if agent_steer && super::inbox::review_box(session) {
                true
            } else if agent_steer && super::inbox::persons_prompt_waits(session) {
                prompt_held.store(true, std::sync::atomic::Ordering::SeqCst);
                true
            } else if agent_steer && !digest && !family && super::inbox::persons_turn(session) {
                // The person's own turn (`inbox.rs`): it goes in after it. A sub-session family
                // message still goes in (`turns.rs`).
                true
            } else {
                false
            }
        };
        // Register Antigravity steers so `queue_edit` `withdraw` can delete their unread
        // `CORTEX_STEP_STATUS_QUEUED` step and detach the open handoff request.
        let withdraw_ack = std::sync::Mutex::new(None);
        let agy_steer =
            (child.translator.is_none() && Self::may_stop_main_only(session)).then(|| {
                antigravity_steer::register(
                    &session.id,
                    &prompt_id,
                    prompt_text(&wire_blocks),
                    text.clone(),
                )
            });
        let (_agy_steer_guard, withdraw_target) = match agy_steer {
            Some((guard, rx)) => (
                Some(guard),
                Some(SteerWithdraw { session: session.clone(), rx, ack: &withdraw_ack }),
            ),
            None => (None, None),
        };
        // Told once the steer is handed to the agent: a held or refused one never is.
        let written = tokio::sync::Notify::new();
        let answer = agent_prompt_hook_inner(
            session,
            &child,
            params,
            turn_id,
            true,
            bound || inbox_notice,
            fence.as_ref(),
            inbox_notice,
            Some(&held as &(dyn Fn() -> bool + Send + Sync)),
            withdraw_target,
            || {
                written.notify_one();
                if inbox_notice {
                    self.inbox_prompt_written(session, &prompt_id);
                }
            },
        );
        // The person's message does not wait behind a long foreground call: once it is written,
        // the call goes to the background until the agent reads the message
        // (`auto_background.rs`). Sent now, it waits for none: a foreground subagent the step's
        // stop would end goes to the background at once.
        let answer = if clicked {
            self.answer_moving_work_now(session, &child, &written, answer).await
        } else if super::auto_background::persons_message(
            opts.provenance.as_ref(),
            opts.agent.as_deref(),
        ) {
            self.answer_moving_work(session, &child, &written, answer).await
        } else {
            answer.await
        };
        // A Stop ended the turn before its agent answered another agent's message. Never
        // written (it waited behind the Stop), it comes back and starts the next turn (module
        // docs of `cancel.rs`). Written, it comes back only once its agent confirms it dropped it
        // unread (Claude Code's `cancel_async_message`): an agent that answers steers only at
        // the turn's end (codex-acp), one whose line went in batched with others, or one that
        // does not answer may have read it, and a second copy would repeat its work.
        let stopped = stopped_unread_answer(&answer);
        // A restart can close this request before its forced-end watch is delivered,
        // including a steer sent into the predecessor of the cancelled carried turn.
        let restarted = session.stopped_agent.load(Ordering::SeqCst) == child.generation;
        let forced_err = (super::cancel::forced_turn(session, turn_id) || restarted)
            && answer.is_err()
            && steer_entered_turn(&answer)
            && stopped.is_none();
        let unread = agent_message
            && match &stopped {
                Some((_, false)) => true,
                Some((_, true)) => self.steer_taken_back(session, &child, &prompt_id).await,
                None => forced_err && self.steer_taken_back(session, &child, &prompt_id).await,
            };
        let answer = match (answer, stopped) {
            // Anyone else's (the person's) steer a Stop ended, and one its agent may have read,
            // ends with the turn, as before.
            (Err(_), Some((turn, _))) if !unread => Ok(turn),
            (Err(_), None) if forced_err && !unread => Ok(super::cancel::forced_answer(restarted)),
            (answer, _) => answer,
        };
        // Read in a turn its agent ran on after the one it was steered into ended: it went into
        // that turn, which the turn before named as it ended (`carried_turn.rs`).
        let into = match super::carried_turn::steer_carry(&answer) {
            // Boxed: this future stays small (it runs inside a prompt's, `steer_queued`).
            Some(seq) => Box::pin(Self::carried_into(session, seq)).await,
            None => None,
        };
        {
            let mut now =
                session.steer_now.lock().unwrap_or_else(std::sync::PoisonError::into_inner);
            now.waiting.remove(&prompt_id);
            now.persons.remove(&prompt_id);
            now.sent.remove(&prompt_id);
            // No steer waits on an older carried turn any more (`carried_turn.rs`).
            if now.waiting.is_empty() {
                super::carried_turn::trim_successors(&mut now.successors);
            }
        }
        let turn_id = into.as_deref().unwrap_or(turn_id);
        if let Some(count) = count {
            count.done(!unread && steer_entered_turn(&answer));
        }
        // An inbox digest's steer that went into the turn and failed with it: the messages it
        // took go back held, as messages that joined a failed turn do (`inbox_digest.rs`). One a
        // Stop kept from its agent goes back unheld: its messages start the next turn.
        if answer.is_err() && steer_entered_turn(&answer) {
            let made =
                session.inbox_digests.lock().unwrap_or_else(|e| e.into_inner()).remove(&prompt_id);
            if let Some(made) = made {
                self.requeue_joined(session, &made, !unread);
                if unread {
                    self.steer_stopped_unread(session, &prompt_id, turn_id);
                    return Err(stopped_steer_refused());
                }
            }
        }
        let answer = if unread {
            self.steer_stopped_unread(session, &prompt_id, turn_id);
            if inbox_notice {
                // Its messages are new again and go in as the next turn (`notice_done`).
                self.inbox_notice_unwritten(session, &prompt_id);
            }
            Err(stopped_steer_refused())
        } else if stop_held.load(std::sync::atomic::Ordering::SeqCst)
            && matches!(&answer, Err(e) if e.message.starts_with(crate::claude_stdio::STEER_NO_TURN))
        {
            Err(stopped_steer_refused())
        } else {
            answer
        };
        let mut r = match answer {
            Err(e) if e.message.starts_with(crate::claude_stdio::STEER_NO_TURN) => {
                let Some(blocks) = fallback else {
                    // Logged above, it never went: the log says so (the turn cap's notice or an
                    // inbox notice whose turn ended or that a waiting prompt held, a steer-only
                    // one the person's prompt queued ahead of meanwhile). An inbox notice's
                    // messages go in with the next notice (`inbox.rs` `notice_done`): unmarked,
                    // the chat showed them twice, and the log said they went in twice.
                    let waits = prompt_held.load(std::sync::atomic::Ordering::SeqCst);
                    if bound || waits || inbox_notice {
                        let msg = json!({"promptId": prompt_id, "turnId": turn_id});
                        self.append(session, "mux", "steer_withdrawn", msg);
                    }
                    if waits {
                        return Err(super::inbox::prompt_waits_steer_refused());
                    }
                    return Err(e);
                };
                // A send-now (`interrupt`) still goes next, but the turn it was for has ended:
                // it stops no other.
                let opts = PromptOptions {
                    prompt_id: Some(prompt_id),
                    message_id: opts.message_id,
                    control,
                    cloud_mobile: opts.cloud_mobile,
                    trust_gate,
                    interrupt: opts.interrupt,
                    interrupt_turn: opts.interrupt.then(|| turn_id.to_owned()),
                    provenance: opts.provenance,
                    message_sender: opts.message_sender,
                    agent: opts.agent,
                    class: opts.class,
                    // Queued under its key, so a later correction still replaces it.
                    supersede: opts.supersede,
                    display_parts: opts.display_parts,
                    full_access_device: opts.full_access_device,
                    // Accepted as a steer already: a full queue does not refuse it now.
                    admitted: true,
                    ..PromptOptions::default()
                };
                return Box::pin(self.run_prompt(session, blocks, client, false, opts)).await;
            }
            // Taken back before the agent read it: the log says so, and the steer ends there.
            Err(e) if e.message.starts_with(crate::claude_stdio::STEER_WITHDRAWN) => {
                let msg = json!({"promptId": prompt_id, "turnId": turn_id});
                self.append(session, "mux", "steer_withdrawn", msg);
                if let Some(ack) =
                    withdraw_ack.lock().unwrap_or_else(std::sync::PoisonError::into_inner).take()
                {
                    let _ = ack.send(());
                }
                json!({"stopReason": "withdrawn"})
            }
            r => r?,
        };
        // Read: the log says so at once, so a chat stops offering the X on its row then. Until
        // now a chat learned it only from the agent's next words, which may come a minute later
        // or never (a reply that is only a tool call), and a take-back meanwhile was refused
        // with nothing to show why (Leo, 2026-11-06: "I can't ... cancel and edit these
        // messages").
        if r.get("stopReason").and_then(Value::as_str) == Some("steered") {
            let msg = json!({"promptId": prompt_id, "turnId": turn_id});
            self.append(session, "mux", "steer_read", msg);
        }
        merge_mux_meta(&mut r, json!({"promptId": prompt_id, "turnId": turn_id, "steer": true}));
        Ok(r)
    }

    /// Another agent's steer a Stop ended the turn of before its agent read it (`steer_turn`):
    /// the log says it came back (`steer_returned`) and starts the next turn.
    fn steer_stopped_unread(&self, session: &Arc<Session>, prompt_id: &str, turn_id: &str) {
        let msg = json!({"promptId": prompt_id, "turnId": turn_id, "reason": "stopped"});
        self.append(session, "mux", "steer_returned", msg);
    }

    /// Whether the agent dropped steer `prompt_id` unread when asked (`MUX_STEER_WITHDRAW`,
    /// Claude Code's `cancel_async_message`). False when it read it, holds it batched with other
    /// messages, cannot take one back (codex-acp), or its process ends first. No timeout, as for
    /// the person's take-back (`queue_edit.rs` `withdraw_steer`): the drop is on its way once
    /// asked, so only the agent's answer, or its end, says whether the message left it; one
    /// given up on early could still be dropped after, and be in neither place.
    async fn steer_taken_back(
        &self,
        session: &Arc<Session>,
        child: &Arc<ChildAgent>,
        prompt_id: &str,
    ) -> bool {
        let Some(sid) = session.read_meta(|m| m.agent_session_id.clone()) else { return false };
        if child.translator.is_none() && Self::may_stop_main_only(session) {
            return self.withdraw_antigravity_steer(session, child, &sid, prompt_id).await;
        }
        let params = json!({"sessionId": sid, "promptId": prompt_id});
        let answer = child.request(method::MUX_STEER_WITHDRAW, params).await;
        matches!(&answer, Ok(v) if v["withdrawn"] == true)
    }
}

/// Whether a steer's answer means it went into the running turn: any answer but one that found
/// no turn or was withdrawn before the agent read it. One the turn took that ended in an error
/// was still part of it.
fn steer_entered_turn(answer: &Result<Value, RpcError>) -> bool {
    !matches!(answer, Err(e) if e.message.starts_with(crate::claude_stdio::STEER_NO_TURN)
        || e.message.starts_with(crate::claude_stdio::STEER_WITHDRAWN))
}

#[cfg(all(test, acpmux_tests_hub))]
#[path = "steer_end_tests.rs"]
mod tests;

#[cfg(all(test, acpmux_tests_hub))]
#[path = "steer_end_race_tests.rs"]
mod race_tests;
