//! Settle a turn using the host’s replayed answers and any forced stop.

use super::*;

/// Whether a logged steer answer (a JSON-RPC response) ended its turn: any
/// stop reason but Claude Code's `steered` (`steer_end.rs`).
pub(super) fn steer_answer_ends_turn(msg: &Value) -> bool {
    msg.pointer("/result/stopReason").and_then(Value::as_str).is_some_and(|r| r != "steered")
}

pub(super) fn logged_response(
    msg: &Value,
) -> tokio::sync::oneshot::Receiver<Result<Value, RpcError>> {
    let (tx, rx) = tokio::sync::oneshot::channel();
    let _ = tx.send(response_result(msg));
    rx
}

/// The answer that settles a recovered turn: its own prompt's, the first
/// steer answer that ends the turn (`steered` answers do not), or the end
/// acpmux forces on turn `turn_id` (`ended`: Stop past its grace, `cancel.rs`;
/// a stalled turn, `stalled_turn.rs`). Without that last one Stop never ended
/// a turn an adopted host ran whose agent did not answer the cancel.
pub(super) async fn turn_answer(
    own: tokio::sync::oneshot::Receiver<Result<Value, RpcError>>,
    steers: Vec<tokio::sync::oneshot::Receiver<Result<Value, RpcError>>>,
    mut ended: tokio::sync::watch::Receiver<Option<(String, Value)>>,
    turn_id: &str,
    slots: Vec<crate::hub::steer_end::HandoffSlot>,
) -> Result<Value, RpcError> {
    use futures::StreamExt;
    let prompts = async move {
        if !slots.is_empty() {
            return crate::hub::steer_end::adopted_handoff_answer(slots, own, steers).await;
        }
        let mut ending = steers
            .into_iter()
            .map(|rx| async move {
                match rx.await {
                    Ok(Ok(v)) if v.get("stopReason").and_then(Value::as_str) != Some("steered") => {
                        Some(Ok(v))
                    }
                    _ => None,
                }
            })
            .collect::<futures::stream::FuturesUnordered<_>>()
            .filter_map(std::future::ready);
        tokio::select! {
            r = own => r.unwrap_or_else(|_| Err(RpcError::internal("agent response channel dropped"))),
            Some(r) = ending.next() => r,
        }
    };
    // acpmux ended this turn itself: Stop past its grace, or a stalled turn.
    // The end may have come already, before this task ran.
    let forced = async {
        loop {
            if let Some((turn, answer)) = ended.borrow_and_update().clone()
                && turn == turn_id
            {
                return answer;
            }
            if ended.changed().await.is_err() {
                return std::future::pending().await;
            }
        }
    };
    tokio::select! {
        biased;
        answer = forced => Ok(answer),
        result = prompts => result,
    }
}

pub(super) fn response_result(msg: &Value) -> Result<Value, RpcError> {
    match msg.get("error") {
        Some(e) if !e.is_null() => {
            Err(serde_json::from_value(e.clone())
                .unwrap_or_else(|_| RpcError::internal("agent error")))
        }
        _ => Ok(msg.get("result").cloned().unwrap_or(Value::Null)),
    }
}

pub(super) fn restore_steers(
    session: &Session,
    turn_id: &str,
    work: &OpenWork,
    handoff: bool,
) -> Vec<crate::hub::steer_end::HandoffSlot> {
    // Reserve before publishing the turn, even for a logged
    // refusal. Stop must not withdraw the correction in the gap
    // before its durable fallback has been queued.
    let pending: std::collections::HashSet<_> =
        work.steers.iter().map(|(id, _)| id.to_string()).collect();
    session.steer_now.lock().unwrap_or_else(|e| e.into_inner()).adopted_steer =
        (!pending.is_empty()).then(|| (turn_id.to_owned(), pending));
    if handoff { adopt_work_handoffs(session, turn_id, work) } else { Vec::new() }
}

