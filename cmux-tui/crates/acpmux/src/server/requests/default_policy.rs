//! The default permission policy request (`_acpmux/set_default_policy`): `{policy}`.

use super::*;

/// Set this machine's default permission policy and save it.
pub(super) async fn set(hub: &Arc<Hub>, params: &Value) -> Result<Value, RpcError> {
    let policy: PermissionPolicy = str_param(params, "policy")
        .ok_or_else(|| RpcError::invalid_params("policy is required"))?
        .parse()
        .map_err(RpcError::invalid_params)?;
    refuse_full_access_policy(hub, Some(policy))?;
    {
        let mut cfg = hub.config.write().await;
        cfg.permission_policy = policy;
        hub.permission_defaults_changed();
        cfg.save().map_err(|e| RpcError::internal(format!("save permission policy: {e}")))?;
    }
    // deny-all and review are lockdowns: every chat without a policy of its own follows
    // them (`hub/policy_mode.rs`).
    if matches!(policy, PermissionPolicy::DenyAll | PermissionPolicy::Review) {
        hub.follow_default_policy().await;
    } else if policy == PermissionPolicy::ApproveAll {
        hub.approve_pending_default_tools().await;
    }
    Ok(json!({"policy":policy.to_string()}))
}
