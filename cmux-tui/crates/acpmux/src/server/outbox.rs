//! `_acpmux/send_queue` and `_acpmux/send_status`: the transport `acpmux send --no-wait` uses
//! (`hub/outbox.rs` has the record and the design).
//!
//! `send_queue {request}` takes the `session/prompt` params the CLI would have sent, records them
//! and answers at once with the delivery id; only the unix socket may (the daemon sends them on
//! as the unix socket does). Each delivery then runs here: it opens a connection to this daemon,
//! as the sender's own session when the sender proved one (its caller token, minted again), and
//! sends the prompt there, so every rule of a direct send applies, and a peer's session is
//! forwarded as usual (`peer_forward.rs`). An attempt ends on the target's acceptance (or its
//! answer), on a refusal, or after [`ATTEMPT_WAIT`] with nothing heard. A connection error, a
//! peer that is down and a slow target are tried again after [`RETRY_DELAYS_SECS`], with the same
//! prompt id and `resend`, so a target that took the first attempt answers with it and never runs
//! it twice. A
//! refusal (no such session, the folder's trust, a bad prompt, a full agent pair) fails the
//! delivery at once, and a paused agent pair (`agent_pairs.rs`) leaves it `held` there: the
//! person's resume runs it, so it is never sent again from here.
//!
//! The mesh relay is a transport under this outbox, never a way around it. While a peer's link is
//! down and no attempt has left this daemon, an attempt that fails as not sent hands a text-only
//! delivery to the team hub, addressed to the session id the peer's last list named
//! (`mesh_send.rs` `relay`). The hub's receipt settles the delivery as delivered there; a
//! delivery the relay cannot carry (attachments, `--supersede`, a class) or a hub that refuses it
//! stays here and is tried again as before. A post whose answer was lost may have reached the
//! hub, so that delivery is tried again only through the relay, never on the peer's link too.
//!
//! An `ssh://` peer's machine is also reached by a plain ssh login while its link is down
//! (`ssh_carry.rs`): from the second attempt that finds the link down, the far CLI's own
//! `send --no-wait` takes the message under the delivery's prompt id. Taken there, the delivery
//! is delivered, pinned to no link, so a reconnect never sends it again.
//!
//! `send_status {deliveryId, waitMs?}` answers the delivery's state, after waiting up to
//! `waitMs` (at most [`MAX_STATUS_WAIT_MS`]) for it to settle. A target no one here resolves goes
//! to the mesh hub when the relay is on, and its status is the hub's receipt (`mesh_send.rs`).

use crate::no_panic::JsonExt;
use std::collections::HashMap;
use std::time::Duration;

use super::*;
use crate::hub::no_session::NO_SESSION_PREFIX;
use crate::hub::outbox::{Delivery, RETRY_DELAYS_SECS, RETRY_FOR_MS, RETRY_TAIL_CAP_SECS, State};

/// What an attempt that did not deliver leaves the delivery as.
#[derive(Debug, PartialEq)]
pub(super) enum Next {
    /// Tried again after the next delay.
    Retry,
    /// Tried again too, and known never to have left this daemon (a peer that is down): the
    /// mesh relay may carry it instead.
    Unsent,
    /// A refusal: failed, with its error.
    Fail,
    /// The target holds it for a paused agent pair.
    Held,
    /// The target's machine answered that it has no such session: failed at once, never tried
    /// again (a name that is no session's stays so; `hub/no_session.rs`).
    NoSession,
    /// The session the attempt named (`sessionCreatedAt`) is not the one under that id now (it
    /// was purged and made again): a first delivery reads the session again and tries again; a
    /// delivery again of a prompt that session took fails (`hub/open_delivery.rs`).
    Stale,
    /// The chat moved to another daemon (`transfer.moved`, its `movedTo`): nothing ran here, and
    /// the delivery follows it to this `HOST/SESSION` at once (`follow_move`).
    Moved(String),
    /// The chat moved to a sibling daemon on this machine (`session transfer --to SOCKET`:
    /// `movedTo {socket, sessionId}`, no host), which no `HOST/SESSION` reaches: the delivery is
    /// handed to that daemon's own outbox (`hand_to_socket`).
    MovedToSocket { socket: String, session: String },
    /// The chat is being moved right now (`transfer.moving`): tried again after
    /// [`MOVING_RETRY`], without spending a retry delay, until the move commits (then
    /// [`Next::Moved`]) or aborts (then it runs here).
    Moving,
}

