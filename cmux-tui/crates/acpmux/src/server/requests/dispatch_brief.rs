use super::*;

fn dispatch_text(params: &Value) -> Result<String, RpcError> {
    let text = params
        .get("brief")
        .or_else(|| params.get("text"))
        .and_then(Value::as_str)
        .ok_or_else(|| RpcError::invalid_params("dispatch requires brief text"))?;
    if text.trim().is_empty() {
        return Err(RpcError::invalid_params("brief text is empty"));
    }
    if text.len() > 1_000_000 {
        return Err(RpcError::invalid_params("brief exceeds 1 MB"));
    }
    Ok(text.to_owned())
}

/// The child's name: the caller's `name` as given, else one made from its title or brief.
pub(super) fn dispatch_name(params: &Value, brief: &str) -> String {
    if let Some(name) =
        params.get("name").and_then(Value::as_str).map(str::trim).filter(|n| !n.is_empty())
    {
        return name.to_owned();
    }
    let title = params
        .get("title")
        .and_then(Value::as_str)
        .unwrap_or_else(|| brief.lines().next().unwrap_or("dispatch"));
    let mut out = title
        .chars()
        .map(|c| if c.is_ascii_alphanumeric() { c.to_ascii_lowercase() } else { '-' })
        .collect::<String>();
    out = out.trim_matches('-').chars().take(60).collect();
    if out.is_empty() {
        let uuid = uuid::Uuid::now_v7().to_string();
        out = format!("dispatch-{}", uuid.get(..8).unwrap_or(&uuid));
    }
    out
}

pub(super) fn peer_approve_all_allowed(
    policy: Option<&str>,
    preset_policy: Option<PermissionPolicy>,
    approved: bool,
) -> bool {
    policy != Some("approve-all")
        || (approved && preset_policy == Some(PermissionPolicy::ApproveAll))
}

/// A dispatch's `host` that is this machine: `auto`, `local`, or its own name.
fn names_this_host(host: &str) -> bool {
    use crate::placement::canonical;
    matches!(host, "auto" | "local") || canonical(host) == canonical(crate::hub::host_label())
}

/// A replayed brief row as `conn` may see it. A peer daemon's connection gets only a brief this
/// host ran (`Hub::brief_ran_here`), without `suggestedHost`, a peer of this host. A row a peer
/// ran names that peer in `host`, `target` and `to`: its id or key is refused as taken, the
/// answer whichever peer ran it.
pub(super) fn brief_for(
    hub: &Hub,
    conn: &Conn,
    mut row: Value,
    identity: Option<&workflow_dispatch::Identity>,
) -> Result<Value, RpcError> {
    if row.get("durable").and_then(Value::as_bool) == Some(true) {
        let identity =
            identity.ok_or_else(|| RpcError::not_found("no durable brief for this caller"))?;
        workflow_dispatch::check_caller(conn, &row)?;
        workflow_dispatch::check(&row, identity)?;
    }
    if conn.origin != Origin::Peer {
        return Ok(row);
    }
    if !hub.brief_ran_here(&row) && !workflow_dispatch::local_reservation(&row) {
        return Err(RpcError::invalid_params(
            "another brief has this briefId or idempotencyKey; dispatch with new ones",
        )
        .with_data(json!({"reason": "dispatch.brief_taken"})));
    }
    if let Some(obj) = row.as_object_mut() {
        obj.remove("suggestedHost");
    }
    Ok(row)
}

