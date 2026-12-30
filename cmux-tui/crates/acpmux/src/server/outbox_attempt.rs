//! Single delivery attempt, relay/direct transport, and move/refusal classification (`server/outbox.rs`).

use super::*;

/// One attempt through the mesh relay (`mesh_send.rs` `relay`): the hub's acceptance, or why
/// not and what next. The hub answers a key it holds before it checks anything else, so a hub
/// that refused the post outright holds none: the peer's link may try it again (`Next::Unsent`).
/// The two refusals that say it holds an earlier message under the key, and any failure that may
/// have left the post with it, keep it for the relay alone (`Delivery::relay_post`). None when
/// the relay cannot carry it.
pub(super) async fn relay_attempt(
    hub: &Arc<Hub>,
    delivery: &Delivery,
) -> Option<(Result<Value, (String, Next)>, bool)> {
    let outcome = super::mesh_send::relay(hub, delivery).await?;
    // The hub lists no session by that name, for a target only it routes: what the send relay
    // may carry (`outbox_broker.rs`).
    let unlisted = outcome.as_ref().err().is_some_and(|e| {
        e.code.as_deref() == Some("mesh.unknown_recipient") && hub_only(hub, &delivery.target)
    });
    let outcome = outcome.map_err(|e| {
        let held =
            matches!(e.code.as_deref(), Some("mesh.idempotency_conflict" | "mesh.not_found"));
        let passes = crate::mesh_retry::transient(&e, true);
        if hub_only(hub, &delivery.target) {
            // Only the hub routes it: its refusal is final, said with its reason, and anything
            // else is tried again through it on the outbox's back-off.
            return if e.code.as_deref() == Some(super::mesh_send::BACKING_OFF) {
                // Not asked: the reason it waits is still the hub's last answer.
                let why = delivery.error.clone();
                (why.unwrap_or_else(|| super::mesh_send::waiting_reason(&e)), Next::Retry)
            } else if passes || held {
                (super::mesh_send::waiting_reason(&e), Next::Retry)
            } else if unknown_recipient_waits(&e, delivery.attempts + 1) {
                // Not listed is not gone: the hub's address book is fed by heartbeats, so a
                // paused or restarting machine reads as unknown for a while (EAGAIN, not ENOENT).
                (format!("{UNLISTED}: {e}"), Next::Retry)
            } else {
                (format!("the mesh hub refused it: {e}"), Next::Fail)
            };
        }
        let next = if e.refused && !held {
            hub.outbox.update(&delivery.id, |d| d.relay_post = None);
            Next::Unsent
        } else {
            Next::Retry
        };
        (format!("the mesh relay did not take it: {e}"), next)
    });
    Some((outcome, unlisted))
}

