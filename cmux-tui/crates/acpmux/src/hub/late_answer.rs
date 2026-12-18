//! Part of `Hub`; see `hub/mod.rs`. A turn settled `outcome_unknown` whose agent answers after all.
//!
//! A turn that was heard and then adopted without its prompt is ended `failed` ("never received
//! this turn's prompt") while its agent runs it on; the agent's own answer comes seconds later
//! (Leo, 2026-12-16: "? what the heck happened here!/", "Failed after 2m 15s" above a turn that
//! worked). That answer ends the turn as it says.
use crate::hub::*;

impl Hub {
    /// Ends the turn `failed` (`outcome_unknown`), as nothing has answered it; the agent's prompt
    /// answer, should it come, settles it again (`settle_late_answer`).
    pub(in crate::hub) async fn fail_unheard_turn(
        self: &Arc<Self>,
        session: &Arc<Session>,
        child: &Arc<ChildAgent>,
        failed: Value,
    ) {
        let late = child.await_unclaimed_prompt_answer().await;
        self.append_unknown_outcome(session, failed.clone());
        let (hub, session) = (self.clone(), session.clone());
        // The hub's scope owns it: a closing hub ends the wait.
        self.scope.spawn_named("late-answer", async move {
            if let Ok(answer) = late.await {
                hub.settle_late_answer(&session, &failed, &answer);
            }
        });
    }

    /// The agent's own answer to a turn settled `outcome_unknown` came after all: the turn ended
    /// as it says. Its reply is in the log already; this records the end (`turn_end`, a
    /// completed `turn_result`, `lastTurn`) over the provisional failure. Not when a later turn
    /// has begun or ended since.
    pub(in crate::hub) fn settle_late_answer(
        &self,
        session: &Session,
        failed: &Value,
        answer: &Value,
    ) {
        let later = match session.turn.lock() {
            Ok(turn) => turn.is_some(),
            Err(error) => {
                tracing::error!("late answer could not inspect the current turn: {error}");
                return;
            }
        } || session.read_meta(|m| {
            m.last_turn
                .as_ref()
                .and_then(|t| t.get("status"))
                .and_then(Value::as_str)
                != Some("failed")
        });
        if later {
            return;
        }
        let stop = answer.get("stopReason").cloned().unwrap_or(Value::Null);
        let (seq, id) = (failed.get("turnSeq"), failed.get("turnId"));
        self.append(
            session,
            "mux",
            "turn_end",
            json!({"stopReason": stop, "turnId": id, "turnSeq": seq}),
        );
        let status = if stop.as_str() == Some("cancelled") {
            "cancelled"
        } else {
            "completed"
        };
        self.append_stamped_turn_result(session, json!({"status": status, "stopReason": stop, "detail": "late_answer", "turnSeq": seq, "turnId": id, "promptId": failed.get("promptId"), "trigger": failed.get("trigger")}));
        self.save_meta(session);
    }
}

#[cfg(all(test, acpmux_tests_hub))]
#[path = "late_answer_tests.rs"]
mod tests;
