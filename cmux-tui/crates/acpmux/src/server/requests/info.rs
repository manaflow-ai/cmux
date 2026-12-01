//! The session info request (`_acpmux/info`): one chat's detail, or with `sessionIds` the
//! session list's rows of up to [`MAX_KEYS`] chats by key ([`rows`]).

use super::*;

mod live_tree;

/// The most keys one `_acpmux/info` with `sessionIds` asks for (the design doc, "asks by key
/// (`_acpmux/info`, at most 100 a request)").
pub(crate) const MAX_KEYS: usize = 100;

/// The most row bytes one reply of [`rows`] holds; it holds one row however large.
pub(crate) const ROWS_REPLY_BYTES: usize = 256 * 1024;

/// A local caller's `deliveryAttempt` on a permission answer (`hub/permissions/receipt.rs`);
/// a paired device's is refused.
pub(super) fn delivery_attempt<T: serde::de::DeserializeOwned>(
    conn: &Conn,
    params: &Value,
) -> Result<Option<T>, RpcError> {
    let Some(value) = params.get("deliveryAttempt") else { return Ok(None) };
    if !matches!(conn.origin, Origin::Local | Origin::LocalApp) {
        return Err(RpcError::invalid_params("deliveryAttempt is local only"));
    }
    serde_json::from_value(value.clone())
        .map(Some)
        .map_err(|_| RpcError::invalid_params("invalid deliveryAttempt"))
}

/// A permission answer's one-tap `choiceId` (`hub/ask_choices.rs`), which goes alone: one that
/// is not a string, or that has an option, answers or annotations (`extra`) beside it, is refused.
pub(super) fn lone_choice(params: &Value, extra: bool) -> Result<Option<&str>, RpcError> {
    let Some(choice) = params.get("choiceId").filter(|v| !v.is_null()) else { return Ok(None) };
    let choice =
        choice.as_str().ok_or_else(|| RpcError::invalid_params("choiceId must be a string"))?;
    if extra {
        return Err(RpcError::invalid_params(
            "choiceId goes alone: no optionId, answers or annotations beside it",
        ));
    }
    Ok(Some(choice))
}

