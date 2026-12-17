fn refuse_full_access_policy(hub: &Hub, policy: Option<PermissionPolicy>) -> Result<(), RpcError> {
    if policy.is_some_and(crate::hub::full_access_bound::policy_is_full_access)
        && !hub.approve_all_allowed()
    {
        return Err(crate::hub::start_mode::full_access_off());
    }
    Ok(())
}

#[cfg(all(test, acpmux_tests_server))]
mod dispatch_policy_tests;

#[cfg(all(test, acpmux_tests_server))]
mod admission_force_tests;

/// `_acpmux/rows` (`rows/serve.rs`), off the async thread: a chat's first read folds its log.
/// With `follow`, the connection must be attached to the chat; its later row changes go to it
/// as `_acpmux/rows_patch` (`deliver`).
async fn rows(hub: &Arc<Hub>, conn: &Conn, params: &Value) -> Result<Value, RpcError> {
    let s = hub.resolve(session_key(params)?)?;
    let follow = params.get("follow").and_then(Value::as_bool) == Some(true);
    if follow && conn.sub_opts(&s.id).is_none() {
        return Err(RpcError::invalid_params("follow reads an attached chat: attach it first")
            .with_data(json!({"reason": "rows.not_attached"})));
    }
    let (hub2, id, params) = (hub.clone(), s.id.clone(), params.clone());
    let (reply, following) =
        tokio::task::spawn_blocking(move || crate::rows::read(&*hub2, &id, &params))
            .await
            .map_err(|e| RpcError::internal(format!("rows: {e}")))??;
    if let Some(following) = following
        && let Some(sub) = conn.subs.lock_or_recover().get_mut(&s.id)
    {
        sub.rows = Some(following);
    }
    Ok(reply)
}

/// `_acpmux/queue_text` (`hub/queue_text.rs`), out of `dispatch_request` and boxed there, so its
/// wait adds nothing to that future's size.
async fn queue_text(hub: &Arc<Hub>, params: &Value) -> Result<Value, RpcError> {
    let s = hub.resolve(session_key(params)?)?;
    // The queue a restart rebuilds from the log.
    hub.session_log(&s).await;
    let prompt_id = str_param(params, "promptId")
        .ok_or_else(|| RpcError::invalid_params("promptId is required"))?;
    hub.queued_text(&s, prompt_id)
}

/// An agent message's provenance with which session sent it and on what harness, for display
/// only (`prompt_provenance::FROM_SESSION_ID`): the session this connection proved, else what a
/// peer daemon said of its own proven caller, else what a relay on this machine's unix socket
/// said of the machine it relays for (`prompt_provenance::FROM_RELAY`); a client's claim is dropped. A person's prompt and
/// none are left as they are. Out of `dispatch_request`, whose future must stay small.
/// How a prompt reached this daemon, as it saw it (`prompt_provenance::TRANSPORT`).
fn transport_of(conn: &Conn) -> &'static str {
    if conn.is_trigger() {
        return "trigger";
    }
    match conn.origin {
        super::Origin::Local => "unix",
        super::Origin::LocalApp => "app",
        super::Origin::Web | super::Origin::Peer => super::carrier::transport(conn),
    }
}

/// The labels a prompt's sender gave about itself, kept as claims (`prompt_provenance::CLAIMED`),
/// and the old acpmux CLI its connection is (`cli_caller.rs`), which proves no caller.
fn claimed_labels(conn: &Conn, params: &Value) -> serde_json::Map<String, Value> {
    let mut out = serde_json::Map::new();
    if let Some(client) = conn.declared().and_then(crate::cli_caller::Declared::old_client) {
        out.insert(crate::cli_caller::CLAIMED_CLIENT.to_owned(), json!(client));
    }
    let Some(mux) = params.pointer("/_meta/acpmux") else { return out };
    for key in ["cliHost", "fromHarness", "via"] {
        if let Some(value) = mux.get(key).and_then(Value::as_str) {
            let value = value.trim();
            if !value.is_empty() && value.len() <= 256 && !value.chars().any(char::is_control) {
                out.insert(key.to_owned(), json!(value));
            }
        }
    }
    out
}