pub(super) async fn dispatch_brief(
    hub: &Arc<Hub>,
    conn: &Arc<Conn>,
    mut params: Value,
    start: &mut Option<(brief_start::Pending, Value)>,
) -> Result<Value, RpcError> {
    if hub.briefs.load_failed() {
        return Err(RpcError::internal(
            "brief ledger is unreadable; repair $ACPMUX_HOME/briefs.json before dispatch",
        ));
    }
    let brief = dispatch_text(&params)?;
    let durable = workflow_dispatch::requested(&params)?;
    let cancelling = match params.get("action").and_then(Value::as_str) {
        None | Some("start") => false,
        Some("cancel") if durable => true,
        _ => {
            return Err(RpcError::invalid_params(
                "dispatch action must be start or durable cancel",
            ));
        }
    };
    let id = params
        .get("briefId")
        .and_then(Value::as_str)
        .filter(|s| !s.is_empty())
        .map(str::to_owned)
        .unwrap_or_else(|| format!("brief-{}", uuid::Uuid::now_v7()));
    let identity = durable.then(|| workflow_dispatch::identity(&params, &id));
    if let Some(identity) = &identity
        && let Some(previous) = hub.briefs.get(&id)
    {
        workflow_dispatch::check_caller(conn, &previous)?;
        workflow_dispatch::check(&previous, identity)?;
    }
    let idempotency = params
        .get("idempotencyKey")
        .or_else(|| params.get("idempotency_key"))
        .and_then(Value::as_str)
        .filter(|key| !key.is_empty());
    let requested_host = params
        .get("host")
        .or_else(|| params.get("target"))
        .and_then(Value::as_str)
        .unwrap_or("auto")
        .to_owned();
    let selected = if durable {
        hub.briefs
            .get(&id)
            .and_then(|row| row.get("host").and_then(Value::as_str).map(str::to_owned))
            .unwrap_or(requested_host)
    } else {
        requested_host
    };
    let forwarded = params.get("forwarded").and_then(Value::as_bool) == Some(true);
    // A peer daemon's connection never learns this host's peers (`redact::hide_peers_from_peer`):
    // its brief runs on this host. `auto` weighs no peer, and any other host is refused with one
    // answer, whether this host has a peer of that name or not, up or down.
    let from_peer = conn.origin == Origin::Peer;
    if from_peer && !forwarded && !names_this_host(&selected) {
        return Err(RpcError::invalid_params(format!(
            "a peer's dispatch runs on this host only: host {selected:?} is not this host; pass host \"local\" or \"auto\""
        ))
        .with_data(json!({"reason": "dispatch.peer_host"})));
    }
    // A retry of a brief already taken answers as before, whatever the placement rules now say
    // of a new lane on the host it names (`auto` finding no host, or `role_refusal`).
    let replay = || -> Option<Result<Value, RpcError>> {
        let existing = hub.briefs.existing(&id, idempotency)?;
        if durable && existing.get("outcome").is_none() {
            return None;
        }
        Some(brief_for(hub, conn, existing, identity.as_ref()).map(|existing| {
            json!({"brief":existing,"event":crate::hub::dispatch::event("dispatch", &existing),"replayed":true})
        }))
    };
    let host = if forwarded || from_peer || selected == "local" {
        None
    } else if selected == "auto" {
        match super::place::auto_host(hub, &brief, &params).await {
            Ok(host) => host,
            Err(why) => {
                if let Some(replayed) = replay() {
                    return replayed;
                }
                return Err(RpcError::not_found(format!(
                    "{why}; use --machine MACHINE or connect one with `acpmux machine add`"
                )));
            }
        }
    } else {
        if let Some(why) = super::place::role_refusal(&selected, super::place::brief_work(&brief)) {
            if let Some(replayed) = replay() {
                return replayed;
            }
            return Err(RpcError::invalid_params(format!(
                "host {selected:?} is not allowed for this dispatch ({why}); `acpmux machine pick` lists the hosts that are"
            )));
        }
        Some(selected.clone())
    };
    if let Some(peer_name) = host {
        let peer = hub.peer_by_name(&peer_name).ok_or_else(|| {
            RpcError::not_found(format!(
                "no peer {peer_name:?}; run `acpmux machine ls` and connect it"
            ))
        })?;
        if !peer.connected.load(std::sync::atomic::Ordering::SeqCst) {
            // A link on its way back is waited for; one down for long refuses as
            // `peer_unreachable` (retryable: nothing was sent).
            peer.await_reconnect().await?;
        }
        let epoch = if durable {
            Some(peer.lists_on(workflow_dispatch::FEATURE).ok_or_else(|| {
                RpcError::invalid_params("this peer does not support durable agent dispatch")
                    .with_data(json!({"reason":"dispatch.durable_unsupported"}))
            })?)
        } else {
            None
        };
        if !durable && let Some(existing) = hub.briefs.claim(&id, idempotency) {
            let existing = brief_for(hub, conn, existing, None)?;
            return Ok(
                json!({"brief":existing,"event":crate::hub::dispatch::event("dispatch", &existing),"replayed":true}),
            );
        }
        if let Some(identity) = &identity {
            workflow_dispatch::reserve_remote(
                hub,
                conn.caller(),
                &params,
                &id,
                identity,
                &peer_name,
            )
            .await?;
        }
        let original = params.clone();
        params.set("forwarded", json!(true));
        params.set("host", json!(peer_name));
        params.set("briefId", json!(id));
        params.set_path(&["_meta", "acpmux", "dispatchSource"], json!({
            "from": conn.caller().map(|id| hub.session_name(id)).unwrap_or_else(|| conn.label()),
            "host": crate::host_pressure::host_name(),
        }));
        super::remote_guard::mark_forwarded(conn.origin, conn.auth, &original, &mut params);
        // Its session there is this caller's (a workflow's remote activity: its owning agent).
        crate::hub::merge_mux_meta(&mut params, created_by_stamp(hub, conn, &original));
        // Its chat there follows this Mac's answer to cmux's tools (`cmux_tools_answer.rs`).
        let answer = crate::hub::cmux_tools_answer::here_for(
            crate::user_settings::text().as_deref(),
            &params,
        );
        crate::hub::cmux_tools_answer::stamp(&mut params, answer);
        let sent = peer.request_on(method::MUX_DISPATCH, params, epoch).await;
        // As for `session/new` (`start_refusals.rs`); a durable dispatch's Ok clears no record.
        hub.start_refusals.note_answer(&peer_name, &sent, !durable, crate::store::now_ms());
        let mut result = match sent {
            Ok(result) => result,
            Err(e) => {
                if !durable {
                    hub.briefs.release(&id);
                }
                return Err(forward_failed(format!("dispatch to {peer_name}"), e));
            }
        };
        if let Some(row) = result.get("brief").cloned() {
            if let Some(identity) = &identity {
                let row = workflow_dispatch::cache_remote(hub, &id, identity, row).await?;
                result.set("brief", row);
            } else {
                hub.briefs.put(row);
            }
        }
        return Ok(result);
    }

    let title = params
        .get("title")
        .and_then(Value::as_str)
        .unwrap_or_else(|| brief.lines().next().unwrap_or("dispatch"))
        .to_owned();
    let from = params
        .pointer("/_meta/acpmux/dispatchSource/from")
        .and_then(Value::as_str)
        .map(str::to_owned)
        .unwrap_or_else(|| {
            conn.caller().map(|id| hub.session_name(id)).unwrap_or_else(|| conn.label())
        });
    let explicit_to = params.get("to").and_then(Value::as_str);
    let target_to = params.get("target").and_then(Value::as_str).filter(|target| *target != "auto");
    let to = explicit_to
        .or(target_to)
        .unwrap_or_else(|| if selected == "auto" { "local" } else { &selected })
        .to_owned();
    let stop = params
        .get("stopCondition")
        .or_else(|| params.get("stop_condition"))
        .and_then(Value::as_str)
        .unwrap_or("report when the task is complete")
        .to_owned();
    let mut name = dispatch_name(&params, &brief);
    if let Some(identity) = &identity {
        // Separate attempts/corrections may share a human title, but own
        // distinct durable children. Replays retain the same stable name.
        name = format!(
            "{}-{}",
            name.chars().take(40).collect::<String>(),
            identity.session_id.chars().skip(4).take(12).collect::<String>()
        );
    }
    let pick = |k: &str| params.get(k).and_then(Value::as_str).map(str::to_owned);
    let (harness, model) = match (pick("harness"), pick("model")) {
        (Some(harness), model) => (Some(harness), model),
        (None, Some(model)) => {
            model.split_once('/').map_or((Some(model.clone()), None), |(harness, model)| {
                (Some(harness.to_owned()), Some(model.to_owned()))
            })
        }
        (None, None) => (None, None),
    };
    let mut new_params = json!({"mcpServers": [], "_meta": {"acpmux": {"name": name}}});
    // A taken name is kept with a `-N` suffix, never the agent's; a replay with an identity
    // keeps its exact name, so the same child is found again.
    if identity.is_none() {
        new_params
            .set_path(&["_meta", "acpmux", "ifNameTaken"], json!(crate::hub::SUFFIX_TAKEN_NAME));
    }
    if let Some(obj) = new_params.pointer_mut("/_meta/acpmux").and_then(Value::as_object_mut) {
        for (key, value) in [
            ("harness", harness),
            ("preset", pick("preset")),
            ("model", model),
            ("effort", pick("effort")),
            ("policy", pick("policy")),
            ("route", pick("route")),
        ] {
            if let Some(value) = value {
                obj.insert(key.into(), json!(value));
            }
        }
        if let Some(via) = params.pointer("/_meta/acpmux/via") {
            obj.insert("via".into(), via.clone());
        }
        // A forwarding peer's own answer of who creates it; `creator_of` takes it from a
        // proven peer only (`hub/created_by.rs`).
        if let Some(by) =
            params.pointer(&format!("/_meta/acpmux/{}", crate::hub::created_by::FIELD))
        {
            obj.insert(crate::hub::created_by::FIELD.into(), by.clone());
        }
        // The forwarding Mac's answer to cmux's tools; the session/new below takes it from a
        // peer daemon only (`cmux_tools_answer::asked`).
        let answer = format!("/_meta/acpmux/{}", crate::hub::cmux_tools_answer::FIELD);
        if let Some(answer) = params.pointer(&answer) {
            obj.insert(crate::hub::cmux_tools_answer::FIELD.into(), answer.clone());
        }
    }
    if durable && let Some(ceiling) = params.get("allowedTools") {
        new_params.set_path(&["_meta", "acpmux", "workflowAllowedTools"], ceiling.clone());
    }
    if let Some(cwd) = pick("cwd") {
        new_params.set("cwd", json!(cwd));
    }
    let requested_approve_all = new_params
        .pointer("/_meta/acpmux/policy")
        .and_then(Value::as_str)
        .and_then(|policy| policy.parse::<PermissionPolicy>().ok())
        == Some(PermissionPolicy::ApproveAll);
    if conn.origin == Origin::Peer && requested_approve_all {
        let preset = new_params.pointer("/_meta/acpmux/preset").and_then(Value::as_str);
        let allowed = if let Some(preset) = preset {
            let cfg = hub.config.read().await;
            cfg.presets.get(preset).is_some_and(|p| {
                peer_approve_all_allowed(Some("approve-all"), p.policy, p.mode_approved())
            })
        } else {
            peer_approve_all_allowed(Some("approve-all"), None, false)
        };
        if !allowed {
            return Err(RpcError::new(
                -32000,
                "peer dispatch approve-all requires a person-approved preset",
            )
            .with_data(json!({
                "reason": "policy.denied",
                "recovery": "use an approved preset with policy=approve-all, or dispatch with policy=ask"
            })));
        }
    }
    if conn.origin != Origin::Local {
        let device = super::remote_guard::sending_device(conn, &new_params);
        super::remote_guard::check(
            hub,
            conn.origin,
            conn.auth,
            device.as_deref(),
            method::SESSION_NEW,
            &mut new_params,
            false,
            false,
        )
        .await?;
    }
    let remote_authenticated = conn.auth.authenticated()
        && super::remote_guard::control_of(conn.origin, conn.auth, &new_params)
            == crate::hub::Control::Web;
    hub.person_check(
        conn.person_for(hub, method::SESSION_NEW),
        remote_authenticated,
        conn.caller(),
        !conn.origin.web_class(),
        method::SESSION_NEW,
        &new_params,
    )
    .await?;
    let origin = conn.app_origin(hub);
    super::trust_gate::check(hub, origin, method::SESSION_NEW, &new_params, None).await?;
    if !durable && let Some(existing) = hub.briefs.claim(&id, idempotency) {
        let existing = brief_for(hub, conn, existing, None)?;
        return Ok(
            json!({"brief":existing,"event":crate::hub::dispatch::event("dispatch", &existing),"replayed":true}),
        );
    }
    // A new lane that starts here is checked here too, whoever sent it (`place::here_refusal`);
    // a replay of a brief already taken (above) starts nothing and answers as before.
    if !cancelling && let Some(why) = super::place::here_refusal(super::place::brief_work(&brief)) {
        if !durable {
            hub.briefs.release(&id);
        }
        return Err(RpcError::invalid_params(format!(
            "this host is not allowed for this dispatch ({why}); `acpmux machine pick` lists the hosts that are"
        ))
        .with_data(json!({"reason": "dispatch.host_refused"})));
    }
    if durable {
        let row = json!({"briefId":id,"title":title,"brief":brief,"from":from,"to":to,
            "target":selected,"host":if forwarded {params.get("host").cloned().unwrap_or(json!("local"))}else{json!("local")},"stopCondition":stop,"fromSession":conn.caller()});
        if cancelling {
            return heap(|| workflow_dispatch::cancel(hub, conn, &params, &id, row)).await;
        }
        return heap(|| workflow_dispatch::local(hub, conn, &params, &id, new_params, row)).await;
    }
    *start = Some((
        brief_start::Pending {
            idempotency: idempotency.map(str::to_owned),
            id,
            title,
            brief,
            from,
            to,
            selected,
            stop,
            forwarded,
            from_peer,
            params,
        },
        new_params,
    ));
    Ok(Value::Null)
}

// The tag that marks a side chat, valued with its chat's session (`hub/btw.rs`).
