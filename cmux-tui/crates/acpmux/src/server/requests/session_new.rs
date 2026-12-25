//! Session creation kept outside the general method match's poll frame.
//!
//! Brief dispatch creates a session through the ordinary dispatcher. Polling creation inside
//! the general match kept its 795 KB debug-build frame on that nested path (Linux x86_64),
//! overflowing a default Tokio worker. `request_stack` exercises that path on a 2 MiB stack.

use super::*;
use crate::peer::Peer;
use crate::server::{peer_forward, remote_guard::session_new_peer, trust_gate};

/// Wait for an imminent reconnect and pin a gated start to the link that negotiated Trust.
pub(super) async fn prepare_peer_link(
    peer: &Peer,
    conn: &Conn,
    params: &Value,
) -> Result<Option<u64>, RpcError> {
    // A start asks the link to retry within a second (`peer_wanted.rs`). A peer past
    // its reconnect window, or whose login was refused, skips this wait.
    if !peer.ready() && peer.reconnects_soon() {
        tokio::select! {
            _ = peer_forward::await_link(peer, peer_forward::PROMPT_LINK_WAIT) => {}
            () = conn.closed() => {
                return Err(RpcError::internal("the client closed the connection"));
            }
        }
    }
    if !trust_gate::gated(conn.origin, params) {
        return Ok(None);
    }
    let link = peer.link_epoch();
    if !peer.ready() {
        return Err(peer.unreachable_error());
    }
    let supports_trust = peer.supports_trust_gate();
    if !peer.ready() || peer.link_epoch() != link {
        return Err(peer.unreachable_error());
    }
    if !supports_trust {
        return Err(trust_gate::peer_unsupported(&peer.name));
    }
    Ok(Some(link))
}

