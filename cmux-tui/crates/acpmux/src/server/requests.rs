//! Request and notification handlers for one client connection.

use super::shutdown_reason::shutdown_reason;
use super::*;
use crate::heap_future::heap;
use crate::no_panic::{JsonExt, LockExt};

mod agent_credentials;
use agent_credentials::agent_credentials_update;
mod brief_start;
mod briefs;
pub(super) mod cancel_refused;
mod composer;
mod context;
mod create_marks;
mod events;
mod handoff_start;
mod info;
mod initialize;
pub(super) use initialize::note_initialize;
pub(crate) mod last;
#[path = "requests/mailbox.rs"]
mod mailbox;
mod opencode_access;
mod permission_respond;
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

mod attach;
pub(super) use attach::attach;
mod dispatch_brief;
use dispatch_brief::{brief_for, dispatch_brief};
#[cfg(test)]
use dispatch_brief::{dispatch_name, peer_approve_all_allowed};
mod dispatch_catalog;
mod dispatch_fleet;
mod dispatch_ops;
mod lifecycle;
use lifecycle::{
    caller_sends_no_files, claimed_labels, fork_session, new_on_peer, preparation_budget,
    preserve_owned_uploads_for_retry, prompt_preparation, queue_text, rename, route_ask_below,
    route_bare_key, rows, stamp_bound_sender, starts_sub_session, synced_mark, transport_of,
};
mod prepare;
pub(super) use prepare::handle_request;
mod session_prompt;
mod shutdown;

pub(super) fn ask<'a>(
    conn: &'a Conn,
    params: &Value,
    who: &'a str,
) -> crate::hub::admission::Ask<'a> {
    let can_force = can_force(conn.origin);
    let force = can_force && force_asked(params);
    let person = person_asks(conn);
    let chief = can_force && crate::hub::admission::chief_asked(params);
    // A Web client, here or via a peer, learns no host name or path.
    let web =
        super::remote_guard::control_of(conn.origin, conn.auth, params) == crate::hub::Control::Web;
    let name = create_name(params);
    // A peer daemon's connection never learns this host's peers (`redact::hide_peers_from_peer`).
    let peers = conn.origin != Origin::Peer;
    // Only `session/new` follows a placed create (`hub/admission_redirect.rs`).
    let redirect = crate::hub::admission_redirect::movable(params);
    let auto = auto_place_asked(conn.origin, params);
    // The caller hears the wait when it begins (`_acpmux/admission_waiting`), not only in the
    // reply up to `AUTO_WAIT_BOUND` later.
    let waiting: Option<crate::hub::admission::Waiting<'a>> = auto.then(|| {
        Box::new(move |note: Value| {
            conn.send(&Message::notification(method::MUX_ADMISSION_WAITING, note));
        }) as crate::hub::admission::Waiting<'a>
    });
    // The harness it asks for, as `session/new` reads it; none: the default.
    let harness = mux_meta(params).and_then(|m| m.get("harness")).and_then(Value::as_str);
    let harness = harness.map(str::to_owned);
    crate::hub::admission::Ask {
        force,
        can_force,
        person,
        chief,
        who,
        local: !web,
        peers,
        name,
        redirect,
        harness,
        auto,
        waiting,
        // The session this connection proved it runs in: its lane's fan-out cap applies.
        caller: conn.caller().filter(|_| !person),
    }
}

/// Whether a create may wait for the fleet to add a machine: only a start whose place choice was
/// Auto (`_meta.acpmux.autoPlace: true`, sent by `acpmux new --host auto` or a placed `new`, and by
/// the app's Auto start). An explicit choice (a named machine, this Mac, Cloud) never sends it and
/// is admitted as before. A peer daemon's connection never waits: the daemon that forwarded or
/// redirected the create already did.
pub(super) fn auto_place_asked(origin: Origin, params: &Value) -> bool {
    origin != Origin::Peer
        && mux_meta(params)
            .and_then(|meta| meta.get(crate::hub::admission::AUTO_PLACE_FIELD))
            .and_then(Value::as_bool)
            == Some(true)
}

/// A peer request's `reply` with what its `wait` saw (`Hub::wait_for_peer`) as `wait`; none
/// without one.
fn with_wait(mut reply: Value, waited: Value) -> Value {
    if !waited.is_null() {
        reply.set("wait", waited);
    }
    reply
}

/// Whether the person asks on `conn`: it proved it is the person, or it is this host's app pane (a
/// peer's `via: app` is its client's word, not proof). The admission's `person` and a chat's
/// `Session::person` (its start waits as long as its harness works, `hub/lifecycle.rs`).
pub(super) fn person_asks(conn: &Conn) -> bool {
    conn.is_person() || conn.origin == Origin::LocalApp
}

/// `_meta.acpmux.waitStart` from a local connection that is no agent's or lane's: those keep the
/// start deadline (cx-m5up), as does a remote connection.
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

/// Whether this connection's `forceAdmit` is honoured: this host's unix socket
/// or app, as for `--policy` and `--mode`; a Web client's or a peer's is not.
pub(super) fn can_force(origin: Origin) -> bool {
    !origin.web_class()
}

