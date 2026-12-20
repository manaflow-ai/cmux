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
    let pending: std::collections::HashSet<_> = work
        .steers
        .iter()
        .filter(|(id, answer)| {
            !answer.as_ref().is_some_and(|msg| {
                settled(&response_result(msg), work.extension_steers.contains(&id.to_string()))
            })
        })
        .map(|(id, _)| id.to_string())
        .collect();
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
fn settled(answer: &Result<Value, RpcError>, extension: bool) -> bool {
    if extension && let Ok(v) = answer {
        return settled(&crate::hub::steer_end::extension_result(v.clone()), false);
    }
    use crate::claude_stdio::{STEER_NO_TURN, STEER_WITHDRAWN};
    match answer {
        Ok(v) => {
            v.get("stopReason").and_then(Value::as_str) == Some("steered")
                && crate::hub::carried_turn::steer_carry(answer).is_none()
        }
        Err(e) => e.message.starts_with(STEER_NO_TURN) || e.message.starts_with(STEER_WITHDRAWN),
    }
}

/// After Antigravity's early end_turn the latest unanswered handoff is
/// the active prompt. Other adapters still own the original prompt.
pub(super) async fn await_steer(
    session: &Arc<Session>,
    child: &ChildAgent,
    turn: &str,
    id: &Value,
    last: bool,
    extension: bool,
) -> tokio::sync::oneshot::Receiver<Result<Value, RpcError>> {
    let answer = if last {
        child.await_prompt_response(id.clone()).await
    } else {
        child.await_response(id.clone()).await
    };
    let (tx, rx) = tokio::sync::oneshot::channel();
    let (session, turn, key) = (Arc::downgrade(session), turn.to_owned(), id.to_string());
    tokio::spawn(async move {
        let Ok(answer) = answer.await else { return };
        if settled(&answer, extension)
            && let Some(session) = session.upgrade()
            && let Some((owner, pending)) =
                session.steer_now.lock().unwrap_or_else(|e| e.into_inner()).adopted_steer.as_mut()
            && *owner == turn
        {
            pending.remove(&key);
        }
        let _ = tx.send(answer);
    });
    rx
}
