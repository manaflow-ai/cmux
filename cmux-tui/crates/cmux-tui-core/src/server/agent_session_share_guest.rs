//! A link share's guest (`agent_session_shares.rs`): the author it binds as
//! (`agent-session-proxy-bind {link_guest}`) and the check of each frame it sends after.
//!
//! A Drive role a paired phone's lane granted ([`Invitee::granted_by`]) needs that phone's Full
//! access as it is now, as the grant did (Rule 4, T45): while acpmux refuses the phone the Mac
//! app's rules (switched off, removed), the guest binds and sends as Talk, its prompts waiting for
//! the owner's approval. An acpmux older than the lane cannot say, and serves the phone by this
//! Mac's pairing store, so the store says instead: Full access on holds the role; off, removed or
//! without the setting is refused. While acpmux does not say (not answering, the phone's record
//! pending), a bound guest keeps the role it bound with and a guest binding reads as Talk. The
//! person's own invites, from the Mac app or any connection that is not a phone's lane, are
//! unaffected.

use std::collections::HashMap;
use std::path::PathBuf;
use std::sync::{Arc, LazyLock, Mutex, MutexGuard};
use std::time::{Duration, Instant};

use base64::Engine as _;
use cmux_json::JsonSet as _;
use serde::Deserialize;
use serde_json::{Value, json};

use super::{
    GUEST_PREFIX, Guest, InviteState, LinkShare, Refusal, Role, Teammate, digest, role_of,
    tab_session, valid_id,
};
use crate::mux::Mux;
use crate::server::MuxClientRegistryExt as _;
use crate::server::agent_session_attach::agent_session_link::{
    AcpmuxSocket, NotMac, device_on_in_the_store,
};

/// How long acpmux's answer for a granting phone stands: a guest's frames that come together ask
/// once (each ask is a link of its own, which may wait seconds), and a phone switched off takes
/// its guests' Drive role within this.
const GRANT_FRESH: Duration = Duration::from_secs(3);

/// What acpmux says, now, of the phone that granted a Drive role.
#[derive(Clone, Copy)]
enum Grant {
    /// It serves the phone as the Mac app, or (older than the lane) the pairing store has the
    /// phone's Full access on: the role holds.
    Holds,
    /// It holds the phone to the Web's rules, or the phone was removed; or (older than the lane)
    /// the pairing store has the phone off, removed, or without the setting.
    Refused,
    /// It did not say: not answering, or the phone's record pending.
    Unknown,
}

/// acpmux's answers by its socket and the granting phone, each with when it came.
type Answers = HashMap<(PathBuf, String), (Instant, Grant)>;

/// acpmux's latest [`Answers`].
static GRANTS: LazyLock<Mutex<Answers>> = LazyLock::new(Mutex::default);

/// What acpmux at `path` says of `phone`: its answer from the last [`GRANT_FRESH`], else asked.
fn grant(path: PathBuf, phone: String) -> Grant {
    let key = (path, phone);
    if let Some((at, grant)) = lock(&GRANTS).get(&key)
        && at.elapsed() < GRANT_FRESH
    {
        return *grant;
    }
    let socket = AcpmuxSocket::for_phone(key.0.clone(), Some(key.1.clone()));
    let grant = match socket.serves_as_the_mac() {
        Ok(()) => Grant::Holds,
        Err(NotMac::Refused) => Grant::Refused,
        // Older than the lane, acpmux serves the phone by its pairing record, which says.
        Err(NotMac::Outdated) if device_on_in_the_store(&key.0, &key.1) => Grant::Holds,
        Err(NotMac::Outdated) => Grant::Refused,
        Err(NotMac::Pending | NotMac::Unavailable) => Grant::Unknown,
    };
    let mut grants = lock(&GRANTS);
    grants.retain(|_, (at, _)| at.elapsed() < GRANT_FRESH);
    grants.insert(key, (Instant::now(), grant));
    grant
}

/// The phone whose lane granted `guest`'s Drive role, if a phone's lane did ([`role_of`]: the
/// account's live invite).
pub(super) fn drive_granted_by(share: &LinkShare, guest: &Guest) -> Option<String> {
    let account = guest.account.as_ref()?;
    if role_of(guest, &share.invitees) != Role::Drive {
        return None;
    }
    let invite = share.invitees.iter().find(|i| i.account == *account);
    invite.filter(|i| i.state == InviteState::Invited)?.granted_by.clone()
}

/// `author` with the role it has now: a Drive role granted `by` a phone's lane reads as Talk
/// (with the owner's approval, as [`super::author_of`] writes one) while acpmux refuses that phone
/// the Mac app's rules, or, older than the lane, its pairing store has the phone off. While acpmux
/// does not say, a guest `bound` as Drive keeps it, and one binding (no `bound`) reads as Talk.
/// Asked on a link of its own, never under the shares lock.
fn as_granted(mux: &Mux, mut author: Value, by: Option<String>, bound: Option<&Value>) -> Value {
    let Some(phone) = by else { return author };
    let socket: Option<PathBuf> = mux.control_clients().agent_sessions.socket();
    let bound_drive = bound.is_some_and(|bound| bound["role"] == json!(Role::Drive));
    match socket.map_or(Grant::Unknown, |path| grant(path, phone)) {
        Grant::Holds => return author,
        Grant::Unknown if bound_drive => return author,
        Grant::Unknown | Grant::Refused => {}
    }
    author.set("role", json!(Role::Talk));
    author.set("approval", json!("owner"));
    author
}

