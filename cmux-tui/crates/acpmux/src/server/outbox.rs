//! `_acpmux/send_queue`/`send_status`: `acpmux send --no-wait`'s transport (`hub/outbox.rs`).
//!
//! `send_queue {request}` (unix socket only) records the `session/prompt` params, answers the
//! delivery id, then delivers it to this daemon as the sender's proved session, so
//! direct-send rules and `peer_forward.rs` apply. Attempts end on acceptance, refusal, or
//! [`ATTEMPT_WAIT`] of silence; errors, down peers and slow targets retry after
//! [`RETRY_DELAYS_SECS`] with the same prompt id and `resend`, never running twice. Refusals
//! (no session, folder trust, bad prompt, full agent pair) fail at once; a paused pair
//! (`agent_pairs.rs`) holds it for resume.
//!
//! The mesh relay is under the outbox: a down peer with nothing sent hands a text-only
//! delivery to the team hub for the peer's last-listed session (`mesh_send.rs` `relay`),
//! whose receipt settles it. Attachments, `--supersede`, a class or a hub refusal stay here;
//! a lost-answer post retries only via the relay.
//! `ssh://` peer, link down: from the 2nd attempt `ssh_carry.rs` runs the far `send --no-wait`
//! under the prompt id; delivered on no link, never resent.
//! `send_status {deliveryId, waitMs?}` waits up to `waitMs` ([`MAX_STATUS_WAIT_MS`] max) to
//! settle; unresolved targets go to the mesh hub (relay on), status its receipt.

use crate::no_panic::JsonExt;
use std::collections::HashMap;
use std::time::Duration;

use super::*;
use crate::hub::no_session::NO_SESSION_PREFIX;
use crate::hub::outbox::{Delivery, RETRY_DELAYS_SECS, RETRY_FOR_MS, State};

/// What an attempt that did not deliver leaves the delivery as.
#[derive(Debug, PartialEq)]
pub(super) enum Next {
    /// Tried again after the next delay.
    Retry,
    /// Retried; never left (peer down): relay may carry it.
    Unsent,
    /// A refusal: failed, with its error.
    Fail,
    /// The target holds it for a paused agent pair.
    Held,
    /// No such session on the target: fails, never retried (`hub/no_session.rs`).
    NoSession,
    /// `sessionCreatedAt` mismatch (remade): a first delivery rereads and retries, a
    /// resend fails (`hub/open_delivery.rs`).
    Stale,
    /// `transfer.moved`: nothing ran; `follow_move` to its `HOST/SESSION` now.
    Moved(String),
    /// Moved to a local sibling daemon (`--to SOCKET`, no host): `hand_to_socket`.
    MovedToSocket { socket: String, session: String },
    /// `transfer.moving`: retry per [`MOVING_RETRY`], no back-off, until
    /// [`Next::Moved`] or abort.
    Moving,
}

/// A move freezes the chat only while copying its bundle, so a short fixed wait keeps
/// the message right behind it.
const MOVING_RETRY: Duration = Duration::from_millis(250);

/// Then the usual back-off (large bundle, slow link, stuck client not yet ended).
const MOVING_FAST_FOR: Duration = Duration::from_secs(120);

/// Caps `movedTo` loops so a message can't bounce all day.
const MAX_MOVES_FOLLOWED: u32 = 16;

/// Resets on every line answered (progress, an update). Leo, 2026-11-24:
/// "if it's making good progress, it shiukd be allowed to keep going?"
const ATTEMPT_WAIT: Duration = Duration::from_secs(120);
/// `Delivery::waits_behind` recheck without a wake.
const AFTER_RECHECK: Duration = Duration::from_secs(5);
/// The longest a `send_status` waits for a delivery to settle.
const MAX_STATUS_WAIT_MS: u64 = 10_000;

pub(super) async fn handle(
    hub: &Arc<Hub>,
    conn: &Arc<Conn>,
    m: &str,
    params: &Value,
) -> Result<Value, RpcError> {
    if m == method::MUX_SEND_STATUS {
        return status(hub, conn, params).await;
    }
    if conn.origin != Origin::Local {
        return Err(crate::hub::outbox::local_only());
    }
    queue(hub, conn, params, false).await
}

