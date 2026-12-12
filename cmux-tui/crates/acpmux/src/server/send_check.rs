//! The submit-time check of a send's name (plans/cmux-next/message-delivery-successors.md; Leo,
//! 2026-11-24: "well clearly we need to have better listeners/scheduling to make sure those
//! messages are recievable"). A send to a session on a peer that is down used to be queued with
//! no look at the name, relayed to the mesh hub later, refused there as unknown, and failed with
//! nobody told. Now, before it is queued:
//!
//! - a successor or role claim here or on a connected peer takes it (`Hub::successor_for`);
//! - else the hub's address book is read (bounded): a live session there that took the name over
//!   (`formerNames`) or claimed the role takes it; a host the hub lists live with no such session
//!   is no session, refused in the call;
//! - a host the hub lists no daemon for may come back (a laptop asleep): the send is queued, the
//!   reply says the name was not checked, and a failure at the end bounces to its sender
//!   (`hub/dead_letters.rs`). A book that does not answer queues it the same way;
//! - a bare name or `HOST/NAME` the hub did not take within its wait is checked once more
//!   ([`unanswered`]): one the book lists nowhere, with no start of it running here, is no
//!   session, refused in the call; one a start here is bringing waits for it, and fails with the
//!   start's reason if it is refused (`mesh_control_send::starting`).

use std::sync::Arc;
use std::time::Duration;

use serde_json::{Value, json};

use crate::hub::Hub;

use crate::mesh::{AddressBook, BookSession, MeshHub, valid_role};
use crate::rpc::RpcError;

/// How long the send waits for the hub's address book before it queues the message unchecked.
/// It was 3 s: a hub that holds requests (the duress bench's `hubslow` leg) made every send to a
/// host only the hub reaches wait all of it (CLI `send --no-wait` p50 3018 ms, p99 3317 ms, the
/// socket send 3004 ms), where the book is a check and queuing unchecked is its fallback.
const BOOK_WAIT: Duration = Duration::from_millis(300);

/// After a read of the book did not answer within [`BOOK_WAIT`] (or failed), how long sends skip
/// it and queue unchecked at once: a hub that held one read holds the next, so only the first
/// send of a slow stretch pays the wait.
const BOOK_QUIET: Duration = Duration::from_secs(10);

/// One bounded read of the hub's address book for a send's check, or why there is none (said in
/// the send's `recipientNote`). Skipped while [`BOOK_QUIET`] runs after one that did not answer.
pub(crate) async fn read_book(hub: &Hub, mesh: &Arc<dyn MeshHub>) -> Result<AddressBook, String> {
    let now = tokio::time::Instant::now();
    if let Some(until) = *hub.outbox.book_quiet_until.lock().unwrap_or_else(|e| e.into_inner())
        && now < until
    {
        return Err("the mesh hub's address book did not answer a moment ago".into());
    }
    let read = match tokio::time::timeout(BOOK_WAIT, mesh.sessions()).await {
        Ok(Ok(book)) => Ok(book),
        Ok(Err(e)) => Err(format!("the mesh hub's address book: {e}")),
        Err(_) => Err(format!(
            "the mesh hub's address book did not answer within {} ms",
            BOOK_WAIT.as_millis()
        )),
    };
    *hub.outbox.book_quiet_until.lock().unwrap_or_else(|e| e.into_inner()) =
        read.is_err().then(|| tokio::time::Instant::now() + BOOK_QUIET);
    read
}

/// What the check found for a send's target.
#[derive(Debug, PartialEq)]
pub(crate) enum Check {
    /// Send it to this key (`HOST/NAME`, or a session id here) instead.
    Successor(String),
    /// Refused in the call.
    Refuse(String),
    /// Queued as before; `Some` says why the name could not be checked.
    Queue(Option<String>),
}

