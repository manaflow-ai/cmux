use super::*;

pub(in super::super) async fn handle_request(
    hub: &Arc<Hub>,
    conn: &Arc<Conn>,
    m: &str,
    params: Value,
    sender_token: Option<crate::sender_token::Presented>,
) -> Result<Value, RpcError> {
    let mut reply = Box::pin(handle_request_unstamped(hub, conn, m, params, sender_token)).await;
    // Every `session/new` refusal says why in a short code (`requests/start_reason.rs`).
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
    // Freed memory goes back to the system once requests stop (malloc_quiet_trim.rs).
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
    // The person is here (the app's pane or a proven person on this machine, never a script, an
    // agent or a remote client): a spare that idled out while they were away starts again now,
    // before their next new chat (`hub/pool/spare.rs`).
    if person_asks(conn) && !conn.origin.web_class() && !conn.agent_side() {
        hub.spare_on_person_request();
    }
    if matches!(
        m,
        method::TRIGGER_CHAT_ENSURE | method::TRIGGER_CHAT_SEND | method::TRIGGER_CHAT_STATUS
    ) {
        return heap(|| super::trigger_chat::handle(hub, conn, m, params)).await;
    }
    // Before forwarding: only the local connection's authenticated caller may attest itself.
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
    // The owner's Cloud credential for one of this daemon's own sessions, by its exact id: handled
    // here, before any name routing or peer forward can send it elsewhere (`agent_credentials.rs`).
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
    // Audited on arrival, once every gate above took it: a `session/prompt`'s reply comes only
    // when its turn ends, which may be minutes (2026-11-05: a message between two lane machines
    // was in the receiver's log 186 s after it arrived). A refusal after this is its own line.
    let crossing = cross_host_prompt(conn.origin, m, &params);
    if let Some(fields) = &crossing {
        crate::xhost_audit::record_queued("received", fields.clone());
    }
    let mut reply = if verdict == crate::hub::person::PersonVerdict::PeerOnly {
        // The check saw a peer's prompt: only the peer decides it. If the
        // name no longer names a peer's session (renamed, killed, a new
        // local session with that prefix), refuse; never handle it here.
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
    // A session only the hub reaches, for a verb the hub does not carry: said so, never
    // `no session` (`mesh_read.rs`).
    super::mesh_relay::read::explain_no_session(hub, conn, m, key.as_deref(), &mut reply);
    super::remote_guard::after(hub, conn.origin, m, key.as_deref(), &mut reply);
    if let (Some(mut fields), Err(e)) = (crossing, &reply) {
        // Never the error's text, which may quote the message: its code only.
        fields.set("error", json!(e.code));
        crate::xhost_audit::record_queued("refused", fields);
    }
    reply
}

/// Resolve and verify the caller before dispatch. A timed-out check cannot forward or run a prompt.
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
    // A bare name or prefix on this machine's socket names the one live session here or on a
    // peer; every check below reads the route it found (`hub/key_route.rs`).
    if conn.origin == Origin::Local {
        route_bare_key(hub, m, &mut params)?;
    }
    // The app's pane answers as `LocalApp`; a Web or peer connection never reaches a child so.
    if matches!(conn.origin, Origin::Local | Origin::LocalApp) {
        route_ask_below(hub, m, &mut params);
    }
    // The pane's fork through a turn is a session/fork, checked as one from
    // here on (`fork_through.rs`).
    let m = super::fork_through::as_session_fork(hub, m, &mut params).await?;
    // A request that is not the person's own, naming a session here at the VM
    // boundary, runs under the Web's rules from here on (`hub/vm_boundary.rs`).
    let control = super::remote_guard::control_of(conn.origin, conn.auth, &params);
    hub.refuse_at_vm_boundary(conn.auth, control, m, &mut params)?;
    // A policy raise the person proved in another machine's app: count and spend it before checks.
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
    // For trust writes, remote_guard retains trust.remote for forwarded Web callers.
    super::peer_forward::refuse_peer_selector(conn.origin, m, &params)?;
    // Only the person allows or widens what runs without asking (`hub/person.rs`): one
    // check, before the request runs or reaches a peer. Held to the Web's rules: a Web
    // connection, or a peer forwarding for its own Web client (`via: web`); a peer
    // forwarding its unix socket or app keeps the person rule.
    let remote_authenticated = conn.auth.authenticated()
        && super::remote_guard::control_of(conn.origin, conn.auth, &params)
            == crate::hub::Control::Web;
    let verdict = hub
        .person_check(
            conn.person_for(hub, m) || policy_proved,
            remote_authenticated,
            conn.caller(),
            !conn.origin.web_class(),
            m,
            &params,
        )
        .await
        .map_err(|e| challenge(e, &params))?;
    // Again after the guard's awaits: a session that took the name meanwhile (`hub/vm_boundary.rs`).
    hub.refuse_at_vm_boundary(conn.auth, control, m, &mut params)?;
    let resolved = proved_chat
        .or_else(|| super::session_key(&params).ok().and_then(|key| hub.resolve(key).ok()));
    super::trust_gate::check(hub, conn.app_origin(hub), m, &params, resolved.as_ref()).await?; // the folder-trust gate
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
    // What the socket peer's process chain shows of a send that names its harness, looked at
    // once here, before the outbox keeps it or a peer gets it (`sender_harness.rs`).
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
            // The program that ran a send no session proved (`sender_program.rs`), so a prompt
            // no proof attributes still says which program sent it.
            crate::sender_program::stamp(prompt, pid, carried, conn.caller().is_none()).await;
            // Whether a local send presented this host's sender token (`sender_token.rs`): only a
            // unix connection's is read; the Web's, the app pane's and a peer link's were taken
            // out unread (`server/mod.rs`).
            let token = sender_token.filter(|_| {
                conn.origin == super::Origin::Local
                    && matches!(conn.socket_peer, crate::sender_harness::SocketPeer::Pid(_))
            });
            let matched = match token {
                Some(token) => {
                    let home = crate::config::home();
                    let check = move || crate::sender_token::matches(&home, &token);
                    Some(crate::stamp_pool::run(check).await.unwrap_or(false))
                }
                None => None,
            };
            crate::sender_token::stamp(prompt, matched, carried);
            // Who sent it, as the `Sent-by:` line the daemon appends to its text (`sent_by.rs`):
            // only a local connection that proved its session, before the outbox or a peer
            // takes it, so every route carries the sender's own line. Its `_meta` copy is the
            // daemon's alone: one a client sent is dropped.
            crate::sent_by::drop_claimed(prompt, carried);
            if conn.origin == super::Origin::Local
                && let Some(caller) = conn.caller()
            {
                crate::sent_by::stamp_send(hub, prompt, caller);
            }
            // A Claude desktop session's own send, bound to its bridged chat by the same pid
            // (`hub/desktop_bridge.rs`), so an answer reaches it.
            let outbox = conn.socket_peer == crate::sender_harness::SocketPeer::Outbox;
            hub.stamp_bridged_sender(prompt, pid, outbox, conn.caller().is_some()).await;
        }
    }
    Ok((m, params, resolved, verdict))
}

/// The cross-host audit line's fields (`xhost_audit.rs`) for a message request that crossed
/// machines to reach this daemon: a peer daemon forwarded it, or its sender names another
/// machine (a broker on this host relaying a lane VM's message). None for any other request.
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