/// Local, or one-hop relay (`hop_in`, `send_hop.rs`) that never hops again.
pub(super) async fn queue(
    hub: &Arc<Hub>,
    conn: &Arc<Conn>,
    params: &Value,
    hop_in: bool,
) -> Result<Value, RpcError> {
    let mut request =
        params.get("request").filter(|r| r.is_object()).cloned().ok_or_else(|| {
            RpcError::invalid_params("request (the session/prompt params) is required")
        })?;
    let target = request
        .get("sessionId")
        .and_then(Value::as_str)
        .filter(|t| !t.is_empty())
        .ok_or_else(|| RpcError::invalid_params("request.sessionId is required"))?
        .to_owned();
    // Shown sender's address, a taken-over name's heir, a down peer's hub (`send_check.rs`).
    let (asked, target) = crate::hub::inbox::readdress(hub, &mut request, target);
    let (target, unchecked) = super::send_check::route(hub, &mut request, target).await?;
    // `@team` addresses: always via hub, never local names; mesh sender gates/validates.
    if target.starts_with('@') {
        if let Some(mesh) = hub.mesh.get() {
            return super::mesh_send::send(hub, conn, &mesh, &request, &target).await;
        }
        return Err(RpcError::invalid_params("team messaging requires a configured mesh relay")
            .with_data(json!({"reason": "team_messaging_unavailable", "address": target})));
    }
    // Fixed before sending; `mesh_send.rs` uses the same key, so a resend is one message.
    let mux = request
        .as_object_mut()
        .map(|r| r.entry("_meta").or_insert_with(|| json!({})))
        .and_then(Value::as_object_mut)
        .map(|meta| meta.entry("acpmux").or_insert_with(|| json!({})))
        .and_then(Value::as_object_mut)
        .ok_or_else(|| RpcError::invalid_params("request._meta.acpmux must be an object"))?;
    mux.remove("forwardProjection");
    if mux.get("promptId").and_then(Value::as_str).is_none_or(str::is_empty) {
        mux.insert("promptId".into(), json!(uuid::Uuid::now_v7().to_string()));
    }
    // Retriable hub miss, and why.
    let mut hub_post: Option<(crate::mesh::OutMessage, String)> = None;
    // The hub provably holds no copy of `hub_post` (`Posted::Queue::unreached`).
    let mut hub_unreached = false;
    // Else: no such session, refused now.
    if hub.resolve(&target).is_err()
        && hub.resolve_remote(&target).is_none()
        && hub.peer_down_for(&target).is_none()
        && hub.no_session_is_final(&target)
    {
        // Relay on: the hub may know names unknown here (`mesh_send.rs`); ambiguous ones stay
        // refused (`Hub::mesh_may_route`). A 503 or silent hub queues for retry (RFD 0049 R1).
        // Unpeered HOST/NAME: one hop via a peer (`send_hop.rs`); a refusal names the route.
        let mut hop_tried: Vec<Value> = vec![];
        if !hop_in {
            match super::send_hop::try_hop(hub, conn, &request, &target).await {
                super::send_hop::Hop::Sent(mut answer) => {
                    super::send_check::note(&mut answer, &asked, &target, None);
                    return Ok(answer);
                }
                super::send_hop::Hop::Failed(e) => return Err(e),
                super::send_hop::Hop::NoRoute(tried) => hop_tried = tried,
            }
        }
        if let Some(mesh) = hub.mesh.get()
            && hub.mesh_may_route(&target)
        {
            match super::mesh_send::post_or_queue(hub, conn, &mesh, &request, &target).await {
                // Taken; notes when another session got it (link, heir, moved chat).
                super::mesh_send::Posted::Answered(answer) => {
                    return answer.map(|mut row| {
                        super::send_check::note(&mut row, &asked, &target, None);
                        row
                    });
                }
                super::mesh_send::Posted::Queue { post, why, unreached } => {
                    hub_post = Some((post, why));
                    hub_unreached = unreached;
                }
            }
        } else {
            // No such session there: refuse now with closest names (`hub/no_session.rs`).
            let (mut text, mut data) = hub.no_session_text(&target);
            super::send_hop::note_route(&mut text, &mut data, &hop_tried);
            return Err(
                RpcError::invalid_params(format!("no session: {target} ({text})")).with_data(data)
            );
        }
    }
    // Hub or book can't tell: name unchecked.
    let unchecked = unchecked.or_else(|| hub_post.as_ref().map(|(_, why)| why.clone()));
    // A peer that is down now: queued and tried again, and the answer says so.
    let host_unreachable = hub.host_unreachable_for(&target);
    // Over the caps it is refused now, never kept (`attach.rs`).
    crate::attach::check_wire(&request)?;
    let now = crate::store::now_ms();
    let delivery_id = uuid::Uuid::now_v7().to_string();
    if let Some(mux) = request.pointer_mut("/_meta/acpmux").and_then(Value::as_object_mut) {
        mux.insert("messageId".into(), Value::String(delivery_id.clone()));
    }
    let new = Delivery {
        id: delivery_id,
        target,
        request,
        caller: conn.caller().filter(|_| !conn.is_person()).map(str::to_owned),
        // A token it could not prove keeps the replay off the owner too (#38260 F1).
        unproven_caller: conn.unproven_caller.get().filter(|_| !conn.is_person()).cloned(),
        not_terminal: !conn.is_person() && !conn.may_be_owner_terminal(),
        state: State::Queued,
        attempts: 0,
        // Hub may hold it: relay-only resend.
        never_sent: hub_post.is_none(),
        resends: 0,
        resent_at: 0,
        relay_post: hub_post.as_ref().map(|(post, _)| post.clone()),
        relay_unreached: hub_post.is_some() && hub_unreached,
        direct_maybe: false,
        open_on_peer: false,
        pin: None,
        proof: None,
        error: hub_post.map(|(_, why)| why),
        accepted: None,
        created_at: now,
        updated_at: now,
    };
    // Attachments: once, beside outbox.json.
    let kept = hub.outbox.attachments_path(&new);
    if let Some(path) = kept.clone() {
        let request = new.request.clone();
        tokio::task::spawn_blocking(move || crate::hub::outbox::keep_attachments(&path, &request))
            .await
            .map_err(|e| RpcError::internal(e.to_string()))?
            .map_err(|e| crate::recovery::write_error("cannot keep the attachments", e, None))?;
    }
    // The one durable write (journal group commit): blocking pool at on-screen tier
    // (`qos.rs`), so a slow disk never holds an async worker nor agents starve it.
    let added = {
        let (hub, new) = (hub.clone(), new.clone());
        tokio::task::spawn_blocking(move || crate::qos::on_screen(|| hub.outbox.add(new)))
            .await
            .map_err(|e| RpcError::internal(e.to_string()))?
    };
    // Unsaved: sender resends; attachments go.
    let delivery = match added {
        Ok(delivery) => delivery,
        Err(e) => {
            if let Some(path) = kept {
                forget_attachments(path).await;
            }
            return Err(crate::recovery::write_error(
                "cannot keep the message",
                e,
                Some("outbox.not_saved"),
            ));
        }
    };
    // The same prompt id again: the first delivery, already on its way.
    if delivery.id == new.id {
        spawn(hub.clone(), delivery.id.clone());
    } else if handed_away(&delivery) {
        // A sibling hands back what we handed it (`hand_to_socket`): the chat moved back first,
        // nothing ran, so it reopens and delivers here (else it was lost).
        if let Some(path) = kept {
            forget_attachments(path).await;
        }
        hub.outbox.update_saved(&delivery.id, |d| {
            d.state = State::Queued;
            d.accepted = None;
            d.pin = None;
            d.error = Some("handed back here: its chat moved back".into());
        });
        spawn(hub.clone(), delivery.id.clone());
        let delivery = hub.outbox.get(&delivery.id).unwrap_or(delivery);
        return Ok(delivery.status());
    } else {
        if let Some(path) = kept {
            forget_attachments(path).await;
        }
        drop_own_uploads(hub, &new, &delivery).await;
    }
    let mut status = delivery.status();
    if host_unreachable {
        status.set("hostUnreachable", json!(true));
    }
    super::send_check::note(&mut status, &asked, &delivery.target, unchecked);
    Ok(status)
}

/// Direct peer sends keep a durable projection intent (the peer may accept as this
/// daemon exits); recovery reads the target journal, never resends. The receiver's message
/// id (`server/requests.rs`: nonempty `messageId`, else prompt id), shared by intent and check.
pub(super) fn forwarded_message_id(params: &Value) -> &str {
    let nonempty = |key: &str| {
        params
            .pointer(&format!("/_meta/acpmux/{key}"))
            .and_then(Value::as_str)
            .filter(|id| !id.is_empty())
    };
    nonempty("messageId").or_else(|| nonempty("promptId")).unwrap_or_default()
}

pub(super) async fn remember_forward(
    hub: &Arc<Hub>,
    peer: &str,
    target: &str,
    caller: &str,
    params: &Value,
) -> Result<String, RpcError> {
    let prompt_id = params.pointer("/_meta/acpmux/promptId").and_then(Value::as_str);
    let target = format!("{peer}/{target}");
    let text = params
        .get("prompt")
        .and_then(Value::as_array)
        .map(|blocks| crate::hub::prompt_text(blocks))
        .or_else(|| params.get("text").and_then(Value::as_str).map(str::to_owned))
        .unwrap_or_default();
    let message_id = forwarded_message_id(params);
    let sender = params.pointer("/_meta/acpmux/messageSender").cloned().unwrap_or_else(|| {
        json!({"name": hub.session_name(caller), "sessionId": caller,
                                 "host": crate::hub::host_label()})
    });
    // Just projection and address; recovery needs nothing else.
    let request = json!({"sessionId": target, "_meta": {"acpmux": {
        "promptId": prompt_id,
        "forwardProjection": {"sender": sender, "text": text, "messageId": message_id}
    }}});
    let now = crate::store::now_ms();
    let intent = Delivery {
        id: uuid::Uuid::now_v7().to_string(),
        target,
        request,
        caller: Some(caller.to_owned()),
        unproven_caller: None,
        not_terminal: false,
        // Held is terminal to older daemons, so rollback never sends it.
        state: State::Held,
        attempts: 0,
        never_sent: false,
        resends: 0,
        resent_at: 0,
        relay_post: None,
        relay_unreached: false,
        direct_maybe: false,
        open_on_peer: false,
        pin: None,
        proof: None,
        error: None,
        accepted: None,
        created_at: now,
        updated_at: now,
    };
    hub.outbox
        .remember_forward(intent)
        .map(|delivery| delivery.id)
        .map_err(|e| crate::recovery::write_error("cannot persist peer message intent", e, None))
}

