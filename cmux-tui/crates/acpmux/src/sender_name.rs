//! Validation shared by prompt provenance and the hub's agent-message digest.

use crate::rpc::RpcError;
use serde_json::{Value, json};

/// Longest sender name in `_meta.acpmux.fromAgent`, in characters.
pub const MAX_FROM_AGENT_CHARS: usize = 64;

/// `_meta.acpmux.fromAgent` of a `session/prompt`: `None` when absent or null.
pub fn declared_sender(params: &Value) -> Result<Option<String>, RpcError> {
    match params.pointer("/_meta/acpmux/fromAgent") {
        None | Some(Value::Null) => Ok(None),
        Some(Value::String(name))
            if !name.trim().is_empty()
                && name.chars().count() <= MAX_FROM_AGENT_CHARS
                && !name.chars().any(|c| c.is_control()) =>
        {
            Ok(Some(name.trim().to_owned()))
        }
        Some(_) => Err(RpcError::invalid_params(format!(
            "fromAgent must be one line of 1 to {MAX_FROM_AGENT_CHARS} characters"
        ))
        .with_data(json!({"reason": "from_agent.value_refused"}))),
    }
}
