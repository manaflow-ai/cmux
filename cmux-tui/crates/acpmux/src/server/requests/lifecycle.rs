use super::*;

pub(super) fn caller_sends_no_files(
    hub: &Arc<Hub>,
    conn: &Conn,
    m: &str,
    params: &Value,
) -> Result<(), RpcError> {
    let Some(caller) = conn.caller() else { return Ok(()) };
    let blocks = match m {
        method::SESSION_PROMPT => params.get("prompt"),
        method::MUX_SEND_QUEUE => params.pointer("/request/prompt"),
        _ => None,
    };
    let files = blocks
        .and_then(Value::as_array)
        .is_some_and(|b| crate::attach::any(b) || crate::prompt_uploads::any(b));
    let upload = matches!(
        m,
        method::MUX_FILE_PUT
            | method::MUX_FILE_PUT_BEGIN
            | method::MUX_FILE_PUT_CHUNK
            | method::MUX_FILE_PUT_FINISH
            | method::MUX_FILE_PUT_CANCEL
    );
    if !(files || upload) {
        return Ok(());
    }
    match hub.resolve(caller) {
        Ok(caller) => hub.subsession_attach_check(&caller),
        Err(_) => Ok(()),
    }
}

/// Swap the bare session key of `m`'s params (`sessionId` or `session`; a send's
/// `request.sessionId`) for the route [`Hub::key_route`] finds. A method that names no session
/// or answers itself for a peer's session (`peer_forward.rs`) keeps its params as they are, and
/// so does `keep`, whose `sessionId` is an exact id this connection owns (`ephemeral.rs`).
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
    } else if m != method::MUX_KEEP && super::peer_forward::names_a_session(m) {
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

/// Whether a `session/new` starts a sub-session: it names a parent, or omits one
/// and comes from an agent's own session (`ParentAsk::Caller` resolves to it).
pub(super) fn starts_sub_session(
    ask: Option<crate::hub::lineage::ParentAsk>,
    agent_caller: bool,
) -> bool {
    use crate::hub::lineage::ParentAsk;
    match ask {
        Some(ParentAsk::Named(_)) => true,
        Some(ParentAsk::Caller) => agent_caller,
        Some(ParentAsk::Root) | None => false,
    }
}

/// `session/new` on the peer `peer_name` (`_meta.acpmux.peer`), for a caller's
/// own `peer` and for a create admission placed there (`hub/admission_redirect.rs`).
pub(super) async fn new_on_peer(
    hub: &Arc<Hub>,
    conn: &Arc<Conn>,
    params: &Value,
    peer_name: &str,
) -> Result<Value, RpcError> {
    // A credential is for an agent on this machine only: never sent on to a peer.
    if mux_meta(params).and_then(|m| m.get(crate::agent_credentials::FIELD)).is_some() {
        return Err(RpcError::invalid_params(
            "credentials start an agent on this machine only, never on a peer",
        ));
    }
    // A machine only the mesh hub reaches starts it through the hub (`hub_start_admits`).
    if hub.peer_by_name(peer_name).is_none()
        && super::mesh_control_send::hub_start_admits(conn.origin, conn.auth, params)
        && hub.mesh.get().is_some()
        && hub.mesh_book_has_host(peer_name)
    {
        return super::mesh_control_send::start_through_hub(hub, conn, params, peer_name).await;
    }
    let report_to = super::lane_parent::remote_report_target(hub, conn, params)?;
    let peer = hub.peer_by_name(peer_name).ok_or_else(|| RpcError::no_peer(peer_name))?;
    if let Some(registry) = mux_meta(params).and_then(|m| m.get("cloudRegistryId"))
        && !registry.as_str().is_some_and(|id| hub.peer_has_cloud_registry(&peer, id))
    {
        return Err(RpcError::no_peer(peer_name));
    }
    let trust_link = session_new::prepare_peer_link(&peer, conn, params).await?;
    // A provisioned VM holds one parent session (`hub/agent_vm.rs`): a second
    // parent-less start there is refused. A sub-session start names its parent,
    // or omits it and an agent caller's own session is its parent (`lineage.rs`).
    let asks_parent = starts_sub_session(
        crate::hub::lineage::parent_ask(mux_meta(params)).ok(),
        conn.caller().filter(|_| !conn.is_person()).is_some(),
    );
    if let Some(refusal) = hub.one_parent_check(&peer, asks_parent) {
        return Err(refusal);
    }
    let mut p = params.clone();
    super::peer_forward::strip_new_meta(&mut p);
    // The chat there follows this Mac's answer to cmux's tools (`cmux_tools_answer.rs`).
    let answer =
        crate::hub::cmux_tools_answer::here_for(crate::user_settings::text().as_deref(), &p);
    crate::hub::cmux_tools_answer::stamp(&mut p, answer);
    super::remote_guard::mark_forwarded(conn.origin, conn.auth, params, &mut p);
    // An approved no-prompt preset's chat runs unattended there (`unattended_presets.rs`).
    let unattended = hub.forward_unattended_preset(conn.caller(), &peer.name, &mut p).await?;
    // A full-access starter's chat runs in full access there too, and the person's
    // own start at the person's start level (`hub/full_access_children.rs`).
    let carried = hub.forward_start_policy(person_start(conn, params), conn.caller(), &mut p).await;
    // This caller's own opt-out for its remote chains there (`hub/vm_boundary.rs`),
    // for the person's own clients here only (`vm_boundary::owner`): a saved
    // `vmBoundary`, or a dedicated agent VM of this caller's own fleet registry
    // (`hub/agent_vm.rs`).
    super::lane_parent::mark_forwarded_boundary(hub, conn, params, &peer, &mut p);
    crate::hub::merge_mux_meta(&mut p, created_by_stamp(hub, conn, params));
    if let Some((name, digest)) = &unattended {
        hub.unattended_preset_holds(name, digest).await?;
    }
    // A peer that takes no full access from this machine still starts the person's
    // own chat, asking, as before the start level was carried (`Carried::Person`).
    let asking = (carried == crate::hub::full_access_children::Carried::Person)
        .then(|| crate::hub::full_access_children::without_carried_policy(&p));
    let started = match super::remote_guard::hint::new_on(&peer, params, p, trust_link).await {
        Err(e)
            if asking.is_some()
                && e.data.as_ref().is_some_and(|d| d.get("fullAccessRefusedBy").is_some()) =>
        {
            let asking = asking.unwrap_or_default();
            super::remote_guard::hint::new_on(&peer, params, asking, trust_link).await
        }
        r => r,
    };
    // A refusal by its own remote chain keeps the machine out of the automatic pick
    // for a while; a start that works there clears it (`start_refusals.rs`).
    hub.start_refusals.note(&peer.name, &started, crate::store::now_ms());
    let mut result = started?;
    if let Some(approved) = &unattended {
        let id = result.get("sessionId").and_then(Value::as_str);
        hub.log_unattended_start(approved, &peer.name, conn.caller(), id);
    }
    if let Some(id) = result.get("sessionId").and_then(Value::as_str) {
        super::lane_parent::report_remote_created(hub, conn, report_to, &peer.name, id)?;
        // Findable by name at once, before the peer's own list or notice says so.
        let name = result
            .pointer("/_meta/acpmux/name")
            .or_else(|| mux_meta(params).and_then(|m| m.get("name")))
            .and_then(Value::as_str);
        hub.note_created_remote(&peer.name, id, name);
        view::subscribe_remote(hub, conn, id, &peer.name, None);
        peer.mark_attached(id);
    }
    if let Some(obj) = result.as_object_mut() {
        obj.insert("peer".into(), Value::String(peer.name.clone()));
    }
    Ok(result)
}

/// Whether a start on `conn` is the person's own here, which carries the person's start level to
/// another machine (`hub/full_access_children.rs`): the unix socket or the app, by the proof
/// the connection presented, and not held to the Web's rules (`remote_guard::control_of`).
/// A proven caller session is told apart by `Hub::forward_start_policy` itself.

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

/// A read or unread mark a person set here, as one edit in the synced replica (`hub/synced.rs`).
pub(super) fn synced_mark(hub: &Hub, params: &Value, read: bool) {
    if let Ok(key) = session_key(params)
        && let Ok(s) = hub.resolve(key)
    {
        hub.synced_record(crate::hub::synced::read_key(&s.id), json!(read));
    }
}

/// A fixed identity is a typed internal argument, never a session/new field.

pub(super) async fn fork_session(
    hub: &Arc<Hub>,
    conn: &Arc<Conn>,
    params: Value,
    resolved: Option<Arc<crate::hub::Session>>,
) -> Result<Value, RpcError> {
    let s = resolved_session(hub, resolved.as_ref(), &params)?;
    let cwd = str_param(&params, "cwd").map(PathBuf::from);
    let name = mux_meta(&params)
        .and_then(|m| m.get("name"))
        .and_then(Value::as_str)
        .or_else(|| params.get("name").and_then(Value::as_str))
        .map(str::to_owned);
    let env = crate::session_env::parse(mux_meta(&params))?;
    let workspace_id = crate::session_env::workspace_id(mux_meta(&params), &env)?;
    let through = super::fork_through::through(&params);
    let start_later = super::fork_through::starts_later(&params);
    // A remote device's switch is its new chat (`hub/fork.rs` `Retarget::remote`); the
    // owner's own daemon's is this machine's (`remote_guard::owner_control`).
    let remote_switch = conn.origin.web_class()
        && !super::remote_guard::owner_control(conn.origin, conn.auth, &params);
    let retarget = super::fork_through::retarget(&params)?.map(|r| crate::hub::Retarget {
        remote: remote_switch,
        person: conn.is_person() && !conn.origin.web_class(),
        ..r
    });
    let switched = retarget.is_some();
    // A subagent's own conversation, a model, a mode (`hub/fork_subagent.rs`). The mode
    // pick is the person's own on this Mac: one that does not ask widens a narrow policy
    // first, as their mode pick does (`SESSION_SET_MODE` below).
    let start = crate::hub::fork_subagent::ForkStart::from_params(
        &params,
        conn.is_person() && !conn.origin.web_class(),
    )?;
    let who = who(conn);
    let (new, warning) = if let Some(prompt) =
        params.pointer("/_meta/acpmux/beforePromptId").and_then(Value::as_str)
    {
        // A switch forks the chat as it is now; a fork before a prompt keeps its harness.
        if retarget.is_some() || !start.is_plain() {
            return Err(RpcError::invalid_params(
                "a fork before a prompt keeps the chat's harness: omit harness",
            ));
        }
        let request =
            params.pointer("/_meta/acpmux/requestId").and_then(Value::as_str).unwrap_or_default();
        Box::pin(hub.fork_before(&s, prompt, request, ask(conn, &params, &who))).await?
    } else {
        // Fork Conversation's Cancel names the fork by this token (`hub/fork_cancel.rs`),
        // from before its admission: a Cancel while it is admitted stops it too.
        let token = params.pointer("/_meta/acpmux/cancelToken").and_then(Value::as_str);
        let fork = async {
            let admitted = hub.admit_new(ask(conn, &params, &who)).await?;
            if crate::hub::fork_cancel::cancelled() {
                return Err(crate::hub::fork_cancel::cancelled_refusal());
            }
            // Onto another harness (`_meta.acpmux.harness`, `hub/fork.rs` `Retarget`): a
            // pick of another harness's model in a started chat, at its next send.
            let new = match retarget {
                _ if !start.is_plain() => {
                    if through.is_some() {
                        return Err(RpcError::invalid_params(
                            "a fork of a subagent, or one on a picked model or mode, forks the chat as it is now: omit throughSeq",
                        ));
                    }
                    let fork = hub.fork_with_start(
                        &s,
                        retarget,
                        name,
                        cwd,
                        env,
                        workspace_id,
                        start_later,
                        start,
                    );
                    admitted.run(fork).await?
                }
                Some(retarget) => {
                    let fork = hub.fork_to(&s, retarget, name, cwd, env, workspace_id, start_later);
                    admitted.run(fork).await?
                }
                None => {
                    let fork = hub.fork(&s, name, cwd, env, workspace_id, through, start_later);
                    admitted.run(fork).await?
                }
            };
            Ok((new, admitted.warning.clone()))
        };
        // One fork per `requestId`: a retry after a restart gets the fork it made
        // (`hub/fork_request.rs`, cmux#50084).
        let request = params.pointer("/_meta/acpmux/requestId").and_then(Value::as_str);
        hub.fork_once(&s, request, hub.fork_cancellable(token, fork)).await?
    };
    // Onto another harness from a remote device: the mode a chat that device starts runs
    // in (`session/new` above), its family's reviewed asking default, or the fork is
    // ended and refused. A plain fork keeps the chat's mode, which the guard checked.
    if switched && remote_switch {
        let peer = super::remote_guard::settles_as_peer(conn.origin, conn.auth, &params);
        let cloud_mobile = super::remote_guard::cloud_mobile(&params);
        heap(|| super::remote_guard::settle_web_session_mode(hub, &new, peer, cloud_mobile))
            .await?;
    }
    attach(hub, conn, &new.id);
    let meta = new.meta();
    let mut summary = hub.session_summary(&new);
    if let Some(w) = warning {
        summary.set("admission", w);
    }
    Ok(
        json!({"sessionId": new.id, "modes": crate::hub::permission_modes::of_session(&meta), "configOptions": meta.config_options, "_meta": {"acpmux": summary}}),
    )
}

pub(super) async fn rows(hub: &Arc<Hub>, conn: &Conn, params: &Value) -> Result<Value, RpcError> {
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
pub(super) async fn queue_text(hub: &Arc<Hub>, params: &Value) -> Result<Value, RpcError> {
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
pub(super) fn transport_of(conn: &Conn) -> &'static str {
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
pub(super) fn claimed_labels(conn: &Conn, params: &Value) -> serde_json::Map<String, Value> {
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

pub(super) fn stamp_bound_sender(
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
pub(super) async fn prompt_preparation<T>(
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
pub(super) fn preserve_owned_uploads_for_retry(owned: &mut crate::attach::OwnedUploads) {
    let _ = owned.take();
}

pub(super) fn preparation_budget(
    deadline: Option<&Value>,
    now: u64,
) -> Result<std::time::Duration, RpcError> {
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