/// Who asks, for the admission log: the proven caller session, else the
/// connection's origin and id.
pub(super) fn who(conn: &Conn) -> String {
    match conn.caller() {
        Some(session) => format!("session {session}"),
        None => format!("{:?} connection {}", conn.origin, conn.id),
    }
}

/// Subscribe the connection to a session and, when that is new, count it
/// as attached (remote sessions are not counted; their host does that).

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

/// The part of a cancel that belongs to the connection it came on: the turn preparations made
/// there end. The repeat of a cancel sent on two paths (`dual_requests.rs`) runs this, and
/// takes the first copy's Stop.
pub(super) fn cancel_on_connection(hub: &Hub, conn: &Conn, params: Option<&Value>) {
    let Some(params) = params else { return };
    if let Ok(key) = session_key(params)
        && let Ok(s) = hub.resolve(key)
    {
        conn.cancel_preparation(&s.id);
    }
}

pub(super) async fn handle_notification(
    hub: &Arc<Hub>,
    conn: &Arc<Conn>,
    m: &str,
    mut params: Value,
) {
    super::remote_guard::note_vouched_phone(hub, conn, &params);
    // A paired phone's connection that runs nothing more (a replaced credential, a removed phone,
    // its Full access gone off): its notifications neither, as its requests (`pairing.rs` `gate`).
    if let Some(refusal) = super::pairing::device_refusal(hub, conn) {
        if m == method::SESSION_CANCEL {
            let sent = params.get("sessionId").cloned().unwrap_or(Value::Null);
            cancel_refused::tell(hub, conn, &sent, &refusal);
        }
        return;
    }
    match m {
        method::SESSION_CANCEL => {
            // Notifications have no response channel, but they still cross
            // the same origin/ownership boundary as request-form cancels,
            // the VM boundary's owner rule included (`hub/vm_boundary.rs`).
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
                    // The person's Stop holds the agents' messages behind it (`hub/cancel.rs`),
                    // a peer's person's too (`person_stop.rs`).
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
        // Taken by the connection's read loop, in order with its requests (`in_flight.rs`).
        method::CANCEL_REQUEST => {}
        _ => tracing::debug!(conn = %conn.id, "ignored notification {m}"),
    }
}

pub(super) fn person_start(conn: &Conn, params: &Value) -> bool {
    matches!(conn.auth, ConnAuth::LocalSocket | ConnAuth::LocalApp)
        && super::remote_guard::control_of(conn.origin, conn.auth, params)
            == crate::hub::Control::Local
}

/// `_meta.acpmux` for a start this daemon forwards to a peer: who creates it, as this daemon
/// decides it (`hub/created_by.rs`); the peer takes it from this link only.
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

async fn dispatch_request_with_identity(
    hub: &Arc<Hub>,
    conn: &Arc<Conn>,
    m: &str,
    params: Value,
    resolved: Option<Arc<crate::hub::Session>>,
    fixed_id: Option<String>,
    received: tokio::time::Instant,
) -> Result<Value, RpcError> {
    // The Chief reads a paired machine's harnesses before placing a task there.
    // Only this machine's own clients may select a peer; send no caller params
    // onward, so neither another hop nor a health refresh/update can be requested.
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
            // A peer needs auth enums, never diagnostic paths or a probe that
            // runs programs. Missing cached rows remain unknown to its picker.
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
    // Rows by key (`info.rs`) are answered here, a peer's from its mirror: never forwarded, and
    // refused when they name one session beside them.
    let rows_by_key =
        m == method::MUX_INFO && params.get("sessionIds").is_some_and(|keys| !keys.is_null());
    // An agent's prompt that wakes a chat on a host past its lane cap or held moves the chat
    // first, behind `lane_overflow.rebalance`; once moved, the forward below takes the prompt
    // there (`wake_move.rs`, RFD 0181 B6).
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
    // The app's prompt to a chat on a machine only the hub reaches (`mesh_read.rs`).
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
    ) && conn.web_upload(hub, m, &params)
    {
        return crate::hub::file_uploads::web::handle(hub, m, params).await;
    }
    // These methods create sessions or dispatch session/new or session/prompt, or fork and
    // prompt through the hub, while their poll is on the worker stack. Keep the large method
    // match out of their parent chain, after ordinary routing above. The composer includes ask
    // and btw: both enter the fork machinery (request_stack uses a default 2 MiB worker).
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

async fn dispatch_method(
    hub: &Arc<Hub>,
    conn: &Arc<Conn>,
    m: &str,
    mut params: Value,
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
        method::MUX_WORKSPACE_ROSTER if conn.origin == Origin::Local => {
            hub.workspace_roster(&params)
        }
        // Counts this machine's own sends only: a peer's note would mix another daemon's callers.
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
            // A peer request is always owner-only: it cannot ask this daemon to transit a
            // selector to a third machine. Local callers stay on v1 until cut E removes the
            // watched table; this additive cut must not change what a local reader sees.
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
        // Decided in order in `Conn::bind_person`; a proof that came before this run's key waits
        // for it here (`Conn::settle_prove`).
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
            // The app gives its key apart from sign-in, so it can arrive after the enrollment
            // pass that would have pinned it: while the window is open, collect again.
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
            // With this Mac's paired phones' public keys, which `host approvals enroll` also
            // enrolls on a peer, so a phone may allow once there too.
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
            // The unix socket only: the app reaches a daemon it started over
            // its own exec channel (`acp stdio`), never over a WebSocket.
            if conn.origin != Origin::Local {
                return Err(RpcError::invalid_params(
                    "_acpmux/person_holds is accepted only over the local unix socket",
                ));
            }
            // A few answers per connection. Not a security bound (a new
            // connection gets 8 more): the answers are an HMAC over
            // caller-chosen nonces that is valid only in its own domain, so
            // they never serve as a decision or connection proof.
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
                // The VM provisioning exec (root) gives an unsigned daemon its key
                // (`daemon/provision.rs`); an agent, the daemon's own user, never can.
                (false, _) if conn.transport.provisioner() => {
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
        // A scoped key from the machine that keeps its provider's bootstrap (`keys_relay.rs`).
        method::MUX_KEYS_MINT => super::keys_relay::mint(hub, conn, &params).await,
        method::SESSION_LOAD => session_open::load(hub, conn, resolved.as_ref(), &params),
        method::SESSION_RESUME => session_open::resume(hub, conn, resolved.as_ref(), &params),
        method::SESSION_LIST => super::list_reply::acp_list(hub, conn, &params).await,
        method::SESSION_PROMPT => {
            heap(|| session_prompt::handle(hub, conn, params, resolved, received)).await
        }
        // ACP defines cancel as a notification; a client that sends it as a
        // request gets an empty result instead of a request forwarded to
        // the agent that never answers.
        method::SESSION_CANCEL => {
            let s = hub.resolve(session_key(&params)?)?;
            conn.cancel_preparation(&s.id);
            if let Err(e) = person_stop::stop(hub, conn, &params, &s).await {
                tracing::debug!(conn = %conn.id, "cancel: {e}");
            }
            Ok(json!({}))
        }
        method::SESSION_SET_MODE => {
            let s = resolved_session(hub, resolved.as_ref(), &params)?;
            let mode = str_param(&params, "modeId")
                .ok_or_else(|| RpcError::invalid_params("modeId is required"))?;
            if let Some(policy) = opencode_access::pick(mode) {
                return heap(|| opencode_access::apply(hub, conn, &s, policy)).await;
            }
            // The person's pick of a mode that does not ask widens a narrower policy first
            // (`policy_mode.rs`, user 20336); so does the owner's phone's (T45).
            if conn.picks_as_person(hub) {
                heap(|| hub.person_widens_policy_for(&s, method::SESSION_SET_MODE, &params)).await;
            }
            // A paired machine with Full access on (`remote_guard.rs` `full_access_device`).
            if let Some(device) = super::remote_guard::full_access_device(hub, conn, &params) {
                let set = crate::hub::SetRequest::Mode(mode.to_owned());
                return heap(|| hub.set_for_full_access_device(&s, &device, set)).await;
            }
            // A mode pick holds for this chat only; new chats start in the default (start_mode.rs).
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
            if conn.picks_as_person(hub) {
                let m = method::SESSION_SET_CONFIG_OPTION;
                heap(|| hub.person_widens_policy_for(&s, m, &params)).await;
            }
            if let Some(device) = super::remote_guard::full_access_device(hub, conn, &params) {
                let set = crate::hub::SetRequest::Config(id.to_owned(), value);
                return heap(|| hub.set_for_full_access_device(&s, &device, set)).await;
            }
            // The app pane's effort pick is saved for the next new chat (start_defaults.rs).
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
        method::MUX_ATTACH => heap(|| attach::handle(hub, conn, params)).await,
        method::MUX_SHUTDOWN => heap(|| shutdown::handle(hub, conn, params)).await,
        other => {
            if let Some(reply) = heap(|| {
                dispatch_fleet::try_dispatch(hub, conn, other, &mut params, resolved.as_ref())
            })
            .await?
            {
                return Ok(reply);
            }
            if let Some(reply) =
                heap(|| dispatch_catalog::try_dispatch(hub, conn, other, &mut params)).await?
            {
                return Ok(reply);
            }
            if let Some(reply) = heap(|| {
                dispatch_ops::try_dispatch(hub, conn, other, &mut params, resolved.as_ref())
            })
            .await?
            {
                return Ok(reply);
            }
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

/// MDM forces `sessions.allowFullAccess` off: a request for the approve-all policy (`approve-all`, `yolo`)
/// on `session/new`, `_acpmux/set_policy` or `_acpmux/set_default_policy` is refused, as a
/// switch into a full-access mode is (`full_access_off`). A stored approve-all runs as `ask`
/// meanwhile (`Hub::policy_for`).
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

/// `_acpmux/rows` (`rows/serve.rs`), off the async thread: a chat's first read folds its log.
/// With `follow`, the connection must be attached to the chat; its later row changes go to it
/// as `_acpmux/rows_patch` (`deliver`).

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