fn stamp_bound_sender(
    hub: &Arc<Hub>,
    conn: &Arc<Conn>,
    to: &str,
    params: &Value,
    provenance: Option<Value>,
    person_message: bool,
) -> Option<Value> {
    let provenance = provenance?;
    if person_message {
        return Some(provenance);
    }
    // The session this connection proved, else the bridged chat a Claude desktop session's send
    // was bound to by its process tree (`hub/desktop_bridge.rs`).
    let bridged = crate::hub::desktop_bridge::bridged_sender(params);
    let caller = conn.caller().or(bridged);
    let bound = match caller {
        Some(caller) if !conn.is_person() && caller != to => hub
            .resolve(caller)
            .ok()
            .map(|from| crate::prompt_provenance::BoundSender::of_session(&from.id, &from.meta())),
        _ if conn.origin == super::Origin::Peer => crate::prompt_provenance::peer_sender(params),
        // A relay on this machine (the lane-gh broker's `acpmux send`), outside any session: its
        // word on the machine and session it took the message from (`prompt_provenance::FROM_RELAY`).
        None if conn.origin == super::Origin::Local => {
            crate::prompt_provenance::relay_sender(params)
        }
        _ => None,
    };
    let caller_bound = caller.is_some_and(|caller| !conn.is_person() && caller != to)
        && bound.as_ref().is_some_and(|b| b.session_id.is_some());
    let mut provenance = crate::prompt_provenance::stamp_sender(provenance, bound.as_ref());
    // A caller token proved the sending session: the daemon bound who sent it, whatever name it
    // gave (`prompt_provenance::VERIFIED`).
    if let (true, Some(fields)) = (caller_bound, provenance.as_object_mut()) {
        fields.insert(crate::prompt_provenance::VERIFIED.to_owned(), json!(true));
    }
    Some(provenance)
}

/// Bounds every await while an incoming prompt is prepared for the hub.
async fn prompt_preparation<T>(
    expires: tokio::time::Instant,
    wait: &'static str,
    preparation: impl std::future::Future<Output = T>,
) -> Result<T, RpcError> {
    let timeout = expires.saturating_duration_since(tokio::time::Instant::now());
    tokio::time::timeout_at(expires, preparation)
        .await
        .map_err(|_| RpcError::deadline_exceeded(wait, timeout))
}

/// A timed-out preparation must leave prompt-owned uploads for the caller's retry.
fn preserve_owned_uploads_for_retry(owned: &mut crate::attach::OwnedUploads) {
    let _ = owned.take();
}

fn preparation_budget(deadline: Option<&Value>, now: u64) -> Result<std::time::Duration, RpcError> {
    let deadline = match deadline {
        None => now.saturating_add(120_000),
        Some(value) => value
            .as_u64()
            .ok_or_else(|| RpcError::invalid_params("deadline_ms must be an unsigned integer"))?,
    };
    let remaining =
        deadline.checked_sub(now).filter(|ms| *ms > 0 && *ms <= 600_000).ok_or_else(|| {
            RpcError::invalid_params("prepare deadline must be within the next 600 seconds")
        })?;
    Ok(std::time::Duration::from_millis(remaining))
}

/// A request forwarded to a peer failed: what was forwarded and why, keeping the peer's
/// `data` (a `peer_unreachable` stays retryable, the request was not sent). The link already
/// waited for a peer on its way back (`Peer::await_reconnect`).
pub(super) fn forward_failed(what: String, e: RpcError) -> RpcError {
    let error = RpcError::internal(format!("{what} failed: {e}"));
    match e.data {
        Some(data) => error.with_data(data),
        None => error,
    }
}

/// The attach asked for no `timeBreakdown` (`omitTimeBreakdown: true`, the phone): its rows leave
/// it out as its reply does (`SubOpts::omit_time_breakdown`).
fn omits_time_breakdown(params: &Value) -> bool {
    params.get("omitTimeBreakdown").and_then(Value::as_bool) == Some(true)
}

#[cfg(test)]
#[path = "requests_cloud_preparation_tests.rs"]
mod cloud_preparation_tests;