/// Search every receiver page, queued too; a local intent names the journal.
async fn reconcile_forward(hub: &Arc<Hub>, delivery: &Delivery) -> Result<Value, (String, Next)> {
    let intent =
        delivery.request.pointer("/_meta/acpmux/forwardProjection").unwrap_or(&Value::Null);
    let caller = delivery.caller.as_deref().unwrap_or_default();
    // Outbox resumes before sessions load (`daemon.rs`); read the sender first.
    hub.session_meta(caller).await;
    let source = hub
        .resolve(caller)
        .ok()
        .filter(|s| s.id == caller)
        .ok_or_else(|| ("the message sender no longer exists".to_owned(), Next::Fail))?;
    // The intent's target is `peer/chat` (`remember_forward`).
    let (target_peer, target) =
        delivery.target.split_once('/').unwrap_or(("", delivery.target.as_str()));
    if let Some(accepted) = &delivery.accepted {
        if hub.append_sender_message_event(
            &source.id,
            intent["sender"].clone(),
            intent["text"].as_str().unwrap_or_default().to_owned(),
            intent["messageId"].as_str().unwrap_or_default().to_owned(),
            delivery.updated_at,
            target_peer,
            target,
        ) {
            return Ok(accepted.clone());
        }
        return Err(("cannot persist sender message projection".into(), Next::Retry));
    }
    let (peer, target, _) = hub
        .resolve_remote(&delivery.target)
        .ok_or_else(|| ("the message receiver is not reachable yet".to_owned(), Next::Retry))?;
    let mut after = 0;
    loop {
        let page = peer
            .request(
                method::MUX_EVENTS,
                json!({
                    "sessionId": target, "afterSeq": after, "limit": 256,
                    "kinds": ["_acpmux/message"]
                }),
            )
            .await
            .map_err(|e| (e.message, Next::Retry))?;
        let events = page
            .get("events")
            .and_then(Value::as_array)
            .ok_or_else(|| ("peer returned no message page".to_owned(), Next::Retry))?;
        for event in events {
            let msg = &event["msg"];
            if event["kind"] == "_acpmux/message"
                && msg["messageId"] == intent["messageId"]
                && msg["sessionId"] == target
                && msg.pointer("/sender/sessionId").and_then(Value::as_str) == Some(caller)
            {
                if !hub.append_sender_message_event(
                    &source.id,
                    intent["sender"].clone(),
                    intent["text"].as_str().unwrap_or_default().to_owned(),
                    intent["messageId"].as_str().unwrap_or_default().to_owned(),
                    msg["at"].as_u64().unwrap_or_else(crate::store::now_ms),
                    target_peer,
                    &target,
                ) {
                    return Err((
                        "cannot persist sender message projection".to_owned(),
                        Next::Retry,
                    ));
                }
                return Ok(json!({"sessionId": target, "promptId": delivery.prompt_id(),
                                 "recovered": true}));
            }
        }
        if page.get("hasMore").and_then(Value::as_bool) != Some(true) {
            return Err(("the receiver has not recorded this message".to_owned(), Next::Retry));
        }
        let next = events.iter().filter_map(|e| e["seq"].as_u64()).max().unwrap_or(after);
        if next <= after {
            return Err(("peer message page did not advance".to_owned(), Next::Retry));
        }
        after = next;
    }
}

/// Settle only after the caller has written the sender-side message projection.
pub(super) fn forward_accepted(hub: &Arc<Hub>, id: &str, accepted: Value, stored: bool) {
    hub.outbox.update(id, |d| {
        if d.request.pointer("/_meta/acpmux/forwardProjection").is_none()
            || d.state == State::Delivered
        {
            return;
        }
        d.state = if stored { State::Delivered } else { State::Held };
        d.accepted = Some(accepted);
        d.error = None;
        crate::attach::strip(&mut d.request);
    });
    if !stored {
        spawn(hub.clone(), id.to_owned());
    }
}

/// Peer saw the prompt id before (`peer_forward.rs` `is_duplicate`), maybe as another
/// message. Record nothing: check the receiver's journal for our message id, record only
/// if held, fail when retries run out.
pub(super) fn forward_unconfirmed(hub: &Arc<Hub>, id: &str) {
    hub.outbox.update(id, |d| {
        if d.request.pointer("/_meta/acpmux/forwardProjection").is_none() || d.settled() {
            return;
        }
        d.state = State::Held;
        d.accepted = None;
        d.error = Some("the peer took this prompt id before; reading its journal".into());
    });
    if hub.outbox.get(id).is_some_and(|d| !d.settled()) {
        spawn(hub.clone(), id.to_owned());
    }
}

pub(super) fn forward_refused(hub: &Arc<Hub>, id: &str, error: &RpcError) {
    hub.outbox.update(id, |d| {
        // Post-acceptance turn failures never undo delivery.
        if d.settled() || d.accepted.is_some() {
            return;
        }
        // A refusal may beat its acceptance notice (steer-only prompt taken, then refused):
        // only the receiver's journal settles it (`reconcile_forward`).
        d.state = State::Held;
        d.error = Some(error.message.clone());
    });
    // It may have reached the peer: reconcile its journal, never resend.
    if hub.outbox.get(id).is_some_and(|d| !d.settled()) {
        spawn(hub.clone(), id.to_owned());
    }
}

/// Deduped onto an earlier delivery: drop uploads only this send named
/// (`attach::blocks_for`), here or on the chat's peer, each cancel with its owner token.
async fn drop_own_uploads(hub: &Arc<Hub>, new: &Delivery, kept: &Delivery) {
    let blocks = |d: &Delivery| {
        d.request.get("prompt").and_then(Value::as_array).cloned().unwrap_or_default()
    };
    let keep = crate::prompt_uploads::upload_ids(&blocks(kept));
    let own = crate::prompt_uploads::owned_refs(&blocks(new));
    let spelled = |id: &str| uuid::Uuid::try_parse(id).map(|id| id.to_string()).ok();
    for (upload, token) in
        own.into_iter().filter(|(id, _)| spelled(id).is_some_and(|id| !keep.contains(&id)))
    {
        if let Ok(session) = hub.resolve(&new.target) {
            let params = json!({"uploadId": upload, "ownerToken": token});
            let id = session.id.clone();
            let _ =
                tokio::task::spawn_blocking(move || crate::hub::file_uploads::cancel(&id, &params))
                    .await;
        } else if let Some((peer, id, _)) = hub.resolve_remote(&new.target) {
            let params = json!({"sessionId": id, "uploadId": upload, "ownerToken": token});
            let _ = peer.request(method::MUX_FILE_PUT_CANCEL, params).await;
        }
    }
}

/// The most `send_status {list: true}` answers.
const LIST_LIMIT: usize = 200;

async fn status(hub: &Arc<Hub>, conn: &Arc<Conn>, params: &Value) -> Result<Value, RpcError> {
    // `{stats: true}` (`hub/outbox_stats.rs`): counts only, no targets, so any conn reads.
    if params.get("stats").and_then(Value::as_bool) == Some(true) {
        return Ok(json!({"stats": hub.outbox.stats()}));
    }
    // `{list: true, caller?, limit?}`: pending messages newest first, as statuses; unix
    // socket only (names targets).
    if params.get("list").and_then(Value::as_bool) == Some(true) {
        if conn.origin != Origin::Local {
            return Err(crate::hub::outbox::local_only());
        }
        let caller = str_param(params, "caller");
        let limit = params
            .get("limit")
            .and_then(Value::as_u64)
            .map_or(LIST_LIMIT, |n| usize::try_from(n).unwrap_or(LIST_LIMIT).min(LIST_LIMIT));
        let (deliveries, pending) = hub.outbox.list(caller, limit);
        let deliveries: Vec<Value> = deliveries.iter().map(Delivery::status).collect();
        return Ok(
            json!({"deliveries": deliveries, "pending": pending, "stats": hub.outbox.stats()}),
        );
    }
    let id = str_param(params, "deliveryId")
        .ok_or_else(|| RpcError::invalid_params("deliveryId is required"))?;
    if id.starts_with(super::mesh_send::PREFIX)
        && let Some(reply) = super::mesh_relay::read::mesh_status(hub, conn, id).await
    {
        return reply;
    }
    let status = outbox_status(hub, id, params).await?;
    match hub.outbox.get(id) {
        Some(delivery) if delivery.settled() => {
            Ok(relayed_status(hub, conn, &delivery, status).await)
        }
        _ => Ok(status),
    }
}

/// `_acpmux/send_status` for outbox `id`.
async fn outbox_status(hub: &Arc<Hub>, id: &str, params: &Value) -> Result<Value, RpcError> {
    let wait = params.get("waitMs").and_then(Value::as_u64).unwrap_or(0).min(MAX_STATUS_WAIT_MS);
    // `firstAttempt`: also end once a failed attempt awaits retry (down peer), on a hub probe
    // (`hub_waiting`), or with every slot held (slow hub, 30 s): waiting tells nothing.
    // Was `send --no-wait` p99 520 ms (hubslow duress, 2026-11-29).
    let first = params.get("firstAttempt").and_then(Value::as_bool) == Some(true);
    let deadline = tokio::time::Instant::now() + Duration::from_millis(wait);
    loop {
        let changed = hub.outbox.changed.notified();
        let delivery = hub.outbox.get(id).ok_or_else(|| {
            RpcError::invalid_params(format!("no delivery {id}"))
                .with_data(json!({"reason": "outbox.unknown", "deliveryId": id}))
        })?;
        let retrying = first
            && (delivery.state == State::Queued
                && (delivery.attempts > 0 || hub.outbox_attempts.available_permits() == 0)
                || hub_waiting(&delivery));
        if delivery.settled() || retrying || tokio::time::Instant::now() >= deadline {
            return Ok(delivery.status());
        }
        let _ = tokio::time::timeout_at(deadline, changed).await;
    }
}

