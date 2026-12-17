//! Part of the chat inbox (`inbox.rs`): whether the person's own prompt or turn holds another
//! agent's message or a notice back (see `inbox.rs`'s module docs): a prompt waiting in the
//! queue, the chat's first work waiting, the person's own turn running, or a turn past its cap.

use super::*;

/// Whether the person's (or any) prompt waits in the queue: no notice steers into the running
/// turn then, so it is never held up behind them. One a failed turn holds or that waits for the
/// owner (`QueuedPrompt::aside`) runs nothing, so it holds no notice back.
pub(super) fn prompt_waits(session: &Session) -> bool {
    session.queue.lock().unwrap_or_else(|e| e.into_inner()).iter().any(|q| !q.aside())
}

/// Whether one of the person's prompts waits in the queue (not held, no agent's message): no other
/// agent's steer goes into the running turn then (`turns.rs`), so the turn can end for it.
/// Other agents' messages waiting do not hold one: they never held each other up.
pub(in crate::hub) fn persons_prompt_waits(session: &Session) -> bool {
    let queue = session.queue.lock().unwrap_or_else(|e| e.into_inner());
    queue.iter().any(|q| !q.aside() && q.run.agent.is_none())
}

/// Whether a chat's first work waits in its queue ([`FIRST_WORK`] on its provenance), as one a
/// person's prompt went ahead of does, and one a restart rebuilt with no hold of its own.
pub(super) fn first_work_waits(session: &Session) -> bool {
    let queue = session.queue.lock().unwrap_or_else(|e| e.into_inner());
    queue.iter().any(|q| !q.aside() && is_first_work(q.run.provenance.as_ref()))
}

/// Whether a prompt is the person's own (module docs): no other agent's message, and none of
/// acpmux's own prompts (a notice, a digest, the turn cap's notice, a subagent's retry, a cut
/// turn's continuation, the cache compaction), whose turns take notices and steers as before.
pub(in crate::hub) fn persons_prompt(agent: Option<&str>, provenance: Option<&Value>) -> bool {
    let kind = provenance.and_then(|p| p.get("kind")).and_then(Value::as_str);
    let auto_resume = matches!(
        kind,
        Some(
            "auto_resume"
                | crate::hub::idle::cache_compact::KIND
                | crate::hub::cold_wake::KIND
                | crate::hub::plan_first::GO_KIND
        )
    );
    agent.is_none()
        && !auto_resume
        && !is_notice(provenance)
        && !crate::hub::digest::inbox_digest::is_digest(provenance)
        && !crate::hub::turn_cap::is_notice(provenance)
        && !crate::hub::subagent_retry::is_retry(provenance)
        && !is_subagent_resume(provenance)
}

/// Whether a prompt is the Resume of a stopped subagent (`subagent_resume.rs`): acpmux's own ask
/// of the chat's agent, never the person's words.
fn is_subagent_resume(provenance: Option<&Value>) -> bool {
    provenance.and_then(|p| p.get("kind")).and_then(Value::as_str)
        == Some(crate::hub::subagent_resume::PROVENANCE_KIND)
}

/// Whether the running turn is one the person's own prompt started: no notice and no other
/// agent's steer goes into it (module docs).
pub(in crate::hub) fn persons_turn(session: &Session) -> bool {
    session.turn().is_some_and(|t| t.persons)
}

/// The refusal of another agent's steer-only prompt while the person's own turn runs (module
/// docs): it goes in after that turn, as a turn of its own.
pub(in crate::hub) fn persons_turn_steer_refused() -> RpcError {
    RpcError::invalid_params(
        "steer.unavailable: the person's own turn runs; another agent's message goes in after it, as a turn of its own, so send without steer-only to queue",
    )
    .with_data(json!({"reason": "steer.unavailable", "turnCap": false, "personsTurn": true}))
}

/// Whether a notice may not steer into the running turn now: a prompt waits, the person's own
/// prompt started the turn, or the turn is past its cap (`turns.rs` checks it again at dispatch).
pub(in crate::hub) fn notice_held(session: &Session) -> bool {
    let turn = session.turn();
    prompt_waits(session)
        || review_box(session)
        || turn.as_ref().is_some_and(|t| t.persons)
        || turn.is_some_and(|t| capped(&session.meta(), t.started_at, now_ms()))
}

/// Whether the session's running turn is past its cap.
pub(super) fn capped(meta: &SessionMeta, started_at: u64, now: u64) -> bool {
    crate::hub::turn_cap::turn_cap_ms(meta).is_some_and(|cap| now.saturating_sub(started_at) >= cap)
}
