//! Request and notification handlers for one client connection.

use super::shutdown_reason::shutdown_reason;
use super::*;
use crate::heap_future::heap;
use crate::no_panic::{JsonExt, LockExt};

mod brief_start;
mod briefs;
pub(super) mod cancel_refused;
mod composer;
mod context;
mod create_marks;
mod events;
mod info;
mod initialize;
pub(super) use initialize::note_initialize;
pub(crate) mod last;
#[path = "requests/mailbox.rs"]
mod mailbox;
pub(super) mod person_stop;
mod prompt_sender;
pub(super) use prompt_sender::person_admitted;
use prompt_sender::{app_pane_unproven, owner_terminal};
mod presets;
mod queued;
mod session_new;
mod session_open;
mod session_resources;
mod signature;
mod start_reason;
pub use session_open::FEATURE as SESSION_RESUME_FEATURE;
#[cfg(test)]
#[path = "requests/hold_attach_tests.rs"]
mod hold_attach_tests;
#[cfg(test)]
#[path = "requests/op_once_tests.rs"]
mod op_once_tests;
#[cfg(test)]
#[path = "requests/reopen_attach_bytes_tests.rs"]
mod reopen_attach_bytes_tests;
#[cfg(test)]
#[path = "requests/session_load_newest_tests.rs"]
mod session_load_newest_tests;
mod settled_attach;
#[cfg(test)]
#[path = "requests/settled_attach_tests.rs"]
mod settled_attach_tests;
#[cfg(test)]
#[path = "requests/sub_session_start_tests.rs"]
mod sub_session_start_tests;
mod successor;
mod time_breakdown_gate;
pub(super) use time_breakdown_gate::without as without_time_breakdown;
mod turn_opener;
mod workflow_dispatch;
pub use workflow_dispatch::FEATURE as DURABLE_DISPATCH_FEATURE;
mod disallowed_tools;
#[path = "watches.rs"]
mod watches;

/// Validate hold attach; return its filter.
fn hold_attach_filter(params: &Value) -> Result<crate::hub::EventFilter, RpcError> {
    if params.get("eventStream") != Some(&Value::Bool(true)) {
        return Err(RpcError::invalid_params("hold attach requires eventStream: true"));
    }
    let kinds = params.get("kinds").and_then(Value::as_array).ok_or_else(|| {
        RpcError::invalid_params("hold attach requires kinds to be an array of exact kinds")
    })?;
    if kinds.len() > 16
        || kinds.iter().any(|kind| {
            kind.as_str().is_none_or(|kind| {
                kind.is_empty() || matches!(kind, "transcript" | "mux" | "wire" | "all")
            })
        })
    {
        return Err(RpcError::invalid_params(
            "hold attach kinds must contain at most 16 non-empty exact kinds",
        ));
    }
    for name in ["limit", "afterSeq", "beforeSeq", "maxBytes", "toolOutputMaxBytes", "settled"] {
        if params.get(name).is_some() {
            return Err(RpcError::invalid_params(format!("hold attach does not accept {name}")));
        }
    }
    crate::hub::EventFilter::parse(Some(&Value::Array(kinds.clone())))
}

/// Whether an attach opens the chat on screen, waking a hibernated agent (`hub/idle.rs`
/// `wake_for`, `click`): `visible: true`, or silent and not the acpmux CLI. A silent
/// CLI attach is a read (`session tail`): on NIGHTLY (2026-11-15) lane tails woke
/// 11 idle Chief subs and ~20 chats each pass.
fn attach_shows(conn: &Conn, params: &Value) -> bool {
    match params.get("visible") {
        Some(Value::Bool(visible)) => *visible,
        _ => conn.declared().is_none(),
    }
}

/// Admission ask (`hub/admission.rs`): `forceAdmit`, and if the person asks
/// (`person_asks`).
pub(super) fn ask<'a>(
    conn: &'a Conn,
    params: &Value,
    who: &'a str,
) -> crate::hub::admission::Ask<'a> {
    let can_force = can_force(conn.origin);
    let force = can_force && force_asked(params);
    let person = person_asks(conn);
    // A Web client, here or through a peer, learns no host name or path.
    let web =
        super::remote_guard::control_of(conn.origin, conn.auth, params) == crate::hub::Control::Web;
    let name = create_name(params);
    // Peers never learn this host's peers.
    let peers = conn.origin != Origin::Peer;
    // Only `session/new` follows a placed create (`hub/admission_redirect.rs`).
    let redirect = crate::hub::admission_redirect::movable(params);
    let auto = auto_place_asked(conn.origin, params);
    // Notify at wait start, not only in the reply.
    let waiting: Option<crate::hub::admission::Waiting<'a>> = auto.then(|| {
        Box::new(move |note: Value| {
            conn.send(&Message::notification(method::MUX_ADMISSION_WAITING, note));
        }) as crate::hub::admission::Waiting<'a>
    });
    // Requested harness; none: default.
    let harness = mux_meta(params).and_then(|m| m.get("harness")).and_then(Value::as_str);
    let harness = harness.map(str::to_owned);
    crate::hub::admission::Ask {
        force,
        can_force,
        person,
        who,
        local: !web,
        peers,
        name,
        redirect,
        harness,
        auto,
        waiting,
        // Proven caller: lane fan-out cap.
        caller: conn.caller().filter(|_| !person),
    }
}

/// Whether a create may wait for a new fleet machine: only an Auto place choice
/// (`_meta.acpmux.autoPlace: true`). Never from a peer daemon: the forwarder waited.
pub(super) fn auto_place_asked(origin: Origin, params: &Value) -> bool {
    origin != Origin::Peer
        && mux_meta(params)
            .and_then(|meta| meta.get(crate::hub::admission::AUTO_PLACE_FIELD))
            .and_then(Value::as_bool)
            == Some(true)
}

/// Adds a peer wait's result as `wait`.
fn with_wait(mut reply: Value, waited: Value) -> Value {
    if !waited.is_null() {
        reply.set("wait", waited);
    }
    reply
}

/// Proven person, or this host's app pane (a peer's `via: app` isn't proof). Feeds
/// admission `person` and `Session::person`.
pub(super) fn person_asks(conn: &Conn) -> bool {
    conn.is_person() || conn.origin == Origin::LocalApp
}

/// Local, non-agent `waitStart`; others keep the deadline (cx-m5up).
fn asks_to_wait_on_its_harness(conn: &Conn, params: &Value) -> bool {
    !conn.agent_side()
        && !conn.origin.web_class()
        && mux_meta(params).and_then(|m| m.get("waitStart")).and_then(Value::as_bool) == Some(true)
}

/// The create's name, as `session/new` and `session/fork` read it.
fn create_name(params: &Value) -> Option<String> {
    mux_meta(params)
        .and_then(|m| m.get("name"))
        .and_then(Value::as_str)
        .or_else(|| params.get("name").and_then(Value::as_str))
        .map(str::to_owned)
}

/// `_meta.acpmux.forceAdmit` is true.
pub(super) fn force_asked(params: &Value) -> bool {
    mux_meta(params)
        .and_then(|m| m.get(crate::hub::admission::FORCE_FIELD))
        .and_then(Value::as_bool)
        == Some(true)
}

/// `forceAdmit` counts from unix socket or app, not Web or peers.
pub(super) fn can_force(origin: Origin) -> bool {
    !origin.web_class()
}

/// Log asker: caller session, else origin and id.
pub(super) fn who(conn: &Conn) -> String {
    match conn.caller() {
        Some(session) => format!("session {session}"),
        None => format!("{:?} connection {}", conn.origin, conn.id),
    }
}

/// Subscribe; count new local attaches (remote: their host counts).
pub(super) fn attach(hub: &Hub, conn: &Conn, id: &str) {
    let resolved = hub.resolve(id).ok();
    match &resolved {
        Some(s) => view::subscribe_local(hub, conn, s),
        None => {
            conn.subscribe(id);
        }
    }
    if let Some(s) = resolved {
        conn.bind_mailbox_receipt(crate::session_identity::SessionReceipt::new(
            crate::session_identity::LOCAL_HOST_ID,
            s.id.clone(),
            s.meta().agent_session_id,
            hub.started_at,
        ));
    }
}

fn resolved_session(
    hub: &Hub,
    resolved: Option<&Arc<crate::hub::Session>>,
    params: &Value,
) -> Result<Arc<crate::hub::Session>, RpcError> {
    match resolved {
        Some(session) => Ok(session.clone()),
        None => hub.resolve(session_key(params)?),
    }
}

/// Ends this conn's turn preparations; a repeat (`dual_requests.rs`) reuses the
/// first Stop.
pub(super) fn cancel_on_connection(hub: &Hub, conn: &Conn, params: Option<&Value>) {
    let Some(params) = params else { return };
    if let Ok(key) = session_key(params)
        && let Ok(s) = hub.resolve(key)
    {
        conn.cancel_preparation(&s.id);
        s.abandon_prepared_connection(&conn.id);
    }
}

pub(super) async fn handle_notification(
    hub: &Arc<Hub>,
    conn: &Arc<Conn>,
    m: &str,
    mut params: Value,
) {
    super::remote_guard::note_vouched_phone(hub, conn, &params);
    match m {
        method::SESSION_CANCEL => {
            // Notifications cross the same origin/owner/VM boundary (`hub/vm_boundary.rs`).
            let control = super::remote_guard::control_of(conn.origin, conn.auth, &params);
            let sent = params.get("sessionId").cloned().unwrap_or(Value::Null);
            if let Err(e) = hub.refuse_at_vm_boundary(conn.auth, control, m, &mut params) {
                return cancel_refused::tell(hub, conn, &sent, &e);
            }
            let device = super::remote_guard::sending_device(conn, &params);
            if conn.origin != Origin::Local
                && let Err(e) = super::remote_guard::check(
                    hub,
                    conn.origin,
                    conn.auth,
                    device.as_deref(),
                    m,
                    &mut params,
                    false,
                    false,
                )
                .await
            {
                return cancel_refused::tell(hub, conn, &sent, &e);
            }
            // Again after the guard's awaits (`hub/vm_boundary.rs`).
            if let Err(e) = hub.refuse_at_vm_boundary(conn.auth, control, m, &mut params) {
                return cancel_refused::tell(hub, conn, &sent, &e);
            }
            if let Ok(key) = session_key(&params) {
                // A chat that moved to a peer is stopped there (`hub/moved_forward.rs`).
                let moved = hub.moved_forward(key);
                if let Ok(s) = hub.resolve(key)
                    && moved.is_none()
                {
                    conn.cancel_preparation(&s.id);
                    s.abandon_prepared_connection(&conn.id);
                    // Stop holds agents' messages, peer person's too.
                    if let Err(e) = person_stop::stop(hub, conn, &params, &s).await {
                        tracing::debug!(conn = %conn.id, "cancel: {e}");
                    }
                } else if let Some((peer, id, row)) = moved.or_else(|| hub.resolve_remote(key)) {
                    let turn = cancel_refused::row_turn(&row);
                    let mut forwarded = json!({"sessionId": id});
                    super::remote_guard::mark_forwarded(
                        conn.origin,
                        conn.auth,
                        &params,
                        &mut forwarded,
                    );
                    super::remote_guard::attest_person(
                        &mut forwarded,
                        person_admitted(conn, &params),
                    );
                    super::remote_guard::attest_owner_phone(hub, conn, &params, &mut forwarded);
                    person_stop::mark(conn, &params, &peer, &mut forwarded);
                    cancel_refused::forward(conn, peer, key, turn, forwarded).await;
                }
            }
        }
        // Read loop takes it (`in_flight.rs`).
        method::CANCEL_REQUEST => {}
        _ => tracing::debug!(conn = %conn.id, "ignored notification {m}"),
    }
}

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

