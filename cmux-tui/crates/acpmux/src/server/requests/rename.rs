//! The rename request (`_acpmux/rename`): a chat's name, spoken handle or icon.

use super::*;

/// `_acpmux/rename`: a chat's name, or its spoken handle (`newHandle`).
pub(super) async fn rename(hub: &Arc<Hub>, params: &Value) -> Result<Value, RpcError> {
    let s = hub.resolve(session_key(params)?)?;
    // `newIcon`: the icon every surface draws for it (`session_icon.rs`), alone or with a
    // new handle; null or "none" clears it.
    let icon = match params.get("newIcon") {
        None => None,
        Some(Value::Null) => Some(None),
        Some(Value::String(raw)) if crate::session_icon::clears(raw) => Some(None),
        Some(Value::String(raw)) => {
            let (id, name) =
                s.read_meta(|m| (m.id.clone(), m.handle.clone().unwrap_or_else(|| m.name.clone())));
            let name = params.get("newHandle").and_then(Value::as_str).unwrap_or(&name);
            Some(Some(
                crate::session_icon::SessionIcon::parse(raw, &id, name)
                    .map_err(RpcError::invalid_params)?,
            ))
        }
        Some(_) => {
            return Err(RpcError::invalid_params("newIcon must be a string or null"));
        }
    };
    if params.get("newHandle").is_some() || icon.is_some() {
        if params.get("newName").is_some() || params.get("to").is_some() {
            return Err(RpcError::invalid_params(
                "rename a name, or set a handle and an icon, in one request",
            ));
        }
        if let Some(handle) = params.get("newHandle") {
            let handle = handle
                .as_str()
                .ok_or_else(|| RpcError::invalid_params("newHandle must be a string"))?;
            hub.rename_spoken_handle(&s, handle)?;
        }
        if let Some(icon) = icon {
            hub.set_session_icon(&s, icon)?;
        }
        return Ok(hub.session_summary(&s));
    }
    let name = str_param(params, "newName")
        .or_else(|| str_param(params, "to"))
        .ok_or_else(|| RpcError::invalid_params("newName is required"))?;
    crate::session_name::validate(name).map_err(RpcError::invalid_params)?;
    // A registered chat's name is its address: only `acpmux register` moves it, so no
    // client renames it away for another session to take.
    if crate::hub::register::is_registered(&s) && s.meta().name != name {
        return Err(RpcError::invalid_params(
            "a registered chat is renamed only by `acpmux register NAME` from its own session",
        )
        .with_data(json!({"reason": "rename.registered"})));
    }
    hub.rename(&s, name.to_owned()).await?;
    // The name the rename settled on, as one edit in the synced replica (`hub/synced.rs`).
    hub.synced_record(crate::hub::synced::title_key(&s.id), json!(s.meta().name));
    Ok(hub.session_summary(&s))
}