/// [`relay_attempt`], and while the team hub is down a copy to the target's machine directly
/// (`mesh_direct.rs`, RFD 0086): only with `meshRelay.directSend` on, for a target only the hub
/// routes, on a machine this daemon's book lists, and only once every hub post of it provably
/// never left here (`Delivery::relay_unreached`). A refusal of the hub's still fails it; a
/// timeout or an answer still waits for the hub. Once a copy may have gone direct
/// (`Delivery::direct_maybe`, saved first), only the direct path tries it again, under the same
/// key, so the hub never holds a second copy.
pub(super) async fn relay_or_direct(
    hub: &Arc<Hub>,
    delivery: &Delivery,
) -> Option<Result<Value, (String, Next)>> {
    use super::mesh_direct::{self, Direct};
    let fresh = hub.outbox.get(&delivery.id);
    if fresh.as_ref().is_some_and(|d| d.direct_maybe) {
        return Some(direct_again(hub, delivery).await);
    }
    if let Some(why) = fresh.as_ref().and_then(super::outbox_broker::handed_before) {
        return Some(Err((why, Next::Fail)));
    }
    let outcome = match relay_attempt(hub, delivery).await {
        // The hub does not list it: the send relay carries it when it lists it.
        Some((outcome, true)) => {
            Some(super::outbox_broker::after_unlisted(hub, delivery, outcome).await)
        }
        other => other.map(|(outcome, _)| outcome),
    };
    let Some(Err((why, next))) = &outcome else { return outcome };
    if *next == Next::Fail {
        return outcome;
    }
    // Read after the post: a first one recorded its message and whether it left.
    let Some(fresh) = hub.outbox.get(&delivery.id) else { return outcome };
    let Some(post) = fresh.relay_post.as_ref().filter(|_| fresh.relay_unreached) else {
        return outcome;
    };
    if !hub_only(hub, &delivery.target) || !mesh_direct::switch_on(hub).await {
        return outcome;
    }
    let Some(machine) = mesh_direct::machine(hub, post) else { return outcome };
    // Saved before it goes: a crash mid-attempt leaves it for the direct path alone.
    if !hub.outbox.update_saved(&delivery.id, |d| d.direct_maybe = true) {
        return outcome;
    }
    let host = machine.1.clone();
    Some(match mesh_direct::attempt(hub, &machine, post, fresh.attempts.max(1)).await {
        Direct::Taken(accepted) => Ok(accepted),
        Direct::Refused(reason) => Err((format!("{host} refused it: {reason}"), Next::Fail)),
        Direct::NotRun(reason) => {
            // The first direct copy ran nothing: the hub may carry it after all.
            hub.outbox.update(&delivery.id, |d| d.direct_maybe = false);
            Err((format!("{why}; not sent directly either: {reason}"), Next::Retry))
        }
        Direct::Maybe(reason) => {
            Err((format!("{why}; sent to {host} directly, not settled yet: {reason}"), Next::Retry))
        }
    })
}

/// A delivery whose copy may have gone to its machine directly: tried again that way only, never
/// posted to the hub, since only the direct prompt id dedups it there.
pub(super) async fn direct_again(
    hub: &Arc<Hub>,
    delivery: &Delivery,
) -> Result<Value, (String, Next)> {
    use super::mesh_direct::{self, Direct};
    let wait = |why: String| {
        Err((
            format!(
                "sent to its machine directly before; {why}, so it waits, never sent another way"
            ),
            Next::Retry,
        ))
    };
    let fresh = hub.outbox.get(&delivery.id);
    let Some(post) = fresh.as_ref().and_then(|d| d.relay_post.as_ref()) else {
        return wait("its message is gone".into());
    };
    if !mesh_direct::switch_on(hub).await {
        return wait("direct sends are off here now (meshRelay.directSend)".into());
    }
    let Some(machine) = mesh_direct::machine(hub, post) else {
        return wait("this machine's book does not list its machine now".into());
    };
    let attempt = fresh.as_ref().map_or(1, |d| d.attempts.max(1));
    match mesh_direct::attempt(hub, &machine, post, attempt).await {
        Direct::Taken(accepted) => Ok(accepted),
        Direct::Refused(reason) => Err((format!("{} refused it: {reason}", machine.1), Next::Fail)),
        // An earlier copy may have run there: this one running nothing proves nothing of it.
        Direct::NotRun(reason) | Direct::Maybe(reason) => wait(reason),
    }
}

/// The reason a kept delivery waits while the hub lists no session by its name.
pub(super) const UNLISTED: &str = "the hub lists no session by that name yet (its machine may be paused, \
     restarting or between heartbeats); tried again before it fails";

/// How many attempts a kept delivery makes while the hub answers `mesh.unknown_recipient`: on the
/// outbox's back-off ([`RETRY_DELAYS_SECS`]: 2, 5, 10, 30, 60, 120, 300 s) eight attempts span
/// about nine minutes, about three of the hub's 90 s heartbeat leases. The hub lists a session
/// only once its daemon heartbeats it, so a paused, waking or restarting machine reads as unknown
/// for a while: a not-yet-listed name is EAGAIN, not ENOENT. On one lane VM (2026-11-23 to
/// 11-25) all 3 of 69 failed deliveries were this answer, on their second attempt. A send the
/// hub refuses this way at once is still `no session` to its sender (`mesh_send.rs`): only a
/// delivery the outbox already keeps waits, so a typo is never kept.
pub(super) const UNKNOWN_RECIPIENT_ATTEMPTS: u32 = 8;