/// Hub refused at send (`mesh_send::post_or_queue`: 5xx, no answer in `INLINE_WAIT`, shut
/// gate); only the relay reposts, maybe probing for all of `RELAY_WAIT` (`hubslow`), so a
/// quick wait gains nothing. Was p99 521 ms (24/100 sends; `all` 748 ms).
fn hub_waiting(delivery: &Delivery) -> bool {
    !delivery.settled() && delivery.relay_post.is_some() && delivery.error.is_some()
}

/// Hub's status once relayed, else (or if silent) `own`.
async fn relayed_status(
    hub: &Arc<Hub>,
    conn: &Arc<Conn>,
    delivery: &Delivery,
    own: Value,
) -> Value {
    let relayed = delivery.accepted.as_ref().and_then(|a| a.get("relayDeliveryId"));
    let (Some(relay), Some(mesh)) = (relayed.and_then(Value::as_str), hub.mesh.get()) else {
        return own;
    };
    match super::mesh_send::status(hub, conn, &mesh, relay).await {
        Ok(mut status) => {
            // For `acpmux send`: steered, session.
            if let (Some(accepted), Some(kept)) = (
                status.get_mut("accepted").and_then(Value::as_object_mut),
                delivery.accepted.as_ref(),
            ) {
                for key in ["steer", "sessionId"] {
                    if let Some(v) = kept.get(key).filter(|v| !v.is_null()) {
                        accepted.insert(key.into(), v.clone());
                    }
                }
            }
            status.set("deliveryId", json!(delivery.id));
            status.set("relayDeliveryId", json!(relay));
            status.set("target", json!(delivery.target));
            status
        }
        Err(_) => own,
    }
}

/// Delivers the ones a restart left unsettled (`Hub` `outbox.open`).
pub fn resume(hub: &Arc<Hub>, pending: Vec<Delivery>) {
    for delivery in pending {
        spawn(hub.clone(), delivery.id);
    }
}

fn spawn(hub: Arc<Hub>, id: String) {
    if !hub.outbox.start_delivery(&id) {
        return;
    }
    tokio::spawn(async move {
        struct Running(Arc<Hub>, String);
        impl Drop for Running {
            fn drop(&mut self) {
                self.0.outbox.end_delivery(&self.1);
            }
        }
        let _running = Running(hub.clone(), id.clone());
        deliver(&hub, &id).await;
    });
}

