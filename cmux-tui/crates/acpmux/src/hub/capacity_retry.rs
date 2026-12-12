//! Bound the harness's in-turn capacity loop before using the daemon's backed-off retry chain.
//! Older Codex reports `Reconnecting... N` without a maximum. Those notices never end its
//! prompt, so `auto_resume` cannot apply its budget until we end the failed attempt here.
//!
//! A route whose upstream account needs reauth (`turn_errors::is_route_account_signed_out`:
//! "503 Service Unavailable: refresh selected account: token refresh previously failed (401):
//! refresh_token_invalidated: ... reauth required") ends at its first retry. No retry of the same
//! route can succeed, and each answered 503 starts the stalled count again (`turn_retry.rs`), so
//! the turn stayed "Thinking" for as long as Codex kept reconnecting: 10 to 47 minutes in the GUI
//! (2026-12-02, a Codex account whose refresh failed on 2026-10-08), while a terminal Codex
//! printed "Reconnecting..." to the person at once. The turn fails with Codex's own words, so
//! the existing route-signed-out pause (`pause_state.rs`, `auto_resume::waits_it_out`) shows it.

use super::*;

const MAX_CAPACITY_RETRIES: u8 = 3;

#[derive(Debug, Default)]
pub(super) struct Retries {
    generation: u64,
    count: u8,
    ending: bool,
}

impl Retries {
    fn observe(&mut self, generation: u64, limit: u8) -> bool {
        // A real model response, new turn or new agent resets the consecutive failures.
        // A retry notice itself never increments stalled_gen (tap.rs from_the_model).
        if self.generation != generation {
            *self = Self { generation, ..Self::default() };
        }
        self.count = self.count.saturating_add(1);
        self.count >= limit && !std::mem::replace(&mut self.ending, true)
    }
}

impl Hub {
    pub(super) fn end_capacity_retries(&self, session: &Arc<Session>, retry: &Value) {
        let error = retry["error"].as_str().unwrap_or("");
        let status = retry["errorStatus"].as_u64();
        if retry["source"] != "codex" {
            return;
        }
        let signed_out = crate::turn_errors::is_route_account_signed_out(error);
        let capacity = crate::turn_errors::transient_cause(error) == Some("capacity")
            || (error.is_empty() && matches!(status, Some(503 | 529)));
        if !(signed_out || capacity) {
            return;
        }
        let limit = if signed_out { 1 } else { MAX_CAPACITY_RETRIES };
        let generation = session.stalled_gen.load(Ordering::SeqCst);
        let Some(turn) = session.turn() else { return };
        if super::cancel::is_stopping(session, &turn.turn_id) {
            return;
        }
        if !session
            .stream
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner)
            .capacity_retries
            .observe(generation, limit)
        {
            return;
        }
        let cause = if error.is_empty() { "The selected model is at capacity" } else { error };
        let (key, kind) = if signed_out {
            ("routeAccountSignedOut", "route_account_signed_out")
        } else {
            ("capacityRetryExhausted", "capacity_retry_exhausted")
        };
        let answer = json!({"stopReason": "cancelled", "_meta": {"acpmux": {
            key: {"error": cause, "attempts": limit}
        }}});
        self.append(
            session,
            "mux",
            kind,
            json!({"turnId": turn.turn_id, "attempts": limit, "error": cause}),
        );
        let session = session.clone();
        let turn_id = turn.turn_id;
        let cut = super::cut_cause::api_error(cause);
        self.scope.spawn_until_cancelled("capacity-retry-end", async move {
            let ours = |s: &Session| {
                s.stalled_gen.load(Ordering::SeqCst) == generation
                    && s.turn().is_some_and(|t| t.turn_id == turn_id)
                    && !super::cancel::is_stopping(s, &turn_id)
            };
            let _ = tokio::time::timeout(super::stalled_turn::CANCEL_SEND, async {
                // Cancel names the session, not the turn. Hold the next prompt behind this
                // write so a delayed cancel cannot end the automatic retry's new turn.
                let _input = session.input_handoff.lock().await;
                let child = session.child.lock().await.clone();
                if ours(&session)
                    && let (Some(child), Some(sid)) =
                        (child, session.read_meta(|m| m.agent_session_id.clone()))
                {
                    // Publish the typed failure before the agent can acknowledge cancellation.
                    session.steer_end.send_replace(Some((turn_id.clone(), answer.clone())));
                    super::cut_cause::set(&session, cut.clone());
                    let _ = child.notify(method::SESSION_CANCEL, json!({"sessionId": sid})).await;
                }
            })
            .await;
            if ours(&session) {
                session.steer_end.send_replace(Some((turn_id, answer)));
            }
        });
    }

    pub(super) fn capacity_retry_error(answer: &Value) -> Option<RpcError> {
        if let Some(gone) = answer.pointer("/_meta/acpmux/routeAccountSignedOut") {
            // Codex's words unchanged: they are what `is_route_account_signed_out` reads.
            let cause = gone["error"].as_str().unwrap_or("");
            return Some(RpcError::new(-32000, format!(
                "{cause} (the model route's account must sign in again; acpmux ended the turn instead of waiting on Codex's reconnects)"
            )).with_data(json!({"detail": "route_account_signed_out"})));
        }
        let exhausted = answer.pointer("/_meta/acpmux/capacityRetryExhausted")?;
        let cause = exhausted["error"].as_str().unwrap_or("The selected model is at capacity");
        Some(RpcError::new(-32000, format!(
            "{cause}. Stopped repeated capacity retries; further automatic attempts use the configured backoff and retry limit."
        )).with_data(json!({"detail": "capacity_retry_exhausted", "attempts": MAX_CAPACITY_RETRIES})))
    }
}

#[cfg(all(test, acpmux_tests_hub))]
#[path = "capacity_retry_tests.rs"]
mod tests;
