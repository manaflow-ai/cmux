//! Project mesh requests onto the same allowlist at both ends of the connection.

use super::{RpcError, Value, crossing, json, method};
use crate::session_env::inference;
use serde_json::Map;

/// Only the selected route may cross with a model change. The receiving daemon supplies
/// the session, harness and authority, even for a hand-crafted request that skipped the sender.
pub(super) fn project(m: &str, params: &Value) -> Result<Map<String, Value>, RpcError> {
    let mut picked = Map::new();
    for key in crossing(m) {
        if let Some(value) = params.get(*key) {
            picked.insert((*key).to_owned(), value.clone());
        }
    }
    if m == method::SESSION_SET_MODEL
        && let Some(mode) = inference::requested(params.pointer("/_meta/acpmux"))?
    {
        picked.insert("_meta".into(), json!({"acpmux": {"inferenceMode": mode}}));
    }
    Ok(picked)
}

pub(super) fn body_checked(m: &str, params: &Value) -> Result<String, RpcError> {
    let picked = project(m, params)?;
    // Version 2 is an explicit wire commitment that the receiver understands the
    // inference route metadata. Older receivers reject unknown envelope versions
    // before projecting the params, so they cannot silently fall back to their
    // default route.
    let version = if picked.contains_key("_meta") { 2 } else { 1 };
    Ok(json!({"version": version, "method": m, "params": picked, "parts": true}).to_string())
}

/// Validate the envelope before the receiver projects its allowlisted params. A version-1
/// receiver must refuse a pinned route instead of treating it as an ordinary model change.
pub(super) fn validate_version(version: u64, m: &str, params: &Value) -> Result<(), String> {
    let mode = if m == method::SESSION_SET_MODEL {
        inference::requested(params.pointer("/_meta/acpmux")).map_err(|error| error.message)?
    } else {
        None
    };
    match (version, m, mode) {
        (1, _, None) | (2, method::SESSION_SET_MODEL, Some(_)) => Ok(()),
        (1, _, Some(_)) => Err("inference metadata requires read body version 2".into()),
        (2, method::SESSION_SET_MODEL, None) => {
            Err("version 2 requires an explicit inference mode".into())
        }
        _ => Err("unsupported read body version".into()),
    }
}