async fn deliver(hub: &Arc<Hub>, id: &str) {
    let mut delays = RETRY_DELAYS_SECS.iter();
    // The wait after the schedule ran out, doubled each time (`retry_delay`).
    let mut tail = 0u64;
    // How many moves of its chat this delivery followed (`Next::Moved`).
    let mut moves_followed = 0u32;
    // When it first found its chat mid-move (`Next::Moving`).
    let mut moving_since: Option<std::time::Instant> = None;
    loop {
        let Ok(permit) = hub.outbox_attempts.acquire().await else { return };
        let Some(delivery) = hub.outbox.get(id) else { return };
        if delivery.settled() {
            return;
        }
        // Owner wrote its records: taken, never resent, open on them (`hub/open_delivery.rs`).
        if delivery.proof.is_some() && delivery.pin.is_some() {
            hub.outbox.update(id, |d| {
                if !d.settled() {
                    let (pin, answer) = (d.pin.clone(), json!({"proven": true}));
                    crate::hub::open_delivery::accepted(d, pin, answer);
                }
            });
            return;
        }
        // Past its day (a restart resumes old ones too): failed, never sent this late.
        if expired(&delivery, crate::store::now_ms()) {
            let saved = hub.outbox.update_saved(id, |d| {
                if !d.settled() {
                    d.state = State::Failed;
                    let last =
                        d.error.take().map(|e| format!("; last error: {e}")).unwrap_or_default();
                    d.error = Some(format!("not delivered within a day of being sent{last}"));
                    crate::attach::strip(&mut d.request);
                }
            });
            // Its bytes go once the file says it failed: a restart reads it open otherwise.
            if saved && let Some(path) = hub.outbox.attachments_path(&delivery) {
                forget_attachments(path).await;
            }
            return;
        }
        // Behind an earlier send (`AFTER_KEY`): waits, woken on change or periodically.
        let changed = hub.outbox.changed.notified();
        tokio::pin!(changed);
        changed.as_mut().enable();
        if delivery.waits_behind(&hub.outbox).is_some() {
            drop(permit);
            let _ = tokio::time::timeout(AFTER_RECHECK, changed).await;
            continue;
        }
        // Armed first (`notify_waiters` misses later waits): a mid-attempt ready counts.
        let ready = hub.outbox.peer_ready.notified();
        tokio::pin!(ready);
        ready.as_mut().enable();
        // Shared `peer_ready`: this peer's count (`Outbox::note_peer_ready`) says if ours (no `/`: never).
        let ready_seen = own_ready_count(&hub.outbox, &delivery.target);
        // `Gate::opened` (`mesh_gate.rs`): hub-carried retry at once (RFD 0086 item 2).
        let opened = hub.mesh.gate().opened.notified();
        tokio::pin!(opened);
        opened.as_mut().enable();
        // This attempt asked the team hub (or its gate kept it from asking).
        let mut relayed = false;
        let attempt = delivery.attempts + 1;
        // Saved as maybe sent, pinned, first: unsaved never goes (#37284 review at a088585e).
        let mut saved = hub.outbox.update_saved(id, |d| {
            if !d.settled() {
                start_attempt(d, attempt);
            }
        });
        if hub.outbox.get(id).is_none_or(|d| d.settled()) {
            return;
        }
        let mut request = delivery.request.clone();
        // Ordering for this outbox alone: the receiver never sees it.
        if let Some(mux) = request.pointer_mut("/_meta/acpmux").and_then(Value::as_object_mut) {
            mux.remove(crate::hub::outbox::AFTER_KEY);
        }
        // Retries ask for the first's outcome.
        if attempt > 1
            && let Some(mux) = request.pointer_mut("/_meta/acpmux").and_then(Value::as_object_mut)
        {
            mux.insert("resend".into(), json!(true));
        }
        // Link took none (`Delivery::never_sent`).
        let mut link_unsent = true;
        // Via `ssh_carry.rs`: open on no link.
        let mut by_ssh = false;
        // Pinned peer session: read and saved before the first attempt (survives a crash), fixed
        // once one may have reached the peer (`open_delivery.rs`); released if none did.
        let projection = request.pointer("/_meta/acpmux/forwardProjection").is_some();
        let fresh_pin = delivery.pin.is_none();
        let pin = if projection {
            None
        } else {
            delivery.pin.clone().or_else(|| crate::hub::open_delivery::pin(hub, &delivery.target))
        };
        if fresh_pin && pin.is_some() {
            saved &= hub.outbox.update_saved(id, |d| d.pin.clone_from(&pin));
        }
        let outcome = if !saved {
            // Nothing went on the link.
            Err(("the outbox could not be saved; tried again".to_owned(), Next::Retry))
        } else if request.pointer("/_meta/acpmux/forwardProjection").is_some() {
            // Projection: reconcile, never the link.
            link_unsent = false;
            tokio::time::timeout(ATTEMPT_WAIT, reconcile_forward(hub, &delivery))
                .await
                .unwrap_or_else(|_| Err(("peer message lookup timed out".into(), Next::Retry)))
        } else if delivery.relay_post.is_some() {
            // The hub may hold it: only the relay retries it, so it is never sent twice.
            relayed = true;
            relay_or_direct(hub, &delivery).await.unwrap_or_else(|| {
                let key = delivery.relay_post.as_ref().map_or("", |m| m.idempotency_key.as_str());
                let why = format!(
                    "the mesh relay is off here; the team hub may hold it (key {key}), so it is not sent again another way"
                );
                Err((why, Next::Retry))
            })
        } else {
            crate::hub::open_delivery::name_generation(&mut request, pin.as_ref());
            let caller = Caller::of(&delivery);
            let mut outcome = attempt_once(hub, caller, request, Origin::Local).await;
            link_unsent = matches!(outcome, Err((_, Next::Unsent)));
            // Link still down later: try an ssh login (`ssh_carry.rs`). Taken: done. Maybe
            // reached: only resent by prompt id, never via the relay.
            if link_unsent
                && attempt >= super::ssh_carry::CARRY_FROM_ATTEMPT
                && let Some(carry) = super::ssh_carry::carry(hub, &delivery).await
            {
                let error = outcome.err().map(|(e, _)| e).unwrap_or_default();
                outcome = match carry {
                    super::ssh_carry::Carry::Taken(answer) => {
                        by_ssh = true;
                        Ok(answer)
                    }
                    super::ssh_carry::Carry::Maybe(why) => {
                        link_unsent = false;
                        Err((format!("{error}; ssh carry: {why}"), Next::Retry))
                    }
                    super::ssh_carry::Carry::NotTaken(why) => {
                        Err((format!("{error}; ssh carry: {why}"), Next::Unsent))
                    }
                };
            }
            match outcome {
                // Nothing has reached the target: the mesh relay carries it when it can.
                Err((error, Next::Unsent)) if delivery.never_sent => {
                    relayed = true;
                    match relay_or_direct(hub, &delivery).await {
                        Some(Ok(accepted)) => Ok(accepted),
                        Some(Err((why, next))) => Err((format!("{error}; {why}"), next)),
                        None => Err((error, Next::Unsent)),
                    }
                }
                // `HOST/ID` only the hub reaches (`follow_move`): the hub carries it, not a
                // local "no session".
                Err((error, Next::NoSession)) if hub.mesh_only_host(&delivery.target) => {
                    relayed = true;
                    match relay_or_direct(hub, &delivery).await {
                        Some(outcome) => outcome,
                        None => Err((error, Next::NoSession)),
                    }
                }
                outcome => outcome,
            }
        };
        match outcome {
            Ok(accepted) => {
                // Peer may lose it with its disk until the owner's copy holds it
                // (`hub/open_delivery.rs`): open till then. ssh/direct-taken: far daemon's.
                let direct = accepted.get("via").and_then(Value::as_str) == Some("direct");
                let pin = if by_ssh || direct { None } else { pin };
                let open = pin.is_some();
                let saved = hub.outbox.update_saved(id, |d| {
                    crate::hub::open_delivery::accepted(d, pin, accepted);
                    // Settled: drop attachment bytes (`attach.rs`); open: keep for resend.
                    if !open {
                        crate::attach::strip(&mut d.request);
                    }
                });
                if saved
                    && !open
                    && let Some(path) = hub.outbox.attachments_path(&delivery)
                {
                    forget_attachments(path).await;
                }
                return;
            }
            Err((error, next)) => {
                // A ready link ends the wait only if this attempt never left or the peer had not
                // listed sessions; a taken one waits its full delay, lest a flapping link resend it.
                let mut wake_on_ready = link_unsent;
                // No session: fail with nearest names, unless the machine is down or not
                // relisted (retry).
                let (error, next) = match next {
                    Next::NoSession if hub.peer_down_for(&delivery.target).is_some() => {
                        wake_on_ready = true;
                        (error, Next::Unsent)
                    }
                    Next::NoSession if !hub.no_session_is_final(&delivery.target) => {
                        wake_on_ready = true;
                        (error, Next::Retry)
                    }
                    // A moved chat keeps its id; the hub's book finds it (closed copy keeps only
                    // the first hop, `movedTo`).
                    Next::NoSession => {
                        if let Some(to) = moved_on(hub, &delivery.target).await
                            && follow_move(hub, id, &to, moves_followed)
                        {
                            moves_followed += 1;
                            continue;
                        }
                        let (text, _) = hub.no_session_text(&delivery.target);
                        (format!("{NO_SESSION_PREFIX}{text}"), Next::NoSession)
                    }
                    // Remade since read. First attempt: retry. Later: the old session may have
                    // taken it, so fail, saying why.
                    Next::Stale if fresh_pin => {
                        hub.outbox.update(id, |d| d.pin = None);
                        (error, Next::Retry)
                    }
                    Next::Stale => (error, Next::Fail),
                    // Moved before running: follow, same prompt id (runs once); too many moves
                    // fails, naming the last.
                    Next::Moved(to) => {
                        if follow_move(hub, id, &to, moves_followed) {
                            moves_followed += 1;
                            continue;
                        }
                        let why = format!("{error}; followed {moves_followed} moves, last to {to}");
                        (why, Next::Fail)
                    }
                    // Sibling daemon here: its outbox takes over; silence retries.
                    Next::MovedToSocket { socket, session } => {
                        let handoff = hand_to_socket(&delivery, &socket, &session);
                        match tokio::time::timeout(ATTEMPT_WAIT, handoff).await.unwrap_or_else(
                            |_| {
                                Err(format!(
                                    "the daemon at {socket} did not answer within {} s",
                                    ATTEMPT_WAIT.as_secs()
                                ))
                            },
                        ) {
                            // Files stay for the sibling; the settled sweep removes them.
                            Ok(accepted) => {
                                hub.outbox.update_saved(id, |d| {
                                    crate::hub::open_delivery::accepted(d, None, accepted);
                                });
                                return;
                            }
                            Err(why) => (format!("{error}; {why}"), Next::Retry),
                        }
                    }
                    // Mid-move: fast retry until `expired`.
                    Next::Moving
                        if moving_since.get_or_insert_with(std::time::Instant::now).elapsed()
                            > MOVING_FAST_FOR =>
                    {
                        (error, Next::Retry)
                    }
                    Next::Moving => {
                        hub.outbox.update(id, |d| {
                            if !d.settled() {
                                d.state = State::Queued;
                                d.error = Some(error.clone());
                            }
                        });
                        drop(permit);
                        tokio::time::sleep(MOVING_RETRY).await;
                        continue;
                    }
                    next => (error, next),
                };
                wake_on_ready |= next == Next::Unsent;
                let delay = matches!(next, Next::Retry | Next::Unsent)
                    .then(|| retry_delay(&mut delays, &mut tail, &delivery, crate::store::now_ms()))
                    .flatten();
                // Pin: the generation an attempt may have reached; kept only once one reaches
                // the peer, so a remade session isn't failed stale (review of #37284 at
                // c4a6f4e7, F3).
                let drop_pin = !hub.at_c4a6();
                hub.outbox.update(id, |d| {
                    if d.settled() {
                        return;
                    }
                    d.never_sent = delivery.never_sent && link_unsent;
                    if drop_pin && d.never_sent && d.relay_post.is_none() {
                        d.pin = None;
                    }
                    d.state = match (next, delay) {
                        (Next::Held, _) => State::Held,
                        (_, Some(_)) if d.projection_only() => State::Held,
                        (_, Some(_)) => State::Queued,
                        _ => State::Failed,
                    };
                    d.error = Some(error);
                    if d.settled() {
                        crate::attach::strip(&mut d.request);
                    }
                });
                if hub.outbox.get(id).is_none_or(|d| d.state == State::Delivered) {
                    return;
                }
                let Some(secs) = delay else {
                    if let Some(path) = hub.outbox.attachments_path(&delivery) {
                        forget_attachments(path).await;
                    }
                    return;
                };
                // A ready peer link ends the wait (`Outbox::peer_ready`). Projection intents keep
                // their bounded schedule and full delays, so other peers' reconnects or a restart
                // cannot burn their retries; a message never waits past its day.
                //
                // A hub-carried delivery (its key dedups a re-post) wakes when the hub's gate
                // opens. One a shut gate held waits for the gate's next probe (plus jitter) or any
                // hub post, so twenty sends refused in one window go together, in order
                // (`waits_behind`), not one per window (RFD 0049 R1).
                let own = retry_sleep(&delivery, secs, crate::store::now_ms());
                let by_hub = hub.outbox.get(id).is_some_and(|d| d.relay_post.is_some());
                let behind_gate = !delivery.projection_only() && relayed && hub.mesh.gate().shut();
                let wait = match hub.mesh.gate().reopens_at().filter(|_| behind_gate) {
                    Some(at) => own.min(gate_wait(at, crate::peer_link::jitter())),
                    None => own,
                };
                drop(permit);
                let sleep = tokio::time::sleep(wait);
                tokio::pin!(sleep);
                let on_ready = !delivery.projection_only() && wake_on_ready;
                // An unlisted name waits its own back-off: waking on other posts would burn
                // [`UNKNOWN_RECIPIENT_ATTEMPTS`].
                let unlisted = hub
                    .outbox
                    .get(id)
                    .is_some_and(|d| d.error.as_deref().is_some_and(|e| e.contains(UNLISTED)));
                let on_open = !delivery.projection_only() && (by_hub || behind_gate) && !unlisted;
                // A gate wake tries only as the gate's probe (`Gate::claim_ahead`); the rest
                // re-wait. A hub failing most posts flaps the gate: 2026-11-28, at 503
                // mesh.unavailable for hours, acpmux-outbox did 250-280 requests a minute and the
                // daemon 150% CPU on six machines.
                let own_at = sleep.deadline() + own.saturating_sub(wait);
                let gate_next = || match hub.mesh.gate().reopens_at() {
                    Some(at) => own_at.min(at + GATE_JITTER.mul_f64(crate::peer_link::jitter())),
                    None => own_at,
                };
                loop {
                    tokio::select! {
                        () = &mut sleep => {
                            if tokio::time::Instant::now() >= own_at
                                || hub.mesh.gate().claim_ahead()
                            {
                                break;
                            }
                            sleep.as_mut().reset(gate_next());
                        }
                        () = &mut opened, if on_open => {
                            opened.set(hub.mesh.gate().opened.notified());
                            opened.as_mut().enable();
                            // Spread so a first failure shuts the gate.
                            tokio::time::sleep(GATE_JITTER.mul_f64(crate::peer_link::jitter()))
                                .await;
                            if hub.mesh.gate().claim_ahead() {
                                break;
                            }
                            sleep.as_mut().reset(gate_next());
                        }
                        () = &mut ready, if on_ready => {
                            // `peer_ready` fires for any peer; waking on another's flap retried (and
                            // ssh-carried) the whole queue. Only this target's peer, ready or listed since
                            // arming and up now, ends it (review of #53719, F1). Re-armed before the look
                            // so no ready is missed.
                            ready.set(hub.outbox.peer_ready.notified());
                            ready.as_mut().enable();
                            if !own_ready_since(&hub.outbox, ready_seen.as_ref()) {
                                continue;
                            }
                            let Ok(_permit) = hub.outbox_attempts.acquire().await else { return };
                            if hub.peer_down_for(&delivery.target).is_none() {
                                break;
                            }
                        }
                    }
                }
            }
        }
    }
}