/// How long a delivery to a chat in the middle of a move waits before it tries again. A move
/// freezes the chat only while its bundle is copied, so a short fixed wait keeps the message
/// right behind the chat instead of minutes behind it on the back-off.
const MOVING_RETRY: Duration = Duration::from_millis(250);

/// How long a delivery tries a chat mid-move every [`MOVING_RETRY`]. A move that takes longer
/// (a large bundle on a slow link, a stuck client its watch has not ended yet) is tried on the
/// usual back-off from then on.
const MOVING_FAST_FOR: Duration = Duration::from_secs(120);

/// How many moves one delivery follows in a row before it fails: a chat moving in a loop
/// (`movedTo` chains that point back) must not keep a message bouncing for its whole day.
const MAX_MOVES_FOLLOWED: u32 = 16;

/// How long one attempt waits for the target's acceptance with nothing heard from it: each line
/// the connection answers (a forward's progress, an update) starts it again, so an attempt that is
/// moving is never cut off. Leo, 2026-11-24: "if it's making good progress, it shiukd be allowed
/// to keep going?"
const ATTEMPT_WAIT: Duration = Duration::from_secs(120);
/// How often a delivery held behind another (`Delivery::waits_behind`) looks again when no
/// outbox change woke it.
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

/// A send's queueing, after its caller was checked: a local `send_queue`, or a peer's one-hop
/// relay (`hop_in`, `send_hop.rs`), which never hops again.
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
    // A shown sender goes to the address it decorates (`inbox::readdress`), a name nothing live
    // here answers to to who took it over, a peer that is down via the hub (`send_check.rs`).
    let (asked, target) = crate::hub::inbox::readdress(hub, &mut request, target);
    let (target, unchecked) = super::send_check::route(hub, &mut request, target).await?;
    // One text from a script to the whole fleet is refused before any of it leaves.
    if !hop_in {
        super::script_fanout::check(hub, conn, &request, &target)?;
    }
    // Team-scoped addresses are always hub-routed and are never resolved as
    // local session names. The mesh sender applies the team-messaging gate and address
    // validation before posting them.
    if target.starts_with('@') {
        if let Some(mesh) = hub.mesh.get() {
            return super::mesh_send::send(hub, conn, &mesh, &request, &target).await;
        }
        return Err(RpcError::invalid_params("team messaging requires a configured mesh relay")
            .with_data(json!({"reason": "team_messaging_unavailable", "address": target})));
    }
    // Its prompt id, fixed before anything is sent: the hub's key for it (`mesh_send.rs`) and
    // the outbox's are the same, so a post the outbox sends again is the same message.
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
    // A post the hub did not take in a way that passes, kept for the outbox's retry, and why.
    let mut hub_post: Option<(crate::mesh::OutMessage, String)> = None;
    // The hub provably holds no copy of `hub_post` (`Posted::Queue::unreached`).
    let mut hub_unreached = false;
    // A session here, one a peer lists, or one on a peer that is down now: anything else is no
    // session, said at once.
    if hub.resolve(&target).is_err()
        && hub.resolve_remote(&target).is_none()
        && hub.peer_down_for(&target).is_none()
        && hub.no_session_is_final(&target)
    {
        // With the mesh relay on, the team hub may know a name nothing here or on a peer matches
        // (`mesh_send.rs`); a name several sessions here or on peers match stays this daemon's
        // refusal (`Hub::mesh_may_route`).
        // A hub that fails in a way that passes (a 503 from overload, no answer) never fails the
        // send: it is kept here and the outbox posts it again (RFD 0049 R1).
        // HOST/NAME on a host this daemon does not peer: one hop through a peer that does and
        // takes hops (`send_hop.rs`); the refusal names the route it tried.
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
                // Taken at once: the answer still says when it went to another session than
                // the one asked for (a link, an heir, a chat found where it moved on to).
                super::mesh_send::Posted::Answered(answer) => {
                    return answer.map(|mut row| {
                        super::send_check::note(&mut row, &asked, &target, None);
                        row
                    });
                }
                super::mesh_send::Posted::Queue { post, why, unreached } => {
                    super::send_check::unanswered(hub, &mesh, &target).await?;
                    hub_post = Some((post, why));
                    hub_unreached = unreached;
                }
            }
        } else {
            // The machine is reachable and has no such session: refused now, never queued,
            // with the closest names there so the sender can pick one (`hub/no_session.rs`).
            let (mut text, mut data) = hub.no_session_text(&target);
            super::send_hop::note_route(&mut text, &mut data, &hop_tried);
            return Err(
                RpcError::invalid_params(format!("no session: {target} ({text})")).with_data(data)
            );
        }
    }
    // The hub did not answer the post, or the book could not tell: the name was not checked.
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
        // The hub may hold a post that did not answer in time: only the relay sends it again.
        never_sent: hub_post.is_none(),
        resends: 0,
        resent_at: 0,
        relay_post: hub_post.as_ref().map(|(post, _)| post.clone()),
        relay_unreached: hub_post.is_some() && hub_unreached,
        direct_maybe: false,
        broker_maybe: false,
        open_on_peer: false,
        pin: None,
        proof: None,
        error: hub_post.map(|(_, why)| why),
        accepted: None,
        created_at: now,
        updated_at: now,
    };
    // Its attachments are kept beside outbox.json, once, never in its snapshot or journal.
    let kept = hub.outbox.attachments_path(&new);
    if let Some(path) = kept.clone() {
        let request = new.request.clone();
        tokio::task::spawn_blocking(move || crate::hub::outbox::keep_attachments(&path, &request))
            .await
            .map_err(|e| RpcError::internal(e.to_string()))?
            .map_err(|e| crate::recovery::write_error("cannot keep the attachments", e, None))?;
    }
    // The send's one durable write (its line in outbox.journal, a group commit with other
    // changes): on the blocking pool at the on-screen CPU tier (`qos.rs`), so a loaded machine or
    // a slow disk never holds an async worker that serves other connections, and agent work at
    // its clamped priority never starves the write the sender waits on.
    let added = {
        let (hub, new) = (hub.clone(), new.clone());
        tokio::task::spawn_blocking(move || crate::qos::on_screen(|| hub.outbox.add(new)))
            .await
            .map_err(|e| RpcError::internal(e.to_string()))?
    };
    // Not on disk, so not kept: the sender is told to send it again, and its attachments go.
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
        // A sibling daemon hands back a message this one handed it (`hand_to_socket`): its chat
        // moved back here before the sibling delivered it. Nothing ran it on either side (each
        // refused it as moved), so it opens again and is delivered here, where the chat is now.
        // Before, the hand-back read the first delivery's `delivered` and the message was lost.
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

