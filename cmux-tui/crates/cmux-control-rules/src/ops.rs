//! The JSON ops the app calls through the app FFI's JSON channel (cmux-layout-reducer-ffi
//! `cmux_layout_reducer_json`, ops `control_rules_*`). Every op is pure. A refusal answers
//! `{error: {id, args, data?, op?}}`, an `invalid_params` the app words in its own strings.
//!
//! | op | request | reply |
//! | --- | --- | --- |
//! | `control_rules_validate` | `{action, params, known_kinds}` | `{request}` or `{error}`; see [`crate::validate`] |
//! | `control_rules_caller` | `{params}` | `{caller}` (null when none is named) or `{error}`; see [`crate::request`] |
//! | `control_rules_batch_ops` | `{params}` | `{count}` or `{error}`; see [`crate::request`] |
//! | `control_rules_normalized_kind` | `{kind}` | `{kind}`: case, `-` and `_` dropped |

use serde_json::{Value, json};

/// A request the op cannot read: the app sent the wrong shape.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum OpError {
    Unknown(String),
    Invalid(String),
}

impl std::fmt::Display for OpError {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        match self {
            Self::Unknown(op) => write!(f, "unknown op {op}"),
            Self::Invalid(why) => write!(f, "invalid request: {why}"),
        }
    }
}

impl std::error::Error for OpError {}

/// Whether `op` is one of these rules' ops.
pub fn serves(op: &str) -> bool {
    op.starts_with("control_rules_")
}

/// Runs `op` on `request` (a JSON object; null means `{}`).
pub fn call(op: &str, request: Value) -> Result<Value, OpError> {
    let request = if request.is_null() { json!({}) } else { request };
    let params = || request.get("params").and_then(Value::as_object).cloned().unwrap_or_default();
    let answer = |result: Result<Value, crate::Refusal>, key: &str| match result {
        Ok(value) => json!({ key: value }),
        Err(refusal) => json!({ "error": refusal.json() }),
    };
    match op {
        "control_rules_validate" => crate::validate::validate(&request),
        "control_rules_caller" => Ok(answer(crate::request::caller(&params()), "caller")),
        "control_rules_batch_ops" => {
            Ok(answer(crate::request::batch_ops(&params()).map(Value::from), "count"))
        }
        "control_rules_normalized_kind" => {
            let kind = request
                .get("kind")
                .and_then(Value::as_str)
                .ok_or_else(|| OpError::Invalid("expected a `kind`".into()))?;
            Ok(json!({ "kind": crate::validate::normalized_kind(kind) }))
        }
        _ => Err(OpError::Unknown(op.to_owned())),
    }
}
