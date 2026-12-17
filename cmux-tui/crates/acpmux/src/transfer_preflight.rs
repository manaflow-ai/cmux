//! The manifest a move's target is asked about before the source freezes or copies anything
//! (`_acpmux/transfer_preflight`, `hub/transfer_in.rs` `receive_admission`): what the chat's
//! `_acpmux/info` tells of it by then. Shared by `acpmux session move --dry-run`
//! (`cli/run/session_move_target_ask.rs`) and `cmux link agent move --preflight` (cmux-tui), so a
//! dry run and the app's preflight ask the target the same question.

use crate::session_env::inference;
use cmux_json::JsonSet as _;
use serde_json::{Value, json};

/// A daemon that predates a pinned route would ignore a new field on a v1 or v2 move.
/// Its schema check rejects v3 before importing anything, even through an old move client.
pub const TRANSFER_SCHEMA: &str = "acpmux.transfer.v1";
pub const DURABLE_TRANSFER_SCHEMA: &str = "acpmux.transfer.v2";
pub(crate) const INFERENCE_TRANSFER_SCHEMA: &str = "acpmux.transfer.v3";

pub(crate) fn schema(harness: &str, pinned: bool) -> &'static str {
    if pinned {
        INFERENCE_TRANSFER_SCHEMA
    } else if harness == "cmux-harness" {
        DURABLE_TRANSFER_SCHEMA
    } else {
        TRANSFER_SCHEMA
    }
}

/// The manifest `transfer_begin` would answer, as far as the chat's `_acpmux/info` tells it
/// before the freeze: its id, harness and schema, and the epoch the move would carry (one past
/// the chat's own; a source that does not report it sends none, and the target then does not
/// judge the epoch).
pub fn manifest(id: &str, info: &Value) -> Value {
    let harness = info.get("harness").and_then(Value::as_str).unwrap_or_default();
    let mode = info.get(inference::FIELD);
    let mut session = json!({"harness": harness});
    if let Some(mode) = mode {
        session.set(inference::FIELD, mode.clone());
    }
    let mut manifest =
        json!({"schema": schema(harness, mode.is_some()), "sessionId": id, "session": session});
    if let Some(epoch) = info.get("ownershipEpoch").and_then(Value::as_u64) {
        manifest.set("epoch", json!(epoch + 1));
    }
    // The agent its harness runs, when the chat's info says: the target names its own harness
    // for the same agent in a refusal, and checks `--as` against it.
    if let Some(family) = info.get("family").and_then(Value::as_str).filter(|f| !f.is_empty()) {
        manifest.set("harnessFamily", json!(family));
    }
    // The env names its first start had that it does not carry, and its preset: the target
    // names those a start there would lack (RFD 0181 B7, `session_manifest::env_to_ask`).
    let env = info.get("manifestEnv");
    if let Some(names) = env.and_then(|e| e.get("names")).filter(|n| n.is_array()) {
        manifest.set("env", names.clone());
        if let Some(preset) = env.and_then(|e| e.get("preset")).and_then(Value::as_str) {
            manifest.set("preset", json!(preset));
        }
    }
    manifest
}