/// Where a send to `target` goes: the target it keeps, or the successor it goes to instead
/// (written into `request.sessionId`), and why its name was not checked when it could not be.
/// A name the check finds no live session for is refused here.
pub(crate) async fn route(
    hub: &Arc<Hub>,
    request: &mut Value,
    mut target: String,
) -> Result<(String, Option<String>), RpcError> {
    // An agent link (`cmux://agent/<harness>/<session>`, a PR footer's web link) names a session
    // by id, never a host: split at its first `/` it was posted to host `cmux:` and refused by
    // the hub as unknown after every attempt. It is read as the session it names, here or on
    // the hub's book, and refused in the call when nothing has it.
    if let Some(link) = link_in(&target) {
        let asked = target.clone();
        let link = link.map_err(|e| refusal(&asked, format!("not a usable agent link: {e}")))?;
        target = link_target(hub, &link).await.map_err(|text| refusal(&asked, text))?;
        request["sessionId"] = json!(target);
    }
    if let Some(found) = hub.successor_for(&target) {
        target = found?;
        request["sessionId"] = json!(target);
    }
    // A closed chat here that moved away keeps one hop of where it went (`movedTo`); a chat that
    // moved on from there keeps its id, and the hub's book lists where it is now. Followed from
    // the old hop, the send failed `no_session` on the second attempt.
    if let Some(id) = moved_away_here(hub, &target)
        && let Some(mesh) = hub.mesh.get()
        && let Ok(book) = read_book(hub, &mesh).await
        && let Some(key) = qualified(&book, &id)
    {
        target = key;
        request["sessionId"] = json!(target);
    }
    let mut unchecked = None;
    // A peer that is down, or a host only the hub reaches: the book says now whether the name
    // lives there, moved to a session that took it over, or is no session at all. Unchecked, a
    // dead name was queued (exit 0), refused by the hub as unknown on each attempt, and its
    // sender heard only from the dead letter minutes later.
    if (hub.peer_down_for(&target).is_some() || hub.mesh_only_host(&target))
        && hub.resolve(&target).is_err()
        && let Some(mesh) = hub.mesh.get()
    {
        match check(hub, &mesh, &target).await {
            Check::Successor(key) => {
                target = key;
                request["sessionId"] = json!(target);
            }
            Check::Refuse(text) if !coming(hub, &target) => return Err(refusal(&target, text)),
            Check::Refuse(_) => unchecked = Some(starting_note(&target)),
            Check::Queue(why) => unchecked = why,
        }
    } else if !target.contains('/')
        && !valid_role(&target)
        && hub.resolve(&target).is_err()
        && let Some(mesh) = hub.mesh.get()
        && let Ok(book) = read_book(hub, &mesh).await
    {
        match bare_id(&book, &target) {
            Check::Successor(key) => {
                target = key;
                request["sessionId"] = json!(target);
            }
            Check::Refuse(text) => return Err(refusal(&target, text)),
            Check::Queue(_) => {}
        }
    }
    Ok((target, unchecked))
}

/// A send to `target` the hub did not answer in time, about to be kept for the outbox's retry
/// (`server/outbox.rs` `queue`): `Err` refuses it in the call when the hub's book (one bounded
/// read) says it names no session and nothing is starting one by that name ([`bare_name`] for a
/// bare name, [`in_book`] for `HOST/NAME`). A book that does not answer keeps it, unchecked.
/// Team addresses and roles are left to their own checks.
pub(crate) async fn unanswered(
    hub: &Hub,
    mesh: &Arc<dyn MeshHub>,
    target: &str,
) -> Result<(), RpcError> {
    if target.starts_with('@') || valid_role(target) {
        return Ok(());
    }
    let Ok(book) = read_book(hub, mesh).await else { return Ok(()) };
    let coming = coming(hub, target);
    let found = if target.contains('/') {
        match in_book(&book, target) {
            Check::Refuse(_) if coming => Check::Queue(None),
            other => other,
        }
    } else {
        bare_name(&book, target, coming)
    };
    match found {
        Check::Refuse(text) => Err(refusal(target, text)),
        _ => Ok(()),
    }
}

/// A session named `target` may still come here: a start of that name runs now
/// (`mesh_control_send::starting`) or one just answered (`Hub::recent_create`), and the book
/// lists it only on the next heartbeat.
pub(crate) fn coming(hub: &Hub, target: &str) -> bool {
    super::mesh_control_send::starting::pending(target) || hub.recent_create(target).is_some()
}

fn starting_note(target: &str) -> String {
    format!(
        "not checked: {target} is being started and is not listed yet; it is kept until it is, \
         and its sender is told if its start fails"
    )
}

