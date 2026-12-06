//! The request-level members of `action.run` and `action.batch`.
//!
//! - `caller` (Swift `ControlCaller.init?(_ params:)`): who sent the request,
//!   `{agent_session?, terminal_id?, workspace?, home_chat}`; an empty string is none. Null when
//!   the request names none; a malformed one is refused, never ignored (`expected_json_object`
//!   with data `{param: "caller"}`, `must_be_string` or `must_be_boolean` with the member's
//!   path, `caller_unnamed` when it names none of `agent_session`, `terminal_id`, `home_chat`).
//! - `ops` (Swift `ControlRouter.batchOps`): a non-empty array of objects, none carrying a
//!   batch-level member (`batch_ops_shape`, `batch_member_per_op` with the member; `op` is the
//!   index of the op refused).

use serde_json::{Map, Value, json};

use crate::Refusal;

/// Members that apply to the whole batch: an op that carries one is refused.
pub const BATCH_LEVEL_MEMBERS: &[&str] = &["wait", "idempotency_key", "after", "caller", "atomic"];

/// The request's `caller`, null when it names none.
pub fn caller(params: &Map<String, Value>) -> Result<Value, Refusal> {
    let members = match params.get("caller") {
        None | Some(Value::Null) => return Ok(Value::Null),
        Some(Value::Object(members)) => members,
        Some(_) => {
            return Err(Refusal::new("expected_json_object", &[]).with(json!({"param": "caller"})));
        }
    };
    let mut caller = Map::new();
    for name in ["agent_session", "terminal_id", "workspace"] {
        match members.get(name) {
            None | Some(Value::Null) => {}
            Some(Value::String(text)) if text.is_empty() => {}
            Some(Value::String(text)) => {
                caller.insert(name.into(), text.clone().into());
            }
            Some(_) => return Err(Refusal::new("must_be_string", &[&format!("caller.{name}")])),
        }
    }
    let home_chat = match members.get("home_chat") {
        None | Some(Value::Null) => false,
        Some(Value::Bool(flag)) => *flag,
        Some(_) => return Err(Refusal::new("must_be_boolean", &["caller.home_chat"])),
    };
    caller.insert("home_chat".into(), home_chat.into());
    if !caller.contains_key("agent_session") && !caller.contains_key("terminal_id") && !home_chat {
        return Err(Refusal::new("caller_unnamed", &[]));
    }
    Ok(Value::Object(caller))
}

/// How many ops `params.ops` holds, once each is an object without a batch-level member.
pub fn batch_ops(params: &Map<String, Value>) -> Result<usize, Refusal> {
    let items = match params.get("ops") {
        Some(Value::Array(items)) if !items.is_empty() => items,
        _ => return Err(Refusal::new("batch_ops_shape", &[])),
    };
    for (index, item) in items.iter().enumerate() {
        let Value::Object(op) = item else {
            return Err(Refusal::new("batch_ops_shape", &[]).at_op(index));
        };
        if let Some(member) = BATCH_LEVEL_MEMBERS.iter().find(|member| op.contains_key(**member)) {
            return Err(Refusal::new("batch_member_per_op", &[member]).at_op(index));
        }
    }
    Ok(items.len())
}

#[cfg(test)]
#[path = "request_tests.rs"]
mod tests;