/// `transferBlocked` is the cached durable transfer decision (`hub/transfer_authority.rs`):
/// true while a move away is begun or committed, null until a restored log is read.
pub(super) async fn info(hub: &Arc<Hub>, conn: &Conn, params: &Value) -> Result<Value, RpcError> {
    if params.get("sessionIds").is_some_and(|ids| !ids.is_null()) {
        return rows(hub, conn, params).await;
    }
    let s = hub.resolve_told(session_key(params)?, conn.origin == Origin::Local)?;
    if let Some(attempt) = params.get("deliveryAttempt") {
        if !matches!(conn.origin, Origin::Local | Origin::LocalApp) {
            return Err(RpcError::invalid_params("deliveryAttempt is local only"));
        }
        let id =
            attempt.as_str().ok_or_else(|| RpcError::invalid_params("invalid deliveryAttempt"))?;
        return Ok(json!({"deliveryAttempt": hub.permission_delivery_status(&s, id)?}));
    }
    // A caller that reads only what the session list's row holds asks with `row: true`
    // (`ROW_WILL_DO`): `acpmux last`, `send` and every other command that resolves a name to its
    // id. It gets this chat's row as `_acpmux/sessions` lists it, with no log wait and no detail
    // built, as a peer chat's read gets its mirrored row (`peer_forward.rs`). The detail ran
    // 60-130 KB a read, and the fleet's resolves made it 25 MB per 10 min of one daemon's replies
    // (2026-11-29). This machine's socket and a peer's link only: a peer mirrors every row.
    if row_will_do(params) && matches!(conn.origin, Origin::Local | Origin::Peer) {
        return own_row(hub, &s);
    }
    // Never waited for: the next read has it (`hub/usage_view.rs`), one pass behind at a time.
    hub.revalidate_usage();
    // After a restart the chat logs are read after the ready line; until
    // then the queue, the turn and the status are the session list's. Info
    // waits for this chat's (#22916; read now if the background pass has not
    // reached it, `hub/log_load.rs`), unless a caller that reads only what the
    // session list holds (its id, env, policy, rules, modes) asks with
    // `waitLogs: false`: it answers at once, with `logsLoading`.
    if params.get("waitLogs").and_then(Value::as_bool) != Some(false) {
        hub.session_log(&s).await;
    }
    let mut detail = hub.session_detail(&s);
    // The Labs pane asks only on opening/refreshing. Other info reads never touch the live tree.
    // Keep the file read on the host's trusted socket/app origins, as for other host-local data.
    if params.get("includeLiveTree") == Some(&Value::Bool(true))
        && matches!(conn.origin, Origin::Local | Origin::LocalApp)
    {
        let cwd = s.read_meta(|m| m.cwd.clone());
        detail.set("liveTree", live_tree::read(&cwd).await);
    }
    if let Some(obj) = detail.as_object_mut() {
        obj.insert("logsLoading".into(), json!(!hub.session_log_loaded(&s)));
        obj.insert("transferBlocked".into(), json!(s.transfer_blocked()));
        obj.insert("ownershipEpoch".into(), json!(s.ownership_epoch()));
        // A move of the chat under way, as its client reports it, and what a move copies
        // (`hub/transfer_live.rs`).
        obj.insert("moveProgress".into(), hub.move_progress(&s.id));
        // A move whose target has not said whether it took the chat (`transfer_watch.rs`).
        obj.insert("moveUndecided".into(), hub.move_undecided(&s));
        obj.insert("historyBytes".into(), json!(hub.history_bytes(&s.id)));
        // Its harness's CPU class now and the time it spent demoted (`hub/cpu_pressure.rs`).
        obj.insert("cpuClass".into(), hub.cpu_class_info(&s));
        // Whether it takes no turn now (`hub/session_hold.rs`), and the fleet hold behind it.
        let held = hub.session_held(&s);
        obj.insert("held".into(), json!(held));
        if held && let Some(fleet) = hub.fleet_hold_shown() {
            obj.insert("fleetHold".into(), fleet);
        }
    }
    // The session env reaches the unix socket only: no summary or
    // event carries it, so a key added to the allowlist later never
    // reaches another origin by default (session_env.rs).
    if conn.origin == Origin::Local
        && let Some(obj) = detail.as_object_mut()
    {
        obj.insert(
            "sessionEnv".into(),
            json!(crate::session_env::shown(&s.read_meta(|m| m.session_env.clone()))),
        );
        // The cmux workspace the chat was recorded for (`workspace_purge.rs`), so the
        // daemon's phone relay can keep an incognito workspace's chats off a phone.
        obj.insert("workspaceId".into(), json!(s.read_meta(|m| m.workspace_id.clone())));
        // The recorded env names a move asks its target about, with the preset that adds env
        // there (`session_manifest::env_to_ask`): names only, and only with the manifest on.
        let m = s.meta();
        let names =
            crate::session_manifest::env_to_ask(m.manifest.as_ref(), &m.cwd, &m.session_env);
        if !names.is_empty() {
            obj.insert("manifestEnv".into(), json!({"names": names, "preset": m.preset}));
        }
        // The tool settings its manifest holds (`session_manifest::tools_shown`): no env, no
        // value, and only with the manifest on, so a move's check can compare both sides.
        if let Some(tools) = crate::session_manifest::tools_shown(m.manifest.as_ref()) {
            obj.insert("manifestTools".into(), tools);
        }
        // How many ports its manifest holds and how many starts found one taken
        // (`session_manifest::ports_shown`): counts only, never a port, only with the manifest on.
        if let Some(ports) = crate::session_manifest::ports_shown(m.manifest.as_ref()) {
            obj.insert("manifestPorts".into(), ports);
        }
        // How many files its working set holds (`session_manifest::prefetched_shown`): a count,
        // never a path, only with the manifest on.
        if let Some(set) = crate::session_manifest::prefetched_shown(m.manifest.as_ref()) {
            obj.insert("manifestPrefetch".into(), set);
        }
        // This daemon's derive counts (`session_manifest::derives_shown`): counts only, and only
        // with the manifest on, so a move's check can tell the target re-derived nothing.
        if let Some(derives) = crate::session_manifest::derives_shown() {
            obj.insert("manifestDerives".into(), derives);
        }
    }
    // One message carries it whole, its largest fields trimmed if need be: a detail refused
    // as too large is refused again on every read (`hub/reply_fit.rs`).
    crate::hub::reply_fit::fit_reply_object(&mut detail);
    Ok(detail)
}

fn row_will_do(params: &Value) -> bool {
    params.get(crate::server::peer_forward::ROW_WILL_DO).and_then(Value::as_bool) == Some(true)
}