/// Whether the hub's answer `e` to attempt `attempt` is a name it does not list yet, with
/// attempts left in [`UNKNOWN_RECIPIENT_ATTEMPTS`].
pub(super) fn unknown_recipient_waits(e: &crate::mesh::HubError, attempt: u32) -> bool {
    e.code.as_deref() == Some("mesh.unknown_recipient") && attempt < UNKNOWN_RECIPIENT_ATTEMPTS
}

/// Whether only the hub routes `target`: no session here, none a peer lists, no peer of it down.
pub(super) fn hub_only(hub: &Hub, target: &str) -> bool {
    hub.resolve(target).is_err()
        && hub.resolve_remote(target).is_none()
        && hub.peer_down_for(target).is_none()
}

/// What delivery `d` is saved as while its attempt `attempt` runs: the record a restart resumes.
/// An attempt on the peer's link may put the frame on the wire before a crash, so it is saved as
/// maybe sent (`never_sent` false) and marked never sent again only once the link refuses it as
/// not sent. A relay-only attempt never touches the link and leaves it.
pub(super) fn start_attempt(d: &mut Delivery, attempt: u32) {
    d.state = if d.projection_only() { State::Held } else { State::Delivering };
    d.attempts = attempt;
    if d.relay_post.is_none() {
        d.never_sent = false;
    }
}

/// Deletes a settled delivery's kept attachments.
pub(super) async fn forget_attachments(path: std::path::PathBuf) {
    let _ = tokio::task::spawn_blocking(move || crate::home_fs::remove_file(path)).await;
}