/// `target`'s peer and its ready/listed count (`Outbox::note_peer_ready`) at arming.
/// None when no `/` names a peer.
fn own_ready_count(outbox: &crate::hub::outbox::Outbox, target: &str) -> Option<(String, u64)> {
    let (peer, rest) = target.split_once('/')?;
    (!peer.is_empty() && !rest.is_empty()).then(|| (peer.to_owned(), outbox.peer_ready_count(peer)))
}

/// Whether [`own_ready_count`]'s peer was ready or listed since.
fn own_ready_since(outbox: &crate::hub::outbox::Outbox, seen: Option<&(String, u64)>) -> bool {
    seen.is_some_and(|(peer, count)| outbox.peer_ready_count(peer) != *count)
}

/// `peer`'s link `link` is ready, journals restored (`hub/peer_snapshot/restore.rs`; `ends`:
/// each session's generation and `lastSeq`). Each open delivery (`hub/open_delivery.rs` `step`),
/// oldest first: failed if lapsed or another generation; closed if proof held; left if proven;
/// else resent by prompt id to its pin. Batches of [`REDELIVER_BATCH`] while up; next link
/// resumes after the last reached. Resends wait [`ATTEMPT_WAIT`] of silence.
/// `since`: kept copies' proof starts (`Store::ahead`); unkept proven ones resend (`od::unproven`).
pub(crate) fn redeliver_open(
    hub: &Arc<Hub>,
    peer: &str,
    link: (u64, u64),
    ends: HashMap<String, (u64, u64)>,
    since: crate::hub::open_delivery::Since,
) {
    let open: Vec<Delivery> = hub
        .outbox
        .open_on_peers()
        .into_iter()
        .filter(|d| d.pin.as_ref().is_some_and(|p| p.peer == peer))
        .collect();
    let open = one_per_prompt(open);
    if open.is_empty() {
        return;
    }
    let scope = &hub.scope;
    let (hub, peer) = (hub.clone(), peer.to_owned());
    scope.spawn_until_cancelled("peer-redeliver-open", async move {
        let on_link = || hub.peer_on_link(&peer, link);
        let from = cursor(&hub).get(&peer).cloned();
        let one = |d: Delivery| {
            let (hub, peer, ends, since) = (hub.clone(), peer.clone(), &ends, &since);
            async move {
                let Ok(_permit) = hub.outbox_attempts.acquire().await else { return };
                if !hub.peer_on_link(&peer, link) {
                    return;
                }
                if let Some(live) = hub.outbox.get(&d.id)
                    && live.open_on_peer
                    && live.pin == d.pin
                {
                    redeliver_one(&hub, &live, link, (ends, since)).await;
                }
                cursor(&hub).insert(peer, (d.created_at, d.id.clone()));
            }
        };
        redeliver_all(open, from, on_link, one).await;
    });
}

/// `open`, oldest per prompt id and pin: the machine answers repeats of an id with its
/// first outcome. No prompt id: kept.
fn one_per_prompt(mut open: Vec<Delivery>) -> Vec<Delivery> {
    open.sort_by(|a, b| (a.created_at, &a.id).cmp(&(b.created_at, &b.id)));
    let mut seen = std::collections::HashSet::new();
    open.retain(|d| {
        let session = d.pin.as_ref().map(|p| p.session.clone()).unwrap_or_default();
        d.prompt_id().is_empty() || seen.insert((d.prompt_id().to_owned(), session))
    });
    open
}

fn cursor(hub: &Hub) -> std::sync::MutexGuard<'_, HashMap<String, (u64, String)>> {
    hub.outbox.redelivered_to.lock().unwrap_or_else(|e| e.into_inner())
}

/// Per-link batch; between batches, re-read the link and yield.
const REDELIVER_BATCH: usize = 256;

/// Runs `one` over `open` past `from`, wrapping, in [`REDELIVER_BATCH`] batches
/// while `on_link` holds; counts runs.
async fn redeliver_all<F, Fut>(
    mut open: Vec<Delivery>,
    from: Option<(u64, String)>,
    on_link: impl Fn() -> bool,
    mut one: F,
) -> usize
where
    F: FnMut(Delivery) -> Fut,
    Fut: std::future::Future<Output = ()>,
{
    open.sort_by(|a, b| (a.created_at, &a.id).cmp(&(b.created_at, &b.id)));
    let after = from.map_or(0, |(at, id)| {
        open.iter().position(|d| (d.created_at, d.id.as_str()) > (at, id.as_str())).unwrap_or(0)
    });
    open.rotate_left(after);
    let mut ran = 0;
    for batch in open.chunks(REDELIVER_BATCH) {
        for d in batch {
            if !on_link() {
                return ran;
            }
            one(d.clone()).await;
            ran += 1;
        }
        tokio::task::yield_now().await;
    }
    ran
}

