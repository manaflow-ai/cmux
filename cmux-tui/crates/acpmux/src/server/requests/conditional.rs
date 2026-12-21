//! A local operation on a specific running prompt or revision.
//! Never allow an alias, a peer hop, or a misplaced guard on kill.
use super::*;

pub(super) fn check(
    hub: &Hub,
    conn: &Conn,
    method: &str,
    params: &Value,
) -> Result<bool, RpcError> {
    if method == method::MUX_SEND_QUEUE
        && params.get("request").is_some_and(crate::hub::cancel::conditional)
    {
        // The outbox retries later and can resolve an alias before
        // dispatch. An input bound to a live turn cannot go through it.
        return Err(RpcError::invalid_params("conditional operations require direct dispatch"));
    }
    if !crate::hub::cancel::conditional(params) {
        return Ok(false);
    }
    let steering = method == method::SESSION_PROMPT
        && params.pointer("/_meta/acpmux/steer") == Some(&Value::Bool(true))
        && params.pointer("/_meta/acpmux/steerOnly") == Some(&Value::Bool(true))
        && params.pointer("/_meta/acpmux/ifRunningPromptId").is_some()
        && params.pointer("/_meta/acpmux/ifTextAtRevision").is_none();
    if !matches!(conn.origin, Origin::Local | Origin::LocalApp)
        || (!steering && method != method::SESSION_CANCEL)
    {
        return Err(RpcError::invalid_params(
            "expected a local conditional cancel or steer-only request",
        ));
    }
    let key = session_key(params)?;
    if hub.resolve(key)?.id != key || hub.moved_forward(key).is_some() {
        return Err(RpcError::invalid_params(
            "conditional operation requires an exact local session id",
        ));
    }
    Ok(true)
}
