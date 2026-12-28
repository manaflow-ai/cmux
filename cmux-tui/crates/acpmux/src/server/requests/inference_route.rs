//! Validate the selected inference route before changing a chat's model or forking it.

use super::*;
use crate::server::{fork_through, remote_guard, routes};
use crate::session_env::inference;
use std::collections::BTreeMap;

pub(super) fn fork_target(
    conn: &Conn,
    params: &Value,
    env: &mut BTreeMap<String, String>,
) -> Result<Option<crate::hub::Retarget>, RpcError> {
    // A remote device's switch is its new chat (`hub/fork.rs` `Retarget::remote`); the
    // owner's own daemon's is this machine's (`remote_guard::owner_control`).
    let remote_switch =
        conn.origin.web_class() && !remote_guard::owner_control(conn.origin, conn.auth, params);
    let retarget = fork_through::retarget_for(
        params,
        conn.origin,
        remote_switch,
        conn.is_person(),
        routes::peer_switch_allowed(conn, params),
    )?;
    inference::record(env, retarget.as_ref().map(|r| r.harness.as_str()), mux_meta(params))?;
    Ok(retarget)
}

pub(super) async fn set_model(
    hub: &Arc<Hub>,
    conn: &Conn,
    params: &Value,
) -> Result<Value, RpcError> {
    let s = hub.resolve(session_key(params)?)?;
    let model = str_param(params, "modelId")
        .ok_or_else(|| RpcError::invalid_params("modelId is required"))?;
    let inference_mode = inference::requested(mux_meta(params))?;
    // The app pane's model pick is saved for the next new chat (start_defaults.rs).
    hub.client_set_model_with_inference(&s, model, conn.origin == Origin::LocalApp, inference_mode)
        .await
}
