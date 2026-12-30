//! Delivery worker loop and open-delivery redelivery (`server/outbox.rs`).

use super::*;

pub(super) async fn deliver(hub: &Arc<Hub>, id: &str) {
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
        // The owner's copy wrote its prompt's records: the peer took it, and it is never sent
        // again (a resend could run it twice); it stays open on them (`hub/open_delivery.rs`).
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
        // Behind an earlier message to the same session (`AFTER_KEY`): it waits for that one to
        // settle, woken by every outbox change and looking again at least every few seconds.
        let changed = hub.outbox.changed.notified();
        tokio::pin!(changed);
        changed.as_mut().enable();
        if delivery.waits_behind(&hub.outbox).is_some() {
            drop(permit);
            let _ = crate::timeout(AFTER_RECHECK, changed).await;
            continue;
        }
        // Armed before the attempt: `notify_waiters` wakes only waits that exist, so a peer
        // ready while the attempt runs or its failure is saved still ends the retry wait.
        let ready = hub.outbox.peer_ready.notified();
        tokio::pin!(ready);
        ready.as_mut().enable();
        // `peer_ready` is one signal for every peer: this delivery's own peer's count, read
        // with it armed, tells whether a ready was this peer's (`Outbox::note_peer_ready`). A
        // target that names no peer (no `/`) never wakes on one.
        let ready_seen = own_ready_count(&hub.outbox, &delivery.target);
        // The same for the hub's gate opening (`mesh_gate.rs` `Gate::opened`): a delivery the
        // hub carries is tried the moment the hub takes a post again (RFD 0086 item 2).
        let opened = hub.mesh.gate().opened.notified();
        tokio::pin!(opened);
        opened.as_mut().enable();
        // This attempt asked the team hub (or its gate kept it from asking).
        let mut relayed = false;
        let attempt = delivery.attempts + 1;
        // Saved as maybe sent, and with its pin, before the attempt may reach the peer
        // (below): an attempt whose state is not on disk does not go (review of #37284 at
        // a088585e: a failed save was logged, and the attempt went).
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
        // A later attempt asks for the first one's outcome when the target took it already.
        if attempt > 1
            && let Some(mux) = request.pointer_mut("/_meta/acpmux").and_then(Value::as_object_mut)
        {
            mux.insert("resend".into(), json!(true));
        }
        // Whether the peer's link, if this attempt used it, took nothing (`Delivery::never_sent`).
        let mut link_unsent = true;
        // The ssh carrier took it (`ssh_carry.rs`): delivered on no link, so open on none.
        let mut by_ssh = false;
        // The peer's session the delivery goes to: read before its first attempt, kept on the
        // delivery before the attempt goes (a crash mid-attempt keeps it), and the same for every
        // later one once an attempt may have reached the peer, so nothing read after that (a link
        // replaced, the session purged and made again) changes where it goes or what is recorded
        // (`open_delivery.rs`). An attempt that reached nothing lets it go (below).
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
            // A projection reconciles with the receiver's log; it never uses the link to send.
            link_unsent = false;
            crate::timeout(ATTEMPT_WAIT, reconcile_forward(hub, &delivery))
                .await
                .unwrap_or_else(|_| Err(("peer message lookup timed out".into(), Next::Retry)))
        } else if delivery.relay_post.is_some() {
            // The hub may hold it already: only the relay tries it again. With the relay off here
            // it may still deliver it (the target's daemon reads it), so it is never sent twice.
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
            // The link is still down on a later attempt: an ssh peer's machine is tried over a
            // plain ssh login (`ssh_carry.rs`). Taken there, it is delivered and never sent
            // again; one that may have reached it is tried again only as a resend of the same
            // prompt id, never through the mesh relay.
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
                // `HOST/ID` on a machine only the hub reaches, as a followed hub move names it
                // (`follow_move`): this daemon's lookup reaches nothing there, so the hub carries
                // it, never a "no session HOST/ID on" this machine.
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
                // A peer's session may lose it with the machine's disk until the owner's copy of
                // that session holds it (`hub/open_delivery.rs`): open until then. One the ssh
                // carrier took is the far daemon's own delivery now: no link sends it again.
                // One its machine took directly is that daemon's own delivery too.
                let direct = matches!(
                    accepted.get("via").and_then(Value::as_str),
                    Some("direct" | "sendRelay")
                );
                let pin = if by_ssh || direct { None } else { pin };
                let open = pin.is_some();
                let saved = hub.outbox.update_saved(id, |d| {
                    crate::hub::open_delivery::accepted(d, pin, accepted);
                    // Settled: its record keeps no attachment bytes (`attach.rs`). One open on
                    // its peer keeps them until it closes: a delivery again sends them too.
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
                // Whether a peer's link that is ready again may end this delivery's wait: only
                // when this attempt never left the daemon (the peer was down) or the peer had not
                // listed its sessions yet. One the link took and nobody answered waits its whole
                // delay: a link that comes back every few minutes under load must not send it
                // again on each one.
                let mut wake_on_ready = link_unsent;
                // No such session there: failed now, naming the closest names, unless its
                // machine is down or has not listed its sessions since it came back (then the
                // answer proves nothing; tried again).
                let (error, next) = match next {
                    Next::NoSession if hub.peer_down_for(&delivery.target).is_some() => {
                        wake_on_ready = true;
                        (error, Next::Unsent)
                    }
                    Next::NoSession if !hub.no_session_is_final(&delivery.target) => {
                        wake_on_ready = true;
                        (error, Next::Retry)
                    }
                    // A chat that moved on from where this delivery was sent keeps its id, and
                    // the hub's book lists where it is now: a closed copy here keeps only its
                    // first hop (`movedTo`), so the old host's "no session" is not the end.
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
                    // Purged and made again since the attempt read it. A first attempt reached
                    // nothing: read again, and tried. A later one may have been taken by the
                    // session that is gone: it never runs in the new one; failed, saying why.
                    Next::Stale if fresh_pin => {
                        hub.outbox.update(id, |d| d.pin = None);
                        (error, Next::Retry)
                    }
                    Next::Stale => (error, Next::Fail),
                    // The chat moved away before this prompt ran: it goes where the chat went,
                    // now, under the same prompt id (the new daemon runs it once). One that
                    // followed too many moves fails, saying where it last went.
                    Next::Moved(to) => {
                        if follow_move(hub, id, &to, moves_followed) {
                            moves_followed += 1;
                            continue;
                        }
                        let why = format!("{error}; followed {moves_followed} moves, last to {to}");
                        (why, Next::Fail)
                    }
                    // Moved to a sibling daemon here: its outbox takes the delivery over. A
                    // daemon that does not answer is tried again on the back-off.
                    Next::MovedToSocket { socket, session } => {
                        let handoff = hand_to_socket(&delivery, &socket, &session);
                        match crate::timeout(ATTEMPT_WAIT, handoff).await.unwrap_or_else(|_| {
                            Err(format!(
                                "the daemon at {socket} did not answer within {} s",
                                ATTEMPT_WAIT.as_secs()
                            ))
                        }) {
                            // Its attachment files stay: the request the sibling took may name
                            // them, and the settled sweep removes them with the record.
                            Ok(accepted) => {
                                hub.outbox.update_saved(id, |d| {
                                    crate::hub::open_delivery::accepted(d, None, accepted);
                                });
                                return;
                            }
                            Err(why) => (format!("{error}; {why}"), Next::Retry),
                        }
                    }
                    // Mid-move: tried again shortly, on no back-off, while the delivery's day
                    // lasts (`expired`, above).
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
                // A pin is the generation an attempt may have reached. While none reached the
                // peer (nothing went on its link, no relay holds it), none is kept: the next
                // attempt reads the session as the peer lists it then, so a session the peer made
                // again meanwhile is not failed as stale for an attempt it never saw (review of
                // #37284 at c4a6f4e7, F3).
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
                // A peer whose link is ready again ends the wait (`Outbox::peer_ready`): a message
                // to a machine that was down goes the moment it is reachable. A projection intent
                // keeps its bounded schedule: another peer's reconnects must not use it up. A
                // message's wait never runs past its day; an intent's delays are never cut, so an
                // intent older than a day after a restart does not spend its retries at once.
                //
                // A delivery the hub carries (its post is kept) ends its wait when the hub's gate
                // opens: the outbox drains as soon as the hub is back, not on each send's own
                // schedule. Its key makes the post again the same message. One the hub's shut gate
                // held waits for the gate, not its own schedule: until the gate lets its next probe
                // go (with a little jitter, so the queue does not race for it) or the hub takes any
                // post, whichever comes first. Twenty sends refused in one window go together once
                // it opens, in their order (`waits_behind`), rather than one per window as each own
                // back-off ran out (RFD 0049 R1).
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
                // A name the hub does not list yet waits its own back-off: the hub taking some
                // other post says nothing about this name, and waking on it would spend the
                // bounded attempts ([`UNKNOWN_RECIPIENT_ATTEMPTS`]) in a burst.
                let unlisted = hub
                    .outbox
                    .get(id)
                    .is_some_and(|d| d.error.as_deref().is_some_and(|e| e.contains(UNLISTED)));
                let on_open = !delivery.projection_only() && (by_hub || behind_gate) && !unlisted;
                // A wake for the gate (its reopening, or its opening) tries only as the gate's
                // probe (`Gate::claim_ahead`); the rest of the queue waits again with no attempt.
                // A hub that fails most posts and answers something else between them (a 4xx
                // for one name opens the gate too) opens and shuts it every few seconds, and
                // each wake was an attempt by every delivery it carries, all but one kept by the
                // gate: 2026-11-28, a hub at 503 mesh.unavailable for hours, acpmux-outbox at
                // 250-280 requests a minute and the daemon at 150% CPU on six machines.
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
                            // Spread, so the first post the hub fails shuts the gate before the
                            // rest of the queue asks it.
                            tokio::time::sleep(GATE_JITTER.mul_f64(crate::peer_link::jitter()))
                                .await;
                            if hub.mesh.gate().claim_ahead() {
                                break;
                            }
                            sleep.as_mut().reset(gate_next());
                        }
                        () = &mut ready, if on_ready => {
                            // `peer_ready` is one signal for every peer. Another peer's link
                            // coming back leaves this one's as it was: waking for it retried
                            // (and ssh-carried, and journaled) every queued delivery at once on
                            // each link flap anywhere. Only this target's own peer, ready or
                            // listed since the wait was armed and up now, ends it; a target
                            // naming an unknown peer or none, or one whose peer was up all along
                            // (`Next::Unsent` without an outage), waits its own delay (review of
                            // #53719, F1). Re-armed before the look, so a ready in between is not
                            // missed.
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

/// `target`'s own peer and how many times its link was ready or listed so far
/// (`Outbox::note_peer_ready`), read as a delivery arms its `peer_ready` wait. None for a target
/// that names no peer (no `/`): no peer's ready is its own.
pub(super) fn own_ready_count(
    outbox: &crate::hub::outbox::Outbox,
    target: &str,
) -> Option<(String, u64)> {
    let (peer, rest) = target.split_once('/')?;
    (!peer.is_empty() && !rest.is_empty()).then(|| (peer.to_owned(), outbox.peer_ready_count(peer)))
}

/// Whether the peer [`own_ready_count`] read was ready or listed again since: a `peer_ready`
/// that was another peer's leaves it false.
pub(super) fn own_ready_since(
    outbox: &crate::hub::outbox::Outbox,
    seen: Option<&(String, u64)>,
) -> bool {
    seen.is_some_and(|(peer, count)| outbox.peer_ready_count(peer) != *count)
}

/// Peer `peer`'s link `link` is ready, and its journals took back what this daemon kept of them
/// (`hub/peer_snapshot/restore.rs`; `ends`: where each journal ends now, session: generation and
/// `lastSeq`). Every delivery to it that is still open (`hub/open_delivery.rs` `step`) is, oldest
/// first: failed when it lapsed or its session is another generation there; closed when its
/// proof is held there; left open when proven and not seen held yet (never sent again); else
/// sent again as a resend of its own prompt id to its pinned generation (a machine that kept it
/// answers with its first outcome; one that lost it with its disk runs it now, once; a refused
/// one fails it, saying why). All of them go on this link, in batches of [`REDELIVER_BATCH`],
/// while it is up; the next link goes on after the last one reached, so none waits behind the
/// others for good. One task per call; each resend waits [`ATTEMPT_WAIT`] of silence at most.
/// `since`: where each kept copy's open deliveries' proofs begin, as the link's restore read it (`Store::ahead`);
/// a proven delivery whose copy is not kept is sent again (`od::unproven`).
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

/// `open` with one delivery per prompt id and pinned session (the oldest): a resend runs under
/// its own prompt id, and the machine answers every copy of that id with its first outcome, so a
/// second copy on the same link is a send for nothing. One with no prompt id is kept as it is.
pub(super) fn one_per_prompt(mut open: Vec<Delivery>) -> Vec<Delivery> {
    open.sort_by(|a, b| (a.created_at, &a.id).cmp(&(b.created_at, &b.id)));
    let mut seen = std::collections::HashSet::new();
    open.retain(|d| {
        let session = d.pin.as_ref().map(|p| p.session.clone()).unwrap_or_default();
        d.prompt_id().is_empty() || seen.insert((d.prompt_id().to_owned(), session))
    });
    open
}

pub(super) fn cursor(hub: &Hub) -> std::sync::MutexGuard<'_, HashMap<String, (u64, String)>> {
    hub.outbox.redelivered_to.lock().unwrap_or_else(|e| e.into_inner())
}

/// The open deliveries of one link go in batches of this many; between batches the link is read
/// again and the runtime gets the thread.
pub(super) const REDELIVER_BATCH: usize = 256;

/// Runs `one` on each of `open` (oldest first), starting after `from` (the one a link before
/// reached last, by sent time and id) and coming round to it, in batches of
/// [`REDELIVER_BATCH`], while `on_link` holds. Answers how many it ran.
pub(super) async fn redeliver_all<F, Fut>(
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
pub(super) async fn redeliver_one(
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
        let held = crate::timeout(ATTEMPT_WAIT, hub.proof_held(d, link)).await;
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
        // Answered a duplicate with its final outcome already: closed, not sent again (`done_on_peer`).
        Step::Again if od::done_on_peer(d) => close_open(hub, d, od::release).await,
        Step::Again | Step::Unproven => {
            if step == Step::Unproven {
                // Proven by records no restore gave back and no journal holds (review of #37284
                // at 27f3761b, F1): delivered again, as one never proven.
                tracing::warn!(delivery = %d.id, "a proof no machine holds; delivered again");
                hub.outbox.update(&d.id, od::unprove);
            }
            // At most one resend per backoff step (`od::resend_due`), claimed on the record
            // before it goes so two links' redeliveries of the same peer send it once. Read
            // first: a delivery the backoff holds back costs no outbox write.
            if !hub.outbox.get(&d.id).is_some_and(|live| od::resend_due(&live, now)) {
                return;
            }
            let mut claimed = false;
            hub.outbox.update(&d.id, |live| claimed = od::claim_resend(live, now));
            if !claimed {
                return;
            }
            // To the pinned session, by its id, never by the name it was sent to (review of
            // #37284 at 4bce04df, F2).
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

/// Closes open delivery `d` with `f`: settled now, its record keeps no attachment bytes, and
/// the ones kept beside the outbox go.
pub(super) async fn close_open(hub: &Arc<Hub>, d: &Delivery, f: impl FnOnce(&mut Delivery)) {
    let saved = hub.outbox.update_saved(&d.id, |d| {
        f(d);
        crate::attach::strip(&mut d.request);
    });
    // The bytes go only once the file says it closed (review of #37284 at a088585e): a restart
    // that reads it open sends it again, or checks its proof again, with them. A file left
    // without its delivery's bytes' owner is swept at the next open (`Outbox::open`).
    if saved && let Some(path) = hub.outbox.attachments_path(d) {
        forget_attachments(path).await;
    }
}

/// How long `delivery` sleeps before its next attempt, given the schedule's `secs`: a message
/// no longer than what is left of its day ([`RETRY_FOR_MS`]), a projection intent the whole delay.
pub(super) fn retry_sleep(delivery: &Delivery, secs: u64, now: u64) -> Duration {
    let delay = Duration::from_secs(secs);
    if delivery.projection_only() {
        return delay;
    }
    let left = delivery.created_at.saturating_add(RETRY_FOR_MS).saturating_sub(now);
    delay.min(Duration::from_millis(left))
}

/// The most a send behind the hub's gate adds to the gate's reopening, spread by `jitter`
/// (0..1) so the queue's wakes do not all land on the same instant.
pub(super) const GATE_JITTER: Duration = Duration::from_millis(250);

/// How long a send behind the hub's shut gate sleeps: until `reopens_at`, plus its jitter.
pub(super) fn gate_wait(reopens_at: tokio::time::Instant, jitter: f64) -> Duration {
    let left = reopens_at.saturating_duration_since(tokio::time::Instant::now());
    left + GATE_JITTER.mul_f64(jitter.clamp(0.0, 1.0))
}

/// Whether `delivery`, a message (not a projection intent, which keeps its own schedule), is
/// past [`RETRY_FOR_MS`] since it was handed over and still not delivered.
pub(super) fn expired(delivery: &Delivery, now: u64) -> bool {
    delivery.past_retry_window(now)
}

/// The wait before the next attempt of `delivery`: the next of [`RETRY_DELAYS_SECS`], then
/// twice the wait before (`tail`, the last one used), never more than [`RETRY_TAIL_CAP_SECS`],
/// until [`RETRY_FOR_MS`] after the message was handed over: a message whose target never
/// answers costs about one attempt per half hour of its day, and one queued in an outage is
/// tried again within half an hour of its end (`retry_sleep` cuts the last wait at the end of
/// its day). A projection intent keeps the bounded schedule alone. None: it fails.
pub(super) fn retry_delay(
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
    *tail = (*tail).max(last).saturating_mul(2).min(RETRY_TAIL_CAP_SECS.max(last));
    Some(*tail)
}
