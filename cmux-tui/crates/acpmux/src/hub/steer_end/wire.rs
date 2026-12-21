//! Select the agent’s supported mid-turn protocol and interpret its receipt.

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
/// Not here: Claude Code (acpmux's own adapter says `steering.supported`), supported versions of codex-acp, and Gemini CLI ("gemini-cli"), whose ACP server aborts the running prompt when a new one
/// arrives, so a message sent mid-turn waits in acpmux's queue for the next turn.
const STEERS_UNADVERTISED: [&str; 2] = ["Antigravity ACP Server", "OpenCode"];

/// Whether the agent of `agentInfo` `info` steers without saying so ([`STEERS_UNADVERTISED`]).
pub(in crate::hub) fn steers_unadvertised(info: Option<&Value>) -> bool {
    steer_wire(info) == SteerWire::Prompt
        && info
            .and_then(|i| i.get("name"))
            .and_then(Value::as_str)
            .is_some_and(|name| STEERS_UNADVERTISED.contains(&name))
}

/// Whether the agent of `agentInfo` `info` answers a turn's earlier prompt `end_turn` as soon as a
/// steer arrives while the turn runs on (`agy acp`): that answer is a handoff, not the turn's end
/// (`HandoffSlot`). OpenCode and codex-acp answer every prompt when the turn really ends.
pub(in crate::hub) fn answers_earlier_prompt_early(info: Option<&Value>) -> bool {
    info.and_then(|i| i.get("name")).and_then(Value::as_str) == Some("Antigravity ACP Server")
}

/// The external adapter advertises _session/steering. A second session/prompt can cancel
/// the first. Before 2.4.0 even the extension can independently start an untracked turn
/// when the prompt is still starting or already over (codex-acp docs/steering.md).
/// The embedded cmux-codex-acp adapter has its own turn-id-bound prompt protocol.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub(in crate::hub) enum SteerWire {
    Prompt,
    Extension,
    OpenCode,
    Queue,
}

pub(in crate::hub) fn steer_wire(info: Option<&Value>) -> SteerWire {
    let Some(info) = info else {
        return SteerWire::Prompt;
    };
    match info.get("name").and_then(Value::as_str) {
        // OpenCode 2 rejects a second session/prompt while a tool runs.
        // It advertises _session/steering with injected/promptRequired.
        // The 1.x adapter instead accepts an overlapping session/prompt.
        Some("OpenCode") => {
            let major = info
                .get("version")
                .and_then(Value::as_str)
                .and_then(|v| v.split('.').next()?.parse::<u32>().ok());
            return if major.is_some_and(|n| n >= 2) {
                SteerWire::OpenCode
            } else {
                SteerWire::Prompt
            };
        }
        Some("@agentclientprotocol/codex-acp") => {}
        _ => return SteerWire::Prompt,
    }
    let version = info.get("version").and_then(Value::as_str).unwrap_or_default();
    let mut parts = version.split('.').map(|part| part.parse::<u32>().ok());
    match (parts.next(), parts.next(), parts.next(), parts.next()) {
        (Some(Some(major)), Some(Some(minor)), Some(Some(_)), None) if (major, minor) >= (2, 4) => {
            SteerWire::Extension
        }
        _ => SteerWire::Queue,
    }
}

pub(super) async fn extension_receipt(
    wire: SteerWire,
    child: &ChildAgent,
    session: &Session,
    turn_id: &str,
    send: impl std::future::Future<Output = Result<Value, RpcError>>,
) -> Result<Value, RpcError> {
    // timeout: this receipt only acknowledges injection. A broken adapter can leave the
    // queue waiting forever. An unknown receipt must never trigger a duplicate prompt.
    let receipt = tokio::time::timeout(std::time::Duration::from_secs(15), send)
        .await
        .map_err(|_| {
            RpcError::internal("steer.receipt_unknown: agent did not acknowledge steering")
        })?
        .and_then(extension_result)?;
    // OpenCode checks activity before it prepares the steer. If the
    // prompt ends meanwhile, it can reply "injected" to an idle queue
    // without resuming it. Never mark that as read or replay it.
    if wire == SteerWire::OpenCode
        && (!child.prompt_pending().await || session.turn().is_none_or(|t| t.turn_id != turn_id))
    {
        return Err(RpcError::internal(
            "steer.receipt_unknown: OpenCode completed before confirming the correction",
        ));
    }
    Ok(receipt)
}

pub(in crate::hub) fn extension_result(answer: Value) -> Result<Value, RpcError> {
    match answer.get("outcome").and_then(Value::as_str) {
        Some("injected") => Ok(json!({"stopReason": "steered"})),
        Some("promptRequired" | "failed") => {
            Err(RpcError::invalid_params(crate::claude_stdio::STEER_NO_TURN))
        }
        _ => Err(RpcError::internal(
            "steer.receipt_unknown: agent returned an unexpected steering outcome",
        )),
    }
}

/// Whether an ACP `initialize` result's agent steers mid-turn: it says so with
/// `_meta.steering.supported`, or is one of [`STEERS_UNADVERTISED`].
pub(in crate::hub) fn init_supports_steering(init: &Value) -> bool {
    (steer_wire(init.get("agentInfo")) != SteerWire::Queue
        && init.pointer("/_meta/steering/supported").and_then(Value::as_bool).unwrap_or(false))
        || steers_unadvertised(init.get("agentInfo"))
}