/// Forgets acpmux's answers from `socket`, so the next frame asks it again.
#[cfg(test)]
pub(in crate::server) fn expire_grants(socket: &std::path::Path) {
    lock(&GRANTS).retain(|(path, _), _| path != socket);
}

fn lock<T>(mutex: &Mutex<T>) -> MutexGuard<'_, T> {
    mutex.lock().unwrap_or_else(|e| e.into_inner())
}

/// `agent-session-proxy-bind {link_guest: {share_id, guest_id}}`: the author of a live guest.
pub(in crate::server) fn guest_author(mux: &Arc<Mux>, link: Value) -> Result<Value, Refusal> {
    #[derive(Deserialize)]
    #[serde(deny_unknown_fields)]
    struct Link {
        share_id: String,
        guest_id: String,
    }
    let link: Link = serde_json::from_value(link).map_err(|_| Refusal::BadRequest)?;
    let shares = &mux.control_clients().agent_sessions.link_shares;
    let directory = mux.session_state_directory();
    shares.serve(mux);
    let found = shares.guest(directory.as_deref(), &link.share_id, &link.guest_id);
    shares.settle(mux);
    #[cfg(test)]
    if let Some(hook) = shares.bind_hook.lock().unwrap_or_else(|e| e.into_inner()).take() {
        hook();
    }
    let found = found.map(|(_, _, author, by)| as_granted(mux, author, by, None));
    found.map_err(|_| Refusal::ShareEnded)
}

/// The acpmux prompt id of a guest's prompt: `g-` and 22 characters of base64url SHA-256 of the
/// share, the guest and the prompt's `client_id`.
pub(super) fn guest_prompt_id(share_id: &str, guest_id: &str, client_id: &str) -> String {
    let hash = digest(&[share_id, guest_id, client_id]);
    let prompt_id = base64::engine::general_purpose::URL_SAFE_NO_PAD.encode(hash);
    format!("g-{}", prompt_id.get(..22).unwrap_or(&prompt_id))
}

/// A bound guest's frame: its share and guest are still live, it names no other author or chat,
/// and it goes to the surface that shows the share's chat (whatever surface it named). A prompt's
/// id is `g-` and 22 characters of base64url SHA-256 of the share, the guest and the frame's
/// `client_id`, so acpmux's prompt ledger runs a retried prompt once.
pub(in crate::server) fn check_guest(
    mux: &Mux,
    client: u64,
    bound: Value,
    supplied: Option<Value>,
    pinned: Option<Value>,
    object: &mut serde_json::Map<String, Value>,
) -> Result<Teammate, Refusal> {
    let id = bound.get("id").and_then(Value::as_str).unwrap_or_default();
    let (share_id, guest_id) = id
        .strip_prefix(GUEST_PREFIX)
        .and_then(|rest| rest.split_once('.'))
        .ok_or(Refusal::NotTrusted)?;
    let shares = &mux.control_clients().agent_sessions.link_shares;
    let directory = mux.session_state_directory();
    let found = shares.guest(directory.as_deref(), share_id, guest_id);
    shares.settle(mux);
    let (session, surface, author, by) = found.map_err(|_| Refusal::ShareEnded)?;
    let phone_granted = by.is_some();
    let author = as_granted(mux, author, by, Some(&bound));
    if author != bound && phone_granted {
        // acpmux refuses the granting phone now, or serves it again: its connection closes
        // and its relay binds again with the role it has now, as for an owner's role change.
        lock(&shares.rebound).push(format!("{share_id}.{guest_id}"));
        shares.settle(mux);
    }
    if author != bound
        || supplied.is_some_and(|a| a != bound)
        || pinned.is_some_and(|p| p.as_str() != Some(session.as_str()))
    {
        return Err(Refusal::NotTrusted);
    }
    let cmd = object.get("cmd").and_then(Value::as_str).unwrap_or_default().to_owned();
    if cmd == "agent-session-prompt" {
        let client_id = object.remove("client_id");
        let client_id = client_id.as_ref().and_then(Value::as_str).filter(|c| valid_id(c));
        let Some(client_id) = client_id else { return Err(Refusal::BadRequest) };
        object.insert("prompt_id".into(), json!(guest_prompt_id(share_id, guest_id, client_id)));
    }
    if cmd == "agent-session-detach" {
        // This connection's attachment to the shared chat, on whatever surface it resolved to
        // (after a restart that is not the share's stored one).
        let attached = mux
            .control_clients()
            .agent_sessions
            .lock()
            .attachments
            .iter()
            .find(|((c, _), a)| *c == client && a.record_session == session)
            .map(|((_, s), _)| *s);
        object.insert("surface".into(), json!(attached.unwrap_or(surface)));
        return Ok(Teammate { author, pinned: None });
    }
    let surface = chat_surface(mux, &session, surface).ok_or(Refusal::NotShared)?;
    object.insert("surface".into(), json!(surface));
    Ok(Teammate { author, pinned: Some(session) })
}

/// The share's surface, or (after a restart renumbered the surfaces) the one showing its chat.
pub(in crate::server) fn chat_surface(mux: &Mux, session: &str, surface: u64) -> Option<u64> {
    let shown = Some(surface).filter(|s| tab_session(mux, *s).as_deref() == Some(session));
    shown.or_else(|| {
        let surfaces = mux.with_state(|state| state.surfaces.keys().copied().collect::<Vec<_>>());
        surfaces.into_iter().find(|s| tab_session(mux, *s).as_deref() == Some(session))
    })
}
