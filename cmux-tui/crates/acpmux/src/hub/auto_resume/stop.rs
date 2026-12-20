//! Commit an explicit Stop or retire scheduled retries at shutdown.

use super::*;

impl Hub {
    /// [`Hub::stop_auto_resume`], reading the journal only until `by`: the scan checks it on
    /// every line, so one large log cannot hold a shutdown past its deadline.
    pub(super) fn stop_auto_resume_by(&self, session: &Session, by: Option<std::time::Instant>) {
        let expired = || by.is_some_and(|by| std::time::Instant::now() >= by);
        let mut pending = session.auto_resume.lock();
        #[cfg(test)]
        if let Some(locked) =
            session.auto_resume.stop_locked.lock().unwrap_or_else(|e| e.into_inner()).take()
        {
            let _ = locked.send(());
        }
        // A lazy startup may not have installed the saved retry's mark yet. Journal the
        // cancellation boundary under the same lock as recovery: only schedules before
        // this record are stopped, never a later turn after an earlier idle Stop.
        // The first close records this boundary while the chat is still open. A closed
        // chat cannot restore a retry, and stopping it again must not refresh its age.
        let waiting_mark = matches!(
            pending.as_ref(),
            Some(Mark::Waiting { retry: Some(_), .. } | Mark::Firing(..))
        );
        let mut journal_retry = None;
        let mut journal_prompt = None;
        let mut journal_finished = None;
        let boundaries = [
            b"auto_resume_scheduled".as_slice(),
            b"auto_resume_stopped",
            b"auto_resume_skipped",
            b"auto_resume_settled",
            b"auto_resume_exhausted",
            b"turn_stop_requested",
            b"steer_stop_requested",
            b"turn_started",
            b"turn_result",
        ];
        let _ = self.store.scan_back(
            &session.id,
            0,
            u64::MAX,
            // Past `by`, the next line goes to `visit`, which ends the scan.
            &|_, kind| !boundaries.contains(&kind) && !expired(),
            &mut |e: EventRecord| {
                if expired() {
                    return false;
                }
                // A crash can leave the failed result durable before its schedule. Stop
                // must suppress that unscheduled recovery too, even before startup loads it.
                let retryable_result = e.kind == "turn_result"
                    && e.msg.get("status").and_then(Value::as_str) == Some("failed")
                    && e.msg.get("errorText").and_then(Value::as_str).is_some_and(|error| {
                        crate::turn_errors::resume_cause(error, error).is_some()
                    });
                // A refusal can arrive after a result or its retry marker.
                // Fence that parent's unread corrections independently of
                // the completed prompt and its retry state.
                if by.is_none()
                    && matches!(
                        e.kind.as_str(),
                        "turn_result"
                            | "auto_resume_scheduled"
                            | "auto_resume_stopped"
                            | "auto_resume_skipped"
                            | "auto_resume_settled"
                            | "auto_resume_exhausted"
                    )
                {
                    journal_finished =
                        e.msg.get("turnId").and_then(Value::as_str).map(str::to_owned);
                }
                if e.kind == "auto_resume_scheduled" || retryable_result {
                    journal_retry = e.msg.get("turnId").and_then(Value::as_str).map(str::to_owned);
                    journal_prompt =
                        e.msg.get("promptId").and_then(Value::as_str).map(str::to_owned);
                }
                false
            },
        );
        let active = session.turn();
        let active_turn = active.as_ref().map(|turn| turn.turn_id.clone());
        let stopping_turn = active_turn.clone().or_else(|| match pending.as_ref() {
            Some(Mark::Ending(t) | Mark::Stopped(t)) => Some(t.clone()),
            Some(Mark::Waiting { turn, retry: None, .. }) => Some(turn.clone()),
            _ => None,
        });
        if session.status() != SessionStatus::Closed
            && !session.replaced.load(std::sync::atomic::Ordering::SeqCst)
        {
            // Shutdown only retires queued retries. A guarded interruption may
            // have settled while the shutdown task was waiting for this lock.
            if by.is_none()
                && let Some(turn_id) = stopping_turn.as_ref()
            {
                // Ordinary Stop has no retry state or retry watcher update. Its durable
                // turn-scoped boundary still forbids recovery if the turn later fails,
                // or if restart interrupts it before a result was written.
                self.append(
                    session,
                    "mux",
                    "turn_stop_requested",
                    json!({"turnId": turn_id, "promptId": active.as_ref().map(|turn| &turn.prompt_id)}),
                );
            } else if waiting_mark || journal_retry.is_some() {
                let turn_id = match pending.as_ref() {
                    Some(Mark::Waiting { turn, .. } | Mark::Firing(turn, _)) => Some(turn.clone()),
                    _ => journal_retry,
                };
                let prompt_id = match pending.as_ref() {
                    Some(Mark::Waiting { retry: Some(retry), .. }) => Some(retry.prompt_id.clone()),
                    _ => journal_prompt,
                };
                self.append(
                    session,
                    "mux",
                    "auto_resume_stopped",
                    json!({"turnId": turn_id, "promptId": prompt_id}),
                );
            }
            if by.is_none()
                && stopping_turn.is_none()
                && let Some(turn_id) = journal_finished
            {
                // A completed request stays completed in the prompt ledger.
                self.append(session, "mux", "steer_stop_requested", json!({"turnId": turn_id}));
            }
        }
        let settles = settled_by_stop(pending.as_ref());
        let (ending, fired) = match pending.as_ref() {
            Some(Mark::Ending(t)) => (Some(t.clone()), None),
            Some(Mark::Firing(t, fired_gen) | Mark::Stopping { turn: t, fired_gen, .. }) => {
                (Some(t.clone()), Some(*fired_gen))
            }
            _ => (None, None),
        };
        if fired.is_some() {
            // The fired task's turn never starts now, even once its mark is gone.
            session.auto_resume.fence_fired();
        }
        match (session.turn().map(|t| t.turn_id), ending) {
            (Some(t), _) => pending.replace(Mark::Stopped(t)),
            // A nested match, not an `if let` guard: those need Rust 1.95, past the 1.91 MSRV.
            (None, Some(t)) => match fired {
                Some(fired_gen) => pending.replace(Mark::stopping(t, fired_gen)),
                None => pending.replace(Mark::Stopped(t)),
            },
            (None, None) => pending.take(),
        };
        drop(pending);
        // A row may have shown this turn's retry being decided: watchers and peers hear it
        // settle, though an idle Stop records nothing else (Codex review, round 3).
        if let Some(turn) = settles {
            self.settled_unretried(session, &turn, "stopped");
        }
    }
}
