//! Resolve the local or peer session before checking access to a request.

use super::*;

pub(super) fn resolved_session(
    hub: &Hub,
    resolved: Option<&Arc<crate::hub::Session>>,
    params: &Value,
) -> Result<Arc<crate::hub::Session>, RpcError> {
    match resolved {
        Some(session) => Ok(session.clone()),
        None => hub.resolve(session_key(params)?),
    }
}

/// A permission answer sent to a chat for an ask pending in an open sub-session below it (the
/// parent's page draws its children's asks, `hub/asks_below.rs`) names that sub-session from here
/// on, so every check below is the child's own, as if it had been sent there. Only on this
/// machine's socket and the app's own pane (`Origin::LocalApp`): the answer still needs what an
/// answer to the child needs (the person, or a proof); a key that does not resolve, or an ask
/// pending in the named chat, stays as it was.
pub(super) fn route_ask_below(hub: &Arc<Hub>, m: &str, params: &mut Value) {
    if m != method::MUX_PERMISSION_RESPOND {
        return;
    }
    let Some(field) = ["sessionId", "session"].into_iter().find(|f| params[*f].is_string()) else {
        return;
    };
    let (Some(key), Some(pid)) = (params[field].as_str(), params["permissionId"].as_str()) else {
        return;
    };
    if let Ok(session) = hub.resolve(key)
        && let Some(child) = hub.asking_below(&session, pid)
    {
        params[field] = Value::String(child);
    }
}

pub(super) fn route_bare_key(hub: &Arc<Hub>, m: &str, params: &mut Value) -> Result<(), RpcError> {
    // A machine named in another case or by a prefix (`new --host`, `dispatch --host`) reads as
    // the one peer it names, by the same rule (`Hub::host_route`).
    let host = match m {
        method::SESSION_NEW | method::MUX_HARNESSES | method::MUX_HARNESS_HEALTH => {
            params.pointer_mut("/_meta/acpmux/peer")
        }
        method::MUX_DISPATCH => {
            let field = ["host", "target"].into_iter().find(|f| params[*f].is_string());
            field.and_then(|f| params.get_mut(f))
        }
        _ => None,
    };
    if let Some(slot) = host
        && let Some(peer) = slot.as_str().map(|h| hub.host_route(h)).transpose()?.flatten()
    {
        *slot = Value::String(peer);
    }
    let slot = if m == method::MUX_SEND_QUEUE {
        params.pointer_mut("/request/sessionId")
    } else if m != method::MUX_KEEP && crate::server::peer_forward::names_a_session(m) {
        let field = ["sessionId", "session"].into_iter().find(|f| params[*f].is_string());
        field.and_then(|f| params.get_mut(f))
    } else {
        None
    };
    let Some(slot) = slot else { return Ok(()) };
    let Some(key) = slot.as_str() else { return Ok(()) };
    if let Some(route) = hub.key_route(key)? {
        *slot = Value::String(route);
    }
    Ok(())
}
