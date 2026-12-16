//! A chat's private routing choices travel as ACP metadata or launch settings.
//! Never expose the route or its history as a child process variable.

use super::{HarnessProfile, SessionMeta};
use crate::session_env::inference;
use serde_json::{Value, json};

pub(super) fn send_cloud_mode(meta: &SessionMeta, params: &mut Value) {
    if meta.harness == crate::config::CLOUD_V2_PROFILE
        && let Some(mode) = meta.session_env.get(inference::KEY)
    {
        crate::hub::merge_mux_meta(params, json!({(inference::FIELD): mode}));
    }
}

/// The session's own env last, over the preset, never expanded: its
/// values were checked as given (session_env.rs).
pub(super) fn apply_env(
    meta: &SessionMeta,
    requested_claude_team: bool,
    profile: &mut HarnessProfile,
) {
    for (k, v) in &meta.session_env {
        if k == inference::KEY
            || k == inference::HISTORY
            || (requested_claude_team && k == "CMUX_CLAUDE_AUTH")
        {
            continue;
        }
        profile.env.insert(k.clone(), v.clone());
    }
}
