//! `acp.session.fork` (the agent pane's "Fork from Here"): `{ sessionId,
//! throughSeq }` -> `{ sessionId }` of a new session holding the source's
//! conversation through the turn whose `turn_result` is `throughSeq`.
//!
//! The hub forks a chat at its end (`session/fork`; Claude's
//! `--resume --fork-session`, the agent's own `session/fork` otherwise). A
//! Claude chat can also fork through an earlier turn (session replay's
//! Continue from here): the fork resumes a copy of Claude's transcript cut
//! at that turn (`hub/fork_at.rs`). Any other agent can fork only through
//! the latest completed turn; an earlier one is refused with a clear error.
//! The request becomes a plain `session/fork` (with `_meta.acpmux.throughSeq`
//! for an earlier turn) before any guard runs, so it gets exactly
//! session/fork's checks. `live: true` (Fork Conversation) forks the whole chat
//! as it is now, also while its turn runs, and needs no `throughSeq`; a working
//! chat is never refused (`hub/fork.rs`).

use super::*;
use crate::no_panic::JsonExt;
use crate::store::SessionStatus;

/// Advertised in `initialize` as `_meta.acpmux.operations`.
pub const FORK_OPERATIONS: [&str; 2] =
    [method::ACP_SESSION_FORK, "acp.session.fork.beforePromptId"];

/// `acp.session.fork` as the `session/fork` it becomes. Any other method
/// stays as it is, less a `throughSeq`: only `acp.session.fork` names one.
/// A fork of a chat on another computer (a peer's) through a turn or before a
/// prompt stays `acp.session.fork`: it is forwarded whole (`peer_forward.rs`),
/// and the peer's own daemon makes it the `session/fork`, with its own checks
/// of the chat it holds. A live one becomes that machine's `session/fork` here
/// (`to_session_fork`).
pub(super) async fn as_session_fork<'m>(
    hub: &Hub,
    m: &'m str,
    params: &mut Value,
) -> Result<&'m str, RpcError> {
    if m == method::ACP_SESSION_FORK {
        if names_a_peers_chat(hub, params) && !plain_live(params) {
            return Ok(m);
        }
        *params = to_session_fork(hub, params).await?;
        return Ok(method::SESSION_FORK);
    }
    if let Some(meta) = params.pointer_mut("/_meta/acpmux").and_then(Value::as_object_mut) {
        meta.remove("throughSeq");
        // A `session/fork`'s own `requestId` names the whole fork (`hub/fork_request.rs`); one
        // sent with a boundary only this canonical operation mints goes with it.
        let boundary = meta.remove("beforePromptId").is_some();
        if boundary || m != method::SESSION_FORK {
            meta.remove("requestId");
        }
        meta.remove("startLater");
    }
    Ok(m)
}

/// Whether a `session/fork` came from `acp.session.fork` (Fork Conversation), which answers once
/// the fork's chat is made and starts its agent after (`Hub::fork`'s `start_later`).
pub(super) fn starts_later(params: &Value) -> bool {
    params.pointer("/_meta/acpmux/startLater").and_then(Value::as_bool).unwrap_or(false)
}

/// Listed in `initialize`'s `_meta.acpmux.features`: `session/fork` takes `_meta.acpmux.harness`
/// and `model` (a switch onto another harness, `hub/fork.rs` `Retarget`). A build without it
/// forks on the chat's own harness and ignores them, so a switch goes only to a peer that lists
/// it (`peer_forward.rs`).
pub const RETARGET_FEATURE: &str = "sessionForkRetarget";

/// Listed in `initialize`'s `_meta.acpmux.features`: every fork takes a `requestId` (`session/fork`'s
/// `_meta.acpmux.requestId`, `acp.session.fork`'s `requestId` without `beforePromptId` too), and a
/// retry with it answers the fork the first request made (`hub/fork_request.rs`). An older build
/// refuses `acp.session.fork`'s without a boundary, so a client sends one only where listed.
pub const FORK_REQUEST_FEATURE: &str = "forkRequestId";