/// Adopts Antigravity steer handoff slots for a recovered turn, carrying each
/// steer's recorded `promptId` and whether its response was already logged.
pub(super) fn adopt_work_handoffs(
    session: &Session,
    turn_id: &str,
    work: &OpenWork,
) -> Vec<crate::hub::steer_end::HandoffSlot> {
    let adopted_steers: Vec<(Option<String>, bool)> = work
        .steers
        .iter()
        .map(|(id, logged)| (work.steer_prompts.get(&id.to_string()).cloned(), logged.is_some()))
        .collect();
    crate::hub::steer_end::adopt_handoffs(
        session,
        turn_id,
        work.prompt_response.is_some(),
        &adopted_steers,
    )
}

/// Only these receipts prove that the opening prompt still owns
/// the turn. An early end_turn can instead transfer ownership.
fn settled(answer: &Result<Value, RpcError>, carry: Option<u64>) -> bool {
    use crate::claude_stdio::{STEER_NO_TURN, STEER_WITHDRAWN};
    match answer {
        Ok(v) => {
            v.get("stopReason").and_then(Value::as_str) == Some("steered")
                && crate::hub::carried_turn::steer_carry(answer).is_none_or(|n| Some(n) == carry)
        }
        Err(e) => e.message.starts_with(STEER_NO_TURN) || e.message.starts_with(STEER_WITHDRAWN),
    }
}

fn settle(
    session: &Session,
    turn: &str,
    key: &str,
    answer: &Result<Value, RpcError>,
    carry: Option<u64>,
) {
    if settled(answer, carry)
        && let Some((owner, pending)) =
            session.steer_now.lock().unwrap_or_else(|e| e.into_inner()).adopted_steer.as_mut()
        && owner == turn
    {
        pending.remove(key);
    }
}

type SteerAnswer = tokio::sync::oneshot::Receiver<Result<Value, RpcError>>;

impl Hub {
    /// A steer can precede the carried prompt's own wire request.
    /// Attach its receipt on both paths, and release its reservation
    /// only after unread_steer has published any required fallback.
    pub(super) async fn recover_turn_steers(
        self: &Arc<Self>,
        session: &Arc<Session>,
        child: &ChildAgent,
        work: &OpenWork,
        unclaimed: &mut std::collections::BTreeMap<String, super::open_work::LateSteer>,
        handoff: bool,
    ) -> Vec<SteerAnswer> {
        let mut answers = Vec::new();
        let Some((_, turn, ..)) = &work.turn else { return answers };
        let carry = work.turn_carry_seq;
        for (id, logged) in &work.steers {
            let key = id.to_string();
            unclaimed.remove(&key);
            let prompt = work.steer_prompts.get(&key).cloned();
            let extension = work.extension_steers.contains(&key);
            let receipt = prompt.as_ref().and_then(|p| work.private_steers.get(p)).copied();
            if let Some(logged) = logged {
                if self.recovered_answer(
                    session,
                    prompt.as_deref(),
                    logged,
                    extension,
                    receipt.map(|p| p.0),
                ) {
                    let mut result = response_result(logged);
                    if extension {
                        result = result.and_then(crate::hub::steer_end::extension_result);
                    }
                    settle(session, turn, &key, &result, carry);
                }
                if handoff {
                    answers.push(logged_response(logged));
                }
                continue;
            }
            let answer = if handoff && work.steers.last().is_some_and(|(last, _)| last == id) {
                child.await_prompt_response(id.clone()).await
            } else {
                child.await_response(id.clone()).await
            };
            let answer = self.unread_steer_runs_next(session, prompt, answer, extension, receipt);
            let (tx, rx) = tokio::sync::oneshot::channel();
            let (s, t) = (Arc::downgrade(session), turn.clone());
            tokio::spawn(async move {
                let Ok(result) = answer.await else { return };
                if let Some(s) = s.upgrade() {
                    settle(&s, &t, &key, &result, carry);
                }
                let _ = tx.send(result);
            });
            answers.push(rx);
        }
        answers
    }
}

#[test]
fn a_recovered_stop_accepts_its_own_carried_receipt_only() {
    let carried = Ok(json!({"stopReason":"steered","_meta":{"claude":{"carried":3}}}));
    assert!(settled(&carried, Some(3)));
    assert!(!settled(&carried, Some(2)));
    assert!(!settled(&carried, None));
    assert!(settled(&Ok(json!({"stopReason":"steered"})), None));
    assert!(!settled(&Ok(json!({"stopReason":"end_turn"})), Some(3)));
}