/// A direct peer send needs a durable projection intent: the peer may accept
/// just before this daemon exits and loses its in-memory acceptance callback.
/// Recovery only reads the target journal; it never retransmits a direct prompt.
/// send_queue entries keep their own delivery/retry semantics; this separate
/// intent stays pending if persisting the sender projection fails after acceptance.
/// The message id a forwarded prompt's receiver keeps (`server/requests.rs` takes a nonempty
/// `messageId`, else the prompt id), so the sender's intent and acceptance check name the same one.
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
    // Store only the projection and its address: recovery needs no attachments,
    // caller tokens, or executable prompt payload.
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
        // Held is terminal to older daemons: rollback never sends this lookup
        // record as a prompt. New code recognizes the forwardProjection marker.
        state: State::Held,
        attempts: 0,
        never_sent: false,
        resends: 0,
        resent_at: 0,
        relay_post: None,
        relay_unreached: false,
        direct_maybe: false,
        broker_maybe: false,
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

/// Find a receiver projection across every page, including messages still queued
/// there. Only a locally recorded intent can name the source journal to repair.
async fn reconcile_forward(hub: &Arc<Hub>, delivery: &Delivery) -> Result<Value, (String, Next)> {
    let intent =
        delivery.request.pointer("/_meta/acpmux/forwardProjection").unwrap_or(&Value::Null);
    let caller = delivery.caller.as_deref().unwrap_or_default();
    // A restart resumes the outbox before the saved sessions load (`daemon.rs`): the sender is
    // read on demand, or after the load, before its absence counts.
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

/// The peer answered as for a prompt id it took before (`peer_forward.rs` `is_duplicate`): the
/// message it kept may be another one (a direct send, then a `send_queue` retry of its prompt id
/// with its own delivery id). Nothing is recorded from the answer; the intent reads the
/// receiver's journal for its own message id, as after a restart, and records the sender's copy
/// only when the receiver holds it, or fails when its retries run out.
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
        // A turn can fail after its message was accepted. It cannot undo that
        // acceptance or turn a delivered event into a failed delivery.
        if d.settled() || d.accepted.is_some() {
            return;
        }
        // A refusal can come back before the acceptance notice it followed (a steer-only
        // prompt taken, then refused with no turn), and the receiver's copy may still wait on
        // its repair: only the receiver's journal settles it, read on the retry schedule
        // (`reconcile_forward`), as for any unconfirmed intent.
        d.state = State::Held;
        d.error = Some(error.message.clone());
    });
    // The request may have reached the peer before a disconnect. Reconcile its
    // journal without sending the prompt again, even if this daemon stays up.
    if hub.outbox.get(id).is_some_and(|d| !d.settled()) {
        spawn(hub.clone(), id.to_owned());
    }
}