/// One open delivery of a link's redelivery (`redeliver_open`).
async fn redeliver_one(
    hub: &Arc<Hub>,
    d: &Delivery,
    link: (u64, u64),
    (ends, since): (&HashMap<String, (u64, u64)>, &crate::hub::open_delivery::Since),
) {
    use crate::hub::open_delivery::{self as od, Again, Step};
    let now = crate::store::now_ms();
    let Some(pin) = d.pin.clone() else { return };
    let mut step = od::step_after_restore(d, (now, link), (ends, since), hub.at_27f3());
    if step == Step::Check {
        let held = tokio::time::timeout(ATTEMPT_WAIT, hub.proof_held(d, link)).await;
        step = od::checked(held.unwrap_or(None));
    }
    match step {
        Step::Lapse => {
            let lapsed = crate::hub::outbox::OPEN_LAPSED.to_owned();
            close_open(hub, d, |d| d.fail_open(lapsed)).await;
        }
        Step::Stale => {
            tracing::warn!(delivery = %d.id, "a proven delivery's session is another generation now");
            close_open(hub, d, |d| d.fail_open(od::STALE.to_owned())).await;
        }
        Step::Lost => {
            tracing::warn!(delivery = %d.id, "a proven delivery's machine holds another history");
            close_open(hub, d, |d| d.fail_open(od::LOST.to_owned())).await;
        }
        Step::Release => close_open(hub, d, od::release).await,
        Step::Wait | Step::Check => {}
        // Already final there: closed (`done_on_peer`).
        Step::Again if od::done_on_peer(d) => close_open(hub, d, od::release).await,
        Step::Again | Step::Unproven => {
            if step == Step::Unproven {
                // Proof nothing holds (review of #37284 at 27f3761b, F1): resend.
                tracing::warn!(delivery = %d.id, "a proof no machine holds; delivered again");
                hub.outbox.update(&d.id, od::unprove);
            }
            // One resend per backoff step (`od::resend_due`), claimed so two links send once;
            // read first: no write.
            if !hub.outbox.get(&d.id).is_some_and(|live| od::resend_due(&live, now)) {
                return;
            }
            let mut claimed = false;
            hub.outbox.update(&d.id, |live| claimed = od::claim_resend(live, now));
            if !claimed {
                return;
            }
            // Pinned id, not name (#37284 at 4bce04df, F2).
            let request = od::again_request(d, &pin);
            let again = match attempt_once(hub, Caller::of(d), request, Origin::Local).await {
                Ok(answer) => Again::Taken(answer),
                Err((error, Next::Fail | Next::NoSession | Next::Stale)) => Again::Refused(error),
                Err(_) => Again::Unknown,
            };
            if let Again::Refused(error) = &again {
                tracing::warn!(delivery = %d.id, "a delivery again was refused: {error}");
            }
            let mut settled = false;
            hub.outbox.update(&d.id, |d| settled = od::after_again(d, again));
            if settled {
                close_open(hub, d, |_| {}).await;
            }
        }
    }
}

/// Settles `d` via `f`; drops its attachment bytes and files.
async fn close_open(hub: &Arc<Hub>, d: &Delivery, f: impl FnOnce(&mut Delivery)) {
    let saved = hub.outbox.update_saved(&d.id, |d| {
        f(d);
        crate::attach::strip(&mut d.request);
    });
    // Bytes go once saved closed (#37284 at a088585e); a restart reading it open needs
    // them. `Outbox::open` sweeps orphans.
    if saved && let Some(path) = hub.outbox.attachments_path(d) {
        forget_attachments(path).await;
    }
}

/// Next sleep: `secs`, capped for a message at its day's end ([`RETRY_FOR_MS`]).
fn retry_sleep(delivery: &Delivery, secs: u64, now: u64) -> Duration {
    let delay = Duration::from_secs(secs);
    if delivery.projection_only() {
        return delay;
    }
    let left = delivery.created_at.saturating_add(RETRY_FOR_MS).saturating_sub(now);
    delay.min(Duration::from_millis(left))
}

/// Max jitter on a gated send's wake, spreading the queue.
const GATE_JITTER: Duration = Duration::from_millis(250);

fn gate_wait(reopens_at: tokio::time::Instant, jitter: f64) -> Duration {
    let left = reopens_at.saturating_duration_since(tokio::time::Instant::now());
    left + GATE_JITTER.mul_f64(jitter.clamp(0.0, 1.0))
}

/// A message (not an intent) undelivered past [`RETRY_FOR_MS`].
fn expired(delivery: &Delivery, now: u64) -> bool {
    delivery.past_retry_window(now)
}

/// Next wait: [`RETRY_DELAYS_SECS`], then doubling (`tail`) to [`RETRY_FOR_MS`]: ~log2
/// of its day in attempts, not one per 15 min (`retry_sleep` cuts the last). Intents:
/// bounded schedule only. None: fail.
fn retry_delay(
    delays: &mut std::slice::Iter<'_, u64>,
    tail: &mut u64,
    delivery: &Delivery,
    now: u64,
) -> Option<u64> {
    if let Some(secs) = delays.next() {
        *tail = *secs;
        return Some(*secs);
    }
    let within = now < delivery.created_at.saturating_add(RETRY_FOR_MS);
    if !within || delivery.projection_only() {
        return None;
    }
    let last = RETRY_DELAYS_SECS.last().copied().unwrap_or(1);
    *tail = (*tail).max(last).saturating_mul(2);
    Some(*tail)
}

