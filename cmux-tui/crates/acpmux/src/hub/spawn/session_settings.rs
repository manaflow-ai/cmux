//! A chat's private routing choices travel as ACP metadata or launch settings.
//! Never expose the route or its history as a child process variable.

use super::{HarnessProfile, SessionMeta};
use crate::session_env::inference;
use serde_json::{Value, json};

/// An explicit Cloud inference route is only safe when the child bridge has
/// advertised the matching ACP metadata feature in its own initialize reply.
/// Older bridges do not understand the field and would otherwise silently use
/// their default route.
pub(in crate::hub) fn require_cloud_mode_feature(
    meta: &SessionMeta,
    init: &Value,
) -> Result<bool, crate::rpc::RpcError> {
    require_cloud_mode_feature_for(
        &meta.harness,
        meta.session_env.get(inference::KEY).map(String::as_str),
        init,
    )
}

fn require_cloud_mode_feature_for(
    harness: &str,
    mode: Option<&str>,
    init: &Value,
) -> Result<bool, crate::rpc::RpcError> {
    let supported = init
        .pointer("/_meta/acpmux/features")
        .and_then(Value::as_array)
        .is_some_and(|features| features.iter().any(|f| f.as_str() == Some(inference::FIELD)));
    if !supported && harness == crate::config::CLOUD_V2_PROFILE && mode.is_some() {
        return Err(unsupported_cloud_mode());
    }
    Ok(supported)
}

pub(in crate::hub) fn unsupported_cloud_mode() -> crate::rpc::RpcError {
    crate::rpc::RpcError::invalid_params(
        "The selected inference route is unavailable in this Cloud ACP bridge.",
    )
    .with_data(json!({
        "reason": "peerFeature.unsupported",
        "features": [inference::FIELD],
    }))
}

pub(in crate::hub) fn send_cloud_mode(meta: &SessionMeta, params: &mut Value) {
    if meta.harness == crate::config::CLOUD_V2_PROFILE
        && let Some(mode) = meta.session_env.get(inference::KEY)
    {
        crate::hub::merge_mux_meta(params, json!({(inference::FIELD): mode}));
    }
}

/// Replay the model with its saved reasoning effort and the chat's own Cloud route.
pub(in crate::hub) fn replay_model(meta: &SessionMeta, sid: &str, model: &str) -> Value {
    let mut params = json!({"sessionId": sid, "modelId": model});
    if let Some(tier) = crate::hub::meta_effort::current(meta) {
        params["_meta"] = json!({"reasoningEffort": tier});
    }
    send_cloud_mode(meta, &mut params);
    params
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

/// Managed settings override even the final inline Claude settings. Apply the
/// same launch and pre-exec checks to interactive and owner-bound cmux models.
pub(super) fn apply_route(
    meta: &SessionMeta,
    profile: &mut HarnessProfile,
    root: &std::path::Path,
) -> Result<(), crate::rpc::RpcError> {
    inference::apply(&meta.session_env, &meta.harness, profile)?;
    if meta.session_env.contains_key(inference::KEY) && inference::local_harness(&meta.harness) {
        if crate::claude_cloud_auth::managed_model_override(root, &profile.env, &meta.cwd) {
            return Err(crate::rpc::RpcError::invalid_params(
                "cmux models cannot use app credentials with managed Claude provider settings",
            ));
        }
        profile.env.insert(crate::config::chief_builtins::cloud::OWNER_MODEL.into(), "1".into());
    }
    Ok(())
}

#[cfg(all(test, acpmux_tests_hub))]
mod tests {
    use super::*;
    use serde_json::json;

    #[test]
    fn explicit_cloud_mode_requires_the_child_feature() {
        let old = json!({"protocolVersion": 1});
        let err =
            require_cloud_mode_feature_for(crate::config::CLOUD_V2_PROFILE, Some("free"), &old)
                .unwrap_err();
        let data = err.data.unwrap();
        assert_eq!(data["reason"], "peerFeature.unsupported");
        assert_eq!(data["features"], json!([inference::FIELD]));

        let current = json!({"_meta": {"acpmux": {"features": [inference::FIELD]}}});
        require_cloud_mode_feature_for(crate::config::CLOUD_V2_PROFILE, Some("free_zdr"), &current)
            .unwrap();
    }

    #[test]
    fn ordinary_and_non_cloud_starts_keep_working_without_the_feature() {
        let old = json!({"protocolVersion": 1});
        require_cloud_mode_feature_for(crate::config::CLOUD_V2_PROFILE, None, &old).unwrap();
        require_cloud_mode_feature_for("claude", Some("free"), &old).unwrap();
    }
}
