//! Route resolution and binding helpers for `session/fork` account switches (`hub/fork.rs`).

use super::*;

/// Validates and resolves an explicit account route target (`_meta.acpmux.routeId`) before a fork
/// is created. `None` picks the family's built-in CLI login route so family defaults do not
/// override the forked chat.
pub(super) async fn resolve_route(
    cfg: &crate::config::Config,
    family: &str,
    profile: &crate::config::HarnessProfile,
    requested: Option<&Option<String>>,
) -> Result<Option<Option<String>>, RpcError> {
    let Some(requested) = requested else { return Ok(None) };
    let (dir, state) = crate::routes::places(cfg);
    let fam = family.to_owned();
    let prof = profile.clone();
    let req = requested.clone();
    let binding = tokio::task::spawn_blocking(move || {
        crate::route_account::resolve_fork_route(
            dir.as_deref(),
            &state,
            &fam,
            &prof,
            req.as_deref(),
        )
    })
    .await
    .map_err(|e| RpcError::internal(e.to_string()))?
    .map_err(|e| crate::hub::route_error(&e))?;
    Ok(Some(binding))
}

/// Parent model inherited when switching accounts on the same harness with no explicit model.
pub(super) fn inherited_model(
    same_harness: bool,
    parent: &crate::store::SessionMeta,
) -> Option<String> {
    if !same_harness {
        return None;
    }
    // Else wherever the harness reports it: one that has it as a config option lists no
    // `models`, and the fork ran at the new account's default model.
    let listed = parent.models.as_ref().and_then(|m| m.get("currentModelId"));
    listed
        .and_then(Value::as_str)
        .map(str::to_owned)
        .or_else(|| super::super::model_options::current_model(parent))
}

/// Applies an explicit fork route binding, or copies the parent's chat route binding when staying
/// in the same family.
pub(super) async fn bind_fork_route(
    hub: &Hub,
    parent_id: &str,
    new_id: &str,
    parent_family: &str,
    target_family: Option<&str>,
    route_override: Option<&Option<String>>,
) -> Result<(), RpcError> {
    if let Some(route_override) = route_override {
        let (_, home) = crate::routes::places(&*hub.config.read().await);
        let binding = format!("chat:{new_id}");
        crate::routes::set_binding(&home, &binding, route_override.as_deref())
            .map_err(|e| RpcError::internal(format!("binding fork route: {e}")))?;
    } else if target_family.is_none_or(|family| family == parent_family) {
        let (_, home) = crate::routes::places(&*hub.config.read().await);
        crate::routes::copy_chat_binding(&home, parent_id, new_id)
            .map_err(|e| RpcError::internal(format!("copying chat route binding: {e}")))?;
    }
    Ok(())
}

/// A fork onto another harness (`session/fork` with `_meta.acpmux.harness`): the person picked
/// another harness's model in a started chat and sent a message (Leo 2026-11-11: "if i switch to
/// a different model in a chat, it should just be able to seamlesly within the same pane do
/// stuff"). The fork runs that harness, starts on `model`, shows the chat's history by reference
/// as any fork does, and its first prompt carries the chat's transcript to the new agent
/// (`rehydrate`): no agent can resume another harness's conversation.
#[derive(Debug, Clone, Default)]
pub struct Retarget {
    /// A family or profile name, as `session/new` takes it; empty for the chat's own (a model
    /// change only).
    pub harness: String,
    /// The model the fork runs, on that harness or the chat's own (`fork_model.rs`): as the
    /// harness lists it, `HARNESS/MODEL` as `-m` spells it too, else the fork is refused.
    pub model: Option<String>,
    /// Target account route (`Some(Some(id))` or `Some(None)` for built-in login).
    pub route: Option<Option<String>>,
    /// A remote device (the Web, or a peer forwarding for it) asked: the new harness starts as a
    /// chat that device starts would (`session/new`), remote-origin and in a reviewed asking
    /// mode the server settles (`remote_guard.rs` `settle_web_session_mode`), never in this
    /// Mac's start mode.
    pub remote: bool,
    /// The person picked it in this Mac's model menu (a person connection, not the Web): a
    /// harness with no mode that asks as much as the chat runs at its own level, as a new chat
    /// they start on it does. An agent's fork (`acpmux session fork`) is still refused
    /// (`subsession_guard.rs` `hold_mode`).
    pub person: bool,
}

/// The new harness a [`Retarget`] resolves to.
pub(super) struct Target {
    /// The fork runs as a remote-origin chat ([`Retarget::remote`], or its parent was one).
    pub(super) remote: bool,
    pub(super) agent: String,
    pub(super) profile: crate::config::HarnessProfile,
    pub(super) family: String,
    pub(super) spawn_model: bool,
    pub(super) model: Option<String>,
    /// The names its model may be prefixed with (`fork_model::listed_model`): the harness as
    /// asked, its profile and its family.
    pub(super) heads: Vec<String>,
    /// The switch named its model (`Retarget::model`): a harness that cannot run it fails the
    /// switch, as an explicit model fails `session/new`, rather than running its own default.
    pub(super) explicit_model: bool,
    /// [`Retarget::person`].
    pub(super) person: bool,
    pub(super) route: Option<Option<String>>,
}
