//! `agent/credentials.update` (`hub/credentials.rs`), moved out of `requests.rs` unchanged.

use super::*;

/// `agent/credentials.update {sessionId, env}` (`hub/credentials.rs`): this socket's, never an
/// agent's own connection; the session by its exact id on this daemon.
pub(super) async fn agent_credentials_update(
    hub: &Arc<Hub>,
    conn: &Arc<Conn>,
    params: &Value,
) -> Result<Value, RpcError> {
    crate::agent_credentials::admit(conn.origin == Origin::Local, conn.caller())?;
    if let Some(bindings) = params.get("withdrawBindings") {
        let invalid =
            || RpcError::invalid_params("withdrawBindings takes scoped connection bindings only");
        if params.as_object().is_none_or(|params| params.len() != 1) {
            return Err(invalid());
        }
        let bindings =
            bindings.as_array().filter(|bindings| !bindings.is_empty()).ok_or_else(invalid)?;
        let bindings = bindings
            .iter()
            .map(|binding| {
                binding
                    .as_str()
                    .filter(|binding| {
                        binding.contains(':') && crate::agent_credentials::valid_connection(binding)
                    })
                    .ok_or_else(invalid)
            })
            .collect::<Result<std::collections::BTreeSet<_>, _>>()?;
        return hub.withdraw_credential_bindings(&bindings).await;
    }
    let id = params
        .get("sessionId")
        .and_then(Value::as_str)
        .filter(|id| !id.is_empty())
        .ok_or_else(|| RpcError::invalid_params("sessionId is required"))?;
    if params.as_object().is_some_and(|o| {
        o.keys().any(|k| !matches!(k.as_str(), "sessionId" | "env" | "endpoint" | "legacyRefresh"))
    }) {
        return Err(RpcError::invalid_params(
            "agent/credentials.update takes sessionId, env, and endpoint",
        ));
    }
    let legacy_refresh = params["legacyRefresh"] == true;
    if params.get("legacyRefresh").is_some()
        && (!legacy_refresh || params.get("endpoint").is_some() || params.get("env").is_none())
    {
        return Err(RpcError::invalid_params(
            "agent/credentials.update takes sessionId, env, and endpoint",
        ));
    }
    let Some(env) = params.get("env") else {
        return hub.credential_status(id).await;
    };
    if !legacy_refresh && env.as_object().is_some_and(|env| env.is_empty()) {
        return hub.revoke_credential(id).await;
    }
    let mut wire = json!({"env": env});
    if let Some(endpoint) = params.get("endpoint") {
        wire["endpoint"] = endpoint.clone();
    }
    let credential = crate::agent_credentials::AgentCredential::parse(&wire)?;
    credential.check_launch_destination()?;
    hub.update_credential(id, credential, legacy_refresh).await
}