/// A bare `target` (no host, not a role) nothing here or on a peer has, whose post the hub did
/// not answer within its wait (`mesh_send::post_or_queue`), against one read of the hub's book.
/// `coming`: a start of that name runs here or just answered.
///
/// An id goes as [`bare_id`] says. A name no live session on the book has, has had
/// (`formerNames`) or answers to as its handle, and no start here is bringing, is no session,
/// refused in the call: queued, it was refused by the hub as `mesh.unknown_recipient` on every
/// attempt for 9 minutes and then bounced (lane-b, 2026-11-29, two sends to
/// `cmux-hosted-full-base-red` after a `new` that answered `starting` with no id; the hub did
/// not answer the inline post within its wait, so each went to the outbox, exit 0).
pub(crate) fn bare_name(book: &AddressBook, target: &str, coming: bool) -> Check {
    match bare_id(book, target) {
        Check::Queue(_) if looks_like_session_id(target) => return Check::Queue(None),
        Check::Queue(_) => {}
        found => return found,
    }
    match in_book(book, target) {
        Check::Queue(Some(_)) if coming => Check::Queue(Some(starting_note(target))),
        Check::Queue(Some(_)) => Check::Refuse(format!(
            "no session: {target} (no session here or on a peer has that name, the mesh hub's \
             address book lists none that has or had it, and no start of it is running here; \
             `acpmux ls --all` lists the names that are)"
        )),
        other => other,
    }
}

/// A bare session id no session here holds, against one read of the hub's book: `HOST/ID` when
/// exactly one live session there has it, refused when none does and nothing took it over (the
/// outbox would accept it, exit 0, and fail it with `mesh.unknown_recipient` after all its
/// attempts: a lost message nobody saw), else as it was.
/// Only an id: a bare name may be a role or a peer's own short name this check does not see.
pub(crate) fn bare_id(book: &AddressBook, target: &str) -> Check {
    if let Some(key) = qualified(book, target) {
        return Check::Successor(key);
    }
    let listed =
        |s: &BookSession| s.session_id == target || s.former_names.iter().any(|n| n == target);
    if !looks_like_session_id(target) || book.sessions.iter().any(listed) {
        return Check::Queue(None);
    }
    Check::Refuse(format!(
        "no session: {target} (no session here has that id, and the mesh hub's address book lists \
         none; address a peer's session as HOST/ID)"
    ))
}

/// A UUID's shape: 36 characters, hex digits and four hyphens at 8, 13, 18 and 23.
fn looks_like_session_id(s: &str) -> bool {
    s.len() == 36
        && s.char_indices().all(|(i, c)| match i {
            8 | 13 | 18 | 23 => c == '-',
            _ => c.is_ascii_hexdigit(),
        })
}

/// A bare session id no session here holds, as `HOST/ID` when exactly one live session on the
/// hub's book has that id. A bare id once went to the hub as a name, which the hub matches only
/// against names: a send to it was queued, accepted (exit 0) and then failed in the outbox with
/// `mesh.unknown_recipient` after all its attempts. It now goes as the id
/// (`mesh_send::recipient`), so a book that does not answer in time no longer loses it.
pub(crate) fn qualified(book: &AddressBook, target: &str) -> Option<String> {
    let mut found = book.sessions.iter().filter(|s| s.session_id == target);
    match (found.next(), found.next()) {
        (Some(s), None) => Some(format!("{}/{}", s.host, s.session_id)),
        _ => None,
    }
}

/// The send's answer says which session it went to when that is not the one asked for, and
/// that its name was not checked when it was not.
pub(crate) fn note(status: &mut Value, asked: &str, sent_to: &str, unchecked: Option<String>) {
    let Some(row) = status.as_object_mut() else { return };
    if asked != sent_to {
        row.insert("redirectedFrom".into(), json!(asked));
    }
    if let Some(why) = unchecked {
        row.insert("recipientChecked".into(), json!(false));
        row.insert("recipientNote".into(), json!(why));
    }
}

/// The check for `target`, a session on a peer that is down (`Hub::peer_down_for`) or a role
/// address, with the mesh relay on.
pub(crate) async fn check(hub: &Hub, mesh: &Arc<dyn MeshHub>, target: &str) -> Check {
    match read_book(hub, mesh).await {
        Ok(book) => in_book(&book, target),
        Err(why) => Check::Queue(Some(format!("not checked: {why}"))),
    }
}