/// Why a switch of a peer's chat cannot go to that peer: it did not list [`RETARGET_FEATURE`].
pub(super) fn retarget_unsupported(peer: &str) -> RpcError {
    RpcError::invalid_params(format!(
        "{peer} runs an acpmux that cannot switch a chat onto another harness: update it, then pick the model again"
    ))
    .with_data(serde_json::json!({"reason": "peer.retarget_unsupported", "peer": peer}))
}

/// Whether `session/fork` params ask for a subagent's fork, a start mode, or a model of the chat's
/// own harness (`hub/fork_subagent.rs`).
pub(super) fn asks_start(params: &Value) -> bool {
    let set =
        |key: &str| params.pointer(&format!("/_meta/acpmux/{key}")).is_some_and(|v| !v.is_null());
    set("subagentId") || set("mode") || (set("model") && !set("harness"))
}

/// Why `_acpmux/route/add` for a peer's chat cannot go to that peer: it did not list
/// `capabilities::PEER_ACCOUNT_ADD`.
pub(super) fn account_add_unsupported(peer: &str) -> RpcError {
    RpcError::invalid_params(format!(
        "{peer} runs an acpmux that cannot add isolated subscription accounts on a peer chat: update it first"
    ))
    .with_data(serde_json::json!({"reason": "peer.account_add_unsupported", "peer": peer}))
}

/// Why a subagent's fork (or a start mode) of a peer's chat cannot go to that peer: it did not
/// list `fork_subagent::FEATURE`.
pub(super) fn start_unsupported(peer: &str) -> RpcError {
    RpcError::invalid_params(format!(
        "{peer} runs an acpmux that cannot fork a subagent or start a fork in a picked mode or model: update it, then try again"
    ))
    .with_data(serde_json::json!({"reason": "peer.fork_subagent_unsupported", "peer": peer}))
}

/// Whether a `session/fork` of a chat on `peer` may be sent there: refused here where that machine
/// would drop part of it and answer with an ordinary fork.
/// Checks owner and caller boundaries for agent login and account sign-in methods before peer
/// routing can lose the original caller identity (`agent_login.rs`, `account_sign_in.rs`).
pub(super) fn authorize_before_forward(
    m: &str,
    conn: &Conn,
    params: &Value,
) -> Result<(), RpcError> {
    if super::agent_login::METHODS.contains(&m) {
        super::agent_login::authorize(conn, params)?;
    } else if super::account_sign_in::METHODS.contains(&m)
        && (conn.caller().is_some()
            || conn.agent_side()
            || !super::account_sign_in::allowed(conn.origin, conn.auth, params))
    {
        return Err(super::account_sign_in::refused());
    }
    Ok(())
}

/// Checks peer capability and owner boundary for account-switch route calls and `session/fork`
/// before forwarding them to `peer` (`peer_forward.rs`). Returns the pinned link epoch when the
/// call relies on `capabilities::PEER_ACCOUNT_SWITCH` so a reconnect cannot drop `routeId` on an
/// older daemon.
pub(super) fn check_peer_forward(
    conn: &Conn,
    peer: &crate::peer::Peer,
    m: &str,
    params: &Value,
) -> Result<Option<u64>, RpcError> {
    if matches!(m, method::MUX_ROUTE_LIST | method::MUX_CHAT_ROUTE_SET) {
        if !super::routes::peer_switch_allowed(conn, params) {
            return Err(super::routes::route_origin_refused());
        }
        if !peer.ready() {
            return Err(peer.unreachable_error());
        }
        let Some(epoch) = peer.supports_peer_account_switch_on() else {
            return Err(account_switch_unsupported(&peer.name));
        };
        return Ok(Some(epoch));
    }
    if m == method::MUX_ROUTE_ADD {
        if !super::routes::peer_switch_allowed(conn, params) {
            return Err(super::routes::route_origin_refused());
        }
        super::routes::validate_peer_add_params(params)?;
        if !peer.ready() {
            return Err(peer.unreachable_error());
        }
        let Some(epoch) = peer.supports_peer_account_add_on() else {
            return Err(account_add_unsupported(&peer.name));
        };
        return Ok(Some(epoch));
    }
    if m == method::SESSION_FORK {
        let owner_switch = super::routes::peer_switch_allowed(conn, params);
        let account_switch = asks_account(params);
        if account_switch && !owner_switch {
            return Err(super::routes::route_origin_refused());
        }
        if account_switch && !peer.ready() {
            return Err(peer.unreachable_error());
        }
        let epoch = account_switch.then(|| peer.supports_peer_account_switch_on()).flatten();
        check_peer(
            &peer.name,
            |feature| peer.lists(feature),
            epoch.is_some(),
            owner_switch,
            params,
        )?;
        return Ok(epoch);
    }
    Ok(None)
}