pub(super) async fn create(
    hub: &Arc<Hub>,
    conn: &Arc<Conn>,
    params: Value,
    fixed_id: Option<String>,
) -> Result<Value, RpcError> {
    if let Some(peer_name) = session_new_peer(&params) {
        return new_on_peer(hub, conn, &params, peer_name).await;
    }
    // A self-update swap holds while this start runs (`daemon/exe_swap.rs`, bounded).
    #[cfg(any(target_os = "linux", target_os = "macos"))]
    let _start = crate::daemon::exe_swap::start_in_flight();
    let mut cwd = str_param(&params, "cwd").map(PathBuf::from);
    let meta = mux_meta(&params);
    // The owner's phone with Full access on starts a chat as the Mac app does: this machine's
    // own, not a remote chain (T45, `remote_guard/owner_phone_app.rs`).
    let app = conn.owner_phone_as_app(hub);
    let web = conn.origin.web_class() && !app;
    // The local app starts a preset by its id only: anything that
    // would shape the harness command from the request is refused.
    // LocalApp cwd: any existing directory of this user until the native transport limits it to workspace roots.
    if conn.origin == Origin::LocalApp {
        super::super::local_app::preset_by_id_only(&params, meta)?;
        if super::super::local_app::names_preset(&params, meta)
            && let Some(given) = &cwd
        {
            cwd = Some(super::super::local_app::canonical_cwd(given).await?);
        }
    }
    // A create sent again after a restart cut its reply (`hub/create_key.rs`): the
    // session the first one made answers it, before admission or a worktree runs again.
    // The local socket's only: a key proves nothing about who sent it.
    let create_key = match conn.origin {
        Origin::Local => crate::hub::create_key::requested(meta)?,
        _ => None,
    };
    if let Some(key) = create_key.as_deref()
        && let Some(s) = hub.created_with_key(key).await
    {
        attach(hub, conn, &s.id);
        if super::super::ephemeral::requested(&params) {
            heap(|| super::super::ephemeral::own(hub, conn, &s)).await;
        }
        let meta = s.meta();
        let mut summary = hub.session_summary(&s);
        summary.set(crate::hub::create_key::REPLAYED, Value::Bool(true));
        if meta.stop_condition.is_some() {
            summary.set(crate::hub::stop_condition::FIELD, Value::Bool(true));
        }
        return Ok(json!({
            "sessionId": s.id,
            "modes": crate::hub::permission_modes::of_session(&meta),
            "configOptions": meta.config_options,
            "_meta": {"acpmux": summary},
        }));
    }
    let mut adopt =
        crate::adopt::AdoptRequest::from_meta(meta).map_err(RpcError::invalid_params)?;
    // A remote connection ends no process on this machine (`hub/terminal_owner.rs`).
    if web && let Some(adopt) = adopt.as_mut() {
        adopt.ends_terminal = None;
    }
    let adopting = adopt.is_some();
    let pick = |key: &str| {
        meta.and_then(|m| m.get(key))
            .and_then(Value::as_str)
            .map(str::to_owned)
            .or_else(|| params.get(key).and_then(Value::as_str).map(str::to_owned))
    };
    let service_tier = pick("serviceTier");
    if web && service_tier.is_some() {
        return Err(RpcError::invalid_params("serviceTier requires a local chat start"));
    }
    let policy = pick("policy")
        .map(|p| p.parse::<PermissionPolicy>().map_err(RpcError::invalid_params))
        .transpose()?;
    refuse_full_access_policy(hub, policy)?;
    // A start that must ask before each change or not start (`hub/require_asking.rs`).
    if crate::hub::require_asking::asked(meta) {
        hub.check_require_asking(
            pick("harness"),
            pick("preset"),
            pick("model"),
            cwd.as_deref(),
            policy,
            meta,
            adopting,
        )
        .await?;
    }
    let mut env = crate::session_env::parse(meta)?;
    // A chat started from another Mac follows that Mac's answer (`cmux_tools_answer.rs`).
    if let Some(answer) = crate::hub::cmux_tools_answer::asked(conn.auth, &params) {
        env.insert(crate::hub::cmux_tools_answer::TOOLS_ANSWER_ENV.to_owned(), answer.to_owned());
    }
    if fixed_id.is_some()
        && let Some(ceiling) = meta.and_then(|meta| meta.get("workflowAllowedTools"))
    {
        let ceiling: Option<Vec<String>> =
            serde_json::from_value(ceiling.clone()).map_err(|_| {
                RpcError::invalid_params("allowedTools must be a list of tool names or null")
            })?;
        if let Some(ceiling) = ceiling {
            if ceiling.iter().any(|name| {
                name.is_empty() || !name.bytes().all(|c| c.is_ascii_alphanumeric() || c == b'_')
            }) {
                return Err(RpcError::invalid_params("allowedTools contains an invalid tool name"));
            }
            env.insert(crate::agent_tools::MCP_TOOLS_ENV.into(), ceiling.join(","));
        }
    }
    // One-shot hooks must not detach background work that outlives the run.
    // This session-only value reaches the harness before its first spawn;
    // forks/handoffs do not copy session_env, and the launcher scrubs the
    // daemon's inherited ACPMUX_* values before applying it.
    if !adopting && super::super::ephemeral::requested(&params) {
        env.insert(crate::session_env::EPHEMERAL.into(), "1".into());
    }
    let route = pick("route");
    if let Some(r) = &route
        && !crate::routes::is_route_id(r)
    {
        return Err(RpcError::invalid_params(format!("route {r:?} is not a route id")));
    }
    // The owner's Cloud credential (`agent_credentials.rs`): this socket's, never an agent's.
    let credential = crate::agent_credentials::requested(meta)?;
    let auth = crate::claude_cloud_auth::requested_env(meta, credential.is_some());
    if credential.is_some() || !auth.as_ref().is_ok_and(|a| a.is_empty()) {
        crate::agent_credentials::admit(conn.origin == Origin::Local, conn.caller())?;
    }
    env.extend(auth?);
    let disallowed_tools = disallowed_tools::disallowed_tools(meta)?;
    let additional_directories = crate::hub::additional_dirs::requested(&params).await?;
    let stop_condition = crate::hub::stop_condition::requested(meta)?;
    let start_roles = crate::hub::Hub::start_roles(meta)?;
    // Read-only work in a folder not trusted (`hub/restricted.rs`): review, or narrower.
    let restricted = crate::hub::restricted::requested(meta)?;
    let policy = if restricted { crate::hub::restricted::start_policy(policy)? } else { policy };
    // Opened in the app as one of the person's chats (`hub/host_level.rs`): `cmux agents chat
    // new`. Only from this machine or the owner's phone: a Web or peer connection's is ignored.
    let opened_for_person = opened_for_person(meta)? && !web;
    // Its parent is the session this connection proved it runs in (`hub/lineage.rs`):
    // an agent's `acpmux new`. An adopted chat or an ephemeral run is nobody's child.
    let parent_ask = crate::hub::lineage::parent_ask(meta)?;
    let tool_call = crate::hub::lineage::tool_call_id(meta)?;
    let lineage = if adopting || super::super::ephemeral::requested(&params) {
        // It records none, but a parent it names is still one the caller owns.
        if let crate::hub::lineage::ParentAsk::Named(id) = &parent_ask {
            hub.check_lineage_parent(conn.caller(), id)?;
        }
        None
    } else {
        hub.new_session_lineage(conn.caller(), parent_ask, tool_call)?
    };
    let lane_parent = super::super::lane_parent(hub, conn, &params);
    let (asked_policy, agent) = (policy.is_some(), conn.caller().filter(|_| !conn.is_person()));
    // A new session needs room on this host (`hub/admission.rs`); an adopt that
    // never forks is not checked. Before the worktree, so a refusal makes none;
    // counted until the create ends.
    let who = who(conn);
    let mut admitted = match &adopt {
        Some(a) if a.if_live != crate::adopt::IfLive::Fork => None,
        _ => Some(hub.admit_new(ask(conn, &params, &who)).await?),
    };
    // The session this one takes over from: its harness is kept (`requests/successor.rs`).
    let succ = successor::find(hub, conn, &params, lineage.as_ref(), adopting).await?;
    let copy = succ.as_ref().and_then(|s| s.copy.clone()).unwrap_or_default();
    // A fleet hold lets only its allowlist start, by name or by harness family (`harness:codex`),
    // unless the person asks (`hub/session_hold.rs`), here or on their phone.
    if !adopting {
        let harness = succ.as_ref().and_then(|s| s.copy.as_ref()).and_then(|c| c.harness.clone());
        let family = hub.admission_family(harness.or_else(|| pick("harness")).as_deref()).await;
        if let Some(refusal) = hub.fleet_hold_refuses_new(
            pick("name").as_deref(),
            Some(&family),
            person_asks(conn) || app,
        ) {
            return Err(refusal);
        }
    }
    // A model route on this host's loopback that takes no connection would kill the session at
    // its first turn: refuse now, with the route named (`model_route_probe.rs`).
    if !adopting
        && let Some(refusal) =
            crate::model_route_probe::refusal(&env, pick("harness").as_deref()).await
    {
        return Err(refusal);
    }
    // No room here and a peer has some: it starts there (`hub/admission_redirect.rs`).
    // A fixed id, an adopt or a successor is this daemon's own; a start that fails
    // there starts here, warned (no start is dropped for a cap).
    if let Some(placed) = admitted
        .as_mut()
        .filter(|_| fixed_id.is_none() && !adopting && succ.is_none())
        .and_then(|a| a.placed.take())
    {
        use crate::hub::admission_redirect as redirect;
        let p = redirect::forwarded(&params, &placed);
        match Box::pin(new_on_peer(hub, conn, &p, &placed.host)).await {
            Ok(result) => {
                redirect::log("redirected", placed.reason, Some(&placed.host), None);
                return Ok(redirect::answer(result, &placed));
            }
            Err(e) => {
                let host = Some(placed.host.as_str());
                redirect::log(
                    "local_forward_failed",
                    placed.reason,
                    host,
                    Some(e.message.as_str()),
                );
                if let Some(a) = admitted.as_mut() {
                    let failed = redirect::forward_failed(&placed, &e.message);
                    let mut w = a.warning.take().unwrap_or_else(|| json!({}));
                    let text = match w.get("warning").and_then(Value::as_str) {
                        Some(cap) => format!("{cap} {failed}"),
                        None => failed,
                    };
                    w.set("warning", json!(text));
                    w.set("placeFailed", json!(placed.host));
                    a.warning = Some(w);
                }
            }
        }
    }
    // It starts here in a filler's room: the filler is hibernated (`free_filler`).
    if let Some((filler, reason)) = admitted.as_mut().and_then(|a| a.freed.take()) {
        crate::hub::admission_redirect::free_filler(hub.clone(), filler, reason);
    }
    // After the request checks above, so a request they refuse makes no worktree.
    let worktree = super::super::new_worktree::ensure(conn.origin, meta, &mut cwd).await?;
    let workspace_id = crate::session_env::workspace_id(meta, &env)?;
    // Who creates it (`hub/created_by.rs`), from what this connection proved.
    let created_by = (!adopting).then(|| {
        hub.creator_of(crate::hub::created_by::Creator {
            person: person_asks(conn),
            caller: conn.caller(),
            control: super::super::remote_guard::proven_control(conn.origin, conn.auth),
            meta,
            workspace: workspace_id.clone(),
        })
    });
    // A script's create also names the program and the service unit that ran it, from the
    // socket peer's process chain (`hub/created_by.rs`).
    let created_by = match created_by {
        Some(by) => {
            let (pid, _) = crate::sender_harness::check_trust(
                conn.socket_peer,
                conn.origin == super::super::Origin::Local,
                false,
            );
            Some(crate::hub::created_by::with_script_origin(by, pid).await)
        }
        None => None,
    };
    // The owner's own daemon starts this machine's own chat, not a remote chain
    // (`remote_guard::owner_control`, cmux#50026): no remote start rule, no asking-mode
    // settle, the mode it asks as this machine's own start. A VM-boundary start stays one.
    // So does the owner's phone (`app`), the person's own start (`start_in_mode`).
    let remote_start = web
        && (!super::super::remote_guard::owner_control(conn.origin, conn.auth, &params)
            || crate::hub::vm_boundary::asked(
                conn.auth,
                super::super::remote_guard::control_of(conn.origin, conn.auth, &params),
                &params,
            ));
    let req = crate::hub::NewRequest {
        harness: copy.harness.or_else(|| pick("harness")),
        preset: copy.preset.or_else(|| pick("preset")),
        name: pick("name"),
        suffix_taken_name: pick("ifNameTaken").as_deref() == Some(crate::hub::SUFFIX_TAKEN_NAME),
        cwd,
        policy,
        model: copy.model.or_else(|| pick("model")),
        effort: copy.effort.or_else(|| pick("effort")),
        service_tier,
        adopt,
        // The caller hears that the adopted chat reads (`_acpmux/adopt_shown`) when its past is
        // logged, not only in the reply once its harness runs.
        adopt_shown: adopting.then(|| {
            let conn = conn.clone();
            crate::hub::AdoptShown::new(move |shown| {
                conn.send(&Message::notification(crate::hub::AdoptShown::METHOD, shown));
            })
        }),
        workspace_id,
        env,
        // LocalApp = same-user secret, equal to the unix socket for STARTING presets; writes stay unix-socket only.
        remote: remote_start,
        vm_boundary: crate::hub::vm_boundary::asked(
            conn.auth,
            super::super::remote_guard::control_of(conn.origin, conn.auth, &params),
            &params,
        ),
        keep_harness_mode: hub.keeps_harness_mode(agent, &params).await,
        starter: hub.starter_of(conn.origin.web_class(), agent),
        route,
        subsession: None,
        lineage,
        created_by,
        disallowed_tools,
        checked_cwd: None,
        additional_directories,
        stop_condition,
        restricted,
        opened_for_person,
        person: person_asks(conn),
        wait_start: asks_to_wait_on_its_harness(conn, &params),
        // Purged by its creator after its work (Chief compactor nodes): its prompt
        // bodies are not kept (`hub/ephemeral.rs`); an `ephemeral` run keeps them.
        throwaway: !adopting
            && mux_meta(&params).and_then(|m| m.get("throwaway")).and_then(Value::as_bool)
                == Some(true),
        require_asking: crate::hub::require_asking::asked(meta),
        credential,
        create_key,
        start_mode_ask: if remote_start || adopting {
            None
        } else {
            hub.start_mode_ask(conn.is_person(), conn.caller(), &params).await
        },
        placed_by: pick("placedBy").filter(|p| p == crate::autocloud_enroll::PLACED_BY_AUTOCLOUD),
        priority: crate::subrouter_priority::asked_tag(meta), // fleet-only-ok: Cloud
    };
    let s = match &admitted {
        Some(admitted) => heap(|| admitted.run(hub.new_session_with_id(req, fixed_id))).await?,
        None => heap(|| hub.new_session_with_id(req, fixed_id)).await?,
    };
    // This connection's own new session: what its `_acpmux/side` may tag (the tour's task).
    conn.note_created(&s.id);
    hub.start_tags_and_roles(&s, meta, &start_roles);
    if remote_start {
        let peer = super::super::remote_guard::settles_as_peer(conn.origin, conn.auth, &params);
        let cloud_mobile = super::super::remote_guard::cloud_mobile(&params);
        // The VM boundary its caller asked for (`hub/vm_boundary.rs`): a
        // session the owner's peer daemon starts with no policy runs
        // approve-all, as vmHost's did. Web clients still ask. Before the
        // mode settles, so a Codex chat there settles in full access
        // (`policy_mode.rs` `bridge_settle_modes`), not the asking mode a
        // narrower policy needs.
        let vm_boundary = s.read_meta(|m| m.vm_boundary) && hub.takes_vm_boundary().await;
        if !asked_policy
            && crate::hub::vm_boundary_peer_approves(
                vm_boundary,
                cfg!(target_os = "macos"),
                super::super::remote_guard::control_of(conn.origin, conn.auth, &params)
                    == crate::hub::Control::Peer,
                hub.approve_all_allowed(),
            )
        {
            heap(|| hub.grant_vm_host_approve_all(&s)).await;
        }
        heap(|| super::super::remote_guard::settle_web_session_mode(hub, &s, peer, cloud_mobile))
            .await?;
    } else {
        heap(|| hub.start_in_mode(conn.is_person() || app, conn.caller(), &params, &s, adopting))
            .await?;
    }
    attach(hub, conn, &s.id);
    if !adopting && let Some(parent) = &lane_parent {
        hub.lane_link(parent, &s.id, super::super::lane_parent::asked_to_report(&params));
    }
    // An adopted id may name a chat that already exists: never tied to this connection.
    if !adopting && super::super::ephemeral::requested(&params) {
        heap(|| super::super::ephemeral::own(hub, conn, &s)).await;
    }
    let meta = s.meta();
    let mut summary = hub.session_summary(&s);
    if let Some(w) = worktree {
        summary.set("worktree", w);
    }
    // A taken name kept with a suffix (`ifNameTaken`): the caller hears the name asked
    // for beside the one it got (`name`).
    if let Some(asked) = pick("name").filter(|n| *n != meta.name) {
        summary.set("requestedName", Value::String(asked));
    }
    // Started past the lane cap: the caller hears it (`hub/admission.rs`).
    if let Some(w) = admitted.as_ref().and_then(|a| a.warning.clone()) {
        summary.set("admission", w);
    }
    successor::warn(hub, succ.as_ref(), &s, &mut summary).await;
    create_marks::mark(&meta, &mut summary);
    Ok(json!({
        "sessionId": s.id,
        "modes": crate::hub::permission_modes::of_session(&meta),
        "configOptions": meta.config_options,
        "_meta": {"acpmux": summary},
    }))
}

/// `_meta.acpmux.openedForPerson`: absent, null or false is no; anything but a boolean is refused.
pub(crate) fn opened_for_person(meta: Option<&Value>) -> Result<bool, RpcError> {
    match meta.and_then(|m| m.get(OPENED_FOR_PERSON)) {
        None | Some(Value::Null) => Ok(false),
        Some(Value::Bool(b)) => Ok(*b),
        Some(_) => {
            Err(RpcError::invalid_params(format!("{OPENED_FOR_PERSON}: must be true or false"))
                .with_data(json!({"reason": "opened_for_person.invalid"})))
        }
    }
}

/// The `_meta.acpmux` field of a chat opened in the app for the person, asked and answered.
pub(crate) const OPENED_FOR_PERSON: &str = "openedForPerson";
