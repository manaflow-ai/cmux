//! OpenCode's Build and Plan are agents, not approval levels. These cmux-owned mode
//! picks use the same local person gesture as other Full access modes. Never send
//! them to the child or remember them as a mode to start the next agent in.

use super::*;

pub(super) fn pick(mode: &str) -> Option<PermissionPolicy> {
    match mode {
        "cmux-opencode-ask" => Some(PermissionPolicy::Ask),
        "cmux-opencode-full-access" => Some(PermissionPolicy::ApproveAll),
        _ => None,
    }
}

pub(super) async fn apply(
    hub: &Arc<Hub>,
    conn: &Conn,
    session: &Arc<crate::hub::Session>,
    policy: PermissionPolicy,
) -> Result<Value, RpcError> {
    if conn.origin != Origin::LocalApp || !conn.is_person() {
        return Err(crate::hub::person::person_required("changing OpenCode permissions"));
    }
    let meta = session.meta();
    if !crate::web_modes::policy_access::family_has_access(&crate::web_modes::family_of(&meta))
        || meta.remote_origin
        || meta.restricted
    {
        return Err(RpcError::invalid_params("expected a local OpenCode or DeepSeek chat"));
    }
    // Neither a stale menu nor a hand-written request can replace a locked or
    // intermediate policy with one of the two composer choices.
    let default = hub.config.read().await.permission_policy;
    let current = match meta.permission_policy.as_deref() {
        Some(value) => value.parse().map_err(RpcError::invalid_params)?,
        None => default,
    };
    if !matches!(current, PermissionPolicy::Ask | PermissionPolicy::ApproveAll) {
        return Err(RpcError::invalid_params("this chat has a different permission policy"));
    }
    if policy == PermissionPolicy::ApproveAll && !hub.full_access_allowed() {
        return Err(crate::hub::start_mode::full_access_off());
    }
    refuse_full_access_policy(hub, Some(policy))?;
    crate::hub::restricted::refuse_widening(&meta, policy)?;
    hub.set_policy_unless_moving(session, policy).await?;
    Ok(json!({"enforcement": hub.session_enforcement(&session.meta())}))
}