/// `name`, else from title or brief.
fn dispatch_name(params: &Value, brief: &str) -> String {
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

fn peer_approve_all_allowed(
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

/// Replayed brief row for `conn`: a peer daemon gets only briefs run here
/// (`Hub::brief_ran_here`), no `suggestedHost`; a peer-run row names its peer.
fn brief_for(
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

async fn dispatch_brief(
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
    // A peer's brief runs here, hiding our peers: `auto` weighs none; any other
    // host gets one refusal.
    let from_peer = conn.origin == Origin::Peer;
    if from_peer && !forwarded && !names_this_host(&selected) {
        return Err(RpcError::invalid_params(format!(
            "a peer's dispatch runs on this host only: host {selected:?} is not this host; pass host \"local\" or \"auto\""
        ))
        .with_data(json!({"reason": "dispatch.peer_host"})));
    }
    // A retried brief answers as before, whatever placement rules now say.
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
        match super::place::auto_host(hub, &brief, params.get("harness").and_then(Value::as_str))
            .await
        {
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
            // Await relink; long-down: `peer_unreachable`, retryable.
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
        // Owned by this caller there.
        crate::hub::merge_mux_meta(&mut params, created_by_stamp(hub, conn, &original));
        // Follows this Mac's cmux-tools answer.
        let answer = crate::hub::cmux_tools_answer::here_for(
            crate::user_settings::text().as_deref(),
            &params,
        );
        crate::hub::cmux_tools_answer::stamp(&mut params, answer);
        let sent = peer.request_on(method::MUX_DISPATCH, params, epoch).await;
        // Note whether that machine refused or worked (`start_refusals.rs`).
        hub.start_refusals.note(&peer_name, &sent, crate::store::now_ms());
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
        // Same title, distinct children; replays keep the name.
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
    // Taken name: `-N` suffix; an identity replay keeps its exact name.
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
        // Forwarder's creator; trusted from proven peers only.
        if let Some(by) =
            params.pointer(&format!("/_meta/acpmux/{}", crate::hub::created_by::FIELD))
        {
            obj.insert(crate::hub::created_by::FIELD.into(), by.clone());
        }
        // Forwarding Mac's cmux-tools answer; trusted from peers only.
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
        super::remote_guard::check(
            hub,
            conn.origin,
            conn.auth,
            None,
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
        conn.is_person(),
        remote_authenticated,
        conn.caller(),
        !conn.origin.web_class(),
        method::SESSION_NEW,
        &new_params,
    )
    .await?;
    super::trust_gate::check(hub, conn.origin, method::SESSION_NEW, &new_params, None).await?;
    if !durable && let Some(existing) = hub.briefs.claim(&id, idempotency) {
        let existing = brief_for(hub, conn, existing, None)?;
        return Ok(
            json!({"brief":existing,"event":crate::hub::dispatch::event("dispatch", &existing),"replayed":true}),
        );
    }
    // A lane starting here is checked here, whoever sent it; replays start nothing.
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

// Side-chat tag (`hub/btw.rs`).

/// A remote-driven agent (`hub/remote_floor.rs`) sends no files: no `send --attach`
/// (queued too), no upload, no upload cancel. Refused before any side effect.
fn caller_sends_no_files(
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

/// Swap `m`'s bare session key (`sessionId`/`session`) for its [`Hub::key_route`]
/// route; no-session methods, peer self-answers (`peer_forward.rs`) and `keep`
/// (owned exact id, `ephemeral.rs`) stay as is. A permission answer for an ask
/// pending in a sub-session below (`hub/asks_below.rs`) names that child, so its
/// checks apply; local socket and `Origin::LocalApp` only. Unresolved keys, or asks
/// pending in the named chat, stay.
fn route_ask_below(hub: &Arc<Hub>, m: &str, params: &mut Value) {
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

fn route_bare_key(hub: &Arc<Hub>, m: &str, params: &mut Value) -> Result<(), RpcError> {
    // `new --host`/`dispatch --host` names its one peer (`Hub::host_route`).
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

/// Names a parent, or omits one from an agent's own session (`ParentAsk::Caller`).
fn starts_sub_session(ask: Option<crate::hub::lineage::ParentAsk>, agent_caller: bool) -> bool {
    use crate::hub::lineage::ParentAsk;
    match ask {
        Some(ParentAsk::Named(_)) => true,
        Some(ParentAsk::Caller) => agent_caller,
        Some(ParentAsk::Root) | None => false,
    }
}

/// For a caller's `peer` or a placed admission (`hub/admission_redirect.rs`).
async fn new_on_peer(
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
    // Hub-only machines start via the hub.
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
    // A new chat waits for a returning peer link (`wait_for_prompt_link`); its ask retries
    // within a second (`peer_wanted.rs`). Before feature checks: a down link lists none.
    // Past its outage window or refused login: refused at once.
    if !peer.ready() && peer.reconnects_soon() {
        tokio::select! {
            _ = super::peer_forward::await_link(&peer, super::peer_forward::PROMPT_LINK_WAIT) => {}
            () = conn.closed() => {
                return Err(RpcError::internal("the client closed the connection"));
            }
        }
    }
    if super::trust_gate::gated(conn.origin, params) && !peer.supports_trust_gate() {
        return Err(super::trust_gate::peer_unsupported(&peer.name));
    }
    // A VM holds one parent session (`hub/agent_vm.rs`): a second parentless start is refused.
    let asks_parent = starts_sub_session(
        crate::hub::lineage::parent_ask(mux_meta(params)).ok(),
        conn.caller().filter(|_| !conn.is_person()).is_some(),
    );
    if let Some(refusal) = hub.one_parent_check(&peer, asks_parent) {
        return Err(refusal);
    }
    let mut p = params.clone();
    super::peer_forward::strip_new_meta(&mut p);
    // Follows this Mac's cmux-tools answer.
    let answer =
        crate::hub::cmux_tools_answer::here_for(crate::user_settings::text().as_deref(), &p);
    crate::hub::cmux_tools_answer::stamp(&mut p, answer);
    super::remote_guard::mark_forwarded(conn.origin, conn.auth, params, &mut p);
    // Approved no-prompt preset: unattended.
    let unattended = hub.forward_unattended_preset(conn.caller(), &peer.name, &mut p).await?;
    // Carries full access or person's level (`hub/full_access_children.rs`).
    let carried = hub.forward_start_policy(person_start(conn, params), conn.caller(), &mut p).await;
    // Own clients' opt-out (`vm_boundary::owner`): a saved `vmBoundary` or own-fleet VM (`hub/agent_vm.rs`).
    super::lane_parent::mark_forwarded_boundary(hub, conn, params, &peer, &mut p);
    crate::hub::merge_mux_meta(&mut p, created_by_stamp(hub, conn, params));
    if let Some((name, digest)) = &unattended {
        hub.unattended_preset_holds(name, digest).await?;
    }
    // No full access there: the person's chat asks (`Carried::Person`).
    let asking = (carried == crate::hub::full_access_children::Carried::Person)
        .then(|| crate::hub::full_access_children::without_carried_policy(&p));
    let started = match super::remote_guard::hint::new_on(&peer, params, p).await {
        Err(e)
            if asking.is_some()
                && e.data.as_ref().is_some_and(|d| d.get("fullAccessRefusedBy").is_some()) =>
        {
            let asking = asking.unwrap_or_default();
            super::remote_guard::hint::new_on(&peer, params, asking).await
        }
        r => r,
    };
    // Refusal benches auto-pick; success clears (`start_refusals.rs`).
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

/// Person's own start (unix socket or app, proven, not Web rules: `remote_guard::control_of`)
/// carries their level (`hub/full_access_children.rs`).
pub(super) fn person_start(conn: &Conn, params: &Value) -> bool {
    matches!(conn.auth, ConnAuth::LocalSocket | ConnAuth::LocalApp)
        && super::remote_guard::control_of(conn.origin, conn.auth, params)
            == crate::hub::Control::Local
}

/// Forwarded start's creator (`hub/created_by.rs`); the peer trusts only this link.
fn created_by_stamp(hub: &Hub, conn: &Conn, params: &Value) -> Value {
    let by = hub.creator_of(crate::hub::created_by::Creator {
        person: person_asks(conn),
        caller: conn.caller(),
        control: super::remote_guard::proven_control(conn.origin, conn.auth),
        meta: mux_meta(params),
        workspace: crate::session_env::workspace_id(mux_meta(params), &Default::default())
            .ok()
            .flatten(),
    });
    json!({crate::hub::created_by::FIELD: serde_json::to_value(by).unwrap_or_default()})
}

pub(super) async fn handle_request(
    hub: &Arc<Hub>,
    conn: &Arc<Conn>,
    m: &str,
    params: Value,
    sender_token: Option<crate::sender_token::Presented>,
) -> Result<Value, RpcError> {
    let mut reply = Box::pin(handle_request_unstamped(hub, conn, m, params, sender_token)).await;
    // Reason code: `requests/start_reason.rs`.
    if m == method::SESSION_NEW
        && let Err(error) = &mut reply
    {
        start_reason::stamp(error);
    }
    reply
}

async fn handle_request_unstamped(
    hub: &Arc<Hub>,
    conn: &Arc<Conn>,
    m: &str,
    params: Value,
    sender_token: Option<crate::sender_token::Presented>,
) -> Result<Value, RpcError> {
    // Trims memory when idle.
    cmux_tui_platform::malloc_quiet_trim::note_activity();
    if conn.is_trigger() && !m.starts_with("trigger/chat.") {
        return Err(RpcError::new(
            -32001,
            "trigger connection accepts trigger/chat operations only",
        ));
    }
    if m == method::MUX_V2 {
        return Err(RpcError::method_not_found(method::MUX_V2));
    }
    // Person here (not script, agent, remote): restart an idled spare (`hub/pool/spare.rs`).
    if person_asks(conn) && !conn.origin.web_class() && !conn.agent_side() {
        hub.spare_on_person_request();
    }
    if matches!(
        m,
        method::TRIGGER_CHAT_ENSURE | method::TRIGGER_CHAT_SEND | method::TRIGGER_CHAT_STATUS
    ) {
        return heap(|| super::trigger_chat::handle(hub, conn, m, params)).await;
    }
    // Only a local caller may attest itself.
    if m == method::MUX_TURN_ATTESTATION {
        let ask =
            crate::turn_attestation::request(&params, conn.caller(), conn.origin == Origin::Local)?;
        let hub = hub.clone();
        return tokio::task::spawn_blocking(move || {
            let identity = cmux_server::pairing::EnrolledIdentity::load_current()
                .map_err(|_| crate::turn_attestation::refused("turn_attestation.not_enrolled"))?;
            hub.issue_turn_attestation(&ask.session_id, &identity, ask.ttl_ms)
        })
        .await
        .map_err(|_| crate::turn_attestation::refused("turn_attestation.unavailable"))?;
    }
    // Owner's Cloud credential by exact id, before routing (`agent_credentials.rs`).
    if m == crate::agent_credentials::UPDATE_METHOD {
        return agent_credentials_update(hub, conn, &params).await;
    }
    if super::agent_login::METHODS.contains(&m) {
        super::agent_login::authorize(conn, &params)?;
    }
    let received = tokio::time::Instant::now();
    let checks = heap(|| prepare_request(hub, conn, m, params, sender_token));
    let (m, params, resolved, verdict) =
        if matches!(m, method::SESSION_PROMPT | method::MUX_SEND_QUEUE) {
            prompt_preparation(
                received + crate::hub::prompt_admission::ANSWER_BOUND,
                "prompt sender and access checks",
                checks,
            )
            .await??
        } else {
            checks.await?
        };
    let key = super::session_key(&params).ok().map(str::to_owned);
    // Audited on arrival: a prompt replies at turn end (2026-11-05: 186 s late). A later
    // refusal logs its own line.
    let crossing = cross_host_prompt(conn.origin, m, &params);
    if let Some(fields) = &crossing {
        crate::xhost_audit::record_queued("received", fields.clone());
    }
    let mut reply = if verdict == crate::hub::person::PersonVerdict::PeerOnly {
        // The peer decides its prompt; a name no longer its session is refused, never run here.
        match super::peer_forward::forward(hub, conn, m, &params).await {
            Some(reply) => reply,
            None => Err(crate::hub::person::person_required(
                "answering a prompt whose session moved between this check and its forward",
            )),
        }
    } else {
        heap(|| dispatch_request_with_identity(hub, conn, m, params, resolved, None, received))
            .await
    };
    // Hub-only session, uncarried verb: say so (`mesh_read.rs`).
    super::mesh_relay::read::explain_no_session(hub, conn, m, key.as_deref(), &mut reply);
    super::remote_guard::after(hub, conn.origin, m, key.as_deref(), &mut reply);
    if let (Some(mut fields), Err(e)) = (crossing, &reply) {
        // Never the error's text, which may quote the message: its code only.
        fields.set("error", json!(e.code));
        crate::xhost_audit::record_queued("refused", fields);
    }
    reply
}

/// A timed-out check never forwards or prompts.
async fn prepare_request<'m>(
    hub: &Arc<Hub>,
    conn: &Arc<Conn>,
    m: &'m str,
    mut params: Value,
    sender_token: Option<crate::sender_token::Presented>,
) -> Result<
    (&'m str, Value, Option<Arc<crate::hub::Session>>, crate::hub::person::PersonVerdict),
    RpcError,
> {
    // Bare name/prefix: one live session here or on a peer (`hub/key_route.rs`).
    if conn.origin == Origin::Local {
        route_bare_key(hub, m, &mut params)?;
    }
    // App pane is `LocalApp`; Web/peer never.
    if matches!(conn.origin, Origin::Local | Origin::LocalApp) {
        route_ask_below(hub, m, &mut params);
    }
    // The pane's fork-through is a session/fork.
    let m = super::fork_through::as_session_fork(hub, m, &mut params).await?;
    // Non-person request at the VM boundary: Web rules (`hub/vm_boundary.rs`).
    let control = super::remote_guard::control_of(conn.origin, conn.auth, &params);
    hub.refuse_at_vm_boundary(conn.auth, control, m, &mut params)?;
    // Spend a policy raise proved in another app.
    let proved_chat = hub.take_person_policy(m, &params);
    let policy_proved = proved_chat.is_some();
    let challenge = |e: RpcError, params: &Value| {
        hub.with_policy_challenge(
            m,
            params,
            &[super::remote_guard::POLICY_REFUSED, crate::hub::person::REASON],
            e,
        )
    };
    // A transitive start is refused before remote mode checks, including via:web.
    if m == method::SESSION_NEW {
        super::peer_forward::refuse_peer_selector(conn.origin, m, &params)?;
    }
    // Before anything runs or is forwarded to a peer (`remote_guard.rs`).
    if conn.origin != Origin::Local {
        let device = super::remote_guard::sending_device(conn, &params);
        super::remote_guard::check(
            hub,
            conn.origin,
            conn.auth,
            device.as_deref(),
            m,
            &mut params,
            policy_proved,
            conn.presented_web_device(),
        )
        .await
        .map_err(|e| challenge(e, &params))?;
    }
    caller_sends_no_files(hub, conn, m, &params)?;
    // Web trust writes stay trust.remote.
    super::peer_forward::refuse_peer_selector(conn.origin, m, &params)?;
    // Only the person widens no-ask (`hub/person.rs`). Web rules for Web or peer
    // `via: web`; a peer's socket/app keeps the person rule.
    let remote_authenticated = conn.auth.authenticated()
        && super::remote_guard::control_of(conn.origin, conn.auth, &params)
            == crate::hub::Control::Web;
    let verdict = hub
        .person_check(
            conn.is_person() || policy_proved,
            remote_authenticated,
            conn.caller(),
            !conn.origin.web_class(),
            m,
            &params,
        )
        .await
        .map_err(|e| challenge(e, &params))?;
    // Again: a session may have taken the name.
    hub.refuse_at_vm_boundary(conn.auth, control, m, &mut params)?;
    let resolved = proved_chat
        .or_else(|| super::session_key(&params).ok().and_then(|key| hub.resolve(key).ok()));
    super::trust_gate::check(hub, conn.origin, m, &params, resolved.as_ref()).await?; // the folder-trust gate
    // A message's class is checked here, before a peer's prompt is forwarded: an older peer
    // ignores the field, and a send queued for later would fail only once it is delivered.
    match m {
        method::SESSION_PROMPT => {
            crate::prompt_class::declared(&params)?;
            crate::prompt_provenance::notice_checked(&params)?;
        }
        method::MUX_SEND_QUEUE => {
            if let Some(request) = params.get("request") {
                crate::prompt_class::declared(request)?;
                crate::prompt_provenance::notice_checked(request)?;
            }
        }
        _ => {}
    }
    // A harness-naming send's process chain, read once before outbox/peer.
    if matches!(m, method::SESSION_PROMPT | method::MUX_SEND_QUEUE) {
        let (pid, carried) = crate::sender_harness::check_trust(
            conn.socket_peer,
            conn.origin == super::Origin::Local,
            conn.origin == super::Origin::Peer && conn.auth.peer_daemon(),
        );
        let prompt =
            if m == method::MUX_SEND_QUEUE { params.get_mut("request") } else { Some(&mut params) };
        if let Some(prompt) = prompt {
            crate::sender_harness::stamp_checked(prompt, pid, carried).await;
            // Names the program behind an unproven send (`sender_program.rs`).
            crate::sender_program::stamp(prompt, pid, carried, conn.caller().is_none()).await;
            // Sender token (`sender_token.rs`): read only on unix; others stripped unread (`server/mod.rs`).
            let token = sender_token.filter(|_| {
                conn.origin == super::Origin::Local
                    && matches!(conn.socket_peer, crate::sender_harness::SocketPeer::Pid(_))
            });
            let matched = match token {
                Some(token) => {
                    let home = crate::config::home();
                    let check = move || crate::sender_token::matches(&home, &token);
                    Some(tokio::task::spawn_blocking(check).await.unwrap_or(false))
                }
                None => None,
            };
            crate::sender_token::stamp(prompt, matched, carried);
            // `Sent-by:` line (`sent_by.rs`): only a local proven session, before outbox or peer.
            // Its `_meta` copy is the daemon's; a client's is dropped.
            crate::sent_by::drop_claimed(prompt, carried);
            if conn.origin == super::Origin::Local
                && let Some(caller) = conn.caller()
            {
                crate::sent_by::stamp_send(hub, prompt, caller);
            }
            // Desktop send bound to its chat by pid (`hub/desktop_bridge.rs`).
            let outbox = conn.socket_peer == crate::sender_harness::SocketPeer::Outbox;
            hub.stamp_bridged_sender(prompt, pid, outbox, conn.caller().is_some()).await;
        }
    }
    Ok((m, params, resolved, verdict))
}

/// `xhost_audit.rs` fields for a cross-machine message: peer-forwarded, or its sender
/// names another host (a broker relaying a lane VM).
fn cross_host_prompt(origin: Origin, m: &str, params: &Value) -> Option<Value> {
    if !matches!(m, method::SESSION_PROMPT | method::MUX_SEND_QUEUE) {
        return None;
    }
    let mut fields = crate::xhost_audit::prompt_fields(params);
    let from = fields.get("from").and_then(Value::as_str).map(str::to_owned);
    let sender_far = from.as_deref().and_then(crate::xhost_audit::other_machine).map(str::to_owned);
    if origin != Origin::Peer && sender_far.is_none() {
        return None;
    }
    fields.set("via", json!(if origin == Origin::Peer { "peer" } else { "socket" }));
    fields.set("fromHost", json!(sender_far));
    Some(fields)
}

pub(super) async fn dispatch_request(
    hub: &Arc<Hub>,
    conn: &Arc<Conn>,
    m: &str,
    params: Value,
    resolved: Option<Arc<crate::hub::Session>>,
) -> Result<Value, RpcError> {
    heap(|| {
        dispatch_request_with_identity(
            hub,
            conn,
            m,
            params,
            resolved,
            None,
            tokio::time::Instant::now(),
        )
    })
    .await
}

/// `_acpmux/rename`: a chat's name, or its spoken handle (`newHandle`).
async fn rename(hub: &Arc<Hub>, params: &Value) -> Result<Value, RpcError> {
    let s = hub.resolve(session_key(params)?)?;
    // `newIcon` (`session_icon.rs`): null or "none" clears.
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
    // A registered name is its address: only `acpmux register` moves it.
    if crate::hub::register::is_registered(&s) && s.meta().name != name {
        return Err(RpcError::invalid_params(
            "a registered chat is renamed only by `acpmux register NAME` from its own session",
        )
        .with_data(json!({"reason": "rename.registered"})));
    }
    hub.rename(&s, name.to_owned()).await?;
    // Synced as one edit (`hub/synced.rs`).
    hub.synced_record(crate::hub::synced::title_key(&s.id), json!(s.meta().name));
    Ok(hub.session_summary(&s))
}

/// A person's read mark (`hub/synced.rs`).
fn synced_mark(hub: &Hub, params: &Value, read: bool) {
    if let Ok(key) = session_key(params)
        && let Ok(s) = hub.resolve(key)
    {
        hub.synced_record(crate::hub::synced::read_key(&s.id), json!(read));
    }
}

/// A fixed identity is a typed internal argument, never a session/new field.
async fn dispatch_request_with_identity(
    hub: &Arc<Hub>,
    conn: &Arc<Conn>,
    m: &str,
    params: Value,
    resolved: Option<Arc<crate::hub::Session>>,
    fixed_id: Option<String>,
    received: tokio::time::Instant,
) -> Result<Value, RpcError> {
    // Chief reads a peer's harnesses. Local clients only; forward no params (no hop, refresh).
    if matches!(m, method::MUX_HARNESSES | method::MUX_HARNESS_HEALTH) {
        if let Some(selected) = params.pointer("/_meta/acpmux/peer") {
            if !matches!(conn.origin, Origin::Local | Origin::LocalApp) {
                return Err(RpcError::invalid_params(
                    "only the local app or unix socket may read a peer's harnesses",
                ));
            }
            let name = selected
                .as_str()
                .filter(|name| !name.is_empty())
                .ok_or_else(|| RpcError::invalid_params("peer must name a paired machine"))?;
            let peer = hub
                .peer_by_name(name)
                .ok_or_else(|| RpcError::not_found(format!("no peer {name:?}")))?;
            let mut answer = tokio::time::timeout(
                std::time::Duration::from_secs(5),
                super::peer_targeted::request(&peer, m, json!({})),
            )
            .await
            .map_err(|_| {
                RpcError::internal(format!("peer {name:?} did not report harnesses in 5 s"))
            })??;
            answer
                .as_object_mut()
                .ok_or_else(|| RpcError::internal("peer did not report a harness object"))?
                .insert("peer".into(), json!(name));
            return Ok(answer);
        }
        if m == method::MUX_HARNESS_HEALTH && conn.origin == Origin::Peer {
            if !params.as_object().is_some_and(|p| p.is_empty()) {
                return Err(RpcError::invalid_params(
                    "a peer reads only cached harness sign-in status with no parameters",
                ));
            }
            // Auth enums only, no paths/probes; uncached stays unknown.
            let rows: Vec<Value> = hub
                .health
                .rows_for_subjects(&hub.health_subjects().await)
                .into_iter()
                .map(|row| json!({"id": row.id, "auth": row.auth}))
                .collect();
            return Ok(json!({"harnesses": rows}));
        }
    }
    if m == method::MUX_SESSION_SEARCH && params.get("allSessions") == Some(&Value::Bool(true)) {
        if params.get("sessionId").is_some() || params.get("session").is_some() {
            return Err(RpcError::invalid_params("allSessions cannot name a session"));
        }
        let control = super::remote_guard::control_of(conn.origin, conn.auth, &params);
        if !crate::hub::vm_boundary::owner(conn.auth, control, &params) {
            return Err(RpcError::new(
                -32001,
                "history search requires the owner's local or peer connection",
            ));
        }
        return hub.search_history(&params, conn.origin != Origin::Peer).await;
    }
    // Keyed rows (`info.rs`): local, refused beside a session.
    let rows_by_key =
        m == method::MUX_INFO && params.get("sessionIds").is_some_and(|keys| !keys.is_null());
    // Waking a chat on a capped/held host moves it first if `lane_overflow.rebalance` (RFD 0181 B6).
    if m == method::SESSION_PROMPT {
        heap(|| super::wake_move::before_prompt(hub, &params)).await;
    }
    // A session that lives on a peer (`peer_forward.rs`).
    if !rows_by_key && let Some(reply) = super::peer_forward::forward(hub, conn, m, &params).await {
        return reply;
    }
    // A session on a machine only the mesh hub reaches (`mesh_read.rs`).
    if !rows_by_key
        && let Some(reply) = super::mesh_relay::read::forward(hub, conn, m, &params).await
    {
        return reply;
    }
    // App prompt to a hub-only chat.
    if let Some(reply) = super::mesh_relay::read::prompt(hub, conn, m, &params).await {
        return reply;
    }
    if matches!(
        m,
        method::MUX_FILE_PUT_BEGIN
            | method::MUX_FILE_PUT_CHUNK
            | method::MUX_FILE_PUT_FINISH
            | method::MUX_FILE_PUT_CANCEL
            | method::MUX_FILE_PUT_STATUS
    ) && super::remote_guard::control_of(conn.origin, conn.auth, &params)
        == crate::hub::Control::Web
    {
        return crate::hub::file_uploads::web::handle(hub, m, params).await;
    }
    // These create sessions or fork/prompt through the hub on the worker stack (default 2 MiB,
    // request_stack): keep this big match out of their poll chain. Ask and btw fork too.
    match m {
        method::SESSION_NEW => heap(|| session_new::create(hub, conn, params, fixed_id)).await,
        method::MUX_DISPATCH => brief_start::run(hub, conn, params).await,
        method::MUX_STEER => heap(|| briefs::steer(hub, conn, params)).await,
        method::SESSION_FORK => heap(|| fork_session(hub, conn, params, resolved)).await,
        m if composer::handles(m) => heap(|| composer::handle(hub, conn, m, &params)).await,
        method::CHAT_FIX_FROM_LINK => {
            heap(|| super::fix_from_link::handle(hub, conn, params, false)).await
        }
        method::CHAT_FIX_FROM_LINK_PREPARE => {
            heap(|| super::fix_from_link::handle(hub, conn, params, true)).await
        }
        other => heap(|| dispatch_method(hub, conn, other, params, resolved, received)).await,
    }
}

async fn fork_session(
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
    // Remote switch: new chat (`Retarget::remote`); owner's: local.
    let remote_switch = conn.origin.web_class()
        && !super::remote_guard::owner_control(conn.origin, conn.auth, &params);
    let retarget = super::fork_through::retarget(&params)?
        .map(|r| crate::hub::Retarget { remote: remote_switch, ..r });
    let switched = retarget.is_some();
    // Subagent fork (`hub/fork_subagent.rs`); a no-ask mode widens policy as `SESSION_SET_MODE`.
    let start = crate::hub::fork_subagent::ForkStart::from_params(
        &params,
        conn.is_person() && !conn.origin.web_class(),
    )?;
    let who = who(conn);
    let (new, warning) = if let Some(prompt) =
        params.pointer("/_meta/acpmux/beforePromptId").and_then(Value::as_str)
    {
        // A pre-prompt fork keeps its harness.
        if retarget.is_some() || !start.is_plain() {
            return Err(RpcError::invalid_params(
                "a fork before a prompt keeps the chat's harness: omit harness",
            ));
        }
        let request =
            params.pointer("/_meta/acpmux/requestId").and_then(Value::as_str).unwrap_or_default();
        Box::pin(hub.fork_before(&s, prompt, request, ask(conn, &params, &who))).await?
    } else {
        // Cancel finds the fork by token, even admitted (`hub/fork_cancel.rs`).
        let token = params.pointer("/_meta/acpmux/cancelToken").and_then(Value::as_str);
        let fork = async {
            let admitted = hub.admit_new(ask(conn, &params, &who)).await?;
            if crate::hub::fork_cancel::cancelled() {
                return Err(crate::hub::fork_cancel::cancelled_refusal());
            }
            // Retarget (`hub/fork.rs`): another harness's model, at the next send.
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
        // Retry reuses (`hub/fork_request.rs`, cmux#50084).
        let request = params.pointer("/_meta/acpmux/requestId").and_then(Value::as_str);
        hub.fork_once(&s, request, hub.fork_cancellable(token, fork)).await?
    };
    // Remote retarget: device's start mode, family's asking default, or refused; a plain
    // fork keeps its guarded mode.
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

async fn dispatch_method(
    hub: &Arc<Hub>,
    conn: &Arc<Conn>,
    m: &str,
    params: Value,
    resolved: Option<Arc<crate::hub::Session>>,
    received: tokio::time::Instant,
) -> Result<Value, RpcError> {
    match m {
        method::MUX_MESH_CONTROL => super::mesh_control_send::handle(hub, conn, &params).await,
        method::MUX_BRIEFS => briefs::list(hub, conn, params).await,
        method::MUX_REPORT => briefs::report(hub, conn, params).await,
        method::MUX_TASK_NEW => briefs::task_new(hub, conn, params).await,
        method::MUX_TASKS => briefs::tasks(hub, conn, params).await,
        method::MUX_WHO_ELSE => {
            hub.who_else(&params, conn.origin == Origin::Local, conn.origin == Origin::Peer).await
        }
        // Own sends only, not a peer's callers.
        method::MUX_SEND_FANOUT if conn.origin == Origin::Local => {
            Ok(crate::send_fanout::handle(conn.caller(), &params, crate::store::now_ms()))
        }
        method::MUX_SEND_FANOUT => Ok(serde_json::json!({"fanout": null})),
        method::MUX_RESOLVE => {
            let names_hosts = conn.auth != ConnAuth::ReadOnlyDevice && conn.origin != Origin::Peer;
            let exact = params.get("exactSessionId").and_then(Value::as_bool) == Some(true);
            let query = if exact {
                str_param(&params, "sessionId")
                    .or_else(|| str_param(&params, "query"))
                    .ok_or_else(|| RpcError::invalid_params("sessionId is required"))?
            } else {
                str_param(&params, "query")
                    .ok_or_else(|| RpcError::invalid_params("query is required"))?
            };
            let bead_only = params.get("bead").and_then(Value::as_bool) == Some(true);
            // A peer is owner-only, no third-machine transit. Local stays v1 until cut E drops the
            // watched table.
            if conn.origin == Origin::Peer {
                let query = Hub::validate_owner_selector(query)?;
                hub.locate_owner(query, bead_only, exact, names_hosts)
            } else {
                if exact {
                    hub.locate_exact(query, names_hosts)
                } else {
                    hub.locate(query, bead_only, names_hosts)
                }
            }
        }
        method::INITIALIZE => initialize::initialize(hub, conn, &params),
        method::AUTHENTICATE => Ok(json!({})),
        method::MUX_GITHUB_APP_LEASE => {
            if conn.origin != Origin::Local {
                return Err(RpcError::new(
                    -32040,
                    "the app lends its sign-in over the unix socket only",
                ));
            }
            // The app's own connection (it proved the person), never another process's.
            if !conn.is_person() {
                return Err(crate::hub::person::person_required("lending the cmux sign-in"));
            }
            hub.github_app.set(&params)
        }
        method::MUX_GITHUB_REST => {
            if conn.origin != Origin::Local {
                return Err(RpcError::new(
                    -32040,
                    "the app's GitHub calls come over the unix socket only",
                ));
            }
            if !conn.is_person() {
                return Err(crate::hub::person::person_required("the app's GitHub calls"));
            }
            crate::github_rest_op::serve(params, &hub.github_app).await
        }
        method::MUX_GITHUB_ACTION => super::github_lane::handle(hub, conn, params).await,
        // Early proof waits for the key (`Conn::settle_prove`).
        method::MUX_PERSON_PROVE => {
            if conn.settle_prove(hub, &params).await {
                Ok(json!({"person": true}))
            } else {
                Err(RpcError::new(
                    -32000,
                    "the person proof does not answer this connection's challenge under this daemon's key (it comes after initialize)",
                )
                .with_data(json!({"reason": crate::hub::person::PROOF_REFUSED})))
            }
        }
        // The person only (`Hub::person_check`): never reached otherwise.
        method::MUX_APPROVERS_SET if conn.is_person() => hub.person.approvers.set(&params),
        method::MUX_APPROVERS if conn.is_person() => Ok(hub.person.approvers.list()),
        method::MUX_APPROVERS_SET | method::MUX_APPROVERS => {
            Err(crate::hub::person::person_required("changing or reading trusted approvers"))
        }
        method::MUX_MAC_APPROVER_SET if conn.is_person() => {
            let set = hub.person.macs.set_own(&params);
            // The app's key may come after enrollment: collect again while open.
            #[cfg(all(feature = "hub-carrier", not(test)))]
            if set.is_ok() {
                crate::consent_grant_service::collect_if_open(hub);
            }
            set
        }
        method::MUX_MAC_APPROVER_SET => {
            Err(crate::hub::person::person_required("setting this Mac's approver key"))
        }
        // This machine's own: never a remote connection's (a peer's included).
        method::MUX_MAC_APPROVERS if conn.origin.web_class() => Err(RpcError::invalid_params(
            "the enrolled Macs are read only on this machine, over its unix socket or app",
        )),
        method::MUX_MAC_APPROVERS => {
            // Phone keys `host approvals enroll` puts on peers too.
            let mut view = hub.person.macs.view(&params);
            if let Some(fields) = view.as_object_mut() {
                fields.insert("thisMacPhones".into(), json!(hub.person.approvers.peer_entries()));
                fields
                    .insert("thisMacPhonePrefix".into(), json!(hub.person.approvers.peer_prefix()));
            }
            Ok(view)
        }
        super::browser_workspaces::SET => hub.person.browser_workspaces.set(conn, &params),
        super::browser_workspaces::READ => hub.person.browser_workspaces.read(conn).await,
        method::MUX_WORKSPACE_ROOTS_SET if conn.is_person() => {
            hub.person.set_workspace_roots(&params)
        }
        method::MUX_WORKSPACE_ROOTS_SET => {
            Err(crate::hub::person::person_required("changing the workspace folders"))
        }
        method::MUX_NEW_CHAT_PICKS_SET if conn.is_person() => {
            hub.person.set_new_chat_picks(&params)
        }
        method::MUX_NEW_CHAT_PICKS_SET => {
            Err(crate::hub::person::person_required("changing the new chat picks"))
        }
        method::MUX_PERSON_HOLDS => {
            // Unix only: the app uses `acp stdio`, never WebSocket.
            if conn.origin != Origin::Local {
                return Err(RpcError::invalid_params(
                    "_acpmux/person_holds is accepted only over the local unix socket",
                ));
            }
            // 8 per connection, not security: domain-bound HMACs over caller nonces prove nothing.
            let calls = conn.holds_calls.fetch_add(1, std::sync::atomic::Ordering::SeqCst);
            if calls >= crate::hub::person::HOLDS_PER_CONNECTION {
                return Err(RpcError::new(
                    -32000,
                    "this connection asked _acpmux/person_holds too often: open a new connection",
                )
                .with_data(json!({"reason": crate::hub::person::HOLDS_LIMIT})));
            }
            let nonce = str_param(&params, "nonce")
                .filter(|n| crate::hub::person::valid_key(n))
                .ok_or_else(|| {
                    RpcError::invalid_params("nonce must be 64 lowercase hex characters")
                })?;
            match hub.person.holds(nonce) {
                Some(proof) => Ok(json!({"instance": hub.person.instance(), "proof": proof})),
                None => Err(RpcError::new(-32000, "this daemon holds no person key")
                    .with_data(json!({"reason": crate::hub::person::NO_KEY}))),
            }
        }
        method::MUX_PERSON_ENROLL => {
            // The unix socket only: a WebSocket peer has no audit token.
            if conn.origin != Origin::Local {
                return Err(RpcError::invalid_params(
                    "_acpmux/person_enroll is accepted only over the local unix socket",
                )
                .with_data(json!({"reason": crate::hub::person::ENROLL_REFUSED})));
            }
            let key = str_param(&params, "key")
                .ok_or_else(|| RpcError::invalid_params("key is required"))?;
            let signed = cmux_link::app_caller::signed_app_build();
            let verified = match (signed, conn.peer.as_ref()) {
                (true, Some(token)) => match cmux_link::app_caller::verify_containing_app(token) {
                    Ok(()) => true,
                    Err(why) => {
                        tracing::warn!("person_enroll refused: {why}");
                        return Err(RpcError::new(
                            -32000,
                            "only the cmux app that contains this daemon may enroll a person key",
                        )
                        .with_data(json!({"reason": crate::hub::person::ENROLL_REFUSED})));
                    }
                },
                (true, None) => {
                    return Err(RpcError::new(-32000, "the peer's audit token is unknown")
                        .with_data(json!({"reason": crate::hub::person::ENROLL_REFUSED})));
                }
                // Root provisioning (`daemon/provision.rs`) keys it; an agent never.
                (false, _)
                    if matches!(conn.transport, Transport::LocalStream { provisioner: true }) =>
                {
                    return hub.person.provision(key);
                }
                (false, _) => false,
            };
            hub.person.enroll(key, verified)
        }
        // Calls that reach another of the person's machines (`machine_relays.rs`).
        m if super::machine_relays::handles(m) => {
            super::machine_relays::dispatch(hub, conn, m, &params).await
        }
        // Scoped key from the bootstrap holder.
        method::MUX_KEYS_MINT => super::keys_relay::mint(hub, conn, &params).await,
        method::SESSION_LOAD => session_open::load(hub, conn, resolved.as_ref(), &params),
        method::SESSION_RESUME => session_open::resume(hub, conn, resolved.as_ref(), &params),
        method::SESSION_LIST => super::list_reply::acp_list(hub, conn, &params).await,
        method::SESSION_PROMPT => {
            // The felt send-to-ack starts here, before the admission wait (`felt.rs`).
            let felt_started = std::time::Instant::now();
            let s = resolved_session(hub, resolved.as_ref(), &params)?;
            // A Cloud VM's part of the send's start trace begins here (`send_trace.rs`).
            crate::send_trace::received(&s.id, &params);
            // Redelivery names its generation (`redeliver_open`): a remade id skips.
            if let Some(generation) =
                mux_meta(&params).and_then(|m| m.get("sessionCreatedAt")).and_then(Value::as_u64)
                && s.meta().created_at != generation
            {
                return Err(RpcError::invalid_params(
                    "this prompt was sent to an earlier session of this id; it is not run",
                )
                .with_data(json!({"reason": "stale_generation", "retryable": false})));
            }
            // Ordered by prompt admission, bounded.
            let admission = crate::hub::prompt_admission::admit(&s, &hub.scope, received).await;
            let answer_due = admission.answer_due();
            attach(hub, conn, &s.id);
            if person_asks(conn) {
                super::lane_parent::person_wrote(hub, &s);
            }
            let mut blocks = params
                .get("prompt")
                .and_then(Value::as_array)
                .cloned()
                .or_else(|| {
                    params
                        .get("text")
                        .and_then(Value::as_str)
                        .map(|t| vec![json!({"type": "text", "text": t})])
                })
                .ok_or_else(|| {
                    RpcError::invalid_params("prompt must be an array of content blocks")
                })?;
            // Raw sent words: did they take the suggestion?
            let sent_text = crate::suggestion_gate::prompt_text(&blocks);
            // A remote web client may not hide text, directly or through a peer daemon.
            let web = super::remote_guard::control_of(conn.origin, conn.auth, &params)
                == crate::hub::Control::Web;
            // This prompt's own uploads (`attach::blocks_for`): an early refusal deletes them. Owned
            // only after a timely lookup: a retry may still name them.
            let mut owned = if web {
                crate::attach::OwnedUploads(Vec::new())
            } else {
                prompt_preparation(
                    answer_due,
                    "prompt_uploads::owned",
                    crate::prompt_uploads::owned_paths(&s.id, &blocks),
                )
                .await
                .map(crate::attach::OwnedUploads)?
            };
            crate::prompt_context::apply(mux_meta(&params), web, &mut blocks)?;
            // `@computer-use`/`@browser-use`: acpmux's fixed note, any origin.
            crate::tool_mentions::add_note(&mut blocks);
            let provenance =
                crate::hub::Hub::prompt_provenance(&params, conn.origin, conn.is_trigger())?;
            // The caller's own provenance: a `cmux agent message`, never an inbox item.
            let given_provenance = provenance.is_some();
            // Hub stamps the person's author.
            let author = crate::author::of_prompt(&params)?;
            // Tool notice: never from Web; a named sender's, never the person's.
            let notice = crate::prompt_provenance::notice_checked(&params)?;
            if notice.is_some() && web {
                return Err(crate::prompt_provenance::notice_origin_refused());
            }
            let notice_sender = notice
                .as_ref()
                .and_then(|n| n.get("sender"))
                .and_then(Value::as_str)
                .map(str::to_owned);
            let provenance = match &notice {
                Some(n) => Some(crate::prompt_provenance::notice(n, &s.id)),
                None => provenance.or_else(|| author.as_ref().map(|a| a.provenance())),
            };
            let person_message = crate::author::of_provenance(provenance.as_ref()).is_some();
            // A proven caller token's send is that session's, not the person's; so is a desktop
            // send bound by process tree (`hub/desktop_bridge.rs`).
            let bridged = crate::hub::desktop_bridge::bridged_sender(&params).map(str::to_owned);
            let caller = conn.caller().map(str::to_owned).or(bridged);
            let provenance = match (provenance, caller.as_deref()) {
                (None, Some(caller)) if !conn.is_person() && caller != s.id => {
                    hub.resolve(caller).ok().map(|from| {
                        let name = from.meta().name;
                        // A Claude Code subagent's send names it (`FROM_SUBAGENT`).
                        crate::prompt_provenance::with_subagent(
                            crate::prompt_provenance::session_message(&from.id, &name, &s.id),
                            &params,
                        )
                    })
                }
                (provenance, _) => provenance,
            };
            // A session-less local relay (lane-gh broker) without `--from`: an agent's (`FROM_RELAY`).
            let relayed = (conn.origin == super::Origin::Local && conn.caller().is_none())
                .then(|| crate::prompt_provenance::relay_sender(&params))
                .flatten()
                .and_then(|sender| sender.relay)
                .map(|relay| relay.name());
            let declared = crate::hub::declared_sender(&params)?.or(relayed);
            // A peer-forwarded prompt names its host (`HOST/NAME`), read only from a peer daemon link.
            let peer_host = (conn.origin == super::Origin::Peer && conn.auth.peer_daemon() && !web)
                .then(|| mux_meta(&params).and_then(|m| m.pointer("/messageSender/host")))
                .flatten()
                .and_then(Value::as_str);
            let declared = declared.map(|name| crate::hub::on_peer_host(name, peer_host));
            // `--from` label is display-only; `fromSessionId` comes from the token.
            let provenance = provenance.map(|provenance| {
                crate::prompt_provenance::stamp_declared(provenance, declared.as_deref())
            });
            // What another agent's message asks of this chat (`prompt_class.rs`).
            let class = crate::prompt_class::declared(&params)?;
            // The inbox thread its sender named (`hub/inbox.rs`).
            let thread = crate::hub::inbox::explicit_thread(mux_meta(&params))?;
            // Self-named (`--from`, `ACPMUX_FROM`, peer session): agent's, not the person's.
            // Not a self-note; a peer's `coordinator` is another.
            let provenance = provenance.or_else(|| {
                let own = s.meta().name;
                let name = declared
                    .as_deref()
                    .filter(|name| conn.origin == super::Origin::Peer || *name != own)?;
                // Local harness claim (`cli/sender.rs`); a peer's binds below.
                let named = crate::prompt_provenance::named_sender(name, &s.id);
                let harness = (conn.origin == super::Origin::Local)
                    .then(|| crate::prompt_provenance::declared_harness(&params))
                    .flatten()
                    .and_then(|declared| declared.harness);
                Some(match harness {
                    Some(harness) => crate::prompt_provenance::with_claimed(
                        named,
                        [(crate::prompt_provenance::FROM_HARNESS, harness)],
                    ),
                    None => named,
                })
            });
            let provenance =
                stamp_bound_sender(hub, conn, &s.id, &params, provenance, person_message);
            // Chief named (manaflow-ai/cmux#27914).
            let provenance = provenance.map(|p| {
                crate::prompt_provenance::stamp_chief(p, |id| {
                    hub.resolve(id).ok().filter(|from| from.id == id).map(|from| from.meta())
                })
            });
            // A time watch's wake names its due time (`hub/cold_wake.rs` `due_wake`).
            let provenance = crate::hub::cold_wake::stamp_due(provenance, &params);
            // Known vs claimed (`verified`, `transport`, `claimed`): person: none; unproven: `unverified`.
            let transport = transport_of(conn);
            // Owner terminal or unproven app pane, claiming nothing: the person's (`owner_terminal`,
            // `app_pane_unproven`).
            let unproven_owner = provenance.is_none()
                && !person_admitted(conn, &params)
                && declared.is_none()
                && (owner_terminal(conn, &params) || app_pane_unproven(conn, &params));
            let provenance = match provenance {
                Some(p) => Some(crate::prompt_provenance::observed(p, transport)),
                None if unproven_owner || person_admitted(conn, &params) => None,
                // A proven session's note to itself: that session's, as the daemon knows.
                None if conn.caller() == Some(s.id.as_str()) => {
                    let name = hub.session_name(&s.id);
                    // A subagent's report to its own lead's chat names that subagent too.
                    let note = crate::prompt_provenance::with_subagent(
                        crate::prompt_provenance::session_message(&s.id, &name, &s.id),
                        &params,
                    );
                    Some(crate::prompt_provenance::observed(note, transport))
                }
                None => Some(crate::sender_program::on_unverified(
                    crate::prompt_provenance::unverified(
                        &s.id,
                        transport,
                        claimed_labels(conn, &params),
                    ),
                    &params,
                )),
            };
            // A token match labels a named sender `verified` (`sender_token::label`): a label only, never the person's.
            let token = crate::sender_token::matched(&params);
            let provenance = provenance.map(|p| crate::sender_token::label(p, token));
            // Also names the relaying peer.
            let provenance = provenance.map(|p| match conn.origin {
                super::Origin::Peer => {
                    let via = mux_meta(&params).and_then(|m| m.get("via")).and_then(Value::as_str);
                    let p = crate::prompt_provenance::forwarded_by_peer(p, via);
                    // An outbox resend waited for us: the chat wakes (`waited`). A mesh lease's first did not.
                    if conn.auth.peer_daemon()
                        && crate::prompt_provenance::resend_waited(mux_meta(&params))
                    {
                        crate::prompt_provenance::mark_waited(p)
                    } else {
                        p
                    }
                }
                _ => p,
            });
            // Sender deadline (`--within`, `hub/inbox.rs`), kept for the inbox.
            let within = crate::prompt_class::within(&params);
            let provenance = provenance.map(|p| crate::prompt_provenance::mark_within(p, within));
            // No-provenance agent message (`hub/digest.rs`): named or in a session.
            let agent = notice_sender
                .or(declared)
                .or_else(|| conn.caller().map(|id| hub.session_name(id)))
                .filter(|_| !person_message);
            let flag = |k| mux_meta(&params).and_then(|m| m.get(k)).and_then(Value::as_bool);
            let steer = flag("steer").or_else(|| params.get("steer").and_then(Value::as_bool));
            let steer = steer.unwrap_or(false);
            // `--gather` waits for the cold batch (`hub/cold_wake.rs`) or fails.
            let gather = flag(crate::hub::cold_wake::GATHER_META) == Some(true);
            if gather {
                let fire = mux_meta(&params)
                    .and_then(|m| m.pointer("/notice/severity"))
                    .and_then(Value::as_str)
                    == Some("fire");
                let wakes_now = flag("interrupt") == Some(true)
                    || flag("steerNow") == Some(true)
                    || flag("wakeOrFail") == Some(true);
                if let Some(refused) =
                    crate::hub::cold_wake::gather_refusal(agent.is_some(), class, fire, wakes_now)
                {
                    return Err(refused);
                }
            }
            let provenance = provenance.map(|mut p| {
                if gather {
                    p.set(crate::hub::cold_wake::GATHER_META, json!(true));
                }
                p
            });
            // A subagent's prompt starting its lead's lane turn gets its answer
            // (`hub/lane_report_subagents.rs`); a steered one does not.
            let provenance = provenance.map(|p| {
                let lane_of_caller = conn.caller().is_some_and(|c| {
                    c != s.id && hub.lane_report_parent(&s.id).as_deref() == Some(c)
                });
                let steers_in = steer && s.turn().is_some();
                if steers_in || !lane_of_caller {
                    return p;
                }
                crate::prompt_provenance::subagent_gets_reply(p)
            });
            let prompt_id = mux_meta(&params)
                .and_then(|m| m.get("promptId"))
                .and_then(Value::as_str)
                .filter(|p| !p.is_empty())
                .map(str::to_owned);
            let message_id = mux_meta(&params)
                .and_then(|m| m.get("messageId"))
                .and_then(Value::as_str)
                .filter(|id| !id.is_empty())
                .map(str::to_owned);
            // Only a peer daemon may carry this: a client's `_meta` could forge journal records.
            // Paired `client` devices are peers too (`pairing::origin_of`): proof is the peer token.
            let message_sender =
                (conn.origin == super::Origin::Peer && conn.auth.peer_daemon() && !web)
                    .then(|| mux_meta(&params).and_then(|m| m.get("messageSender")))
                    .flatten()
                    .and_then(|sender| {
                        let mut sender: crate::protocol::MessageSender =
                            serde_json::from_value(sender.clone()).ok()?;
                        sender.display_name =
                            sender.display_name.filter(|n| crate::session_handle::valid(n));
                        (!sender.name.is_empty() && !sender.session_id.is_empty())
                            .then(|| serde_json::to_value(sender).ok())
                            .flatten()
                    });
            let mut on_accepted = Some(composer::on_accepted(hub, conn, &s, &params)?);
            // A key replaces queued agent prompts (`supersede.rs`), never a person's.
            let supersede = crate::hub::supersede_key(&params)?.filter(|_| !person_message);
            let supersede_set = supersede.is_some();
            let inbox_on =
                match prompt_preparation(answer_due, "hub.config.read", hub.config.read()).await {
                    Ok(config) => config.agent_inbox(),
                    Err(error) => {
                        preserve_owned_uploads_for_retry(&mut owned);
                        return Err(error);
                    }
                };
            // Restore named uploads' bytes before reads (`prompt_uploads.rs`); a taken id's
            // `prompt_with` replays its first run (`turns.rs` checks at dispatch).
            if crate::prompt_uploads::any(&blocks) {
                let (hub, s, id) = (hub.clone(), s.clone(), prompt_id.clone());
                let resend = flag("resend") == Some(true);
                let resolved = tokio::task::spawn_blocking(move || {
                    match crate::prompt_uploads::resolve(&s.id, web, &mut blocks) {
                        Err(_)
                            if id.as_deref().is_some_and(|id| hub.knows_prompt(&s, id, resend)) =>
                        {
                            Ok(blocks)
                        }
                        result => result.map(|()| blocks),
                    }
                });
                blocks = match prompt_preparation(answer_due, "prompt_uploads::resolve", resolved)
                    .await
                {
                    Ok(result) => result.map_err(|e| RpcError::internal(e.to_string()))??,
                    Err(error) => {
                        preserve_owned_uploads_for_retry(&mut owned);
                        return Err(error);
                    }
                };
            }
            // `--attach` files, after every refusing check: saved, replaced (`attach.rs`).
            let mut saved = None;
            if crate::attach::any(&blocks) {
                crate::attach::check_wire(&params)?;
                let id = s.id.clone();
                let received = tokio::task::spawn_blocking(move || {
                    crate::attach::receive(&id, web, &mut blocks).map(|saved| (blocks, saved))
                });
                (blocks, saved) =
                    match prompt_preparation(answer_due, "attach::receive", received).await {
                        Ok(result) => result.map_err(|e| RpcError::internal(e.to_string()))??,
                        Err(error) => {
                            preserve_owned_uploads_for_retry(&mut owned);
                            return Err(error);
                        }
                    };
            }
            // The daemon-checked harness that sent it (`sender_harness.rs`): stored beside the
            // kept prompt, never part of its sender.
            if matches!(conn.origin, super::Origin::Local | super::Origin::Peer)
                && let Some(claim) = crate::sender_harness::recorded(&params, prompt_id.as_deref())
            {
                let (hub, s) = (hub.clone(), s.clone());
                let write = move |claim: Value| {
                    hub.append(&s, "mux", crate::sender_harness::RECORD_KIND, claim);
                };
                on_accepted = crate::sender_harness::on_kept(claim, write, on_accepted);
            }
            // Caller prints the reply (`readsReply`, `acpmux run`, `send --wait`): its turn is
            // read, never lane-reported again (`hub/lane_report_reads.rs`). A close or cancel
            // revokes it (`prompt_cancel.rs`, F2 of #41361).
            let reads_reply = flag(crate::cli::output::READS_REPLY_META) == Some(true);
            let reader = (reads_reply || flag("wakeOrFail") == Some(true))
                .then(|| super::prompt_cancel::ReaderGone::new(hub, conn.ended.subscribe()));
            let reply_reader = reader
                .as_ref()
                .filter(|_| reads_reply)
                .and_then(|r| hub.lane_report_reply_reader(conn.caller(), &s.id, r.subscribe()));
            if let Some(reader) = &reply_reader {
                on_accepted = Some(reader.watch(on_accepted));
            }
            let cloud_turn: Option<crate::cloud_rewind::CloudTurnEnvelope> =
                match params.get("cloud_turn") {
                    Some(value) => Some(
                        serde_json::from_value(value.clone())
                            .map_err(|_| RpcError::invalid_params("cloud_turn is malformed"))?,
                    ),
                    None => None,
                };
            if let Some(envelope) = cloud_turn.as_ref() {
                if *conn.ended.borrow()
                    || envelope.purpose != "execute"
                    || envelope.session != s.id
                    || prompt_id.as_deref() != Some(envelope.turn.as_str())
                {
                    return Err(RpcError::invalid_params(
                        "cloud execution does not match this prompt",
                    ));
                }
                s.validate_prepared(
                    envelope.turn.as_str(),
                    envelope.turn.as_str(),
                    envelope.generation,
                    &envelope.attempt_id,
                    Some(&conn.id),
                )
                .map_err(|e| RpcError::invalid_params(e.to_string()))?;
            }
            let on_accepted = super::felt::time_ack(felt_started, on_accepted);
            let mut opts = crate::hub::PromptOptions {
                race_guard: None,
                admission: Some(admission),
                cloud_turn,
                prompt_id,
                message_id,
                message_sender,
                on_accepted,
                resend: flag("resend") == Some(true),
                control: super::remote_guard::control_of(conn.origin, conn.auth, &params),
                cloud_mobile: params.pointer("/_meta/acpmux/via").and_then(Value::as_str)
                    == Some("cloud-mobile"),
                trust_gate: super::trust_gate::gated(conn.origin, &params),
                steer_only: flag("steerOnly") == Some(true),
                interrupt: steer && flag("interrupt") == Some(true),
                steer_now: steer && flag("steerNow") == Some(true),
                interrupt_turn: None,
                provenance,
                // Peer flag counts only on a peer daemon's link: paired clients are Peer too.
                human_authenticated: person_message
                    && (conn.is_person()
                        || (conn.origin == super::Origin::Peer && person_admitted(conn, &params))),
                unproven_owner,
                coach: None,
                agent,
                class,
                after_turn: None,
                fired: None,
                supersede,
                display_parts: {
                    let parts = crate::hub::prompt_images::validated_display_parts(
                        mux_meta(&params).and_then(|meta| meta.get("inlineParts")),
                        &blocks,
                    );
                    (!parts.is_empty()).then(|| {
                        let mut parts: Vec<_> = parts.into_iter().collect();
                        parts.sort_by_key(|(index, _)| *index);
                        Value::Array(
                            parts
                                .into_iter()
                                .map(|(index, mut part)| {
                                    part["blockIndex"] = Value::Number((index as u64).into());
                                    part
                                })
                                .collect(),
                        )
                    })
                },
                full_access_device: super::remote_guard::sending_device(conn, &params),
                no_queue: false,
                admitted: false,
                send_now: false,
                thread,
                wake_or_fail: flag("wakeOrFail") == Some(true),
                // Only a caller printing the reply reads it (`hub/question_replies.rs`).
                reply_reader: reader.as_ref().map(super::prompt_cancel::ReaderGone::subscribe),
                inbox: inbox_on
                    && crate::hub::inbox::plain_send(
                        flag("teamMessage") == Some(true),
                        supersede_set,
                        flag("steerOnly") == Some(true),
                        given_provenance,
                    )
                    && !crate::hub::inbox::watch_wake(&params),
            };
            // Unverified names no sender: counted as unnamed.
            let agent_message = opts.provenance.is_some()
                && !crate::prompt_provenance::is_unverified(opts.provenance.as_ref())
                && !person_message;
            if let Err(error) = prompt_preparation(
                answer_due,
                "agent_messages::person_prompt",
                super::agent_messages::person_prompt(hub, conn, &s, agent_message),
            )
            .await
            {
                // No inline guard yet: keep owned uploads for retry; the inline folder's guard cleans it.
                preserve_owned_uploads_for_retry(&mut owned);
                return Err(error);
            }
            // From here the prompt's own uploads go only if the session refuses it.
            let saved = crate::attach::Saved::with_owned(saved, &s.id, owned.take());
            opts.on_accepted = match &saved {
                Some(saved) => saved.watch(opts.on_accepted.take()),
                None => opts.on_accepted.take(),
            };
            // A person's `acpmux send` names its host (`cli/sender.rs`), e.g. "via CLI on big-red";
            // an agent's names its sender.
            let host = crate::prompt_provenance::cli_host(&params)
                .filter(|_| !agent_message && opts.agent.is_none());
            let client = match host {
                Some(host) => format!("{}@{host}", conn.label()),
                None => conn.label(),
            };
            // Person's correction (`prompt_coach.rs`); `owner_terminal` proves nobody.
            if !agent_message && person_admitted(conn, &params) {
                opts.coach = Some(sent_text.clone());
            }
            // Suggestion's answer, if any.
            if !agent_message && person_asks(conn) {
                crate::suggestion_gate::note_prompt(
                    &hub.suggestion_gate,
                    &s.id,
                    &sent_text,
                    crate::suggestion_gate::marked_taken(&params),
                );
                crate::memory_inbox::note_prompt(&s.id, &sent_text);
            } else {
                // Another agent's message answers nothing the person was shown.
                crate::suggestion_gate::withdraw(&hub.suggestion_gate, &s.id);
            }
            // `$/cancel_request` stops it at turn end, never half way.
            let stop = super::prompt_cancel::PromptStop::new(hub, &s, reader);
            opts.on_accepted = stop.watch(opts.on_accepted.take());
            let hub = hub.clone();
            let run = async move {
                let answer = heap(|| hub.prompt_with(&s, blocks, &client, steer, opts)).await;
                // The turn ended (its read was decided) before the answer came back.
                drop(reply_reader);
                if let Some(saved) = saved {
                    saved.settle(&hub, &answer).await;
                }
                answer
            };
            super::prompt_cancel::finish_on_cancel(run, stop).await
        }
        // ACP cancel is a notification; a request one gets an empty reply here.
        method::SESSION_CANCEL => {
            let s = hub.resolve(session_key(&params)?)?;
            conn.cancel_preparation(&s.id);
            s.abandon_prepared_connection(&conn.id);
            if let Err(e) = person_stop::stop(hub, conn, &params, &s).await {
                tracing::debug!(conn = %conn.id, "cancel: {e}");
            }
            Ok(json!({}))
        }
        method::SESSION_SET_MODE => {
            let s = resolved_session(hub, resolved.as_ref(), &params)?;
            let mode = str_param(&params, "modeId")
                .ok_or_else(|| RpcError::invalid_params("modeId is required"))?;
            // A paired machine with Full access.
            if let Some(device) = super::remote_guard::full_access_device(hub, conn, &params) {
                let set = crate::hub::SetRequest::Mode(mode.to_owned());
                return heap(|| hub.set_for_full_access_device(&s, &device, set)).await;
            }
            // No-ask mode widens policy first (user 20336).
            if conn.is_person() && !conn.origin.web_class() {
                heap(|| hub.person_widens_policy_for(&s, method::SESSION_SET_MODE, &params)).await;
            }
            // This chat only (start_mode.rs).
            heap(|| hub.set_mode(&s, mode)).await
        }
        method::SESSION_SET_CONFIG_OPTION => {
            let s = resolved_session(hub, resolved.as_ref(), &params)?;
            let id = str_param(&params, "configId")
                .ok_or_else(|| RpcError::invalid_params("configId is required"))?;
            let value = params
                .get("value")
                .cloned()
                .ok_or_else(|| RpcError::invalid_params("value is required"))?;
            if let Some(device) = super::remote_guard::full_access_device(hub, conn, &params) {
                let set = crate::hub::SetRequest::Config(id.to_owned(), value);
                return heap(|| hub.set_for_full_access_device(&s, &device, set)).await;
            }
            if conn.is_person() && !conn.origin.web_class() {
                let m = method::SESSION_SET_CONFIG_OPTION;
                heap(|| hub.person_widens_policy_for(&s, m, &params)).await;
            }
            // App effort pick seeds new chats.
            heap(|| hub.client_set_config(&s, id, value, conn.origin == Origin::LocalApp)).await
        }
        method::SESSION_SET_MODEL => {
            let s = hub.resolve(session_key(&params)?)?;
            let model = str_param(&params, "modelId")
                .ok_or_else(|| RpcError::invalid_params("modelId is required"))?;
            // The app pane's model pick is saved for the next new chat (start_defaults.rs).
            heap(|| hub.client_set_model(&s, model, conn.origin == Origin::LocalApp)).await
        }
        method::MUX_SET_TOOLS => hub.set_tools(&hub.resolve(session_key(&params)?)?, &params).await,
        method::MUX_PROJECT_NEW => super::project_new::handle(hub, conn.origin, &params).await,
        method::MUX_SET_DIRECTORIES => {
            hub.set_directories(&hub.resolve(session_key(&params)?)?, &params).await
        }
        method::MUX_MCP_RECONNECT => {
            hub.reconnect_mcp(&hub.resolve(session_key(&params)?)?, &params).await
        }
        method::SESSION_CLOSE => {
            let s = hub.resolve(session_key(&params)?)?;
            let why = crate::close_why::CloseWhy::from_params(conn.close_actor(&s.id), &params);
            heap(|| hub.kill_why(&s, false, why)).await?;
            Ok(json!({}))
        }
        method::SESSION_DELETE => {
            let s = hub.resolve(session_key(&params)?)?;
            let why = crate::close_why::CloseWhy::from_params(conn.close_actor(&s.id), &params);
            // `grace: true`: kept 7 days, restorable (`hub/soft_delete.rs`); else gone now.
            if crate::hub::soft_delete::asks_grace(&params) {
                let condition = crate::hub::stop_if_idle::StopCondition::from_params(&params)?;
                return heap(|| hub.soft_delete(&s, condition, why)).await;
            }
            heap(|| hub.kill_why(&s, true, why)).await?;
            Ok(json!({}))
        }
        // ------------------------------------------------ acpmux extensions
        method::MUX_TAILNET_START
        | method::MUX_TAILNET_LOGIN
        | method::MUX_TAILNET_STATE
        | method::MUX_TAILNET_LOGOUT
        | method::MUX_TAILNET_JOIN => {
            if conn.origin.web_class() || !conn.is_person() {
                return Err(crate::hub::person::person_required(
                    "controlling this daemon's embedded tailnet",
                ));
            }
            #[cfg(all(unix, feature = "tailnet"))]
            {
                let controller = hub.tailnet_controller();
                let snapshot = match m {
                    // The params carry the key: parsed here, never logged or echoed.
                    method::MUX_TAILNET_JOIN => {
                        let plan = crate::tailnet::embedded_join::JoinParams::from_value(&params)
                            .and_then(crate::tailnet::embedded_join::JoinParams::plan)
                            .map_err(RpcError::invalid_params)?;
                        controller.join(plan).await
                    }
                    method::MUX_TAILNET_START => controller.start().await,
                    method::MUX_TAILNET_LOGIN => controller.login().await,
                    method::MUX_TAILNET_LOGOUT => controller.logout().await,
                    // MUX_TAILNET_STATE, the one method left from the arm above.
                    _ => Ok(controller.snapshot()),
                }
                .map_err(RpcError::internal)?;
                let mut reply = snapshot.to_json(true);
                // Non-default tailnet joined; no secret.
                if let Some(profile) = controller.join_profile() {
                    reply["join"] = profile.to_json();
                }
                Ok(reply)
            }
            #[cfg(not(all(unix, feature = "tailnet")))]
            {
                Err(RpcError::new(-32000, "tailnet support is not built")
                    .with_data(json!({"reason": "not_built"})))
            }
        }
        // Local app/CLI places workspaces; the front reads it per connection.
        method::MUX_TAILNET_PLACEMENT => {
            if !matches!(conn.origin, Origin::Local | Origin::LocalApp) {
                return Err(RpcError::invalid_params(
                    "only the local app or unix socket may move tailnet placements",
                ));
            }
            let message: cmux_tailnet_front::PlacementMessage = serde_json::from_value(params)
                .map_err(|e| RpcError::invalid_params(format!("placement: {e}")))?;
            let applied = hub.tailnet_placements.apply(&message);
            let reply = cmux_tailnet_front::PlacementReply::from(&applied);
            serde_json::to_value(reply).map_err(|e| RpcError::internal(e.to_string()))
        }
        // `listCounts`: only `ls --json`'s fields, skipping host/disk/agent reads; an older
        // daemon sends full status.
        method::MUX_STATUS if params.get(crate::rpc::LIST_COUNTS) == Some(&Value::Bool(true)) => {
            Ok(hub.list_counts())
        }
        method::MUX_STATUS => Ok(hub.status().await),
        // A heap profile (`heap_profile.rs`); the local socket only.
        method::MUX_HEAP_PROFILE => {
            if conn.origin != Origin::Local {
                return Err(RpcError::method_not_found(m));
            }
            crate::heap_profile::serve(params.clone()).await
        }
        // `cmux-felt` histograms: local only. The pause's watchdog hold
        // (`daemon/watchdog.rs`): unix socket only, run on the guest pre-pause.
        method::MUX_WATCHDOG_HOLD => {
            if conn.origin != Origin::Local {
                return Err(RpcError::invalid_params(
                    "only this machine's unix socket may hold the daemon's watchdog",
                ));
            }
            Ok(crate::daemon_pause::watchdog_hold_reply().await)
        }
        method::MUX_FELT_SNAPSHOT => {
            if !matches!(conn.origin, Origin::Local | Origin::LocalApp) {
                return Err(RpcError::invalid_params(
                    "only the local app or unix socket may read the felt latency",
                ));
            }
            Ok(cmux_felt::snapshot())
        }
        // Per-caller load: local only, it names pids and sessions.
        method::MUX_CALLERS => {
            if !matches!(conn.origin, Origin::Local | Origin::LocalApp) {
                return Err(RpcError::invalid_params(
                    "only the local app or unix socket may read the caller stats",
                ));
            }
            Ok(crate::caller_stats::global().report(&params))
        }
        // Local only: names chats and clients; `on` writes a tail file.
        method::MUX_PERF => {
            if !matches!(conn.origin, Origin::Local | Origin::LocalApp) {
                return Err(RpcError::invalid_params(
                    "only the local app or unix socket may use the perf watch",
                ));
            }
            crate::perf_watch::handle(&params).await
        }
        method::MUX_SESSIONS => {
            // `usage: true` (`ls --wide`/`--json`) reads fresh usage; else the last pass's.
            if params.get("usage") == Some(&Value::Bool(true)) {
                hub.read_usage_for_list().await;
            }
            super::list_reply::sessions(hub, conn, &params).await
        }
        method::MUX_USAGE => {
            // As `sessions {usage: true}`, answering stats only (`hub/usage_answer.rs`).
            hub.read_usage_for_list().await;
            let known = match params.get("known") {
                None | Some(Value::Null) => None,
                Some(Value::String(known)) => Some(known.as_str()),
                Some(_) => return Err(RpcError::invalid_params("known must be a string")),
            };
            Ok(hub.usage_answer(known, conn.origin == super::Origin::Peer))
        }
        method::MUX_WEB_MODES => hub.web_modes_view(&params),
        method::MUX_WEB_TOKEN_ROTATE => hub.rotate_web_token().await,
        method::MUX_WARM => {
            let requested: Vec<String> = params
                .get("sessionIds")
                .and_then(Value::as_array)
                .into_iter()
                .flatten()
                .filter_map(Value::as_str)
                .map(str::to_owned)
                .collect();
            let limit =
                params.get("limit").and_then(Value::as_u64).unwrap_or(3).clamp(1, 8) as usize;
            let web = super::trust_gate::for_web(conn.origin, &params);
            // Only the person starts at the VM boundary.
            let owner = crate::hub::vm_boundary::owner(
                conn.auth,
                super::remote_guard::control_of(conn.origin, conn.auth, &params),
                &params,
            );
            let warmed = heap(|| hub.warm_sessions(&requested, limit, web, owner)).await;
            Ok(json!({"warmed": warmed}))
        }
        method::MUX_PREWARM => {
            // Warm first home folder for a Cloud machine: local socket only.
            if params.get("reserveHome").and_then(Value::as_bool) == Some(true) {
                if conn.origin != Origin::Local {
                    return Err(RpcError::invalid_params(
                        "reserveHome is asked on this machine's own socket only",
                    ));
                }
                let wait = params.get("wait").and_then(Value::as_bool) == Some(true);
                // The harnesses and models the person set up (personal spares, ask-30d56720f6).
                let shapes = crate::hub::parse_home_shapes(params.get("shapes"))?;
                return heap(|| hub.reserve_home_warm(wait, shapes)).await;
            }
            let s = |k: &str| params.get(k).and_then(Value::as_str).map(str::to_owned);
            // Prestart credential (cmux#45953): local socket only, never an agent.
            let credential = crate::agent_credentials::requested(Some(&params))?;
            // Claude auth as `session/new` will name it, so entries key alike.
            let claude_auth =
                crate::claude_cloud_auth::requested_env(Some(&params), credential.is_some())?;
            if credential.is_some() || !claude_auth.is_empty() {
                crate::agent_credentials::admit(conn.origin == Origin::Local, conn.caller())?;
            }
            let shape = crate::hub::PrewarmShape {
                model: s("model").filter(|m| (1..=200).contains(&m.len())),
                workspace_id: s("workspaceId").filter(|w| (1..=128).contains(&w.len())),
                credential,
                claude_auth,
            };
            let request = crate::hub::PrewarmRequest {
                harness: s("harness"),
                preset: s("preset"),
                cwd: s("cwd").map(PathBuf::from),
                wait: params.get("wait").and_then(Value::as_bool) == Some(true),
                release: params.get("release").and_then(Value::as_bool) == Some(true),
                // LocalApp may start presets; writes are unix-only.
                remote: conn.origin.web_class(),
                trust_gate: super::trust_gate::gated(conn.origin, &params),
                trust_web: super::trust_gate::for_web(conn.origin, &params),
                shape,
            };
            heap(|| hub.prewarm(request)).await
        }
        // Read only; Web/Peer get their own session/new's answer (no start mode).
        method::MUX_START_MODE => {
            let s = |k: &str| params.get(k).and_then(Value::as_str).map(str::to_owned);
            hub.start_mode_answer(
                s("harness"),
                s("preset"),
                s("cwd").map(PathBuf::from),
                conn.origin.web_class(),
            )
            .await
        }
        "_acpmux/set_default_policy" => {
            let policy: PermissionPolicy = str_param(&params, "policy")
                .ok_or_else(|| RpcError::invalid_params("policy is required"))?
                .parse()
                .map_err(RpcError::invalid_params)?;
            refuse_full_access_policy(hub, Some(policy))?;
            {
                let mut cfg = hub.config.write().await;
                cfg.permission_policy = policy;
                hub.permission_defaults_changed();
                cfg.save()
                    .map_err(|e| RpcError::internal(format!("save permission policy: {e}")))?;
            }
            // Lockdowns: chats without own policy follow them.
            if matches!(policy, PermissionPolicy::DenyAll | PermissionPolicy::Review) {
                hub.follow_default_policy().await;
            } else if policy == PermissionPolicy::ApproveAll {
                hub.approve_pending_default_tools().await;
            }
            Ok(json!({"policy":policy.to_string()}))
        }
        "_acpmux/peers" => Ok(json!({"peers": hub.peers()})),
        "_acpmux/host_health" => Ok(super::peer_status::host_health(hub, conn.origin).await),
        crate::peer::wg_learn::ADMIT => {
            super::peer_status::wireguard_admit(hub, conn.origin, &params).await
        }
        "_acpmux/peer_status" => super::peer_status::peer_status(hub, conn.origin, &params).await,
        super::autocloud_enroll::METHOD => {
            super::autocloud_enroll::handle(hub, conn, &params).await
        }
        // Peer session copy (`hub/peer_snapshot.rs`): app and unix socket only.
        "_acpmux/peer_snapshot" if conn.origin.web_class() => Err(RpcError::invalid_params(
            "_acpmux/peer_snapshot answers this machine's app and unix socket only",
        )),
        "_acpmux/peer_snapshot" => {
            let (hub, params) = (hub.clone(), params.clone());
            tokio::task::spawn_blocking(move || hub.peer_snapshot(&params))
                .await
                .map_err(|e| RpcError::internal(e.to_string()))?
        }
        // Restore (`hub/journal_restore.rs`): owner daemon's peer-token link or local socket;
        // a paired device, also Peer, never writes history.
        "_acpmux/journal_restore" | "_acpmux/attachments_held"
            if !matches!(
                (conn.origin, conn.auth),
                (Origin::Peer, ConnAuth::PeerToken) | (Origin::Local, ConnAuth::LocalSocket)
            ) =>
        {
            Err(RpcError::invalid_params(
                "_acpmux/journal_restore and _acpmux/attachments_held answer the owner's peer link and the unix socket only",
            ))
        }
        "_acpmux/journal_restore" => hub.journal_restore(&params).await,
        "_acpmux/attachments_held" => hub.attachments_held(&params).await,
        "_acpmux/peer_snapshots_clear" if conn.origin != Origin::Local => Err(
            RpcError::invalid_params("peer snapshots clear requires this machine's unix socket"),
        ),
        "_acpmux/peer_snapshots_clear" => {
            let hub = hub.clone();
            tokio::task::spawn_blocking(move || hub.clear_peer_snapshots())
                .await
                .map_err(|e| RpcError::internal(e.to_string()))?
        }
        // Names every machine's numbers: unix socket and the app pane only.
        "_acpmux/place" if !matches!(conn.origin, Origin::Local | Origin::LocalApp) => {
            Err(RpcError::invalid_params(
                "_acpmux/place answers on this machine's unix socket and the app's own pane only",
            ))
        }
        "_acpmux/place" => Ok(super::place::place(hub, &params).await),
        // Place-menu moves (`place_set.rs`).
        "_acpmux/place_set" | "_acpmux/place_undo" | "_acpmux/place_get"
            if !matches!(conn.origin, Origin::Local | Origin::LocalApp) =>
        {
            Err(RpcError::invalid_params(
                "_acpmux/place_set, place_undo and place_get answer on this machine's unix socket and the app's own pane only",
            ))
        }
        "_acpmux/place_set" => super::place_set::set(hub, &params).await,
        "_acpmux/place_undo" => super::place_set::undo(hub, &params).await,
        "_acpmux/place_get" => super::place_set::get(hub, &params).await,
        // New chat's place mode (`chat_place.rs`): same sockets as `_acpmux/place`.
        "_acpmux/chat_place" | "_acpmux/chat_place_set"
            if !matches!(conn.origin, Origin::Local | Origin::LocalApp) =>
        {
            Err(RpcError::invalid_params(
                "_acpmux/chat_place answers on this machine's unix socket and the app's own pane only",
            ))
        }
        "_acpmux/chat_place" => Ok(super::chat_place::read(hub, &params).await),
        "_acpmux/chat_place_set" => super::chat_place::set(hub, &params).await,
        // Auto chat placement: same clients as `_acpmux/place`.
        method::MUX_PLACE_CHAT if !matches!(conn.origin, Origin::Local | Origin::LocalApp) => {
            Err(RpcError::invalid_params(
                "_acpmux/place_chat answers on this machine's unix socket and the app's own pane only",
            ))
        }
        method::MUX_PLACE_CHAT => Ok(super::place::place_chat(&params).await),
        "_acpmux/move_targets" if conn.origin != Origin::Local => Err(RpcError::invalid_params(
            "_acpmux/move_targets answers on this machine's unix socket only",
        )),
        "_acpmux/move_targets" => Ok(super::move_targets::targets(hub, &params)),
        "_acpmux/directories" => {
            let home = dirs::home_dir().unwrap_or_default();
            let base = str_param(&params, "cwd").map(PathBuf::from).unwrap_or_else(|| home.clone());
            let value = str_param(&params, "path").unwrap_or("");
            let path = crate::directory_input::resolve(&base, value, &home, None)
                .map_err(|e| RpcError::invalid_params(e.to_string()))?;
            let result = tokio::task::spawn_blocking(move || -> Result<Value, std::io::Error> {
                let path = std::fs::canonicalize(path)?;
                if !path.is_dir() { return Err(std::io::Error::other("not a directory")); }
                let children = crate::directory_input::children(&path);
                Ok(json!({"path": path, "parent": path.parent(), "home": home, "directories": children}))
            }).await.map_err(|e| RpcError::internal(e.to_string()))?.map_err(|e| RpcError::invalid_params(e.to_string()))?;
            Ok(result)
        }
        "_acpmux/models" => {
            // Wait until disk lists are served.
            hub.wait_model_caches().await;
            // `probe`: harnesses in use, even if not listed at start.
            if let Some(names) = params.get("probe").and_then(Value::as_array) {
                let names: std::collections::BTreeSet<String> =
                    names.iter().filter_map(Value::as_str).map(str::to_owned).collect();
                if !names.is_empty() {
                    hub.allow_probes(names).await;
                }
            }
            if params.get("refresh").and_then(Value::as_bool).unwrap_or(false) {
                hub.refresh_models().await;
            } else {
                // An old live list is probed again behind this answer (`hub/live_ages.rs`).
                hub.revalidate_live_models().await;
            }
            let mut cat = hub.models_catalog().await;
            super::models_fanout::add_peer_harnesses(hub, conn.origin, &params, &mut cat).await;
            Ok(cat)
        }
        crate::catalog::RPC_GET => Ok(hub.catalog.get()),
        crate::catalog::RPC_REFRESH => Ok(hub.catalog.refresh(false).await),
        "_acpmux/peer_add" => {
            let waited = hub.add_peer_from(&params).await?;
            Ok(with_wait(json!({"peers": hub.peers()}), waited))
        }
        // Peer for this connection's life; unix only.
        "_acpmux/peer_lease" => {
            let text = |k: &str| str_param(&params, k).filter(|v| !v.is_empty()).map(str::to_owned);
            let required = |k: &str| {
                text(k).ok_or_else(|| RpcError::invalid_params(format!("{k} is required")))
            };
            let (name, url, token) = (required("name")?, required("url")?, required("token")?);
            let wait = params.get("wait").and_then(Value::as_bool).unwrap_or(false);
            // Only `true` opts remote chains out of the sandbox.
            let vm_boundary = params.get("vmBoundary") == Some(&Value::Bool(true));
            let (lease, mut settled) = {
                let cfg = hub.config.read().await;
                let registry = text("cloudRegistryId").filter(|id| id.len() <= 128);
                hub.lease_peer(&name, &url, token, text("peerToken"), vm_boundary, registry, &cfg)?
            };
            conn.hold_peer_lease(hub, lease);
            let waited = if wait {
                hub.wait_for_peer(&name, &mut settled, crate::hub::PEER_SETTLE_BUDGET).await
            } else {
                Value::Null
            };
            Ok(with_wait(json!({"lease": name, "peers": hub.peers()}), waited))
        }
        "_acpmux/peer_reconnect" => {
            let name = str_param(&params, "name")
                .ok_or_else(|| RpcError::invalid_params("name is required"))?;
            let wait = params.get("wait").and_then(Value::as_bool).unwrap_or(false);
            // A link that is open stays up unless the caller forces it (`host reconnect`).
            let force = params.get("force").and_then(Value::as_bool).unwrap_or(false);
            let waited = hub.reconnect_peer_with(name, wait, force).await?;
            Ok(with_wait(json!({"peers": hub.peers()}), waited))
        }
        "_acpmux/peer_remove" => {
            let name = str_param(&params, "name")
                .ok_or_else(|| RpcError::invalid_params("name is required"))?;
            hub.remove_peer(name).await?;
            Ok(json!({"peers": hub.peers()}))
        }
        method::MUX_HARNESSES => hub.harnesses_reply(&params, conn.origin.web_class()).await,
        method::MUX_RELOAD_CONFIG => hub.reload_catalog().await,
        // Read or change family defaults: {family?, set?: {...}, clear?: bool}.
        method::MUX_DEFAULTS => {
            let family = str_param(&params, "family").map(str::to_owned);
            let set = params.get("set").filter(|v| v.is_object());
            let clear = params.get("clear").and_then(Value::as_bool).unwrap_or(false);
            if set.is_some() || clear {
                let family = family.clone().ok_or_else(|| {
                    RpcError::invalid_params("family is required to change defaults")
                })?;
                let mut cfg = hub.config.write().await;
                if clear {
                    cfg.defaults.remove(&family);
                } else if let Some(set) = set {
                    let patch: crate::config::SessionDefaults = serde_json::from_value(set.clone())
                        .map_err(|e| RpcError::invalid_params(format!("defaults: {e}")))?;
                    let entry = cfg.defaults.entry(family.clone()).or_default();
                    let mut merged = entry.clone();
                    let Some(fields) = set.as_object() else {
                        return Err(RpcError::invalid_params("defaults: set must be an object"));
                    };
                    // A JSON null clears one field.
                    for (k, v) in fields {
                        if v.is_null() {
                            match k.as_str() {
                                "model" => merged.model = None,
                                "effort" => merged.effort = None,
                                "policy" => merged.policy = None,
                                "prefer" => merged.prefer.clear(),
                                "env" => merged.env.clear(),
                                _ => {}
                            }
                        }
                    }
                    if patch.model.is_some() {
                        merged.model = patch.model;
                    }
                    if patch.effort.is_some() {
                        merged.effort = patch.effort;
                    }
                    if patch.policy.is_some() {
                        merged.policy = patch.policy;
                    }
                    if !patch.prefer.is_empty() {
                        merged.prefer = patch.prefer;
                    }
                    for (k, v) in patch.env {
                        merged.env.insert(k, v);
                    }
                    if merged.is_empty() {
                        cfg.defaults.remove(&family);
                    } else {
                        *entry = merged;
                    }
                }
                if let Err(e) = cfg.save() {
                    return Err(RpcError::internal(format!("save config: {e}")));
                }
            }
            let cfg = hub.config.read().await;
            let mut resolved = serde_json::Map::new();
            let fams = cfg.families();
            for f in fams.keys().chain(cfg.defaults.keys()) {
                if resolved.contains_key(f) {
                    continue;
                }
                let (profile, error) = match cfg.resolve_harness(f) {
                    Ok(p) => (Some(p), None),
                    Err(e) => (None, Some(e)),
                };
                let d = profile.as_deref().map(|p| cfg.defaults_for(p)).unwrap_or_default();
                let kind = if fams.contains_key(f) {
                    "family"
                } else if cfg.harnesses.contains_key(f) {
                    "profile"
                } else {
                    "unused"
                };
                resolved.insert(f.clone(), json!({"kind": kind, "profile": profile, "error": error, "profiles": fams.get(f).cloned().unwrap_or_default(), "model": d.model, "effort": d.effort, "policy": d.policy, "prefer": d.prefer, "env": d.env}));
            }
            match family {
                Some(f) => Ok(resolved
                    .get(&f)
                    .cloned()
                    .unwrap_or(json!({"profile": null, "profiles": []}))),
                None => Ok(json!({"families": resolved, "defaults": cfg.defaults})),
            }
        }
        // Read or change presets (`requests/presets.rs`).
        method::MUX_PRESETS => presets::handle(hub, conn, &params).await,
        method::MUX_MACHINE_INFO => {
            let s = hub.resolve(session_key(&params)?)?;
            if conn.caller() != Some(s.id.as_str()) && !conn.is_person() {
                return Err(RpcError::invalid_params(
                    "machine_info is available only to the calling agent",
                ));
            }
            // Snapshot may scan the whole log: off the dispatcher.
            let hub = Arc::clone(hub);
            tokio::task::spawn_blocking(move || hub.machine_info(&s))
                .await
                .map_err(|e| RpcError::internal(format!("machine info stopped: {e}")))
        }
        method::MUX_CONTEXT | method::MUX_CONTEXT_OVERRIDE => {
            context::handle(hub, conn, m, &params).await
        }
        method::MUX_INFO => info::info(hub, conn, &params).await,
        method::MUX_SESSION_RESYNC => super::session_patch::resync(hub, conn, &params),
        method::MUX_PAUSED_FILES => super::paused_files::handle(hub, conn, &params).await,
        method::MUX_SESSION_FILES => {
            super::session_files::require_local(conn.origin)?;
            let s = hub.resolve(session_key(&params)?)?;
            Ok(super::session_files::describe(hub, &s))
        }
        method::MUX_WAIT if params.get("until") == Some(&json!(["promptOutcome"])) => {
            let s = resolved_session(hub, resolved.as_ref(), &params)?;
            let prompt_id = str_param(&params, "promptId")
                .filter(|id| !id.is_empty())
                .ok_or_else(|| RpcError::invalid_params("promptId is required"))?;
            tokio::select! {
                result = hub.prompt_outcome(&s, prompt_id) => result,
                () = conn.closed() => Err(RpcError::internal("the client closed the connection")),
            }
        }
        // A gone caller stops: its wait would mark the turn read unseen.
        method::MUX_WAIT => tokio::select! {
            result = wait::wait(hub, &params, conn.caller()) => result,
            () = conn.closed() => Err(RpcError::internal("the client closed the connection")),
        },
        method::MUX_WATCH_ADD | method::MUX_WATCH_LS | method::MUX_WATCH_RM => {
            watches::handle(hub, conn, m, &params).await
        }
        method::MUX_SCHEMA => {
            Ok(serde_json::from_str(&crate::schema::SCHEMA.inflate()).unwrap_or(Value::Null))
        }
        // Read-only and the same for every origin, like `_acpmux/schema`.
        method::MUX_PROTOCOL => Ok(crate::protocol::served().clone()),
        // Pure in the ids; same for all origins.
        method::SESSION_SIGNATURE => signature::handle(params),
        // Read on request from the OS, nothing kept (`requests/session_resources.rs`).
        method::MUX_SESSION_RESOURCES => session_resources::handle(hub, &params).await,
        method::MUX_HISTORY => {
            let s = hub.resolve(session_key(&params)?)?;
            let limit = params.get("limit").and_then(Value::as_u64).unwrap_or(20) as usize;
            let turns = hub.history(&s, limit);
            hub.lane_report_history_read(conn.caller(), &s.id, &turns);
            Ok(json!({"sessionId": s.id, "turns": turns}))
        }
        method::MUX_SESSION_SEARCH => {
            let s = hub.resolve(session_key(&params)?)?;
            let query = crate::session_search::Query::from_params(&params)
                .map_err(RpcError::invalid_params)?;
            // A first search of a long log reads it whole: off the runtime.
            let hub = Arc::clone(hub);
            tokio::task::spawn_blocking(move || hub.session_search(&s.id, &query))
                .await
                .map_err(|e| RpcError::internal(format!("session search stopped: {e}")))?
        }
        // The person's data (C5): local only.
        method::MUX_REVIEW_BRIEF => {
            if !matches!(conn.origin, Origin::Local | Origin::LocalApp) {
                return Err(RpcError::method_not_found(method::MUX_REVIEW_BRIEF));
            }
            let s = hub.resolve(session_key(&params)?)?;
            let root = params.get("root").and_then(Value::as_str).map(str::to_owned);
            // A chat's first brief reads its log: off the runtime.
            let hub = Arc::clone(hub);
            tokio::task::spawn_blocking(move || hub.review_brief(&s, root.as_deref()))
                .await
                .map_err(|e| RpcError::internal(format!("review brief stopped: {e}")))?
        }
        // Person only: others could replace or shadow the person's prompts.
        method::MUX_PROMPTS_SAVE | method::MUX_PROMPTS_DELETE if !conn.is_person() => {
            Err(crate::hub::person::person_required("changing saved prompts"))
        }
        method::MUX_STASH_LIST
        | method::MUX_STASH_PUSH
        | method::MUX_STASH_GET
        | method::MUX_STASH_DROP
        | method::MUX_STASH_MOVE => {
            // Unsent drafts: person's composer only.
            if !conn.is_person() {
                return Err(crate::hub::person::person_required("the composer's stashed drafts"));
            }
            let (m, params) = (m.to_owned(), params.clone());
            tokio::task::spawn_blocking(move || crate::stash::handle(&m, &params))
                .await
                .map_err(|e| RpcError::internal(format!("the stash stopped: {e}")))?
        }
        method::MUX_PROMPTS_LIST | method::MUX_PROMPTS_SAVE | method::MUX_PROMPTS_DELETE => {
            let (m, params) = (m.to_owned(), params.clone());
            tokio::task::spawn_blocking(move || crate::prompts::handle(&m, &params))
                .await
                .map_err(|e| RpcError::internal(format!("saved prompts stopped: {e}")))?
        }
        method::MUX_TAG => {
            let s = hub.resolve(session_key(&params)?)?;
            let remove: Vec<String> = params
                .get("remove")
                .and_then(Value::as_array)
                .map(|a| a.iter().filter_map(Value::as_str).map(str::to_owned).collect())
                .unwrap_or_default();
            // Only `acpmux register` sets this tag (`hub/register.rs`); clients can't.
            let set = params.get("set").and_then(Value::as_object);
            if set.is_some_and(|m| m.contains_key(crate::hub::register::REGISTERED_TAG))
                || remove.iter().any(|k| k == crate::hub::register::REGISTERED_TAG)
            {
                return Err(RpcError::invalid_params(format!(
                    "{} is set only by `acpmux register`",
                    crate::hub::register::REGISTERED_TAG
                ))
                .with_data(json!({"reason": "tag.reserved"})));
            }
            hub.set_tags_answered(
                &s,
                set,
                &remove,
                params.get("ttlSeconds").and_then(Value::as_u64),
            )?;
            Ok(hub.session_summary(&s))
        }
        method::MUX_DETACH_PARENT => super::lane_parent::detach(hub, &params),
        // A fixed tag a page relay allows blind; `opId` runs once (`hub/op_once.rs`)
        // so a late resend never undoes a later unarchive.
        method::MUX_ARCHIVE => {
            hub.op_once
                .run(m, &params, || async {
                    let s = hub.resolve(session_key(&params)?)?;
                    let archived =
                        params.get("archived").and_then(Value::as_bool).ok_or_else(|| {
                            RpcError::invalid_params("archived must be true or false")
                        })?;
                    // Logs only changes (`inactive_archive.rs`); unarchive clears the settle reason
                    // (`auto_settle.rs`).
                    let changed = if archived {
                        hub.set_archived(&s, true, false)?
                    } else {
                        hub.unarchive(&s)?
                    };
                    let mut summary = hub.session_summary(&s);
                    if let Some(obj) = summary.as_object_mut() {
                        obj.insert("changed".into(), Value::Bool(changed));
                    }
                    Ok(summary)
                })
                .await
        }
        // Undelete in grace; list deleted.
        method::MUX_UNDELETE => hub.undelete(session_key(&params)?),
        method::MUX_DELETED => Ok(hub.deleted_chats()),
        // Compress the log to one file.
        method::MUX_COLD_ARCHIVE => {
            // Local only: it rewrites the disk.
            if conn.origin.web_class() {
                return Err(RpcError::method_not_found(&format!(
                    "{} (not served to a remote WebSocket connection or a peer)",
                    method::MUX_COLD_ARCHIVE
                )));
            }
            let s = hub.resolve(session_key(&params)?)?;
            let archived = params
                .get("archived")
                .and_then(Value::as_bool)
                .ok_or_else(|| RpcError::invalid_params("archived must be true or false"))?;
            hub.cold_archive_request(s, archived).await
        }
        // Auto mode: own machine, person only (`auto_gate.rs`).
        method::MUX_AUTO_SESSION_SET
        | method::MUX_AUTO_SESSION_MOVE
        | method::MUX_CHAT_MOVE
        | method::MUX_AUTO_SESSION_LEFTOVER
        | method::MUX_AUTO_SESSION_WAKE
        | method::MUX_AUTO_SESSION_TRANSCRIPT => {
            // Heaped: one pointer in this frame.
            heap(|| super::auto_gate::request(hub, conn, m, &params)).await
        }
        // One tag with a session as its value: never another tag (`_acpmux/tag`).
        method::MUX_SIDE => {
            let s = hub.resolve(session_key(&params)?)?;
            let chat = params.get("chat").and_then(Value::as_str).ok_or_else(|| {
                RpcError::invalid_params("chat (the side chat's chat) is required")
            })?;
            // The exact session id, never a name or a prefix.
            let chat = hub.resolve(chat).ok().filter(|c| c.id == chat).ok_or_else(|| {
                RpcError::not_found(format!("no chat with the session id {chat:?}"))
            })?;
            // A fork, or a session this connection just made; never another's.
            hub.mark_side(&s, &chat, conn.created_here(&s.id))?;
            Ok(hub.session_summary(&s))
        }
        method::MUX_HARNESS_ENABLE => {
            super::harness_enable::handle(hub, conn.origin, &params).await
        }
        method::MUX_HARNESS_DISABLE => {
            super::harness_enable::disable(hub, conn.origin, &params).await
        }
        name if super::agent_login::METHODS.contains(&name) => {
            super::agent_login::handle(hub, name, &params).await
        }
        name if super::harness_admin::METHODS.contains(&name) => {
            heap(|| super::harness_admin::handle(hub, conn.origin, name, &params)).await
        }
        method::MUX_ROUTE_LIST
        | method::MUX_ROUTE_SHOW
        | method::MUX_ROUTE_ADD
        | method::MUX_ROUTE_EDIT
        | method::MUX_ROUTE_REMOVE
        | method::MUX_ROUTE_RESTORE
        | method::MUX_ROUTE_TEST
        | method::MUX_ROUTE_DEFAULT_SET
        | method::MUX_CHAT_ROUTE_SET => {
            if m == method::MUX_ROUTE_TEST && params["listModels"] == true && !conn.is_person() {
                return Err(conn.person_only("checking a model connection"));
            }
            let reply = heap(|| super::routes::handle(hub, conn.origin, m, &params)).await;
            if reply.is_ok() && super::connections::changes_connections(m) {
                super::connections::announce_later(hub);
            }
            reply
        }
        name if super::account_sign_in::METHODS.contains(&name) => {
            heap(|| super::account_sign_in::handle(hub, conn, name, &params)).await
        }
        method::MUX_ACCOUNTS | method::MUX_ACCOUNT_SET | method::MUX_ACCOUNT_USAGE => {
            let reply = heap(|| super::accounts::handle(hub, conn.origin, m, &params)).await;
            if reply.is_ok() && super::connections::changes_connections(m) {
                super::connections::announce_later(hub);
            }
            reply
        }
        method::MUX_CONNECTIONS_GROK_HOOK => Err(RpcError::method_not_found(m)),
        name if super::connections::METHODS.contains(&name) => {
            // Tokens go to the person's app only, never an agent.
            if super::connections::reads_token(name) && !conn.is_person() {
                return Err(conn.person_only("reading a connection's token"));
            }
            heap(|| super::connections::handle(hub, conn.origin, name, &params)).await
        }
        method::ACP_TRUST_GET | method::ACP_TRUST_SET => {
            // Only a folder existing here.
            if m == method::ACP_TRUST_SET && conn.origin != Origin::Local {
                super::remote_guard::local_trust_folder(hub, conn.origin, &params).await?;
            }
            super::trust_gate::answer(hub, m, &params).await
        }
        method::MUX_SET_RULES => {
            let s = hub.resolve(session_key(&params)?)?;
            let rules = params.get("rules").cloned().filter(|r| !r.is_null());
            if let Some(r) = &rules {
                crate::hub::rules::validate(r).map_err(RpcError::invalid_params)?;
            }
            hub.set_rules_answered(&s, rules)?;
            Ok(hub.session_summary(&s))
        }
        method::AGENT_SESSION_TURN_PREPARE => {
            let s = hub.resolve(session_key(&params)?)?;
            let prompt_id = params
                .get("prompt_id")
                .and_then(Value::as_str)
                .filter(|id| !id.is_empty())
                .ok_or_else(|| RpcError::invalid_params("prompt_id is required"))?;
            let expected_workspace = std::env::var("CMUX_PLATFORM_WORKSPACE_ID")
                .map_err(|_| RpcError::invalid_params("Cloud workspace is not configured"))?;
            let expected_machine = std::env::var("CMUX_PLATFORM_MACHINE_ID")
                .map_err(|_| RpcError::invalid_params("Cloud machine is not configured"))?;
            if let Some(workspace) = params.get("workspace").and_then(Value::as_str)
                && expected_workspace != workspace
            {
                return Err(RpcError::invalid_params("workspace does not match session"));
            }
            if let Some(machine) = params.get("machine").and_then(Value::as_str)
                && expected_machine != machine
            {
                return Err(RpcError::invalid_params("machine does not match daemon"));
            }
            if params.get("generation").is_some_and(|v| v.as_u64().is_none()) {
                return Err(RpcError::invalid_params("generation must be a number"));
            }
            let generation = params.get("generation").and_then(Value::as_u64);
            let attempt_id = params.get("attempt_id").and_then(Value::as_str).unwrap_or(prompt_id);
            let budget = preparation_budget(params.get("deadline_ms"), crate::store::now_ms())?;
            let expires = tokio::time::Instant::now() + budget;
            let cancellation = conn.preparation_cancel(&s.id);
            let ended = conn.ended.subscribe();
            let workspace = params
                .get("workspace")
                .and_then(Value::as_str)
                .ok_or_else(|| RpcError::invalid_params("workspace is required"))?;
            let machine = params
                .get("machine")
                .and_then(Value::as_str)
                .ok_or_else(|| RpcError::invalid_params("machine is required"))?;
            let generation =
                generation.ok_or_else(|| RpcError::invalid_params("generation is required"))?;
            let authorization: crate::cloud_rewind::CloudTurnEnvelope = serde_json::from_value(
                params
                    .get("authorization")
                    .cloned()
                    .ok_or_else(|| RpcError::invalid_params("authorization is required"))?,
            )
            .map_err(|_| RpcError::invalid_params("authorization is malformed"))?;
            let origin = cmux_cloud_client::backend::platform_origin_env()
                .ok_or_else(|| RpcError::invalid_params("Cloud platform is not configured"))?;
            let preparation = async {
                crate::cloud_rewind::verify_preparation(
                    &origin,
                    workspace,
                    machine,
                    &s.id,
                    prompt_id,
                    generation,
                    attempt_id,
                    &authorization,
                )
                .await
                .map_err(|e| {
                    RpcError::new(-32000, format!("Cloud turn authorization refused: {e}"))
                })?;
                if *cancellation.borrow() || *conn.ended.borrow() {
                    return Err(RpcError::invalid_params("preparation was canceled"));
                }
                s.prepare_turn(prompt_id, generation, attempt_id, &conn.id)
                    .await
                    .map_err(|e| RpcError::invalid_params(e.to_string()))
            };
            let result =
                bounded_preparation(preparation, expires, ended, cancellation.clone()).await;
            let (turn_id, queued, accepted, generation, attempt_id) = match result {
                Ok(ready) => ready,
                Err(error) => {
                    // Also a cancel between ready and handoff.
                    s.abandon_prepared(prompt_id, generation, attempt_id, &conn.id);
                    return Err(error);
                }
            };
            if accepted {
                Ok(
                    json!({"session": s.id, "turn": turn_id, "generation": generation, "attempt_id": attempt_id, "accepted": {"prompt_id": prompt_id, "turn_id": turn_id, "queued": queued}}),
                )
            } else {
                Ok(
                    json!({"session": s.id, "turn": turn_id, "generation": generation, "attempt_id": attempt_id, "queued": queued}),
                )
            }
        }
        method::AGENT_SESSION_TURN_ABANDON => {
            let s = hub.resolve(session_key(&params)?)?;
            let prompt_id = params
                .get("prompt_id")
                .and_then(Value::as_str)
                .filter(|id| !id.is_empty())
                .ok_or_else(|| RpcError::invalid_params("prompt_id is required"))?;
            let generation = params
                .get("generation")
                .and_then(Value::as_u64)
                .ok_or_else(|| RpcError::invalid_params("generation is required"))?;
            let attempt_id = params
                .get("attempt_id")
                .and_then(Value::as_str)
                .ok_or_else(|| RpcError::invalid_params("attempt_id is required"))?;
            Ok(
                json!({"abandoned": s.abandon_prepared(prompt_id, generation, attempt_id, &conn.id)}),
            )
        }
        method::MUX_INBOX_SUBSCRIPTION_SET
        | method::MUX_INBOX_SUBSCRIPTION_REMOVE
        | method::MUX_INBOX_SUBSCRIPTIONS => {
            let s = hub.resolve(session_key(&params)?)?;
            // Only the person or the recipient's own agent manage its bindings. The app pane
            // (`person_asks`) is the person too ("Couldn't read the held messages", Leo 2026-11-22).
            let person = person_asks(conn) || (conn.origin == Origin::Local && !conn.agent_side());
            if !person && conn.caller() != Some(s.id.as_str()) {
                let other = RpcError::invalid_params(
                    "inbox_subscription.other_session: only the person or the chat's own agent manages its bindings",
                )
                .with_data(json!({"reason": "inbox_subscription.other_session"}));
                return Err(conn.refusal("managing another chat's inbox subscription", other));
            }
            // Load deferred and journaled records, as the inbox does.
            hub.session_log(&s).await;
            let thread = || {
                params
                    .get("threadId")
                    .and_then(Value::as_str)
                    .filter(|v| !v.is_empty())
                    .ok_or_else(|| RpcError::invalid_params("threadId is required"))
            };
            match m {
                method::MUX_INBOX_SUBSCRIPTION_SET => hub.set_inbox_subscription(&s, thread()?),
                method::MUX_INBOX_SUBSCRIPTION_REMOVE => {
                    hub.remove_inbox_subscription(&s, thread()?)
                }
                _ => hub.inbox_subscriptions(&s),
            }
        }
        method::MUX_INBOX_THREADS | method::MUX_INBOX_THREAD | method::MUX_INBOX_REPLY => {
            let s = hub.resolve(session_key(&params)?)?;
            // The person's, or the chat's own agent's: no other session reads or answers for it.
            // An old acpmux CLI or an agent's shell that declared no terminal is an agent's too
            // (`cli_caller.rs`).
            // The app's own pane (`person_asks`) is the person too: it never sends
            // `_acpmux/person_prove`, so a gate on `is_person` alone refused the pane's held
            // messages panel ("Couldn't read the held messages", Leo 2026-11-22).
            let person = person_asks(conn) || (conn.origin == Origin::Local && !conn.agent_side());
            if !person && conn.caller() != Some(s.id.as_str()) {
                let other = RpcError::invalid_params(
                    "inbox.other_session: only the person or the chat's own agent reads its inbox",
                )
                .with_data(json!({"reason": "inbox.other_session"}));
                return Err(conn.refusal("reading another chat's inbox", other));
            }
            // Read after the inbox's log load.
            hub.session_log(&s).await;
            let text_of = |k: &str| params.get(k).and_then(Value::as_str).filter(|v| !v.is_empty());
            let thread = || {
                text_of("threadId").ok_or_else(|| RpcError::invalid_params("threadId is required"))
            };
            match m {
                method::MUX_INBOX_THREADS if params.get("search").is_some() => {
                    let query = text_of("search")
                        .ok_or_else(|| RpcError::invalid_params("search needs text"))?;
                    let needle = crate::chats::search::Needle::parse(query)
                        .map_err(RpcError::invalid_params)?;
                    let before = params.get("before").and_then(Value::as_u64);
                    let hub = Arc::clone(hub);
                    tokio::task::spawn_blocking(move || hub.search_held_inbox(&s, &needle, before))
                        .await
                        .map_err(|e| RpcError::internal(format!("inbox search stopped: {e}")))?
                }
                method::MUX_INBOX_THREADS => {
                    // Off the worker, not queued on the blocking pool, which made
                    // `acpmux session inbox` 60 s+ (cosmic-gray, 2026-11-27).
                    let limit = params.get("limit").and_then(Value::as_u64).map(|n| n as usize);
                    let before = params.get("before").and_then(Value::as_u64);
                    Ok(crate::qos::off_worker(|| hub.inbox_threads_page(&s, limit, before)))
                }
                method::MUX_INBOX_THREAD => {
                    let mark = params.get("markRead").and_then(Value::as_bool).unwrap_or(false);
                    let thread = thread()?;
                    // Evicted held messages read from log (`inbox_surge.rs`), as above.
                    let limit = params.get("limit").and_then(Value::as_u64).map(|n| n as usize);
                    let mut reply =
                        crate::qos::off_worker(|| hub.inbox_thread_whole(&s, thread, mark))?;
                    // A page of the newest `limit` messages; `more` says the rest are there.
                    if let (Some(limit), Some(list)) =
                        (limit, reply.get_mut("messages").and_then(Value::as_array_mut))
                    {
                        let total = list.len();
                        list.truncate(limit.max(1));
                        if let Some(map) = reply.as_object_mut() {
                            map.insert("total".into(), json!(total));
                            map.insert("more".into(), json!(total > limit.max(1)));
                        }
                    }
                    Ok(reply)
                }
                _ => {
                    let text = text_of("text")
                        .ok_or_else(|| RpcError::invalid_params("text is required"))?;
                    hub.inbox_reply(&s, thread()?, text).await
                }
            }
        }
        method::MUX_SET_TURN_CAP => {
            let s = hub.resolve(session_key(&params)?)?;
            if let Some(value) = params.get("turnCapMs") {
                // Person only: no agent, unknown token, old CLI or no-terminal shell
                // lifts a cap (`cli_caller.rs`).
                if !conn.is_person() && (conn.origin != Origin::Local || conn.agent_side()) {
                    return Err(conn.person_only("changing a session's turn cap"));
                }
                let cap = match value {
                    Value::Null => None,
                    v => Some(v.as_u64().ok_or_else(|| {
                        RpcError::invalid_params("turnCapMs must be a whole number of ms or null")
                    })?),
                };
                hub.set_turn_cap_answered(&s, cap)?;
            }
            let meta = s.meta();
            Ok(json!({
                "sessionId": s.id,
                "turnCapMs": meta.turn_cap_ms,
                "effectiveTurnCapMs": crate::hub::turn_cap::turn_cap_ms(&meta),
            }))
        }
        method::MUX_ATTACH => {
            let s = hub.resolve(session_key(&params)?)?;
            // The machine's fill, to a client that asked for it (`fill.rs`, RFD 0139).
            super::fill::follow(
                conn,
                params.get("fill") == Some(&Value::Bool(true)),
                &s.id,
                &s.meta().cwd,
            );
            // Hidden unless the person's view, so no unseen turn reads (cmux#66105).
            let hidden = !view::shows_person(conn, params.get("visible"));
            // No stream for a hidden pane; not for peer links, which attach hidden.
            let quiet_hidden = params.get("quietHidden") == Some(&Value::Bool(true))
                && conn.origin != Origin::Peer;
            if params.get("hold") == Some(&Value::Bool(true)) {
                let filter = hold_attach_filter(&params)?;
                if attach_shows(conn, &params) {
                    hub.wake_for(&s, super::trust_gate::for_web(conn.origin, &params), "click");
                    if person_asks(conn) {
                        hub.release_session_hold_for_person(&s);
                    }
                }
                view::attach(
                    hub,
                    conn,
                    &s,
                    SubOpts {
                        event_stream: true,
                        filter,
                        hidden,
                        idle: !hidden && params.get("attending") == Some(&Value::Bool(false)),
                        remote: false,
                        remote_peer: None,
                        remote_presence: None,
                        rows: None,
                        omit_time_breakdown: omits_time_breakdown(&params),
                        quiet_hidden,
                        left_out: 0,
                        left_from: 0,
                        stream_sent: 0,
                    },
                );
                let detail = hub.session_detail(&s);
                let last = s.meta().last_seq;
                let presence = if view::a_link(conn) {
                    hub.presence.shared_snapshot(&s.id)
                } else {
                    hub.presence.snapshot(&s.id)
                };
                let reader = crate::author::author(&params).ok().flatten();
                let read_through = hub.read_through(&s, crate::hub::reader_of(reader.as_ref()));
                let mut reply = json!({
                    "session": detail,
                    "lastSeq": last,
                    "presence": presence,
                    "readThrough": read_through,
                    "hold": true,
                });
                time_breakdown_gate::apply(&mut reply, &params, conn);
                return Ok(reply);
            }
            // Settled view before any log wait (cmuxterm-hq#9655).
            let settled = settled_attach::saved(hub, &s, &params);
            let answered_settled = settled.as_ref().is_some_and(|(_, view)| view.is_some());
            // After a restart, logs load late (`hub/log_load.rs`), on-screen chats first (`qos.rs`).
            // `waitLogs:false` skips the wait, which blanked long chats for tens of seconds;
            // the default waits for exact queue/status.
            if !answered_settled && params.get("waitLogs").and_then(Value::as_bool) != Some(false) {
                if hidden {
                    hub.session_log(&s).await;
                } else {
                    hub.session_log_on_screen(&s).await;
                }
            }
            let filter = crate::hub::EventFilter::parse(params.get("kinds"))?;
            let event_stream = params.get("eventStream").and_then(Value::as_bool).unwrap_or(false);
            // Showing wakes it unless an earlier daemon hibernated it; CLI reads don't.
            if attach_shows(conn, &params) {
                hub.wake_for(&s, super::trust_gate::for_web(conn.origin, &params), "click");
                // The person opening it releases a hold.
                if person_asks(conn) {
                    hub.release_session_hold_for_person(&s);
                }
            }
            view::attach(
                hub,
                conn,
                &s,
                SubOpts {
                    event_stream,
                    filter: filter.clone(),
                    hidden,
                    idle: !hidden && params.get("attending") == Some(&Value::Bool(false)),
                    remote: false,
                    remote_peer: None,
                    remote_presence: None,
                    rows: None,
                    omit_time_breakdown: omits_time_breakdown(&params),
                    quiet_hidden,
                    left_out: 0,
                    left_from: 0,
                    stream_sent: 0,
                },
            );
            let settled_key = match settled {
                Some((_, Some(view))) => {
                    let key = view.key.clone();
                    if let Some(mut reply) =
                        crate::qos::off_worker(|| settled_attach::reply(hub, conn, &s, view))?
                    {
                        time_breakdown_gate::apply(&mut reply, &params, conn);
                        return Ok(reply);
                    }
                    Some(key)
                }
                Some((key, None)) => Some(key),
                None => None,
            };
            let after = params.get("afterSeq").and_then(Value::as_u64);
            let before = params.get("beforeSeq").and_then(Value::as_u64);
            let limit = params.get("limit").and_then(Value::as_u64).unwrap_or(2000) as usize;
            let max_bytes = Some(crate::hub::page_bytes(&params));
            let detail = hub.session_detail(&s);
            // afterSeq alone pages forward; else newest before beforeSeq.
            let newest = after.is_none() || before.is_some();
            // Read first: a page reaching the log's end then covers all records to it.
            let last = s.meta().last_seq;
            // Pages drop superseded output (`store/superseded.rs`) and cut oversized output
            // (`toolOutputMaxBytes`); live records stay whole.
            let page_filter = filter
                .omitting_superseded(params.get("maxBytes").is_some_and(|b| !b.is_null()))
                .cutting_tool_output(events::tool_output_max(&params));
            let read = || {
                hub.events_page(
                    &s.id,
                    after.unwrap_or(0),
                    before,
                    limit,
                    max_bytes,
                    newest,
                    &page_filter,
                )
            };
            // Disk reads off the workers, so a hello never waits (`qos::off_worker`).
            let (page, opener) = crate::qos::off_worker(|| {
                let page = if hidden { read() } else { crate::qos::on_screen(read) }?;
                let opener = turn_opener::turn_opener(hub, &s.id, &page);
                anyhow::Ok((page, opener))
            })
            .map_err(|e| RpcError::internal(e.to_string()))?;
            // The newest page (no or past-end beforeSeq) covers to the log's end; older or
            // partial forward pages cover to their last record.
            let through = if events::reads_to_end(after.is_some(), before, last, page.has_more) {
                last
            } else {
                events::newest_seq(&page.events)
            };
            hub.lane_report_events_read(conn.caller(), &s.id, &page.events);
            let events: Vec<Value> = events::values(&s.id, page.events);
            // Who has the chat open now (`hub/presence.rs`), this attachment included.
            let presence = if view::a_link(conn) {
                hub.presence.shared_snapshot(&s.id)
            } else {
                hub.presence.snapshot(&s.id)
            };
            // Seen cursor; attaching never moves it.
            let reader = crate::author::author(&params).ok().flatten();
            let read_through = hub.read_through(&s, crate::hub::reader_of(reader.as_ref()));
            let mut reply = json!({"session": detail, "events": events, "hasMore": page.has_more, "lastSeq": last, "pageThrough": through, "presence": presence, "turnOpener": opener, "readThrough": read_through});
            // None settled: say so, and write it.
            if let Some(key) = settled_key {
                reply["settled"] = Value::Null;
                hub.settle_view_for_open(&s, key);
            }
            time_breakdown_gate::apply(&mut reply, &params, conn);
            // Page and opener, up to 14 MiB each, may overflow one message.
            crate::hub::fit_reply(&mut reply);
            Ok(reply)
        }
        method::MUX_DETACH => {
            view::detach(hub, conn, &*hub.resolve(session_key(&params)?)?);
            Ok(json!({}))
        }
        method::MUX_VIEW => {
            let done = view::view(hub, conn, &params)?;
            // Showing wakes it (`wake_for`), for the person's own view, not a collaborator's.
            if params.get("visible").and_then(Value::as_bool) == Some(true)
                && crate::author::author(&params).ok().flatten().is_none()
                && let Ok(session) = hub.resolve(session_key(&params)?)
            {
                hub.wake_for(&session, super::trust_gate::for_web(conn.origin, &params), "click");
                if person_asks(conn) {
                    hub.release_session_hold_for_person(&session);
                }
            }
            Ok(done)
        }
        method::MUX_ROOMS => view::rooms(hub, conn, &params),
        method::MUX_FOLLOW => view::follow(hub, conn, &params),
        method::MUX_TYPING => {
            let done = view::typing(hub, conn, &params)?;
            // A person typing into a hibernated chat wakes its agent now (`hub/idle.rs`).
            if params.get("on").and_then(Value::as_bool) == Some(true)
                && let Ok(session) = hub.resolve(session_key(&params)?)
            {
                hub.wake_for(&session, super::trust_gate::for_web(conn.origin, &params), "typing");
            }
            Ok(done)
        }
        method::MUX_LIVE => {
            if view::a_link(conn) {
                return Err(crate::hub::presence::peer_unsupported());
            }
            match params.get("live") {
                None | Some(Value::Null) => {}
                Some(Value::Bool(live)) => {
                    hub.presence.set_live(*live);
                }
                Some(_) => return Err(RpcError::invalid_params("live must be a boolean")),
            }
            Ok(json!({"live": hub.presence.is_live()}))
        }
        method::MUX_LIVE_LIST => {
            if view::a_link(conn) {
                return Err(crate::hub::presence::peer_unsupported());
            }
            let people = serde_json::to_value(hub.presence.live_list()).unwrap_or_default();
            Ok(json!({"live": hub.presence.is_live(), "people": people}))
        }
        method::MUX_HERE_BEAT => {
            if view::a_link(conn) {
                return Err(crate::hub::presence::peer_unsupported());
            }
            Ok(serde_json::to_value(hub.here_beat(&params)?).unwrap_or_default())
        }
        method::MUX_HERE => {
            if view::a_link(conn) {
                return Err(crate::hub::presence::peer_unsupported());
            }
            Ok(serde_json::to_value(hub.here_now(&params)?).unwrap_or_default())
        }
        method::MUX_SYNC_PULL => {
            Ok(serde_json::to_value(hub.sync_pull(&params)?).unwrap_or_default())
        }
        method::MUX_SYNC_PUSH => {
            // Links rename via `mesh_read.rs`; only the own peer daemon pushes edits.
            if view::a_link(conn) && !(conn.origin == Origin::Peer && conn.auth.peer_daemon()) {
                return Err(crate::hub::presence::peer_unsupported());
            }
            Ok(serde_json::to_value(hub.sync_push(&params).await?).unwrap_or_default())
        }
        method::MUX_MARK_UNREAD => {
            let done = view::mark_unread(hub, &params)?;
            synced_mark(hub, &params, false);
            Ok(done)
        }
        method::MUX_MARK_READ => {
            let done = view::mark_read(hub, &params)?;
            synced_mark(hub, &params, true);
            Ok(done)
        }
        method::MUX_SEEN => view::seen(hub, &params),
        method::MUX_PIN => {
            let p: crate::protocol::events::PinParams = serde_json::from_value(params.clone())
                .map_err(|e| RpcError::invalid_params(format!("_acpmux/pin: {e}")))?;
            let s = hub.resolve(&p.session_id)?;
            hub.set_pinned(&s, p.pinned)?;
            Ok(hub.session_summary(&s))
        }
        method::MUX_APP_REPLY => super::app_reply::check(hub, conn, &params),
        method::MUX_HARNESS_INVENTORY_WATCH => super::inventory_watch::handle(hub, conn, &params),
        // A lending Mac counts once queued.
        super::controls::METHOD => super::controls::handle(hub, conn, &params),
        method::MUX_WATCH => super::list_reply::watch(hub, conn, &params).await,
        method::MUX_EVENTS | method::MUX_ATTACHMENT => {
            // A re-read means lost stream: next chunk goes whole (`chunk_deltas.rs`).
            if m == method::MUX_EVENTS
                && conn.chunk_deltas.enabled()
                && let Ok(key) = session_key(&params)
                && let Ok(s) = hub.resolve(key)
            {
                conn.chunk_deltas.forget(&s.id);
            }
            // Disk read: off the workers.
            crate::qos::off_worker(|| events::handle(hub, m, &params, conn.caller()))
        }
        // A read, for whoever may read the log, as `_acpmux/attachment`.
        method::MUX_TURN_SHOTS => {
            let s = hub.resolve(session_key(&params)?)?;
            let turn = str_param(&params, "turnId")
                .ok_or_else(|| RpcError::invalid_params("turnId is required"))?;
            Ok(crate::hub::turn_shots::turn_shots(&s.id, turn).await)
        }
        // A read; `look` captures the page now.
        method::MUX_TURN_FRAMES => {
            // `cmux live` build frame: in the loop's chat and chats that used its tree (or tree only).
            if let Some(source) = str_param(&params, "built") {
                if conn.origin != Origin::Local {
                    return Err(RpcError::new(-32003, "a build frame requires the local socket"));
                }
                let tree = str_param(&params, "tree").map(std::path::Path::new);
                let s = match str_param(&params, "sessionId").filter(|k| !k.is_empty()) {
                    Some(key) => Some(hub.resolve(key)?),
                    None if tree.is_some() => None,
                    None => Some(hub.resolve(session_key(&params)?)?),
                };
                let id = s.as_ref().map(|s| s.id.as_str());
                return Ok(crate::hub::turn_frames::built(id, source, tree));
            }
            let s = hub.resolve(session_key(&params)?)?;
            if params.get("look").and_then(Value::as_bool) == Some(true) {
                return Ok(crate::hub::turn_frames::look(&s.id).await);
            }
            Ok(crate::hub::turn_frames::turn_frames(&s.id, &params).await)
        }
        // Wrap-up card click (`customize_run.rs`): allowlisted argv, no shell. Person only: proven,
        // or this host's pane with a gesture ticket (`gesture_rules`, policy.json).
        method::MUX_CUSTOMIZE_RUN => {
            if !person_asks(conn) {
                return Err(conn.person_only("running cmux customize"));
            }
            crate::customize_run::run(&params).await.map_err(RpcError::invalid_params)
        }
        // `acpmux last` pages, or reply slot.
        method::MUX_LAST | method::MUX_LAST_REPLIES => last::handle(hub, m, &params, conn.caller()),
        // A read, like `_acpmux/events`.
        method::MUX_QUEUE_TEXT => Box::pin(queue_text(hub, &params)).await,
        method::MUX_ROWS => Box::pin(rows(hub, conn, &params)).await,
        method::MUX_MAIL_SEND
        | method::MUX_MAIL_READ
        | method::MUX_MAIL_WAIT
        | method::MUX_MAIL_ACK => mailbox::handle(hub, conn, m, &params).await,
        method::MUX_TEAM_SEND
        | method::MUX_TEAM_INBOX
        | method::MUX_TEAM_READ
        | method::MUX_TEAM_ACK
        | method::MUX_TEAM_LISTEN
        | method::MUX_TEAM_NAVIGATOR
        | method::MUX_TEAM_PICK
        | method::MUX_TEAM_SESSION_INFO
        | method::MUX_TEAM_CUSTOMIZATION
        | method::MUX_TEAM_CUSTOMIZE
        | method::MUX_TEAM_HANDOFF => super::team::handle(hub, conn, m, &params).await,
        method::MUX_REGISTER => {
            // Local pid from accept: registers its own session, never a named one.
            let pid = match (conn.origin, conn.socket_peer) {
                (super::Origin::Local, crate::sender_harness::SocketPeer::Pid(pid)) => pid,
                _ => {
                    return Err(RpcError::invalid_params(
                        "register is taken only from this machine's unix socket",
                    )
                    .with_data(json!({"reason": "register.origin_refused"})));
                }
            };
            let req = crate::hub::register::RegisterRequest::from_params(&params)?;
            hub.register_caller(pid, req).await
        }
        method::MUX_INBOX_RELAY => {
            // As register: the session served is the one the kernel's pid runs under.
            let pid = match (conn.origin, conn.socket_peer) {
                (super::Origin::Local, crate::sender_harness::SocketPeer::Pid(pid)) => pid,
                _ => {
                    return Err(RpcError::invalid_params(
                        "an inbox relay is taken only from this machine's unix socket",
                    )
                    .with_data(json!({"reason": "inbox_relay.origin_refused"})));
                }
            };
            let home = hub.harness_homes().claude;
            crate::claude_inbox_relay::poll(pid, home, &params, conn.ended.subscribe()).await
        }
        method::MUX_SUCCEED => {
            let s = hub.resolve(session_key(&params)?)?;
            let names: Vec<String> = params
                .get("names")
                .and_then(Value::as_array)
                .map(|a| a.iter().filter_map(Value::as_str).map(str::to_owned).collect())
                .unwrap_or_default();
            hub.succeed(&s, &names)
        }
        method::MUX_ROLE => {
            let op = params.get("op").and_then(Value::as_str).unwrap_or("ls");
            if op == "ls" {
                return Ok(hub.roles_list());
            }
            let s = hub.resolve(session_key(&params)?)?;
            let address = params.get("address").and_then(Value::as_str).unwrap_or_default();
            match op {
                "claim" => hub.claim_role(&s, address),
                "release" => hub.release_role(&s, address),
                other => Err(RpcError::invalid_params(format!(
                    "op {other:?}: give claim, release or ls"
                ))),
            }
        }
        // An `opId` runs it once, as `_acpmux/archive` (`hub/op_once.rs`).
        method::MUX_RENAME => hub.op_once.run(m, &params, || rename(hub, &params)).await,
        method::MUX_KEEP => {
            let id = str_param(&params, "sessionId")
                .ok_or_else(|| RpcError::invalid_params("sessionId is required"))?;
            super::ephemeral::keep(conn, id)?;
            Ok(json!({"sessionId": id, "ephemeral": false}))
        }
        method::MUX_KILL => {
            // Cancel an in-flight fork by its token.
            if params.get("cancelFork").and_then(Value::as_bool) == Some(true)
                && let Some(token) = params.get("cancelToken").and_then(Value::as_str)
            {
                return Ok(json!({"cancelled": hub.cancel_pending_fork(token).await?}));
            }
            let s = hub.resolve(session_key(&params)?)?;
            // A cancelled, unused Fork Conversation.
            if params.get("cancelFork").and_then(Value::as_bool) == Some(true) {
                heap(|| hub.cancel_fork(&s)).await?;
                return Ok(json!({"sessionId": s.id, "purged": true}));
            }
            let purge = params.get("purge").and_then(Value::as_bool).unwrap_or(false);
            // `ifIdle`, checked under turn lock.
            let condition = crate::hub::stop_if_idle::StopCondition::from_params(&params)?;
            // Who asked and why: recorded, never refused.
            let why = crate::close_why::CloseWhy::from_params(conn.close_actor(&s.id), &params);
            // Grace delete keeps it 7 days, restorable; else gone now.
            if purge && crate::hub::soft_delete::asks_grace(&params) {
                return heap(|| hub.soft_delete(&s, condition, why)).await;
            }
            heap(|| hub.stop_why(&s, purge, condition, why)).await?;
            Ok(json!({"sessionId": s.id, "purged": purge}))
        }
        // Hibernate if idle, or wake now.
        method::MUX_PAUSE => {
            let s = hub.resolve(session_key(&params)?)?;
            heap(|| hub.pause(&s)).await
        }
        method::MUX_WAKE => {
            let s = hub.resolve(session_key(&params)?)?;
            heap(|| hub.wake(&s)).await
        }
        // Chat hold on/off; fleet hold get/set.
        method::MUX_SESSION_HOLD => {
            let s = hub.resolve(session_key(&params)?)?;
            let held = params.get("held").and_then(Value::as_bool).unwrap_or(true);
            heap(|| hub.set_session_hold(&s, held)).await
        }
        method::MUX_FLEET_HOLD => hub.set_fleet_hold(&params),
        method::MUX_WATCH_TAKE_OVER => super::chats::watch_take_over(hub, &params).await,
        method::MUX_RELEASE_TO_WATCH => {
            super::chats::release_to_watch(hub, &params, conn.origin, conn.socket_peer).await
        }
        method::MUX_QUEUE_EDIT => {
            let s = hub.resolve(session_key(&params)?)?;
            // The queue a restart rebuilds from the logs.
            hub.session_log(&s).await;
            let control = super::remote_guard::control_of(conn.origin, conn.auth, &params);
            // Masked to peers: move, never rewrite, a secret.
            if super::peer_text::masks(conn.origin)
                && str_param(&params, "op") == Some("update")
                && hub.queued_holds_secret(&s, str_param(&params, "promptId").unwrap_or_default())
            {
                return Err(RpcError::invalid_params(
                    "this queued prompt holds a masked secret: edit it on the machine that runs the session",
                ));
            }
            let device = super::remote_guard::sending_device(conn, &params);
            let gated = super::trust_gate::gated(conn.origin, &params);
            hub.queue_edit(&s, &params, control, gated, device.as_deref()).await
        }
        m if queued::handles(m) => queued::handle(hub, conn, m, &params).await,
        method::MUX_SEND_HOP => heap(|| super::send_hop::serve(hub, conn, &params)).await,
        method::MUX_SEND_QUEUE | method::MUX_SEND_STATUS => {
            heap(|| super::outbox::handle(hub, conn, m, &params)).await
        }
        method::MUX_SESSION_AUTH => heap(|| super::session_auth::handle(hub, conn, params)).await,
        method::MUX_PROMPT_WITHDRAW
        | method::MUX_AGENT_PAIR_RESUME
        | method::MUX_AGENT_HOLD
        | method::MUX_RETRY
        | method::MUX_INBOX_DIGEST => super::agent_messages::handle(hub, conn, m, &params).await,
        method::MUX_PERMISSION_GROUPS => {
            let s = hub.resolve(session_key(&params)?)?;
            let mut list = hub.permission_groups(&s, &params)?;
            // Only the person allows; others get no Allow but may use a Mac's signed
            // `macAllowOnce`, forwarded by peers too (`peer_forward.rs`).
            if !conn.is_person() {
                list["allowRefused"] = json!(crate::hub::person::REASON);
                list["macAllowOnce"] = json!(true);
            }
            Ok(list)
        }
        method::MUX_PERMISSION_GROUP_RESPOND => {
            let s = hub.resolve(session_key(&params)?)?;
            let control = super::remote_guard::control_of(conn.origin, conn.auth, &params);
            let device = super::remote_guard::sending_device(conn, &params);
            hub.respond_permission_group(&s, params, control, conn.is_person(), device.as_deref())
                .await
        }
        method::MUX_PERMISSION_CHAT_REVOKE => {
            let s = hub.resolve(session_key(&params)?)?;
            Ok(hub.revoke_permission_chat(&s))
        }
        method::MUX_PERMISSION_RESPOND => {
            let s = hub.resolve(session_key(&params)?)?;
            let pid = str_param(&params, "permissionId")
                .ok_or_else(|| RpcError::invalid_params("permissionId is required"))?;
            let option = str_param(&params, "optionId").map(str::to_owned);
            let answers = params.get("answers").cloned();
            let annotations = params.get("annotations").filter(|v| !v.is_null()).cloned();
            let answered_by = crate::hub::person::answered_by(&params)?;
            let control = super::remote_guard::control_of(conn.origin, conn.auth, &params);
            // `hub/person.rs`: a non-person allow needs a decision proof; the answer spends it.
            let mut answerer = crate::hub::person::Answerer::of(conn.is_person(), &params);
            // Non-owner's label only (`author.rs`).
            let author = crate::author::author(&params)?;
            answerer.author = author.as_ref();
            // One-tap choice (`hub/ask_choices.rs`) maps to an answer; a non-string
            // is refused, never read as a cancel.
            if let Some(choice) = params.get("choiceId").filter(|v| !v.is_null()) {
                let choice = choice
                    .as_str()
                    .ok_or_else(|| RpcError::invalid_params("choiceId must be a string"))?;
                let answered = answers.as_ref().is_some_and(|a| !a.is_null());
                if option.is_some() || answered || annotations.is_some() {
                    return Err(RpcError::invalid_params(
                        "choiceId goes alone: no optionId, answers or annotations beside it",
                    ));
                }
                hub.respond_choice(&s, pid, choice, answered_by, answerer, control).await?;
                return Ok(json!({}));
            }
            // `fork_risky.rs`: only a person may name the fork checkpoint.
            let checkpoint = match params.get("forkCheckpoint").filter(|v| !v.is_null()) {
                Some(carried) => {
                    if !conn.is_person() {
                        return Err(RpcError::invalid_params(crate::hub::person::REASON));
                    }
                    Some(hub.fork_checkpoint(&s, pid, option.as_deref(), carried)?)
                }
                None => None,
            };
            // The paired machine that answers, for D13 (`Hub::local_claude_refusal`).
            let device = super::remote_guard::sending_device(conn, &params);
            answerer.device = device.as_deref();
            hub.respond_permission_annotated(
                &s,
                pid,
                option,
                answers,
                annotations,
                answered_by,
                answerer,
                control,
            )
            .await?;
            Ok(checkpoint.map_or_else(|| json!({}), |c| json!({"forkCheckpoint": c})))
        }
        method::MUX_SET_POLICY => {
            // The chat a proved raise was checked for (`hub/person/policy_grant.rs`).
            let s = resolved_session(hub, resolved.as_ref(), &params)?;
            let policy: PermissionPolicy = str_param(&params, "policy")
                .ok_or_else(|| RpcError::invalid_params("policy is required"))?
                .parse()
                .map_err(RpcError::invalid_params)?;
            refuse_full_access_policy(hub, Some(policy))?;
            crate::hub::restricted::refuse_widening(&s.meta(), policy)?;
            heap(|| hub.set_policy_unless_moving(&s, policy)).await?;
            Ok(hub.session_summary(&s))
        }
        method::MUX_EXPORT => {
            let s = hub.resolve(session_key(&params)?)?;
            let dest = str_param(&params, "dest")
                .map(PathBuf::from)
                .unwrap_or_else(|| crate::config::home().join("bundles"));
            let path = hub.export(&s, &dest).map_err(|e| RpcError::internal(e.to_string()))?;
            Ok(json!({"path": path}))
        }
        method::MUX_IMPORT => {
            let path = str_param(&params, "path")
                .map(PathBuf::from)
                .ok_or_else(|| RpcError::invalid_params("path is required"))?;
            let name = str_param(&params, "name").map(str::to_owned);
            let s = heap(|| hub.import(&path, name)).await?;
            attach(hub, conn, &s.id);
            Ok(hub.session_summary(&s))
        }
        // Chat uploads (peers': `peer_forward.rs`).
        method::MUX_FILE_PUT => crate::hub::file_uploads::handle(hub, params).await,
        method::MUX_FILE_PUT_BEGIN => crate::hub::file_uploads::handle_begin(hub, params).await,
        method::MUX_FILE_PUT_CHUNK => crate::hub::file_uploads::handle_chunk(hub, params).await,
        method::MUX_FILE_PUT_FINISH => crate::hub::file_uploads::handle_finish(hub, params).await,
        method::MUX_FILE_PUT_CANCEL => crate::hub::file_uploads::handle_cancel(hub, params).await,
        method::MUX_FILE_PUT_STATUS => crate::hub::file_uploads::handle_status(hub, params).await,
        method::MUX_UPLOADS_KEEP => crate::hub::file_uploads::handle_keep(hub, params).await,
        // Every Claude workflow of this daemon's chats.
        method::MUX_WORKFLOWS => crate::hub::workflow_index::handle(hub, &params),
        // A chat's media, from this connection's handles; a peer's chat went there.
        method::MUX_MEDIA_OPEN | method::MUX_MEDIA_RANGE => {
            crate::hub::media_read::handle(hub, &conn.media, m, &params).await
        }
        // A chat's subagents, running and lately ended, from its subagent tree.
        method::MUX_SUBAGENT_LIST => crate::hub::subagent_list::handle(hub, &params),
        // A subagent's transcript, read from the files Claude Code writes for the chat.
        method::MUX_SUBAGENT_TRANSCRIPT => {
            heap(|| crate::hub::subagent_transcript::handle(hub, &params)).await
        }
        // Turns from the Claude Code transcript.
        method::MUX_NATIVE_HISTORY => crate::hub::native_history::handle(hub, &params).await,
        method::MUX_SHUTDOWN => {
            tracing::debug!(target: crate::daemon::HANDOFF_TIMING, "handoff timing: handler");
            // Ends VM-boundary runs too: owner only.
            let control = super::remote_guard::control_of(conn.origin, conn.auth, &params);
            if !crate::hub::vm_boundary::owner(conn.auth, control, &params)
                && hub.any_at_vm_boundary()
            {
                return Err(RpcError::new(
                    -32000,
                    "a chat here runs without the sandbox on its owner's own VM; only the owner's own devices stop this daemon",
                )
                .with_data(json!({"reason": "remote.unsandboxed_agent"})));
            }
            // A test runner or `_work`/temp-folder client never stops the person's daemon;
            // only the daemon's env can allow it.
            let allow = crate::daemon::exe_path::allowed_by_env();
            if let Some(why) =
                crate::daemon::exe_path::peer_shutdown_refusal(conn.peer.as_ref(), allow)
            {
                tracing::warn!("{why}");
                return Err(RpcError::new(-32000, why)
                    .with_data(json!({"reason": "shutdown.refused_client"})));
            }
            // `swapIfReplaced`: swap to the installed build make-before-break, serving on
            // until the new one takes the home. A stop left chats daemonless (2026-11-22 23:44Z);
            // old daemons just stop.
            #[cfg(any(target_os = "linux", target_os = "macos"))]
            if params.get("swapIfReplaced").and_then(Value::as_bool) == Some(true)
                && let Some(why) = crate::daemon::exe_swap::request_swap()
            {
                tracing::warn!(
                    reason = %shutdown_reason(&params),
                    "a client asked this daemon to stop; {why}: swapping make-before-break instead of stopping"
                );
                return Ok(json!({"swapping": true, "why": why}));
            }
            // Log who and why: an app update vs a script's stop. `reason`
            // (`shutdown_reason`) feeds the daily count of app stops.
            tracing::warn!(
                client = conn
                    .peer
                    .as_ref()
                    .and_then(cmux_link::app_caller::executable_path)
                    .map_or_else(|| "unknown".to_owned(), |exe| exe.display().to_string()),
                origin = ?conn.origin,
                reason = %shutdown_reason(&params),
                "a client asked this daemon to stop"
            );
            // Restart: exec in place (`daemon/handoff.rs`); a failed precheck
            // answers and the daemon serves on.
            let restart = params.get("restart").and_then(Value::as_bool) == Some(true);
            let handoff = if restart {
                tracing::debug!(target: crate::daemon::HANDOFF_TIMING, "handoff timing: prepare");
                // Build off this frame too: direct boxing leaves a large stack temporary.
                let reason = shutdown_reason(&params);
                heap(|| crate::daemon::prepare_handoff(&reason)).await
            } else {
                None
            };
            if let Some(Err(why)) = &handoff {
                tracing::warn!("restart refused, the daemon serves on: {why}");
                return Err(RpcError::new(
                    -32000,
                    format!(
                        "the restart did not start: the installed build failed its check: {why}"
                    ),
                )
                .with_data(json!({"reason": "restart.handoff_check_failed"})));
            }
            let checked = handoff.is_some();
            // Take-over listener ask (`daemon/listener_handover.rs`), unix socket only,
            // pre-stop; a failure just means it binds.
            #[cfg(unix)]
            let handed: Vec<&'static str> = match (
                params.get(crate::daemon::listener_handover::PARAM).and_then(Value::as_str),
                conn.origin,
                conn.socket_peer,
            ) {
                (Some(side), Origin::Local, crate::sender_harness::SocketPeer::Pid(asker)) => {
                    let side = std::path::PathBuf::from(side);
                    let home = crate::config::home();
                    let conns = params
                        .get(crate::daemon::listener_handover::PARAM_CONNS)
                        .and_then(Value::as_bool)
                        == Some(true);
                    match tokio::task::spawn_blocking(move || {
                        crate::daemon::listener_handover::hand(&home, &side, asker, conns)
                    })
                    .await
                    {
                        Ok(Ok(kinds)) => {
                            tracing::info!(
                                asker,
                                ?kinds,
                                "handed the listeners to the take-over start"
                            );
                            kinds
                        }
                        Ok(Err(why)) => {
                            tracing::warn!(asker, "listener handover refused: {why}");
                            Vec::new()
                        }
                        Err(e) => {
                            tracing::warn!("listener handover task: {e}");
                            Vec::new()
                        }
                    }
                }
                _ => Vec::new(),
            };
            #[cfg(not(unix))]
            let handed: Vec<&'static str> = Vec::new();
            crate::daemon::supervision::stopping(crate::daemon::supervision::shutdown_cause(
                &shutdown_reason(&params),
                restart,
            ));
            // `endAgents` (Quit Everything) ends hosted agents, else they stay;
            // `keepSessions` (Home Chief) spares those.
            let end_agents = params.get("endAgents").and_then(Value::as_bool) == Some(true);
            let keep: std::collections::HashSet<String> = params
                .get("keepSessions")
                .and_then(Value::as_array)
                .into_iter()
                .flatten()
                .filter_map(Value::as_str)
                .map(str::to_owned)
                .collect();
            if end_agents {
                hub.end_agents_at_shutdown(keep.clone())?;
            }
            if restart {
                hub.restart_requested.store(true, std::sync::atomic::Ordering::SeqCst);
            }
            hub.stop_idle_reaper();
            // No await before the stop: a failed request arms nothing. Listeners
            // handed off mean no exec in place.
            let handoff = checked && handed.is_empty() && crate::daemon::commit_handoff();
            hub.shutdown.notify_waiters();
            hub.shutdown.notify_one();
            let kept = if end_agents {
                keep.iter().filter(|id| hub.resolve(id).is_ok()).count()
            } else {
                0
            };
            // Exec: same pid, higher `handoffs` (`cli/shutdown.rs`).
            if handoff {
                Ok(json!({
                    "endAgents": end_agents,
                    "keptSessions": kept,
                    "handoff": true,
                    "handoffs": crate::daemon::handoffs(),
                    "listenersHanded": handed,
                }))
            } else {
                Ok(json!({
                    "endAgents": end_agents,
                    "keptSessions": kept,
                    "listenersHanded": handed,
                }))
            }
        }
        method::MUX_HANDOFF_PREPARE => {
            heap(|| hub.handoff_prepare(&params, conn.origin.web_class())).await
        }
        method::MUX_HANDOFF_GET => hub.handoff_get(&params),
        method::MUX_HANDOFF_DRAFT => hub.handoff_draft(&params).await,
        method::MUX_HANDOFF_START => {
            let control = super::remote_guard::control_of(conn.origin, conn.auth, &params);
            // Its first prompt is the person's only by the same proof as a prompt's.
            let sender = (!person_admitted(conn, &params))
                .then(|| crate::prompt_provenance::HandoffSender { transport: transport_of(conn) });
            hub.handoff_start(&params, control, sender).await
        }
        method::MUX_HANDOFF_DISCARD => heap(|| hub.handoff_discard(&params)).await,
        // Person's move wait handoff, any origin.
        method::MUX_BG_REARM => super::bg_rearm::handle(hub, conn, &params).await,
        // Other session methods go to the agent; may spawn or read (`remote_guard.rs`).
        other => {
            // A method with its own file (`methods/mod.rs`) before the harness gets it.
            if let Some(reply) = heap(|| super::methods::dispatch(hub, conn, other, &params)).await
            {
                return reply;
            }
            let key = session_key(&params).map_err(|_| match other {
                method::MUX_SUBAGENT_STOP | method::MUX_STEER_WITHDRAW | method::MUX_STEP_NOW => {
                    RpcError::invalid_params("sessionId is required")
                }
                _ => RpcError::method_not_found(other),
            })?;
            if !super::remote_guard::forwards(conn.origin, other) {
                return Err(RpcError::invalid_params(format!(
                    "{other} is passed to the harness only from the local unix socket"
                )));
            }
            let s = hub.resolve(key)?;
            crate::hub::person::harness_forward_check(conn.is_person(), other)?;
            heap(|| hub.forward(&s, other, params)).await
        }
    }
}

/// MDM `sessions.allowFullAccess` off: refuse approve-all (`approve-all`, `yolo`)
/// (`full_access_off`); a stored one runs as `ask` (`Hub::policy_for`).
fn refuse_full_access_policy(hub: &Hub, policy: Option<PermissionPolicy>) -> Result<(), RpcError> {
    if policy.is_some_and(crate::hub::full_access_bound::policy_is_full_access)
        && !hub.approve_all_allowed()
    {
        return Err(crate::hub::start_mode::full_access_off());
    }
    Ok(())
}

#[cfg(test)]
mod dispatch_policy_tests;

#[cfg(test)]
mod admission_force_tests;

/// `rows/serve.rs`, off-thread (first read folds the log). `follow`
/// needs attach; changes go as `_acpmux/rows_patch`.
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

/// `hub/queue_text.rs`; boxed out of `dispatch_request`'s future.
async fn queue_text(hub: &Arc<Hub>, params: &Value) -> Result<Value, RpcError> {
    let s = hub.resolve(session_key(params)?)?;
    // The queue a restart rebuilds from the log.
    hub.session_log(&s).await;
    let prompt_id = str_param(params, "promptId")
        .ok_or_else(|| RpcError::invalid_params("promptId is required"))?;
    hub.queued_text(&s, prompt_id)
}

/// Display-only provenance (`prompt_provenance::FROM_SESSION_ID`): proven session,
/// else peer's proven caller, else local relay (`prompt_provenance::FROM_RELAY`);
/// client claims dropped, person's prompts untouched.
/// How a prompt reached us (`prompt_provenance::TRANSPORT`).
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

/// Claims only (`prompt_provenance::CLAIMED`); old CLI (`cli_caller.rs`) proves none.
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
    // Proven session, else desktop bridge's (`hub/desktop_bridge.rs`).
    let bridged = crate::hub::desktop_bridge::bridged_sender(params);
    let caller = conn.caller().or(bridged);
    let bound = match caller {
        Some(caller) if !conn.is_person() && caller != to => hub
            .resolve(caller)
            .ok()
            .map(|from| crate::prompt_provenance::BoundSender::of_session(&from.id, &from.meta())),
        _ if conn.origin == super::Origin::Peer => crate::prompt_provenance::peer_sender(params),
        // A local relay (lane-gh `acpmux send`): its word on the source.
        None if conn.origin == super::Origin::Local => {
            crate::prompt_provenance::relay_sender(params)
        }
        _ => None,
    };
    let caller_bound = caller.is_some_and(|caller| !conn.is_person() && caller != to)
        && bound.as_ref().is_some_and(|b| b.session_id.is_some());
    let mut provenance = crate::prompt_provenance::stamp_sender(provenance, bound.as_ref());
    // A caller token proved the sender, whatever name it gave.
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

/// Timeout: leave uploads for the retry.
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

/// Bounds the wait; leaves no task or timer.
async fn bounded_preparation<T>(
    preparation: impl std::future::Future<Output = Result<T, RpcError>>,
    expires: tokio::time::Instant,
    mut ended: tokio::sync::watch::Receiver<bool>,
    mut cancellation: tokio::sync::watch::Receiver<bool>,
) -> Result<T, RpcError> {
    let stopped = || RpcError::invalid_params("preparation was canceled or disconnected");
    if *ended.borrow() || *cancellation.borrow() {
        return Err(stopped());
    }
    let result = tokio::select! {
        biased;
        _ = ended.changed() => Err(stopped()),
        _ = cancellation.changed() => Err(stopped()),
        _ = tokio::time::sleep_until(expires) => Err(RpcError::invalid_params("prepare deadline has expired")),
        result = preparation => result,
    };
    if *ended.borrow() || *cancellation.borrow() {
        return Err(stopped());
    }
    result
}

#[cfg(test)]
mod cloud_preparation_tests {
    use super::*;
    use std::sync::atomic::{AtomicBool, Ordering};
    use std::time::Duration;

    #[test]
    fn cloud_prepare_deadline_is_defaulted_bounded_and_strictly_typed() {
        assert_eq!(preparation_budget(None, 1000).unwrap(), Duration::from_secs(120));
        assert_eq!(
            preparation_budget(Some(&json!(601000)), 1000).unwrap(),
            Duration::from_secs(600)
        );
        for invalid in
            [json!(1000), json!(999), json!(601001), json!(null), json!("2000"), json!(-1)]
        {
            assert!(preparation_budget(Some(&invalid), 1000).is_err(), "{invalid}");
        }
    }

    struct Dropped(Arc<AtomicBool>);
    impl Drop for Dropped {
        fn drop(&mut self) {
            self.0.store(true, Ordering::SeqCst);
        }
    }

    #[tokio::test(start_paused = true)]
    async fn cloud_prepare_timeout_drops_waiter_without_a_background_task() {
        let (ended, receiver) = tokio::sync::watch::channel(false);
        let (cancel_sender, cancel) = tokio::sync::watch::channel(false);
        let dropped = Arc::new(AtomicBool::new(false));
        let guard = Dropped(dropped.clone());
        let wait = async move {
            let _guard = guard;
            std::future::pending::<Result<(), RpcError>>().await
        };
        assert!(
            bounded_preparation(
                wait,
                tokio::time::Instant::now() + Duration::from_secs(1),
                receiver,
                cancel.clone()
            )
            .await
            .is_err()
        );
        assert!(dropped.load(Ordering::SeqCst));
        drop((ended, cancel_sender));
    }

    #[tokio::test]
    async fn cloud_prepare_disconnect_and_cancel_drop_inflight_verification_or_wait() {
        for disconnect in [false, true] {
            let (ended, receiver) = tokio::sync::watch::channel(false);
            let (cancel_sender, cancel) = tokio::sync::watch::channel(false);
            let dropped = Arc::new(AtomicBool::new(false));
            let guard = Dropped(dropped.clone());
            let wait = async move {
                let _guard = guard;
                std::future::pending::<Result<(), RpcError>>().await
            };
            let mut ready = Box::pin(bounded_preparation(
                wait,
                tokio::time::Instant::now() + Duration::from_secs(120),
                receiver,
                cancel.clone(),
            ));
            assert!(futures::poll!(&mut ready).is_pending());
            if disconnect {
                ended.send_replace(true);
            } else {
                cancel_sender.send_replace(true);
            }
            assert!(ready.await.is_err());
            assert!(dropped.load(Ordering::SeqCst));
        }
    }

    #[tokio::test(start_paused = true)]
    async fn cloud_prepare_ready_response_has_no_remaining_deadline_timer() {
        let (ended, receiver) = tokio::sync::watch::channel(false);
        let (cancel_sender, cancel) = tokio::sync::watch::channel(false);
        let ready = bounded_preparation(
            async { Ok("reserved") },
            tokio::time::Instant::now() + Duration::from_secs(1),
            receiver,
            cancel.clone(),
        )
        .await
        .unwrap();
        tokio::time::advance(Duration::from_secs(600)).await;
        assert_eq!(ready, "reserved");
        assert!(!*cancel.borrow());
        drop((ended, cancel_sender));
    }

    #[tokio::test]
    async fn cloud_prepare_rechecks_disconnect_after_ready_result() {
        let (ended, receiver) = tokio::sync::watch::channel(false);
        let (cancel_sender, cancel) = tokio::sync::watch::channel(false);
        let wait = async {
            ended.send_replace(true);
            Ok("ready but disconnected")
        };
        assert!(
            bounded_preparation(
                wait,
                tokio::time::Instant::now() + Duration::from_secs(1),
                receiver,
                cancel.clone()
            )
            .await
            .is_err()
        );
        drop(cancel_sender);
    }
}

/// `hub/credentials.rs`: never an agent's conn; exact session id.
async fn agent_credentials_update(
    hub: &Arc<Hub>,
    conn: &Arc<Conn>,
    params: &Value,
) -> Result<Value, RpcError> {
    crate::agent_credentials::admit(conn.origin == Origin::Local, conn.caller())?;
    if let Some(bindings) = params.get("withdrawBindings") {
        let invalid =
            || RpcError::invalid_params("withdrawBindings takes scoped connection bindings only");
        if !params.as_object().is_some_and(|params| params.len() == 1) {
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

/// Keeps the peer's `data` (`peer_unreachable`: unsent, retryable); link
/// already waited (`Peer::await_reconnect`).
pub(super) fn forward_failed(what: String, e: RpcError) -> RpcError {
    let error = RpcError::internal(format!("{what} failed: {e}"));
    match e.data {
        Some(data) => error.with_data(data),
        None => error,
    }
}

/// The phone's: rows omit it too (`SubOpts::omit_time_breakdown`).
fn omits_time_breakdown(params: &Value) -> bool {
    params.get("omitTimeBreakdown").and_then(Value::as_bool) == Some(true)
}
