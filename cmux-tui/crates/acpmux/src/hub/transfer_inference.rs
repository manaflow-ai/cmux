//! A pinned route travels in the move manifest and the frozen session.json. Move to Cloud
//! drops sessionEnv on purpose. Only the choice agreed by both documents can restore it.

use super::{RpcError, SessionMeta, Value, transfer_error};
use crate::session_env::inference;
use crate::transfer_preflight::{
    DURABLE_TRANSFER_SCHEMA, INFERENCE_TRANSFER_SCHEMA, TRANSFER_SCHEMA,
};
use cmux_json::JsonSet as _;
use std::collections::BTreeMap;

/// The Cloud guard strips sessionEnv. Keep the validated choice outside that map so
/// the receiver can compare the frozen session with the manifest after scrubbing.
pub(in crate::hub) fn frozen_session(meta: &SessionMeta) -> anyhow::Result<Vec<u8>> {
    let Some(mode) = inference::stored(&meta.session_env) else {
        return Ok(serde_json::to_vec_pretty(meta)?);
    };
    inference::for_transfer(&meta.session_env, &meta.harness)?;
    let mut carried = serde_json::to_value(meta)?;
    carried.set(inference::FIELD, Value::String(mode.to_owned()));
    Ok(serde_json::to_vec_pretty(&carried)?)
}

pub(super) fn manifest_mode(manifest: &Value) -> Result<Option<&str>, RpcError> {
    let mode = inference::requested(manifest.get("session"))?;
    match (manifest.get("schema").and_then(Value::as_str), mode) {
        (Some(TRANSFER_SCHEMA | DURABLE_TRANSFER_SCHEMA), None) => Ok(None),
        (Some(INFERENCE_TRANSFER_SCHEMA), Some(_)) => Ok(mode),
        _ => Err(transfer_error("schema", "unsupported move schema or missing inference mode")),
    }
}

type RestoredRoute = Option<BTreeMap<String, String>>;

/// Check before replacing another copy or installing any credentials. A legacy manifest
/// cannot downgrade a pinned bundle, even when a bridge scrubbed the private env.
pub(super) fn check_bundle(
    manifest: &Value,
    raw: &[u8],
    guarded: bool,
) -> Result<(SessionMeta, RestoredRoute), RpcError> {
    let invalid = |e| transfer_error("schema", format!("invalid session metadata: {e}"));
    let meta: SessionMeta = serde_json::from_slice(raw).map_err(invalid)?;
    let mode = manifest_mode(manifest)?;
    let mismatch = || transfer_error("schema", "inference mode does not match the moved chat");
    let carried: Value = serde_json::from_slice(raw).map_err(invalid)?;
    if inference::requested(Some(&carried))? != mode {
        return Err(mismatch());
    }
    let env = inference::for_transfer(&meta.session_env, &meta.harness)?;
    let saved = inference::stored(&env);
    if saved != mode && (saved.is_some() || !guarded) {
        return Err(mismatch());
    }
    // A guarded move has discarded all launch settings by the time this is applied.
    // If the target substituted a harness, it must preserve the active/history distinction.
    let lands = manifest.get("asHarness").and_then(Value::as_str).unwrap_or(&meta.harness);
    let restore = if let Some(mode) = mode {
        let route = inference::for_harness(mode, &meta.harness);
        if route != inference::for_harness(mode, lands) {
            return Err(mismatch());
        }
        guarded.then_some(route)
    } else {
        None
    };
    Ok((meta, restore))
}

#[cfg(all(test, acpmux_tests_hub))]
#[path = "transfer_inference_tests.rs"]
mod tests;
