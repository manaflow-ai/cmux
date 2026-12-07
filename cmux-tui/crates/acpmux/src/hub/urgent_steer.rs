//! Part of `Hub`; see `hub/mod.rs`. A blocker's notice that goes into a running turn as a steer
//! is read when the agent's current step ends. A step that never ends (Claude Code's model
//! request hung on a 503 and retried minutes apart) left the notice unread for 20 minutes:
//! on 2026-11-26 a coordinator's FIREs and blockers queued behind one such request from
//! 03:58Z until Leo typed "can you wake up" at 04:18Z, whose steer stopped the step at once.
//! Leo: "idk why you got stuck for so long".
//!
//! So a steer that carries a blocker (a block, a question or a FIRE: the notice's thread says
//! `blocker`) and is still unread [`UNREAD_AFTER`] after it was written, in the turn it went
//! into, gets the agent to read it: it looks again every [`UNREAD_AFTER`], [`MAX_STEPS`] times at
//! most. Stop condition: the steer was read or answered, the turn ended or changed, or the agent
//! went. Cleanup: the hub's scope owns the task, so it ends with the hub; it holds only the
//! session, which the hub holds anyway.
//!
//! A step that is a foreground shell or subagent still running is no hung step: it goes to the
//! background (`auto_background.rs`'s Ctrl-B move), so it runs on and its result still comes,
//! and the agent reads the steer as the step ends. Only a step with no such call (a model request
//! that never ends) is stopped, as Send now does (`queue_edit.rs` `step_now`). The stop killed a
//! coordinator's running 2-minute shell call (2026-12-05 03:42Z) to deliver a page; Claude Code
//! reported it as "The user doesn't want to proceed with this tool use", and Leo had to say that
//! a guard, not he, had stopped it.
//!
//! The stop is acpmux's, and says so: the turn it ends ends `end_turn` with
//! `_meta.acpmux.stoppedBy`, not `cancelled` (`claude_stdio::STEP_BY_WATCHDOG`). Before that,
//! on 2026-12-01 a coordinator's chat read "You stopped after 4m 39s" over a Bash call this
//! watchdog cut, and its agent stopped to wait. Leo: "what stop? i never told you to stop.
//! wtf?", "this is false stop attribution".
//!
//! Either way Claude Code words the move as the person's ("manually backgrounded by user", "The
//! user doesn't want to proceed"), so every blocker steer carries [`URGENT_STEER_NOTE`]
//! (`steer_end.rs`), which names this rule.

use super::*;
use std::time::Duration;

/// How long a blocker's steer may sit unread before the agent's step is moved or stopped for it.
pub(super) const UNREAD_AFTER: Duration = Duration::from_secs(120);
/// The most times one steer moves or stops the step.
const MAX_STEPS: usize = 5;
/// The longest the agent's answer to a stop of its step (or its list of running calls) is waited
/// for.
// timeout: a stop that goes unanswered only logs stopped=false; the steer stays queued and is looked at again after UNREAD_AFTER.
const STEP_NOW_WAIT: Duration = Duration::from_secs(5);

/// What a blocker's steer says after its own words, so the agent (and the person reading the
/// chat) can tell this rule from the person when Claude Code words its move as the user's.
pub(super) const URGENT_STEER_NOTE: &str = "[acpmux urgent-steer] This message carries a \
     blocker. If it waits unread 2 minutes behind a running step, acpmux's urgent-steer rule \
     moves a running shell or subagent to the background (Claude Code then says \"manually \
     backgrounded by user\") or, with none running, stops the step (Claude Code then says \"The \
     user doesn't want to proceed\"). That is acpmux, not a person: no one asked you to stop or \
     to wait. A moved call keeps running and its result still comes; check what a stopped one \
     did, then go on.";

/// Whether an inbox notice's provenance carries a blocker in any of its threads.
pub(super) fn carries_blocker(provenance: Option<&Value>) -> bool {
    provenance
        .and_then(|p| p.get("threads"))
        .and_then(Value::as_array)
        .is_some_and(|threads| threads.iter().any(|t| t.get("blocker").and_then(Value::as_bool) == Some(true)))
}