/// One relay attempt (`mesh_send.rs` `relay`). Hub checks keys first, so an outright refusal
/// holds none: the link may retry (`Next::Unsent`). A held-key refusal or maybe-left post
/// keeps it relay-only (`Delivery::relay_post`). None: no relay.
async fn relay_attempt(
    hub: &Arc<Hub>,
    delivery: &Delivery,
) -> Option<Result<Value, (String, Next)>> {
    let outcome = super::mesh_send::relay(hub, delivery).await?;
    Some(outcome.map_err(|e| {
        let held =
            matches!(e.code.as_deref(), Some("mesh.idempotency_conflict" | "mesh.not_found"));
        let passes = crate::mesh_retry::transient(&e, true);
        if hub_only(hub, &delivery.target) {
            // Hub-only route: its refusal is final; else retried via it on back-off.
            return if e.code.as_deref() == Some(super::mesh_send::BACKING_OFF) {
                // Not asked: the reason it waits is still the hub's last answer.
                let why = delivery.error.clone();
                (why.unwrap_or_else(|| super::mesh_send::waiting_reason(&e)), Next::Retry)
            } else if passes || held {
                (super::mesh_send::waiting_reason(&e), Next::Retry)
            } else if unknown_recipient_waits(&e, delivery.attempts + 1) {
                // Unlisted, not gone: heartbeat-fed book lags restarts (EAGAIN, not ENOENT).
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
    }))
}

/// [`relay_attempt`], or with the hub down a direct copy (`mesh_direct.rs`, RFD 0086): needs
/// `meshRelay.directSend`, a hub-only target we list, no hub post left
/// (`Delivery::relay_unreached`). Once `Delivery::direct_maybe` (saved first), only direct
/// retries, so the hub gets no second copy.
async fn relay_or_direct(
    hub: &Arc<Hub>,
    delivery: &Delivery,
) -> Option<Result<Value, (String, Next)>> {
    use super::mesh_direct::{self, Direct};
    if hub.outbox.get(&delivery.id).is_some_and(|d| d.direct_maybe) {
        return Some(direct_again(hub, delivery).await);
    }
    let outcome = relay_attempt(hub, delivery).await;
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
    // Saved first; a crash: direct-only.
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

/// Maybe sent direct: retried only direct, as only its prompt id dedups there.
async fn direct_again(hub: &Arc<Hub>, delivery: &Delivery) -> Result<Value, (String, Next)> {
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
        // An earlier copy may have run.
        Direct::NotRun(reason) | Direct::Maybe(reason) => wait(reason),
    }
}

/// The reason a kept delivery waits while the hub lists no session by its name.
const UNLISTED: &str = "the hub lists no session by that name yet (its machine may be paused, \
     restarting or between heartbeats); tried again before it fails";

/// Attempts on `mesh.unknown_recipient`: on [`RETRY_DELAYS_SECS`] (2, 5, 10, 30, 60, 120,
/// 300 s) eight span ~9 min, ~3 of the hub's 90 s heartbeat leases; an unheartbeated
/// machine is EAGAIN, not ENOENT. One lane VM (2026-11-23 to 11-25): all 3 of 69 failures,
/// on attempt two. A fresh refusal stays `no session` (`mesh_send.rs`): typos aren't kept.
const UNKNOWN_RECIPIENT_ATTEMPTS: u32 = 8;

/// An unlisted-name answer with [`UNKNOWN_RECIPIENT_ATTEMPTS`] left.
fn unknown_recipient_waits(e: &crate::mesh::HubError, attempt: u32) -> bool {
    e.code.as_deref() == Some("mesh.unknown_recipient") && attempt < UNKNOWN_RECIPIENT_ATTEMPTS
}

/// Not here, no peer lists it or is down.
fn hub_only(hub: &Hub, target: &str) -> bool {
    hub.resolve(target).is_err()
        && hub.resolve_remote(target).is_none()
        && hub.peer_down_for(target).is_none()
}

/// The record a restart resumes. A link attempt may hit the wire pre-crash: `never_sent`
/// false until the link refuses it unsent; relay-only leaves it.
fn start_attempt(d: &mut Delivery, attempt: u32) {
    d.state = if d.projection_only() { State::Held } else { State::Delivering };
    d.attempts = attempt;
    if d.relay_post.is_none() {
        d.never_sent = false;
    }
}

/// Deletes a settled delivery's kept attachments.
async fn forget_attachments(path: std::path::PathBuf) {
    let _ = tokio::task::spawn_blocking(move || crate::home_fs::remove_file(path)).await;
}

/// Kept send's session (`Delivery::caller`, `Delivery::unproven_caller`): proven or not.
#[derive(Clone, Copy, Debug)]
pub(super) enum Caller<'a> {
    Proven(&'a str),
    Unproven(&'a str),
    /// No session; no terminal declared.
    NotTerminal,
}

impl<'a> Caller<'a> {
    fn of(delivery: &'a Delivery) -> Option<Self> {
        delivery
            .caller
            .as_deref()
            .map(Caller::Proven)
            .or_else(|| delivery.unproven_caller.as_deref().map(Caller::Unproven))
            .or_else(|| delivery.not_terminal.then_some(Caller::NotTerminal))
    }
}

/// A no-turn duplicate taken by inbox, surge or hold (`hub/turns.rs` `first_acceptance`).
pub(crate) fn taken_without_turn(p: &Value) -> bool {
    ["inbox", "surgeHeld", "sessionHeld", "held"]
        .iter()
        .any(|k| p.get(*k) == Some(&Value::Bool(true)))
}

/// One attempt on an `origin` connection (unix socket, or a peer's for `mesh_relay.rs`),
/// held to its rules.
pub(super) async fn attempt_once(
    hub: &Arc<Hub>,
    caller: Option<Caller<'_>>,
    request: Value,
    origin: Origin,
) -> Result<Value, (String, Next)> {
    attempt(hub, caller, request, origin).await
}

/// Wake bounded by ATTEMPT_WAIT; the answer ends on silence (`IdleDeadline`, #55012).
async fn attempt(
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
            match tokio::time::timeout(ATTEMPT_WAIT, crate::machine_wake::wake(&config, &summary))
                .await
            {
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
    tokio::spawn(super::serve_outbox_connection(hub.clone(), in_rx, out_tx, origin));
    let mut hello = json!({
        "protocolVersion": 1,
        "clientCapabilities": {},
        "clientInfo": {"name": "acpmux-outbox", "version": crate::hub::VERSION},
        "_meta": crate::abi_hello::meta(),
    });
    if let Some(caller) = caller {
        // Unproven: no token, so bound unproven (`Conn::bind_person`).
        let (id, token) = match caller {
            Caller::Proven(id) => (Some(id), crate::hub::person::caller_token(id)),
            Caller::Unproven(id) => (Some(id), String::new()),
            Caller::NotTerminal => (None, String::new()),
        };
        // Never a terminal's: no owner's terminal send (`cli_caller.rs`).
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
    let lines = [
        Message::request(1, method::INITIALIZE, hello).to_line(),
        Message::request(2, method::SESSION_PROMPT, request).to_line(),
    ];
    for line in lines {
        if in_tx.send(line).await.is_err() {
            return Err(("this daemon's connection closed".into(), Next::Retry));
        }
    }
    let mut quiet = cmux_deadline::IdleDeadline::<tokio::time::Instant>::new(ATTEMPT_WAIT, None);
    loop {
        let line = tokio::select! {
            line = out_rx.recv() => line,
            () = tokio::time::sleep_until(quiet.end()) => {
                return Err((
                    format!("nothing heard for {} s", ATTEMPT_WAIT.as_secs()),
                    Next::Retry,
                ));
            }
        };
        quiet.progressed();
        let Some(line) = line else {
            return Err(("this daemon's connection closed".into(), Next::Retry));
        };
        match Message::parse(&line) {
            // A no-turn, no-receipt duplicate is in flight; its answer says. An inbox/hold-taken
            // one is taken (else redeliveries timed out every 120 s; 2026-11-25).
            Ok(Message::Notification { method: m, params: Some(p) })
                if m == method::MUX_PROMPT_ACCEPTED
                    && p.get("promptId").and_then(Value::as_str) == Some(prompt_id.as_str())
                    && !(p.get("duplicate") == Some(&Value::Bool(true))
                        && p.get("turnId").is_none_or(Value::is_null)
                        && !taken_without_turn(&p)) =>
            {
                return Ok(p);
            }
            Ok(Message::Response { id, result, error }) if id == 2 => {
                return match error {
                    None => Ok(result.unwrap_or(Value::Null)),
                    Some(e) => Err((e.message.clone(), next(&e))),
                };
            }
            Ok(Message::Response { id, error: Some(e), .. }) if id == 1 => {
                return Err((e.message, Next::Retry));
            }
            _ => {}
        }
    }
}

/// Paused pair holds; other refusals fail; transport errors retry.
fn next(e: &RpcError) -> Next {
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
    // Unsent (`peer_link::unreachable_error`).
    if reason == "peer_unreachable" {
        return Next::Unsent;
    }
    if reason == "stale_generation" {
        return Next::Stale;
    }
    // Not found there (ours or the peer's): retrying would repeat it.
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

/// Hands `delivery` to the sibling daemon at `socket` it moved to (as `session`) via its
/// `send_queue`, same prompt id, so its outbox owns it (repeats dedup). Answers its status.
/// Never our own socket.
async fn hand_to_socket(delivery: &Delivery, socket: &str, session: &str) -> Result<Value, String> {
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

/// Retargets delivery `id` (target and `sessionId`) to `to` (`HOST/SESSION`), dropping its
/// pin. The old copy refused before running, so the relay may carry it. False past
/// [`MAX_MOVES_FOLLOWED`] or if unsaved.
fn follow_move(hub: &Hub, id: &str, to: &str, followed: u32) -> bool {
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

/// The book's one live session with `target`'s id elsewhere; none without relay, past
/// [`BOOK_WAIT`], or not exactly one.
async fn moved_on(hub: &Hub, target: &str) -> Option<String> {
    let (_, id) = target.split_once('/').filter(|(h, id)| !h.is_empty() && !id.is_empty())?;
    let mesh = hub.mesh.get()?;
    let book = tokio::time::timeout(BOOK_WAIT, mesh.sessions()).await.ok()?.ok()?;
    super::send_check::qualified(&book, id).filter(|to| to != target)
}

/// How long `moved_on` waits for the book.
const BOOK_WAIT: Duration = Duration::from_secs(3);

/// Handed to a sibling daemon (`hand_to_socket`); a hand-back of its prompt id reopens it.
fn handed_away(d: &Delivery) -> bool {
    d.state == State::Delivered && d.accepted.as_ref().is_some_and(|a| a.get("handedTo").is_some())
}

#[cfg(test)]
#[path = "outbox_moved_next_tests.rs"]
mod moved_next_tests;

#[cfg(test)]
#[path = "outbox_book_follow_tests.rs"]
mod book_follow_tests;

#[cfg(test)]
#[path = "outbox_no_session_next_tests.rs"]
mod no_session_next_tests;

#[cfg(test)]
#[path = "outbox_retry_delay_tests.rs"]
mod retry_delay_tests;

#[cfg(test)]
#[path = "outbox_redeliver_tests.rs"]
mod redeliver_tests;

#[cfg(test)]
#[path = "outbox_forward_projection_tests.rs"]
mod forward_projection_tests;

#[cfg(test)]
#[path = "outbox_relay_tests.rs"]
mod relay_tests;

#[cfg(test)]
#[path = "outbox_hub_queue_tests.rs"]
mod hub_queue_tests;

#[cfg(test)]
#[path = "outbox_direct_tests.rs"]
mod direct_tests;
#[cfg(test)]
#[path = "lost_message_tests.rs"]
mod lost_message_tests;
