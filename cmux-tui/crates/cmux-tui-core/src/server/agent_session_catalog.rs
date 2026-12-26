//! The agents a new chat of this machine can start, and their models (`agent-session-catalog-v1`),
//! for a caller that never reaches acpmux itself: a signed-in browser (web_carrier.rs).
//!
//! `agent-session-catalog {}` answers `{harnesses: [{id, name, default, model, models: [{id,
//! name}], sign_in}]}` from acpmux's `_acpmux/models` of this machine alone. `model` is the agent's
//! default model id or null; `models` is what the Mac's own menu lists, without the ones this
//! account cannot use; `sign_in` says the agent must be signed in on this machine first. Ids and
//! names only: no program, argument, folder, environment or probe text is in it. Nothing starts.

use std::sync::Arc;

use serde_json::{Value, json};

use super::agent_session_link::AcpmuxSocket;
use super::{CALL_TIMEOUT, MessageWriter, Refusal, WORKER_STACK_BYTES, ok, refuse};
use crate::mux::Mux;

pub const AGENT_SESSION_CATALOG_CAPABILITY: &str = "agent-session-catalog-v1";

/// Models one agent lists at most.
const MAX_MODELS: usize = 200;

/// `agent-session-catalog` of a trusted local connection (the parent checked trust).
pub(super) fn catalog(
    mux: &Arc<Mux>,
    id: Option<Value>,
    socket: AcpmuxSocket,
    writer: &MessageWriter,
) -> bool {
    let (worker_mux, worker_writer, worker_id) = (mux.clone(), writer.clone(), id.clone());
    let spawned = std::thread::Builder::new()
        .name("mux-agent-catalog".into())
        .stack_size(WORKER_STACK_BYTES)
        .spawn(move || {
            let answer =
                super::agent_session_start::connect(&worker_mux, &socket).and_then(|link| {
                    let answer =
                        link.call("_acpmux/models", json!({"localOnly": true}), CALL_TIMEOUT);
                    link.close();
                    answer.map_err(Refusal::of)
                });
            match answer {
                Ok(models) => ok(&worker_writer, worker_id, plain(&models)),
                Err(refusal) => refuse(&worker_writer, worker_id, refusal),
            };
        });
    if spawned.is_err() {
        return refuse(writer, id, Refusal::Limit);
    }
    true
}

/// acpmux's answer as the caller gets it: built field by field, so what acpmux adds later stays here.
fn plain(models: &Value) -> Value {
    let rows = models.get("harnesses").and_then(Value::as_array);
    let harnesses: Vec<Value> = rows.into_iter().flatten().filter_map(harness).collect();
    json!({"harnesses": harnesses})
}

fn harness(row: &Value) -> Option<Value> {
    let text = |at: &str| row.pointer(at).and_then(Value::as_str).filter(|text| !text.is_empty());
    let yes = |at: &str| row.get(at).and_then(Value::as_bool) == Some(true);
    let id = text("/harness")?;
    let menu = row.get("topModels").and_then(Value::as_array);
    let models: Vec<Value> = row
        .get("models")
        .and_then(Value::as_array)
        .into_iter()
        .flatten()
        .filter(|model| model.get("unavailable").is_none_or(Value::is_null))
        .filter(|model| {
            menu.is_none_or(|menu| {
                menu.is_empty() || model.get("id").is_some_and(|id| menu.contains(id))
            })
        })
        .filter_map(|model| {
            let id = model.get("id").and_then(Value::as_str).filter(|id| !id.is_empty())?;
            let name = model.get("name").and_then(Value::as_str).filter(|name| !name.is_empty());
            Some(json!({"id": id, "name": name.unwrap_or(id)}))
        })
        .take(MAX_MODELS)
        .collect();
    Some(json!({
        "id": id,
        "name": text("/catalog/name").unwrap_or(id),
        "default": yes("isDefault"),
        "model": text("/catalog/defaultModel"),
        "models": models,
        "sign_in": yes("probeSignIn"),
    }))
}

#[cfg(test)]
#[path = "agent_session_catalog_tests.rs"]
mod tests;