/// [`check`] against one read of the book.
pub(crate) fn in_book(book: &AddressBook, target: &str) -> Check {
    if valid_role(target) {
        return book
            .sessions
            .iter()
            .filter_map(|s| s.roles.iter().find(|r| r.address == target).map(|r| (r.claimed_at, s)))
            .max_by_key(|(at, _)| *at)
            .map(|(_, s)| Check::Successor(key_of(s)))
            .unwrap_or_else(|| {
                Check::Refuse(format!(
                    "no session: {target} (no live session here or on the mesh hub holds that role)"
                ))
            });
    }
    let (host, name) = target.split_once('/').unwrap_or(("", target));
    let live = |s: &&BookSession| {
        (host.is_empty() || s.host == host)
            && (s.name == name || s.session_id == name || s.handle.as_deref() == Some(name))
    };
    if book.sessions.iter().any(|s| live(&s)) {
        return Check::Queue(None);
    }
    let heirs: Vec<&BookSession> = book
        .sessions
        .iter()
        .filter(|s| {
            s.former_names
                .iter()
                .any(|n| n == target || (!host.is_empty() && s.host == host && n == name))
        })
        .collect();
    match heirs.as_slice() {
        [one] => return Check::Successor(key_of(one)),
        [] => {}
        many => {
            let mut names: Vec<String> = many.iter().map(|s| key_of(s)).collect();
            names.sort();
            return Check::Refuse(format!(
                "no single session: {target} (several live sessions took it over: {}; send to one)",
                names.join(", ")
            ));
        }
    }
    if !host.is_empty() && book.daemons.iter().any(|d| d.host == host) {
        return Check::Refuse(format!(
            "no session: {target} (its host is up on the mesh hub and lists no such session, and \
             no live session took it over)"
        ));
    }
    Check::Queue(Some(format!(
        "not checked: {target}'s host is down and the mesh hub lists no session that took it over; \
         it is kept and tried again, and its sender is told if it fails"
    )))
}

/// The id of the closed chat here `target` names when it moved to another machine, else None.
fn moved_away_here(hub: &Hub, target: &str) -> Option<String> {
    let s = hub.resolve(target).ok()?;
    s.read_meta(|m| {
        let host = m.moved_to.as_ref()?.get("host")?.as_str()?;
        (m.status == crate::store::SessionStatus::Closed && !host.is_empty()).then(|| s.id.clone())
    })
}

/// The agent link `target` is, when the whole of it is one: None for a session name or address.
fn link_in(target: &str) -> Option<Result<crate::agent_link::AgentLink, String>> {
    let t = target.trim();
    let is_link = t.starts_with("cmux://agent")
        || t.starts_with("https://cmux.com/")
        || t.starts_with("https://www.cmux.com/");
    if !is_link {
        return None;
    }
    Some(crate::agent_link::find(t).unwrap_or_else(|| Err(format!("{t} is no agent link"))))
}

/// The key a send to `link` goes to: the session here whose id or harness id it names, else
/// `HOST/ID` of the one live session on the hub's book that has it. An error names why not.
async fn link_target(
    hub: &Arc<Hub>,
    link: &crate::agent_link::AgentLink,
) -> Result<String, String> {
    if let Some(id) = hub.live_session_by_any_id(&link.session) {
        return Ok(id);
    }
    let Some(mesh) = hub.mesh.get() else {
        return Err(format!(
            "no session: {} (the link's session is not on this machine and the mesh relay is off)",
            link.session
        ));
    };
    match read_book(hub, &mesh).await {
        Ok(book) => by_link(&book, link),
        Err(why) => Err(format!("not sent: {} is not on this machine and {why}", link.session)),
    }
}

/// [`link_target`] against one read of the book: the one session whose id or harness session id
/// is the link's (on the link's host when it names one).
pub(crate) fn by_link(
    book: &AddressBook,
    link: &crate::agent_link::AgentLink,
) -> Result<String, String> {
    let id = link.session.as_str();
    let found: Vec<&BookSession> = book
        .sessions
        .iter()
        .filter(|s| s.session_id == id || s.agent_session_id.as_deref() == Some(id))
        .filter(|s| link.host.as_deref().is_none_or(|h| s.host == h))
        .collect();
    match found.as_slice() {
        [one] => Ok(format!("{}/{}", one.host, one.session_id)),
        [] => Err(format!(
            "no session: {id} (no session here or on the mesh hub's address book has the link's \
             session id; it may have closed)"
        )),
        many => {
            let mut keys: Vec<String> =
                many.iter().map(|s| format!("{}/{}", s.host, s.session_id)).collect();
            keys.sort();
            Err(format!(
                "no single session: {id} (several have it: {}; send to one)",
                keys.join(", ")
            ))
        }
    }
}

fn key_of(s: &BookSession) -> String {
    format!("{}/{}", s.host, s.name)
}

/// The refusal a [`Check::Refuse`] answers the send with.
pub(crate) fn refusal(target: &str, text: String) -> RpcError {
    RpcError::invalid_params(text)
        .with_data(json!({"reason": "send.no_session", "target": target, "checked": "mesh"}))
}

#[cfg(all(test, acpmux_tests_server))]
#[path = "send_check_tests.rs"]
mod tests;
