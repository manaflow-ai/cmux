//! A prompt's acceptance: its outcome, the receipt kept for a retry, and the first answer a caller waits for (part of `hub/turns.rs`).

use super::*;

/// The turn a pending run of `prompt_id` was given on `session`, and whether it still waits in
/// the queue: the queued prompt's, or the running turn's. None while that run has not been
/// accepted (its agent still starts, a check still runs, also one after its turn shows: a
/// Cloud turn's claim can still refuse it), or between its leaving the queue and its turn's
/// start.
pub(super) fn pending_turn(session: &Session, prompt_id: &str) -> Option<(String, bool)> {
    let queued = {
        let queue = session.queue.lock().unwrap_or_else(std::sync::PoisonError::into_inner);
        queue.iter().find(|q| q.prompt_id == prompt_id).map(|q| (q.turn_id.clone(), true))
    };
    queued.or_else(|| {
        let turn = session.turn.lock().unwrap_or_else(std::sync::PoisonError::into_inner);
        turn.as_ref()
            .filter(|t| t.prompt_id == prompt_id && t.accepted)
            .map(|t| (t.turn_id.clone(), false))
    })
}

/// How many recent first-run acceptances a session keeps for resends (`Session::accepted_prompts`).
pub(in crate::hub) const KEPT_ACCEPTS: usize = 512;

pub(super) fn outcome_token(outcome: &PromptOutcome) -> usize {
    Arc::as_ptr(outcome) as usize
}

/// Return the existing outcome, or create a new attempt and retire any receipt for an
/// older attempt with the same client id. The ledger is bounded and can forget a completed
/// outcome while the larger acceptance cache still remembers it; leaving that receipt live
/// would make a new attempt look like a duplicate of the old one.
pub(super) fn begin_outcome(
    session: &Session,
    prompt_id: &str,
    retry_new_attempt: bool,
) -> Result<PromptOutcome, (usize, tokio::sync::watch::Receiver<Option<Result<Value, RpcError>>>)> {
    let mut ledger = session.prompts.lock().unwrap_or_else(|e| e.into_inner());
    if retry_new_attempt
        && ledger
            .iter()
            .find(|(id, _)| id == prompt_id)
            .is_some_and(|(_, outcome)| outcome.borrow().is_some())
    {
        // A reconciled auto-resume retry keeps the public id, but the busy response belongs to
        // the attempt that was just made before the stale agent turn was cleared. Retire that
        // completed outcome so this prompt can be admitted once more without changing its id.
        ledger.retain(|(id, _)| id != prompt_id);
        session
            .accepted_prompts
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .retain(|(id, _, _)| id != prompt_id);
        session
            .pending_acceptances
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .remove(prompt_id);
    }
    match ledger.iter().find(|(id, _)| id == prompt_id) {
        Some((_, outcome)) => Err((outcome_token(outcome), outcome.subscribe())),
        None => {
            // A pending outcome cannot be pruned, so this only retires a receipt whose
            // original outcome is already complete.
            session
                .accepted_prompts
                .lock()
                .unwrap_or_else(|e| e.into_inner())
                .retain(|(id, _, _)| id != prompt_id);
            session.pending_acceptances.lock().unwrap_or_else(|e| e.into_inner()).remove(prompt_id);
            let outcome = Arc::new(tokio::sync::watch::channel(None).0);
            ledger.push_back((prompt_id.to_owned(), outcome.clone()));
            Ok(outcome)
        }
    }
}

/// Keeps the acceptance `v` of client prompt id `prompt_id`'s first run, for a resend of it.
pub(super) fn keep_acceptance(session: &Session, prompt_id: &str, v: &Value) {
    let Some((token, pending)) = session
        .prompts
        .lock()
        .unwrap_or_else(|e| e.into_inner())
        .iter()
        .find(|(id, _)| id == prompt_id)
        .map(|(_, outcome)| (outcome_token(outcome), outcome.borrow().is_none()))
    else {
        return;
    };
    if pending {
        session
            .pending_acceptances
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .insert(prompt_id.to_owned(), (token, v.clone()));
    } else {
        session.pending_acceptances.lock().unwrap_or_else(|e| e.into_inner()).remove(prompt_id);
    }
    {
        let mut kept = session.accepted_prompts.lock().unwrap_or_else(|e| e.into_inner());
        kept.retain(|(id, _, _)| id != prompt_id);
        kept.push_back((prompt_id.to_owned(), token, v.clone()));
        while kept.len() > KEPT_ACCEPTS {
            kept.pop_front();
        }
    }
    session.accepted_seq.send_modify(|n| *n = n.wrapping_add(1));
}

/// Release the overflow receipt once its prompt outcome settles. The token check keeps a late
/// completion from deleting a newer attempt with the same client prompt id.
pub(in crate::hub) fn release_acceptance(
    session: &Session,
    prompt_id: &str,
    outcome: &PromptOutcome,
) {
    let token = outcome_token(outcome);
    let mut pending = session.pending_acceptances.lock().unwrap_or_else(|e| e.into_inner());
    if pending.get(prompt_id).is_some_and(|(kept, _)| *kept == token) {
        pending.remove(prompt_id);
    }
}

/// The acceptance a resend of `prompt_id` answers with: the first run's own (kept as it was
/// accepted), or its place in the queue or its turn (a prompt restored after a restart, accepted
/// by an earlier daemon). Waits while the first run is neither accepted nor ended; None once it
/// ended unaccepted (refused before it was taken: its answer says why).
pub(super) async fn first_acceptance(
    session: &Session,
    prompt_id: &str,
    token: usize,
    first: &mut tokio::sync::watch::Receiver<Option<Result<Value, RpcError>>>,
) -> Option<Value> {
    let mut seq = session.accepted_seq.subscribe();
    loop {
        seq.borrow_and_update();
        let kept = {
            let _ledger = session.prompts.lock().unwrap_or_else(|e| e.into_inner());
            let kept = session
                .accepted_prompts
                .lock()
                .unwrap_or_else(|e| e.into_inner())
                .iter()
                .rev()
                .find(|(id, kept_token, _)| id == prompt_id && *kept_token == token)
                .map(|(_, _, v)| v.clone());
            kept.or_else(|| {
                session
                    .pending_acceptances
                    .lock()
                    .unwrap_or_else(|e| e.into_inner())
                    .get(prompt_id)
                    .filter(|(pending_token, _)| *pending_token == token)
                    .map(|(_, v)| v.clone())
            })
        };
        if kept.is_some() {
            return kept;
        }
        if let Some((turn, queued)) = pending_turn(session, prompt_id) {
            return Some(json!({"turnId": turn, "queued": queued}));
        }
        if first.borrow().is_some() {
            return None;
        }
        tokio::select! {
            changed = first.changed() => if changed.is_err() { return None },
            _ = seq.changed() => {}
        }
    }
}