pub(super) fn check_peer(
    peer: &str,
    lists: impl Fn(&str) -> bool,
    supports_account_switch: bool,
    owner_switch: bool,
    params: &Value,
) -> Result<(), RpcError> {
    if asks_account(params) {
        if !owner_switch {
            return Err(super::routes::route_origin_refused());
        }
        if !supports_account_switch {
            return Err(account_switch_unsupported(peer));
        }
    }
    // A switch onto another harness goes only to a peer that takes one: an older build forks
    // on the chat's own harness and the next message would reach the old provider (review of
    // cmux#41030, F3).
    if asks_retarget(params) && !lists(RETARGET_FEATURE) {
        return Err(retarget_unsupported(peer));
    }
    // A subagent's fork, or one in a picked mode or on a model of the chat's own harness, goes
    // only to a peer that takes them: an older build would fork the whole chat as it is.
    if asks_start(params) && !lists(crate::hub::fork_subagent::FEATURE) {
        return Err(start_unsupported(peer));
    }
    Ok(())
}

/// Whether `session/fork` params ask for a switch onto another harness.
pub(super) fn asks_retarget(params: &Value) -> bool {
    params.pointer("/_meta/acpmux/harness").is_some_and(|v| !v.is_null())
}

/// Whether `session/fork` params ask for a switch onto another account (`routeId`; null is the
/// default account).
pub(super) fn asks_account(params: &Value) -> bool {
    params
        .pointer("/_meta/acpmux")
        .and_then(Value::as_object)
        .is_some_and(|m| m.contains_key("routeId"))
}

/// Why an account switch of a peer's chat cannot go to an older peer: a build without
/// `capabilities::PEER_ACCOUNT_SWITCH` either refuses remote route changes or drops `routeId`
/// and forks on the old account without a word.
pub(super) fn account_switch_unsupported(peer: &str) -> RpcError {
    RpcError::invalid_params(format!(
        "this chat runs on {peer} and stays on its account: to switch it, open the chat on {peer} and pick the account there, or start a new chat here on the account you want"
    ))
    .with_data(serde_json::json!({"reason": "peer.account_switch_unsupported", "peer": peer}))
}

/// The harness a `session/fork` forks onto (`_meta.acpmux.harness`, with `model`): a pick of
/// another harness's model in a started chat, at its next send (`hub/fork.rs` `Retarget`).
pub(super) fn retarget_for(
    params: &Value,
    origin: Origin,
    remote: bool,
    is_person: bool,
    owner_peer_route: bool,
) -> Result<Option<crate::hub::Retarget>, RpcError> {
    let out = retarget(params)?;
    if out.as_ref().is_some_and(|r| r.route.is_some())
        && (origin == Origin::Web || (origin == Origin::Peer && !owner_peer_route))
    {
        return Err(super::routes::route_origin_refused());
    }
    Ok(out.map(|r| crate::hub::Retarget { remote, person: is_person && !origin.web_class(), ..r }))
}

