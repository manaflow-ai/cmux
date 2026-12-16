//! Project mesh requests onto the same allowlist at both ends of the connection.

use super::{RpcError, Value, hub_wait, json, method, pages};
use crate::session_env::inference;
use serde_json::Map;

/// The params of an events read that go across. The session is the target's; nothing else is
/// taken from the asker.
const EVENT_PARAMS: &[&str] = &[
    "afterSeq",
    "beforeSeq",
    "limit",
    "kinds",
    "maxBytes",
    "recordMaxBytes",
    "match",
    "promptIndex",
    "includeReplies",
    "subagent",
    "waitLogs",
];

/// The params of `m` that go across: a page's, a history's count of turns, else none.
fn crossing(m: &str) -> &'static [&'static str] {
    match m {
        _ if pages(m) => EVENT_PARAMS,
        method::MUX_HISTORY => &["limit"],
        method::MUX_SESSION_SEARCH => &["query", "role", "sinceMs", "limit", "withTurnTime"],
        method::MUX_RENAME => &["newName", "to", "newHandle"],
        method::MUX_RETRY => &["subagentId"],
        method::MUX_SESSION_HOLD => &["held"],
        method::MUX_TAG => &["set", "remove", "ttlSeconds"],
        method::MUX_LAST => &["count"],
        method::MUX_PERMISSION_GROUPS => &["groupId"],
        method::MUX_WAIT => hub_wait::CROSSING,
        method::SESSION_SET_MODEL => &["modelId"],
        method::SESSION_SET_CONFIG_OPTION => &["configId", "value"],
        _ => &[],
    }
}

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
    let version =
        (m == method::SESSION_SET_MODEL && picked.get("_meta").is_some()).then_some(2).unwrap_or(1);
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
    if version == 1 {
        if m == method::SESSION_SET_MODEL && mode.is_some() {
            return Err("inference metadata requires read body version 2".into());
        }
        return Ok(());
    }
    if version == 2 {
        if m == method::SESSION_SET_MODEL {
            if mode.is_none() {
                return Err("version 2 requires an explicit inference mode".into());
            }
            return Ok(());
        }
        return Err("unsupported read body version".into());
    }
    Err("unsupported read body version".into())
}
