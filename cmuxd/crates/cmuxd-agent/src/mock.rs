use crate::adapter::{
    AgentAdapter, AgentEvent, AgentSessionDriver, AgentStartSpec, BoxFuture, TurnControl,
};
use cmuxd_proto::{AgentKind, PermissionDecision};
use serde_json::json;
use std::time::Duration;

/// Deterministic mock agent adapter for fast tests, CI verification, and dry-run demos.
///
/// Prompt directives supported for deterministic testing:
/// - `[require-permission:<tool>]`: emits a tool call + permission request and blocks for approval.
/// - `[slow:<ms>]`: pauses in small steps so interrupt/cancel behavior is deterministically testable.
#[derive(Debug, Default)]
pub struct MockAgentAdapter;

struct MockSessionDriver;

impl AgentSessionDriver for MockSessionDriver {
    fn run_turn<'a>(
        &'a mut self,
        turn_id: String,
        prompt: String,
        ctrl: TurnControl,
    ) -> BoxFuture<'a, Result<(), String>> {
        Box::pin(run_mock_turn(turn_id, prompt, ctrl))
    }
}

impl AgentAdapter for MockAgentAdapter {
    fn kind(&self) -> AgentKind {
        AgentKind::Mock
    }

    fn create_session(&self, _spec: AgentStartSpec) -> Box<dyn AgentSessionDriver> {
        Box::new(MockSessionDriver)
    }
}

async fn run_mock_turn(
    turn_id: String,
    prompt: String,
    mut ctrl: TurnControl,
) -> Result<(), String> {
    if let Some(ms) = parse_directive_u64(&prompt, "[slow:") {
        let steps = (ms / 20).max(1);
        for step in 0..steps {
            if ctrl.is_cancelled() {
                ctrl.emit(AgentEvent::TurnCancelled { turn_id });
                return Ok(());
            }
            if step == 0 {
                ctrl.emit(AgentEvent::TextDelta {
                    turn_id: turn_id.clone(),
                    text: "working...".into(),
                });
            }
            tokio::select! {
                _ = ctrl.cancel.changed() => {
                    if *ctrl.cancel.borrow() {
                        ctrl.emit(AgentEvent::TurnCancelled { turn_id });
                        return Ok(());
                    }
                }
                _ = tokio::time::sleep(Duration::from_millis(20)) => {}
            }
        }
    }

    if let Some(tool) = parse_directive_str(&prompt, "[require-permission:") {
        let call_id = format!("call-{turn_id}");
        let req_id = format!("perm-{turn_id}");
        ctrl.emit(AgentEvent::ToolCallRequested {
            turn_id: turn_id.clone(),
            call_id: call_id.clone(),
            tool: tool.clone(),
            input: json!({ "prompt": prompt }),
        });
        ctrl.emit(AgentEvent::PermissionRequested {
            turn_id: turn_id.clone(),
            request_id: req_id.clone(),
            tool: tool.clone(),
            summary: format!("Allow mock tool `{tool}`?"),
        });

        let Some(decision) = ctrl.wait_permission(&req_id).await else {
            ctrl.emit(AgentEvent::TurnCancelled { turn_id });
            return Ok(());
        };
        ctrl.emit(AgentEvent::PermissionResolved {
            turn_id: turn_id.clone(),
            request_id: req_id,
            decision,
        });

        let approved = decision == PermissionDecision::Allow;
        ctrl.emit(AgentEvent::ToolCallFinished {
            turn_id: turn_id.clone(),
            call_id,
            ok: approved,
            output: if approved {
                json!({ "status": "executed" })
            } else {
                json!({ "status": "denied_by_user" })
            },
        });
    }

    ctrl.emit(AgentEvent::TextDelta {
        turn_id: turn_id.clone(),
        text: format!("ack: {prompt}"),
    });
    ctrl.emit(AgentEvent::TurnCompleted {
        turn_id,
        summary: format!("completed: {prompt}"),
    });
    Ok(())
}

fn parse_directive_str(prompt: &str, prefix: &str) -> Option<String> {
    let start = prompt.find(prefix)? + prefix.len();
    let rest = &prompt[start..];
    let end = rest.find(']')?;
    Some(rest[..end].to_string())
}

fn parse_directive_u64(prompt: &str, prefix: &str) -> Option<u64> {
    parse_directive_str(prompt, prefix)?.parse().ok()
}
