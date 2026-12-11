//! `acp.session.fork`'s params.

use schemars::JsonSchema;
use serde::{Deserialize, Serialize};
use serde_json::Value;

/// `acp.session.fork`: a completed-turn, live, or before-prompt fork.
/// Before-prompt requests require requestId and omit both throughSeq and live.
#[derive(Debug, Clone, Serialize, Deserialize, JsonSchema)]
#[serde(rename_all = "camelCase")]
#[schemars(deny_unknown_fields)]
pub struct ForkParams {
    pub session_id: String,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub through_seq: Option<u64>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub live: Option<bool>,
    /// Recorded prompt identity, nonempty and at most 512 UTF-8 bytes. Claude/Codex only.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub before_prompt_id: Option<String>,
    /// Persisted retry identity, nonempty and at most 512 UTF-8 bytes; scoped to the source.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub request_id: Option<String>,
    /// The caller's name for this fork while it is made, at most 128 bytes: `_acpmux/kill` with
    /// `cancelFork` and this token stops it, or takes it back once made (`hub/fork_cancel.rs`).
    #[serde(skip_serializing_if = "Option::is_none")]
    pub cancel_token: Option<String>,
    /// With `live`: the harness the fork runs on, carrying the conversation over (a model switch).
    #[serde(skip_serializing_if = "Option::is_none")]
    pub harness: Option<String>,
    /// The model the fork starts on, at most 256 bytes: with `harness` that harness's, else the
    /// chat's own harness's (set before the reply, or the fork is refused and removed).
    #[serde(skip_serializing_if = "Option::is_none")]
    pub model: Option<String>,
    /// With `live`: fork one of the chat's subagents into a chat of its own, from the subagent's
    /// own conversation, not the chat's (`hub/fork_subagent.rs`). The id `_meta.acpmux.subagents`
    /// names it by, or its `agentId` (a Claude agent's id; a Codex child's thread id is its id).
    /// A Claude Code or Codex chat only; a running subagent forks through its last settled step.
    /// Capability `acp.session.fork.subagent.v1`.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub subagent_id: Option<String>,
    /// With `live`: the permission mode the fork starts in, one of the modes the chat's harness
    /// lists (`modes.availableModes`); another is refused. Capability `acp.session.fork.subagent.v1`.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub mode: Option<String>,
    /// With `harness`: the fork takes the chat's place in its pane (the pane's switch); the chat's
    /// waiting continuation stops once the fork is made (`server/fork_through.rs` `replaced`).
    #[serde(skip_serializing_if = "Option::is_none")]
    pub replaces: Option<bool>,
    #[serde(rename = "_meta", skip_serializing_if = "Option::is_none")]
    pub meta: Option<Value>,
}