/// This daemon's chat `s`'s row as a read's answer, marked so (`ROW_WILL_DO`).
fn own_row(hub: &Arc<Hub>, s: &crate::hub::Session) -> Result<Value, RpcError> {
    let text = hub.own_row_text(s, false);
    match serde_json::from_str::<Value>(&text) {
        Ok(Value::Object(mut row)) => {
            row.insert(crate::server::peer_forward::ROW_WILL_DO.into(), json!(true));
            Ok(Value::Object(row))
        }
        _ => Err(RpcError::internal(format!("the list's row for {} is not a row", s.id))),
    }
}

/// `_acpmux/info` with `sessionIds` and `row: true`: each key's row as `_acpmux/sessions` lists
/// it, made by the same code with the same `withTools` and `usage` (`Hub::rows_by_key`), in the
/// order asked. A key is this daemon's session id, or a peer's (or hub machine's) row key
/// `PEER/ID`, answered from the mirrored row and never sent to the peer. No chat's log is read
/// and no detail is built: a list caller that read the list's keys (agent service v2, row 7b)
/// asks for the rows it prints, [`MAX_KEYS`] a request. The reply is `{rows, missing, rest}`:
/// `missing` the keys that name no row, `rest` the keys past [`ROWS_REPLY_BYTES`] of rows, asked
/// again by the caller.
///
/// Only this machine's socket asks so: a web, device or peer connection keeps the one-chat form
/// its guard scopes (`remote_guard.rs`).
async fn rows(hub: &Arc<Hub>, conn: &Conn, params: &Value) -> Result<Value, RpcError> {
    if conn.origin != Origin::Local {
        return Err(RpcError::invalid_params("sessionIds is read on this machine's socket only"));
    }
    if let Some(one) = ["sessionId", "session", "name"]
        .into_iter()
        .find(|key| params.get(key).is_some_and(|id| !id.is_null()))
    {
        return Err(RpcError::invalid_params(format!("sessionIds and {one} cannot both be given")));
    }
    if params.get(crate::server::peer_forward::ROW_WILL_DO).and_then(Value::as_bool) != Some(true) {
        return Err(RpcError::invalid_params("sessionIds reads the list's rows: send row: true"));
    }
    let keys: Vec<String> = match params.get("sessionIds") {
        Some(Value::Array(ids)) => ids
            .iter()
            .map(|id| id.as_str().map(str::to_owned))
            .collect::<Option<_>>()
            .ok_or_else(|| RpcError::invalid_params("sessionIds must be strings"))?,
        _ => return Err(RpcError::invalid_params("sessionIds must be an array")),
    };
    if keys.is_empty() || keys.len() > MAX_KEYS {
        return Err(RpcError::invalid_params(format!(
            "sessionIds takes 1 to {MAX_KEYS} keys, not {}",
            keys.len()
        )));
    }
    let tools = match params.get("withTools") {
        None | Some(Value::Null) => false,
        Some(Value::Bool(tools)) => *tools,
        Some(_) => return Err(RpcError::invalid_params("withTools must be a boolean")),
    };
    // One usage read for the request, as `_acpmux/sessions {usage: true}` makes it.
    if params.get("usage") == Some(&Value::Bool(true)) {
        hub.read_usage_for_list().await;
    }
    rows_reply(&keys, hub.rows_by_key(&keys, tools), ROWS_REPLY_BYTES)
}

/// The `{rows, missing, rest}` reply of `keys` whose row texts are `texts` (`None` for a key
/// that names no row): rows in the order asked until `budget` bytes of them, at least one, and
/// every key after the first that would pass it in `rest`. A row text that is not a JSON object
/// is an internal error: a client reads every row as one.
fn rows_reply(
    keys: &[String],
    texts: Vec<Option<Arc<str>>>,
    budget: usize,
) -> Result<Value, RpcError> {
    let mut rows = Vec::new();
    let mut missing = Vec::new();
    let mut rest = Vec::new();
    let mut used = 0_usize;
    for (key, text) in keys.iter().zip(texts) {
        if !rest.is_empty() {
            rest.push(key.clone());
            continue;
        }
        let Some(text) = text else {
            missing.push(key.clone());
            continue;
        };
        if !rows.is_empty() && used.saturating_add(text.len()) > budget {
            rest.push(key.clone());
            continue;
        }
        used = used.saturating_add(text.len());
        match serde_json::from_str::<Value>(&text) {
            Ok(row @ Value::Object(_)) => rows.push(row),
            _ => return Err(RpcError::internal(format!("the list's row for {key} is not a row"))),
        }
    }
    Ok(json!({"rows": rows, "missing": missing, "rest": rest}))
}

#[cfg(all(test, acpmux_tests_server))]
#[path = "info_rows_tests.rs"]
mod tests;