pub(super) fn retarget(params: &Value) -> Result<Option<crate::hub::Retarget>, RpcError> {
    let text = |key: &str| -> Result<Option<String>, RpcError> {
        match params.pointer(&format!("/_meta/acpmux/{key}")) {
            None | Some(Value::Null) => Ok(None),
            Some(Value::String(s)) if !s.trim().is_empty() && s.len() <= 256 => Ok(Some(s.clone())),
            Some(_) => Err(RpcError::invalid_params(format!(
                "_meta.acpmux.{key} must be a nonempty string of at most 256 bytes"
            ))),
        }
    };
    let harness = text("harness")?;
    let model = text("model")?;
    // A model is a spawn parameter (`--model`, `${model}` in a launch command): one model id, never
    // a flag or anything else, as a start's (`cmux-agent-pane-policy` `is_model_id`).
    if let Some(m) = &model
        && !cmux_agent_pane_policy::params::is_model_id(m, harness.as_deref())
    {
        return Err(RpcError::invalid_params(
            "_meta.acpmux.model must be one model id (ASCII letters, digits and ._-/:@[]+, not starting with -, or a DeepSeek model pair)",
        ));
    }
    let route = match params
        .pointer("/_meta/acpmux")
        .and_then(Value::as_object)
        .and_then(|m| m.get("routeId"))
    {
        None => None,
        Some(Value::Null) => Some(None),
        Some(Value::String(s)) if !s.trim().is_empty() && s.len() <= 256 => Some(Some(s.clone())),
        Some(_) => {
            return Err(RpcError::invalid_params(
                "_meta.acpmux.routeId must be a nonempty string of at most 256 bytes, or null",
            ));
        }
    };
    // A model with no harness (and no route switch) starts the fork on that model of the chat's
    // own harness (`fork_subagent::ForkStart`), not a switch.
    if harness.is_none() && route.is_none() {
        return Ok(None);
    }
    Ok(Some(crate::hub::Retarget {
        harness: harness.unwrap_or_default(),
        model,
        route,
        remote: false,
        person: false,
    }))
}

/// The earlier turn a `session/fork` from `acp.session.fork` forks through.
pub(super) fn through(params: &Value) -> Option<u64> {
    params.pointer("/_meta/acpmux/throughSeq").and_then(Value::as_u64)
}

/// A `live` fork with no turn or prompt boundary: the one `to_session_fork` sends to a peer's
/// chat as that machine's `session/fork`.
fn plain_live(params: &Value) -> bool {
    params.get("live").and_then(Value::as_bool).unwrap_or(false)
        && params.get("throughSeq").is_none()
        && params.get("beforePromptId").is_none()
}

/// Whether the request names a chat on a peer, not one on this daemon.
fn names_a_peers_chat(hub: &Hub, params: &Value) -> bool {
    session_key(params)
        .is_ok_and(|key| hub.resolve(key).is_err() && hub.resolve_remote(key).is_some())
}

/// What a turn fork keeps of the caller's request: the forward mark and full-access guard, and the
/// child's `name` (`_meta.acpmux.name`, else the top-level `name`, as `session/fork` reads it).
/// Without the name the child took the default `<parent>-fork` (cmux Try another approach labels
/// its sibling).
fn carried_meta(params: &Value) -> serde_json::Map<String, Value> {
    let mut mux = serde_json::Map::new();
    for key in ["via", "requireFullAccess", "name"] {
        if let Some(value) = params.pointer(&format!("/_meta/acpmux/{key}")) {
            mux.insert(key.into(), value.clone());
        }
    }
    if let Some(name) = params.get("name").filter(|name| name.is_string()) {
        mux.entry("name").or_insert_with(|| name.clone());
    }
    mux
}

/// The `acp.session.fork` fields a live fork alone takes, carried into `session/fork`'s
/// `_meta.acpmux`: a switch onto another harness or model, the start mode, and the subagent to
/// fork (`hub/fork_subagent.rs`).
const LIVE_ONLY: [&str; 4] = ["harness", "model", "mode", "subagentId"];

/// A fork request's top-level `name` beside a chat id (`sessionId`, `session`) as
/// `_meta.acpmux.name`, unless that is set: forwarded to a peer, a top-level `name` is dropped as
/// a session selector (`peer_forward.rs`), and the child took `<parent>-fork` (cmux#50023).
pub(super) fn name_to_meta(params: &mut Value) {
    let has_chat =
        ["sessionId", "session"].iter().any(|key| params.get(*key).is_some_and(Value::is_string));
    let Some(name) = params.get("name").filter(|n| n.is_string()).cloned() else { return };
    if !has_chat || params.pointer("/_meta/acpmux/name").is_some() {
        return;
    }
    let Some(obj) = params.as_object_mut() else { return };
    let Some(meta) = obj.entry("_meta").or_insert_with(|| json!({})).as_object_mut() else {
        return;
    };
    if let Some(mux) = meta.entry("acpmux").or_insert_with(|| json!({})).as_object_mut() {
        mux.insert("name".into(), name);
    }
}