/// The calls a `FOREGROUND_WORK` answer lists as still running in the foreground: a shell or a
/// subagent of the chat's own turn, which a move to the background keeps running.
pub(super) fn running_calls(answer: &Value) -> Vec<String> {
    answer
        .get("work")
        .and_then(Value::as_array)
        .into_iter()
        .flatten()
        .filter_map(|call| call.get("toolCallId").and_then(Value::as_str))
        .map(str::to_owned)
        .collect()
}

impl Hub {
    /// Watches the steer `prompt_id`, written into `session`'s turn `turn_id` (module docs).
    pub(super) fn watch_urgent_steer(
        self: &Arc<Self>,
        session: &Arc<Session>,
        prompt_id: &str,
        turn_id: &str,
    ) {
        let hub = self.clone();
        let session = session.clone();
        let (prompt_id, turn_id) = (prompt_id.to_owned(), turn_id.to_owned());
        self.scope.spawn_until_cancelled("urgent-steer", async move {
            for step in 1..=MAX_STEPS {
                tokio::time::sleep(UNREAD_AFTER).await;
                let waiting = session
                    .steer_now
                    .lock()
                    .unwrap_or_else(std::sync::PoisonError::into_inner)
                    .waiting
                    .contains_key(&prompt_id);
                let same_turn = session.turn().is_some_and(|t| t.turn_id == turn_id);
                if !waiting || !same_turn {
                    return;
                }
                let child = session.child.lock().await.clone();
                let (Some(child), Some(sid)) = (child, session.read_meta(|m| m.agent_session_id.clone())) else {
                    return;
                };
                // A running shell or subagent goes to the background instead of being stopped.
                let ask = child.request(crate::claude_stdio::FOREGROUND_WORK, json!({"sessionId": sid.clone()}));
                let running = match tokio::time::timeout(STEP_NOW_WAIT, ask).await {
                    Ok(Ok(answer)) => running_calls(&answer),
                    _ => Vec::new(),
                };
                let mut moved = false;
                for tool in &running {
                    match hub.background_session(&session, Some(tool), true).await {
                        Ok(v) => moved |= v.get("backgrounded").and_then(Value::as_bool) == Some(true),
                        Err(e) => tracing::debug!(tool = %tool, error = %e.message, "urgent-steer: background refused"),
                    }
                }
                if moved {
                    tracing::warn!(session = %session.id, turn = %turn_id, step, calls = running.len(), "urgent-steer: a blocker's steer sat unread; moved the running call to the background for it");
                    hub.append(
                        &session,
                        "mux",
                        "steer_unread_backgrounded",
                        json!({"promptId": prompt_id, "turnId": turn_id, "step": step, "toolCallIds": running}),
                    );
                    continue;
                }
                // Named as acpmux's: the agent's harness stops only a step waiting on the model,
                // and the turn it ends says acpmux stopped it, not the person (`STEP_BY_WATCHDOG`).
                let mut params = super::queue_edit::step_now_params(&session, &sid, &prompt_id);
                if let Some(o) = params.as_object_mut() { o.insert(("by").to_string(), json!(crate::claude_stdio::STEP_BY_WATCHDOG)); }
                let ask = child.request(method::MUX_STEP_NOW, params);
                let answer = tokio::time::timeout(STEP_NOW_WAIT, ask).await;
                let stopped = matches!(&answer, Ok(Ok(v)) if v["interrupted"] == true);
                let held = match &answer {
                    Ok(Ok(v)) => v.get("held").and_then(Value::as_str).map(str::to_owned),
                    _ => None,
                };
                tracing::warn!(session = %session.id, turn = %turn_id, step, stopped, held = ?held, "urgent-steer: a blocker's steer sat unread; asked to stop the agent's step for it");
                let mut record = json!({"promptId": prompt_id, "turnId": turn_id, "step": step, "stopped": stopped, "by": crate::claude_stdio::STEP_BY_WATCHDOG});
                if let Some(held) = held {
                    if let Some(o) = record.as_object_mut() { o.insert(("held").to_string(), json!(held)); }
                }
                hub.append(&session, "mux", "steer_unread_stepped", record);
            }
        });
    }
}

#[cfg(all(test, acpmux_tests_hub))]
#[path = "urgent_steer_tests.rs"]
mod tests;