/// The session a kept send is delivered as (`Delivery::caller`, `Delivery::unproven_caller`): one
/// the sender's connection proved, or one it named with a token this daemon could not prove.
#[derive(Clone, Copy, Debug)]
pub(in crate::server) enum Caller<'a> {
    Proven(&'a str),
    Unproven(&'a str),
    /// No session, from a connection that declared no terminal (`Delivery::not_terminal`).
    NotTerminal,
}

impl<'a> Caller<'a> {
    pub(super) fn of(delivery: &'a Delivery) -> Option<Self> {
        delivery
            .caller
            .as_deref()
            .map(Caller::Proven)
            .or_else(|| delivery.unproven_caller.as_deref().map(Caller::Unproven))
            .or_else(|| delivery.not_terminal.then_some(Caller::NotTerminal))
    }
}

/// Whether acceptance `p`, a duplicate with no turn, is a receipt: the chat's inbox, its surge or
/// a hold took the message, which no turn of its own ever runs (`hub/turns.rs` `first_acceptance`).
pub(crate) fn taken_without_turn(p: &Value) -> bool {
    ["inbox", "surgeHeld", "sessionHeld", "held"]
        .iter()
        .any(|k| p.get(*k) == Some(&Value::Bool(true)))
}

/// One attempt: the target's acceptance, or the error and whether to try again. It runs on a
/// connection of `origin`: the unix socket's for a send here, a peer's for a message the mesh
/// relay delivers (`mesh_relay.rs`), so each is held to its origin's rules.
pub(in crate::server) async fn attempt_once(
    hub: &Arc<Hub>,
    caller: Option<Caller<'_>>,
    request: Value,
    origin: Origin,
) -> Result<Value, (String, Next)> {
    attempt(hub, caller, request, origin).await
}

/// Waking the machine is bounded by ATTEMPT_WAIT on the wall clock; the answer after it ends on
/// silence (`IdleDeadline`), not a wall clock (#55012), so a long answer that keeps arriving runs.
pub(super) async fn attempt(
    hub: &Arc<Hub>,
    caller: Option<Caller<'_>>,
    request: Value,
    origin: Origin,
) -> Result<Value, (String, Next)> {
    let target = request.get("sessionId").and_then(Value::as_str).unwrap_or_default();
    let summary = hub
        .resolve(target)
        .ok()
        .map(|session| hub.session_summary(&session))
        .or_else(|| hub.resolve_remote(target).map(|(_, _, summary)| summary));
    if let Some(summary) = summary {
        let config = hub.config.read().await.machine_wake.clone();
        if let Some(config) = config {
            match crate::timeout(ATTEMPT_WAIT, crate::machine_wake::wake(&config, &summary)).await {
                Ok(Ok(_)) => {}
                Ok(Err(error)) => {
                    return Err((format!("machine wake failed: {error}"), Next::Retry));
                }
                Err(_) => {
                    return Err((
                        format!("machine wake did not finish within {} s", ATTEMPT_WAIT.as_secs()),
                        Next::Retry,
                    ));
                }
            }
        }
    }
    let prompt_id = request
        .pointer("/_meta/acpmux/promptId")
        .and_then(Value::as_str)
        .unwrap_or_default()
        .to_owned();
    let (in_tx, in_rx) = mpsc::channel(16);
    let (out_tx, mut out_rx) = mpsc::channel(1024);
    let _conn = hub.scope.spawn_until_cancelled(
        "outbox-attempt-conn",
        super::serve_outbox_connection(hub.clone(), in_rx, out_tx, origin),
    );
    let mut hello = json!({
        "protocolVersion": 1,
        "clientCapabilities": {},
        "clientInfo": {"name": "acpmux-outbox", "version": crate::hub::VERSION},
        "_meta": crate::abi_hello::meta(),
    });
    if let Some(caller) = caller {
        // An unproven one goes with no token, which proves nothing: the fresh connection binds it
        // unproven, as the sender's own did (`Conn::bind_person`).
        let (id, token) = match caller {
            Caller::Proven(id) => (Some(id), crate::hub::person::caller_token(id)),
            Caller::Unproven(id) => (Some(id), String::new()),
            Caller::NotTerminal => (None, String::new()),
        };
        // Never a terminal's declaration: a send that names a session or declared none is no
        // owner's terminal send (`cli_caller.rs`).
        let mut mux = crate::cli_caller::agent_declaration();
        crate::abi_hello::stamp(&mut mux);
        if let Some(id) = id {
            mux.insert(
                crate::hub::person::CALLER_FIELD.to_owned(),
                json!({"sessionId": id, "token": token}),
            );
        }
        hello.set("_meta", json!({"acpmux": mux}));
    }
    let is_resend = request.pointer("/_meta/acpmux/resend") == Some(&Value::Bool(true));
    let lines = [
        Message::request(1, method::INITIALIZE, hello).to_line(),
        Message::request(2, method::SESSION_PROMPT, request).to_line(),
    ];
    for line in lines {
        if in_tx.send(line).await.is_err() {
            return Err(("this daemon's connection closed".into(), Next::Retry));
        }
    }
    let mut accepted: Option<Value> = None;
    let mut accepted_deadline: Option<tokio::time::Instant> = None;
    let mut quiet = cmux_deadline::IdleDeadline::<tokio::time::Instant>::new(ATTEMPT_WAIT, None);
    loop {
        let wait_until = accepted_deadline.map_or_else(|| quiet.end(), |d| d.min(quiet.end()));
        let line = tokio::select! {
            line = out_rx.recv() => line,
            () = tokio::time::sleep_until(wait_until) => {
                if let Some(p) = accepted {
                    return Ok(p);
                }
                return Err((
                    format!("nothing heard for {} s", ATTEMPT_WAIT.as_secs()),
                    Next::Retry,
                ));
            }
        };
        quiet.progressed();
        let Some(line) = line else {
            if let Some(p) = accepted {
                return Ok(p);
            }
            return Err(("this daemon's connection closed".into(), Next::Retry));
        };
        match Message::parse(&line) {
            // A duplicate with no turn and no receipt is a run of this id still in flight, which
            // may yet be held or refused: its answer says. One the chat's inbox (or a hold)
            // took has no turn of its own and is taken: before, each redelivery of it waited
            // for the message's answer and timed out, every 120 s, forever (2026-11-25).
            Ok(Message::Notification { method: m, params: Some(p) })
                if m == method::MUX_PROMPT_ACCEPTED
                    && p.get("promptId").and_then(Value::as_str) == Some(prompt_id.as_str())
                    && !(p.get("duplicate") == Some(&Value::Bool(true))
                        && p.get("turnId").is_none_or(Value::is_null)
                        && !taken_without_turn(&p)) =>
            {
                let resend_dup = is_resend
                    && (p.get("duplicate") == Some(&Value::Bool(true))
                        || p.get("resent") == Some(&Value::Bool(true))
                        || p.get("withdrawn") == Some(&Value::Bool(true)));
                if resend_dup && !crate::hub::open_delivery::final_duplicate(&p) {
                    accepted = Some(p);
                    accepted_deadline =
                        Some(tokio::time::Instant::now() + Duration::from_millis(250));
                } else {
                    return Ok(p);
                }
            }
            Ok(Message::Response { id, result, error }) if id == 2 => {
                return match (error, accepted) {
                    (None, _) => Ok(result.unwrap_or(Value::Null)),
                    (Some(_), Some(p)) => Ok(p),
                    (Some(e), None) => Err((e.message.clone(), next(&e))),
                };
            }
            Ok(Message::Response { id, error: Some(e), .. }) if id == 1 => {
                return Err((e.message, Next::Retry));
            }
            _ => {}
        }
    }
}

/// A paused pair holds it; any other refusal (a full pair among them) is final; a connection, a
/// peer or a timeout is tried again.
pub(super) fn next(e: &RpcError) -> Next {
    let data = e.data.as_ref();
    if let Some(to) = data.and_then(|d| d.get("movedTo")).filter(|to| to.is_object()) {
        let session = to.get("sessionId").and_then(Value::as_str).filter(|s| !s.is_empty());
        let socket = to.get("socket").and_then(Value::as_str).filter(|s| s.starts_with('/'));
        let host = to.get("host").and_then(Value::as_str).filter(|h| !h.is_empty());
        match (session, host, socket) {
            (Some(session), Some(host), _) => return Next::Moved(format!("{host}/{session}")),
            (Some(session), None, Some(socket)) => {
                let (socket, session) = (socket.to_owned(), session.to_owned());
                return Next::MovedToSocket { socket, session };
            }
            (Some(session), None, None) => return Next::Moved(session.to_owned()),
            _ => {}
        }
    }
    if e.message.starts_with("transfer.moving") {
        return Next::Moving;
    }
    if data.and_then(|d| d.get("held")).and_then(Value::as_bool) == Some(true) {
        return Next::Held;
    }
    let reason = data.and_then(|d| d.get("reason")).and_then(Value::as_str).unwrap_or_default();
    // The peer's link took nothing (`peer_link::unreachable_error`): the request was not sent.
    if reason == "peer_unreachable" {
        return Next::Unsent;
    }
    if reason == "stale_generation" {
        return Next::Stale;
    }
    // No such session on the target's machine: a not-found answer (this daemon's for a peer
    // that lists none, or the peer's own), which every later attempt would give again.
    if reason == "no_session"
        || (e.code == RpcError::not_found("").code && e.message.starts_with("no session matches"))
    {
        return Next::NoSession;
    }
    let flagged = data.and_then(|d| d.get("retryable")).and_then(Value::as_bool);
    match flagged {
        _ if reason.starts_with("agent_pair.") => Next::Fail,
        Some(true) => Next::Retry,
        Some(false) => Next::Fail,
        None if e.code != RpcError::invalid_params("").code => Next::Retry,
        None => Next::Fail,
    }
}

/// Hands delivery `delivery` to the sibling daemon at `socket` that its chat moved to (as
/// `session`): that daemon's own `send_queue`, under the same prompt id, so its outbox owns it
/// from here (a second hand-off of the same prompt id is the first delivery there, never a
/// second run). Its answer, the delivery's status there, is this delivery's acceptance. Never
/// this daemon's own socket: a chat that moved here is no move away.
pub(super) async fn hand_to_socket(
    delivery: &Delivery,
    socket: &str,
    session: &str,
) -> Result<Value, String> {
    let path = std::path::Path::new(socket);
    let own = crate::config::socket_path();
    let canonical = |p: &std::path::Path| std::fs::canonicalize(p).unwrap_or_else(|_| p.to_owned());
    if crate::qos::off_worker(|| canonical(path) == canonical(&own)) {
        return Err("the chat's move names this daemon's own socket".into());
    }
    let client = crate::client::Client::connect_without_caller(path)
        .await
        .map_err(|e| format!("the daemon at {socket} does not answer: {e}"))?;
    let init = json!({"protocolVersion": 1, "clientInfo": {"name": "acpmux-outbox", "version": crate::hub::VERSION},
        "_meta": crate::abi_hello::meta()});
    client.request(method::INITIALIZE, init).await.map_err(|e| e.to_string())?;
    let mut request = delivery.request.clone();
    request.set("sessionId", json!(session));
    let status = client
        .request(method::MUX_SEND_QUEUE, json!({"request": request}))
        .await
        .map_err(|e| format!("the daemon at {socket} did not take it: {e}"))?;
    Ok(json!({"handedTo": {"socket": socket, "sessionId": session}, "status": status}))
}

/// Points delivery `id` at where its chat moved (`to`, `HOST/SESSION`): its target and its
/// request's `sessionId`, with its pin dropped (the pin named the copy that moved away). The
/// moved-away copy refused the prompt before it ran, so the delivery has reached no one and the
/// mesh relay may carry it if the new machine's link is down. False when the delivery already
/// followed [`MAX_MOVES_FOLLOWED`] moves, or could not be saved.
pub(super) fn follow_move(hub: &Hub, id: &str, to: &str, followed: u32) -> bool {
    if followed >= MAX_MOVES_FOLLOWED {
        return false;
    }
    hub.outbox.update_saved(id, |d| {
        if d.settled() {
            return;
        }
        tracing::info!(delivery = %d.id, from = %d.target, to, "outbox: following a moved chat");
        d.target = to.to_owned();
        d.request.set("sessionId", json!(to));
        d.pin = None;
        d.never_sent = true;
        d.state = State::Queued;
        d.error = Some(format!("the chat moved; following it to {to}"));
    })
}

/// Where the chat `target` (`HOST/ID`) names is now, by the mesh hub's book: the one live
/// session with that id, when it is on another `HOST/ID`. None without the relay, when the book
/// does not answer within [`BOOK_WAIT`], or lists no such session or several.
pub(super) async fn moved_on(hub: &Hub, target: &str) -> Option<String> {
    let (_, id) = target.split_once('/').filter(|(h, id)| !h.is_empty() && !id.is_empty())?;
    let mesh = hub.mesh.get()?;
    let book = crate::timeout(BOOK_WAIT, mesh.sessions()).await.ok()?.ok()?;
    super::send_check::qualified(&book, id).filter(|to| to != target)
}

/// How long a delivery that found no session waits for the hub's book (`moved_on`).
// timeout: best-effort mesh address book lookup before failing no_session; must not stall refusal
pub(super) const BOOK_WAIT: Duration = Duration::from_secs(3);

/// Whether `d` settled by handing its message to a sibling daemon its chat moved to
/// (`hand_to_socket`), so a hand-back of the same prompt id reopens it rather than reading it as
/// delivered.
pub(super) fn handed_away(d: &Delivery) -> bool {
    d.state == State::Delivered && d.accepted.as_ref().is_some_and(|a| a.get("handedTo").is_some())
}