/// The `session/fork` params for an `acp.session.fork` request, or why the
/// fork cannot happen at that turn.
async fn to_session_fork(hub: &Hub, params: &Value) -> Result<Value, RpcError> {
    let key = session_key(params)?;
    // `live`: the whole chat as it is now (Fork Conversation), its running turn cut off
    // there (`hub/fork.rs`).
    let live = params.get("live").and_then(Value::as_bool).unwrap_or(false);
    // A switch (`harness`, `model`), a start mode or a subagent forks the chat (or its subagent)
    // as it is now: with `live` only, never at a turn or before a prompt, which would drop them
    // and make an ordinary fork.
    let has_route = params.as_object().is_some_and(|o| o.contains_key("routeId"));
    let switch =
        has_route || LIVE_ONLY.iter().any(|key| params.get(*key).is_some_and(|v| !v.is_null()));
    if switch
        && (!live || params.get("throughSeq").is_some() || params.get("beforePromptId").is_some())
    {
        return Err(RpcError::invalid_params(
            "harness, model, mode, subagentId and routeId fork the chat as it is now: send them with live, without throughSeq or beforePromptId",
        ));
    }
    // A chat on another computer (a peer's, a Cloud machine's) forks there as it is now: the
    // `session/fork` goes to that machine (`peer_forward.rs`), onto another harness too (a pick
    // of another harness's model, sent; Leo 2026-11-11: "across any and all conditions of
    // workspaces/folders/models/provides/harnesses").
    if live
        && hub.resolve(key).is_err()
        && hub.resolve_remote(key).is_some()
        && params.get("throughSeq").is_none()
        && params.get("beforePromptId").is_none()
    {
        let mut mux = carried_meta(params);
        mux.extend(cancel_token(params));
        // `requestId` too: that machine's fork is the one a retry finds (`hub/fork_request.rs`).
        for key in ["harness", "model", "mode", "subagentId", "requestId"] {
            if let Some(value) = params.get(key).filter(|v| v.is_string()) {
                mux.insert(key.into(), value.clone());
            }
        }
        // Carried so the forward refuses it (`account_switch_unsupported`), null (the default
        // account) too: dropped, that machine forked on the old account and nobody was told.
        if let Some(route) = params.get("routeId") {
            mux.insert("routeId".into(), route.clone());
        }
        mux.insert("startLater".into(), json!(true));
        return Ok(json!({"sessionId": key, "_meta": {"acpmux": mux}}));
    }
    let session = hub.resolve(key)?;
    if params.get("beforePromptId").is_some() {
        use crate::hub::fork_before::refused;
        if params.get("throughSeq").is_some() || params.get("live").is_some() {
            return Err(refused(
                "fork.invalid_boundary",
                "beforePromptId excludes throughSeq and live",
            ));
        }
        let field = |key| {
            params.get(key).and_then(Value::as_str)
            .filter(|s| !s.trim().is_empty() && s.len() <= 512)
            .ok_or_else(|| refused("fork.invalid_boundary", "beforePromptId and requestId must be nonempty strings of at most 512 bytes"))
        };
        let prompt = field("beforePromptId")?;
        let request = field("requestId")?;
        let mut mux = json!({"beforePromptId": prompt, "requestId": request});
        for key in ["via", "requireFullAccess"] {
            if let Some(value) = params.pointer(&format!("/_meta/acpmux/{key}")) {
                mux.set(key, value.clone());
            }
        }
        // Only this canonical operation may mint the internal boundary. All guards still run.
        return Ok(json!({"sessionId": session.id, "_meta": {"acpmux": mux}}));
    }
    // Without a boundary, `requestId` names the fork itself: a retry gets the fork it made.
    let request = match params.get("requestId") {
        None | Some(Value::Null) => None,
        Some(Value::String(r)) if !r.trim().is_empty() && r.len() <= 512 => Some(r.clone()),
        Some(_) => {
            return Err(crate::hub::fork_before::refused(
                "fork.invalid_request",
                "requestId must be a nonempty string of at most 512 bytes",
            ));
        }
    };
    let working =
        matches!(session.read_meta(|m| m.status), SessionStatus::Running | SessionStatus::Waiting);
    let can_cut = {
        let harness = session.read_meta(|m| m.harness.clone());
        let cfg = hub.config.read().await;
        cfg.profile(&harness).and_then(|p| crate::config::turn_cut(&harness, p)).is_some()
    };
    // An explicit cut is never widened to the whole working chat.
    if !live && working && !can_cut && params.get("throughSeq").is_some() {
        return Err(RpcError::invalid_params(
            "this agent's chat is working and can be forked only as it is now: fork it live, or through a turn once this one ends",
        )
        .with_data(json!({"reason": "fork.cut_unavailable"})));
    }
    // A working chat with no cut requested can fork as it is now.
    if live || (working && !can_cut) {
        let mut out = json!({"sessionId": session.id});
        let mut mux = carried_meta(params);
        mux.extend(cancel_token(params));
        // A pick of another harness's model, sent (`hub/fork.rs` `Retarget`).
        for key in LIVE_ONLY {
            if let Some(value) = params.get(key).filter(|v| v.is_string()) {
                mux.insert(key.into(), value.clone());
            }
        }
        if let Some(value) = params.as_object().and_then(|o| o.get("routeId")) {
            mux.insert("routeId".into(), value.clone());
        }
        if let Some(request) = &request {
            mux.insert("requestId".into(), json!(request));
        }
        mux.insert("startLater".into(), json!(true));
        out.set("_meta", json!({"acpmux": mux}));
        return Ok(out);
    }
    let through = params
        .get("throughSeq")
        .and_then(Value::as_u64)
        .ok_or_else(|| RpcError::invalid_params("throughSeq is required"))?;
    let mut at_through = false;
    let mut earlier = false;
    let mut after = through.saturating_sub(1);
    loop {
        let page =
            hub.events(&session.id, after, 1000).map_err(|e| RpcError::internal(e.to_string()))?;
        let Some(last) = page.last() else { break };
        after = last.seq;
        for event in &page {
            if event.kind != "turn_result" {
                continue;
            }
            if event.seq == through {
                at_through = true;
            } else if event.seq > through {
                earlier = true;
            }
        }
    }
    if !at_through {
        return Err(RpcError::invalid_params(format!("no completed turn ends at seq {through}")));
    }
    // The resolved id, so the fork's own resolution cannot pick another
    // session; a forward mark (`_meta.acpmux.via`) keeps its guard.
    if earlier && !can_cut {
        return Err(RpcError::invalid_params(
            "only the latest turn of this agent's chat can be forked; an earlier turn needs a Claude or Codex chat",
        ));
    }
    // A working chat moved past its latest finished turn: a fork through it cuts there too.
    let earlier = earlier || working;
    let mut mux = carried_meta(params);
    mux.extend(cancel_token(params));
    if earlier {
        mux.insert("throughSeq".into(), json!(through));
    }
    if let Some(request) = request {
        mux.insert("requestId".into(), json!(request));
    }
    mux.insert("startLater".into(), json!(true));
    let mut out = json!({"sessionId": session.id});
    out.set("_meta", json!({"acpmux": mux}));
    Ok(out)
}

/// The `_meta.acpmux` a Fork Conversation's `session/fork` starts from: its `cancelToken`, which
/// Cancel names it by (`hub/fork_cancel.rs`).
fn cancel_token(params: &Value) -> serde_json::Map<String, Value> {
    let mut mux = serde_json::Map::new();
    if let Some(token) = params.get("cancelToken").filter(|t| t.is_string()) {
        mux.insert("cancelToken".into(), token.clone());
    }
    mux
}

#[cfg(all(test, acpmux_tests_server))]
#[path = "fork_through_tests.rs"]
mod tests;