/// A send that the outbox answered with an earlier delivery of the same prompt id: the uploads
/// it named as its own and the earlier one names not at all (`attach::blocks_for` uploaded them
/// for this send) are never read, so they go, on this daemon or on the peer that holds the chat.
/// Each cancel carries its owner token, which the daemon that holds the upload checks.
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
    // `{stats: true}`: this daemon's send counters and gauges (`hub/outbox_stats.rs`), the
    // `/proc/net/snmp` of agent sends. Counts only, no targets: any connection may read them.
    if params.get("stats").and_then(Value::as_bool) == Some(true) {
        return Ok(json!({"stats": hub.outbox.stats()}));
    }
    // `{list: true, caller?, limit?}`: this daemon's messages to deliver, newest first, each as
    // its status (`acpmux send --status` with no id, `acpmux session inbox`). Only the unix
    // socket reads the list: it names other sessions' targets.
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
    let (status, settled) = outbox_status(hub, id, params).await?;
    if settled { Ok(relayed_status(hub, conn, status).await) } else { Ok(status) }
}

/// `_acpmux/send_status` of an outbox delivery `id`, waiting up to `waitMs` for it to settle.
/// Return the receipt and its settled flag from one observation of the book.
async fn outbox_status(
    hub: &Arc<Hub>,
    id: &str,
    params: &Value,
) -> Result<(Value, bool), RpcError> {
    let wait = params.get("waitMs").and_then(Value::as_u64).unwrap_or(0).min(MAX_STATUS_WAIT_MS);
    // `firstAttempt`: also end once an attempt failed and the delivery waits for its retry (a
    // peer that is down), while its attempt is a hub probe (`hub_waiting`), or while no attempt
    // can start because every attempt slot is taken
    // (attempts held by a slow hub for up to its 30 s deadline): the sender learns nothing more
    // by waiting (`acpmux send`'s quick wait). Before, a send behind eight held hub posts waited
    // out all 500 ms of it: `send --no-wait` p99 520 ms in the hubslow duress leg (2026-11-29).
    let first = params.get("firstAttempt").and_then(Value::as_bool) == Some(true);
    let deadline = tokio::time::Instant::now() + Duration::from_millis(wait);
    loop {
        let changed = hub.outbox.changed.notified();
        // Unrelated outbox changes may wake this waiter. Inspect the record by reference and
        // build the compact receipt only when we have an answer, never copy a full delivery.
        let reply = hub
            .outbox
            .with_delivery(id, |delivery| {
                let settled = delivery.settled();
                let retrying = first
                    && (delivery.state == State::Queued
                        && (delivery.attempts > 0 || hub.outbox_attempts.available_permits() == 0)
                        || hub_waiting(delivery));
                (settled || retrying || tokio::time::Instant::now() >= deadline)
                    .then(|| (delivery.status(), settled))
            })
            .ok_or_else(|| {
                RpcError::invalid_params(format!("no delivery {id}"))
                    .with_data(json!({"reason": "outbox.unknown", "deliveryId": id}))
            })?;
        if let Some(reply) = reply {
            return Ok(reply);
        }
        let _ = crate::timeout_at(deadline, changed).await;
    }
}

/// A delivery the team hub did not take when the send was made (`mesh_send::post_or_queue`: a 5xx,
/// no answer within `INLINE_WAIT`, a shut gate) and that only the outbox's relay posts again: its
/// first attempt may be a probe that waits the whole `RELAY_WAIT` on a hub that holds requests
/// (`hubslow`), so a sender's quick wait learns nothing more by waiting for it. Before, `send
/// --no-wait` waited its full 500 ms on every send whose delivery was mid-probe (hubslow send p99
/// 521 ms on the duress bench, 24 of 100 sends; `all` 748 ms with the CPU-starved start).
fn hub_waiting(delivery: &Delivery) -> bool {
    !delivery.settled() && delivery.relay_post.is_some() && delivery.error.is_some()
}

/// The local receipt, or, once the mesh relay took it, the hub's message's receipt.
/// Use the same local snapshot for the relay metadata and fallback.
async fn relayed_status(hub: &Arc<Hub>, conn: &Arc<Conn>, own: Value) -> Value {
    let relayed = own.pointer("/accepted/relayDeliveryId");
    let (Some(relay), Some(mesh)) = (relayed.and_then(Value::as_str), hub.mesh.get()) else {
        return own;
    };
    match super::mesh_send::status(hub, conn, &mesh, relay).await {
        Ok(mut status) => {
            // What `acpmux send` reads of an acceptance: whether it steered, and the session.
            if let (Some(accepted), Some(kept)) =
                (status.get_mut("accepted").and_then(Value::as_object_mut), own.get("accepted"))
            {
                for key in ["steer", "sessionId"] {
                    if let Some(v) = kept.get(key).filter(|v| !v.is_null()) {
                        accepted.insert(key.into(), v.clone());
                    }
                }
            }
            status.set("deliveryId", own.get("deliveryId").cloned().unwrap_or(Value::Null));
            status.set("relayDeliveryId", json!(relay));
            status.set("target", own.get("target").cloned().unwrap_or(Value::Null));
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

#[path = "outbox_attempt.rs"]
mod outbox_attempt;
#[path = "outbox_deliver.rs"]
mod outbox_deliver;

pub(super) use outbox_attempt::attempt_once;
#[cfg(test)]
pub(crate) use outbox_attempt::taken_without_turn;
use outbox_attempt::*;
use outbox_deliver::deliver;
pub(crate) use outbox_deliver::redeliver_open;
#[cfg(all(test, acpmux_tests_server))]
use outbox_deliver::*;

#[cfg(all(test, acpmux_tests_server))]
#[path = "outbox_moved_next_tests.rs"]
mod moved_next_tests;

#[cfg(all(test, acpmux_tests_server))]
#[path = "outbox_book_follow_tests.rs"]
mod book_follow_tests;

#[cfg(all(test, acpmux_tests_server))]
#[path = "outbox_no_session_next_tests.rs"]
mod no_session_next_tests;

#[cfg(all(test, acpmux_tests_server))]
#[path = "outbox_retry_delay_tests.rs"]
mod retry_delay_tests;

#[cfg(all(test, acpmux_tests_server))]
#[path = "outbox_redeliver_tests.rs"]
mod redeliver_tests;

#[cfg(all(test, acpmux_tests_server))]
#[path = "outbox_forward_projection_tests.rs"]
mod forward_projection_tests;

#[cfg(all(test, acpmux_tests_server))]
#[path = "outbox_relay_tests.rs"]
mod relay_tests;

#[cfg(all(test, acpmux_tests_server))]
#[path = "outbox_hub_queue_tests.rs"]
mod hub_queue_tests;

#[cfg(all(test, acpmux_tests_server))]
#[path = "outbox_direct_tests.rs"]
mod direct_tests;
#[cfg(all(test, acpmux_tests_server))]
#[path = "lost_message_tests.rs"]
mod lost_message_tests;
