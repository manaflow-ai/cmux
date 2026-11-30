//! Link shares (`agent-session-share-*`, chat-multiplayer.md 4.2): one chat via a link of few
//! uses (default 1), expiring (default 24 h). Records persist beside the registry
//! (`agent-session-shares.json`, owner-only, atomic, `state_file.rs`). A share pins the acpmux
//! session, not the per-boot surface.
//!
//! Owner-only verbs: same-user unix, unbound, no relay. Secrets kept as SHA-256. Guests bind via
//! `agent-session-proxy-bind {link_guest}` as `{id: "guest:<share_id>.<guest_id>", name, role, avatar?}`.
//! Accountless: `view`. Signed in (`account`), uninvited, with the secret: itself,
//! `via: link`, a use, `talk` unless `signed_in_role: view`. Invitees: invite's role. Prompts
//! need `approval: "owner"` without a current Drive invite. Each frame and stream record
//! rechecks share, expiry, kick; any end closes connections (`settle`); expiry is a one-shot timer.
//!
//! `agent-session-share-invite {share_id, account, role}`: the room redeems with `account`
//! after sign-in while invited; no use spent. Viewers watch, talkers await approval, drivers
//! send unheld and can stop. `-uninvite` kicks. Invites and `-list` answer `invite_url`
//! (`<room origin>/i/<share_id>`, no secret; null without a room).
//! `-invite-chat {surface, account, role}` makes the invite share if missing (`open.rs`).
//!
//! With a room (`agent_session_share_room.rs`), create provisions there first (`provisioning`);
//! revokes and kicks follow (`pending_room_ops`, retried until acked). Else `active`, `url` null.

use std::collections::{BTreeSet, HashSet};
use std::path::Path;
use std::sync::atomic::{AtomicU64, Ordering};
use std::sync::{Arc, Mutex, Weak};
use std::time::{Duration, SystemTime, UNIX_EPOCH};

use base64::Engine as _;
use cmux_json::JsonSet as _;
use serde::{Deserialize, Serialize};
use serde_json::{Value, json};
use sha2::{Digest as _, Sha256};

use super::super::{MessageWriter, Refusal, Response, ok, send_response, tab_session};
use super::Teammate;
use crate::apps::timer::{TimerId, Timers};
use crate::mux::{Mux, MuxEvent};
use crate::server::agent_transfer::state_file::{read_trusted, save};

#[path = "agent_session_share_link.rs"]
mod link;
#[path = "agent_session_share_transfer.rs"]
mod transfer;
pub(crate) use transfer::{
    abort_transferred_chat_shares, finish_transferred_chat_shares, freeze_transferred_chat_shares,
    reconcile_transferred_chat_shares, stage_transferred_chat_shares,
};
#[path = "agent_session_share_open.rs"]
mod open;
#[path = "agent_session_share_room.rs"]
pub(in crate::server) mod room;

pub(super) const GUEST_PREFIX: &str = "guest:";
const FILE: &str = "agent-session-shares.json";
/// Extra transfer-manifest member carrying link shares with a moved chat.
pub(crate) const TRANSFER_FIELD: &str = "cmuxShares";
const DEFAULT_TTL_SECS: u64 = 24 * 60 * 60;
const MAX_TTL_SECS: u64 = 7 * DEFAULT_TTL_SECS;
const MIN_TTL_SECS: u64 = 60;
const MAX_USES: u32 = 8;
/// Uses of a link with a role: anonymous guests watch, signed-in prompts are held, so many
/// are safe; the room bounds live guests, `fits` recorded ones.
const MAX_LINK_USES: u32 = 1000;
/// A guest's avatar URL (`https://` only), in bytes.
pub(super) const MAX_AVATAR_BYTES: usize = 1024;
/// Records kept (ended ones pruned first); stays far below `state_file.rs` 64 KiB MAX_FILE_BYTES.
const MAX_SHARES: usize = 16;
/// A guest's `client_id` or a redeem's `attempt_id`, in bytes.
const MAX_ID_BYTES: usize = 128;

#[derive(Clone, Copy, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "lowercase")]
enum ShareState {
    Provisioning,
    Active,
    Revoked,
    Expired,
    Closed,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "lowercase")]
enum GuestState {
    Active,
    Kicked,
    Left,
}

#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
struct Guest {
    guest_id: String,
    name: String,
    joined_at: u64,
    state: GuestState,
    /// `attempt_id` SHA-256; retries reuse it.
    attempt_id_sha256: String,
    /// Room-attested account (invitee, or `via: link`); `None`: anonymous.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    account: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    role: Option<Role>,
    /// `link`: joined by secret (a use), not invite; [`forget_gone`] drops it when gone.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    via: Option<Via>,
    /// Avatar beside the guest's messages; dropped when the registry would not fit.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    avatar_url: Option<String>,
}

/// Account join route (absent: invite).
#[derive(Clone, Copy, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "lowercase")]
enum Via {
    Link,
}

impl Guest {
    /// Joined as an invited account (its role, its own bound, no use spent).
    fn invited(&self) -> bool {
        self.account.is_some() && self.via.is_none()
    }
}

/// Keeps an `https://` printable-ASCII avatar, as acpmux `author.rs`; else the guest joins without.
fn avatar(url: Option<String>) -> Option<String> {
    url.filter(|url| {
        url.len() <= MAX_AVATAR_BYTES
            && url.len() > "https://".len()
            && url.starts_with("https://")
            && url.bytes().all(|b| b.is_ascii_graphic())
    })
}

/// A create's terms: lifetime, guest cap, request id (`LinkShare::create_id`).
#[derive(Clone, Debug, Default, PartialEq)]
pub(super) struct ShareTerms {
    pub(super) ttl_secs: u64,
    pub(super) uses: u32,
    pub(super) create_id: Option<String>,
    /// Link role; lifts the uses cap. Anonymous guests only watch.
    pub(super) role: Option<Role>,
    /// Uninvited signed-in role; `None`: `talk`.
    pub(super) signed_in_role: Option<Role>,
}

/// 64 KiB `state_file` bound, less a margin.
const MAX_SAVED_BYTES: usize = 62 * 1024;

/// Restart-safe at worst: every share ended, guest kicked, invitee removed, kick and room
/// `DELETE` queued, roomless share given the largest room answer (`room::adopt`,
/// `room::retire`). Gates adds; kicks, revokes, expiry, closes, room answers are never refused.
fn fits(shares: &[LinkShare]) -> bool {
    let mut worst = shares.to_vec();
    for share in &mut worst {
        // `provisioning` is the longest state; an end writes a shorter one.
        share.state = ShareState::Provisioning;
        if share.room.is_none() {
            share.room = Some(json!({"url": "u".repeat(room::MAX_ROOM_URL_BYTES),
                "host_token": "t".repeat(room::MAX_HOST_TOKEN_BYTES)}));
        }
        for guest in share.guests.iter_mut().filter(|g| g.state == GuestState::Active) {
            guest.state = GuestState::Kicked;
            share.pending_room_ops.push(json!({"op": "kick", "guest_id": guest.guest_id}));
        }
        for invitee in &mut share.invitees {
            invitee.state = InviteState::Removed;
        }
        if !share.delete_queued() {
            share.pending_room_ops.push(json!({"op": "delete"}));
        }
    }
    serde_json::to_vec(&worst).is_ok_and(|bytes| bytes.len() <= MAX_SAVED_BYTES)
}

/// [`fits`] after pruning ended shares, then gone guests ([`forget_gone`]);
/// `connected` is asked only then, under the shares lock.
fn fits_or_prune(shares: &mut Vec<LinkShare>, now: u64, connected: Connected<'_>) -> bool {
    if fits(shares) {
        return true;
    }
    prune(shares);
    if fits(shares) {
        return true;
    }
    forget_gone(shares, now, &connected());
    fits(shares)
}

/// Answers which link guests are still around ([`LinkShares::present`]).
type Connected<'a> = &'a dyn Fn() -> Present;

/// Guests around (`<share_id>.<guest_id>`): bound, or within [`KEEP_MS`] of leaving
/// (`LinkShares::seen`) or of load.
#[derive(Debug, Default)]
pub(super) struct Present {
    pub(super) guests: HashSet<String>,
    pub(super) loaded_at: u64,
}

/// Kept this long past a link guest's join, last disconnect, and registry load, so a redeem
/// retry, a late first bind, or a relay after a room/daemon restart still finds it.
const KEEP_MS: u64 = 10 * 60 * 1000;

/// Drops link guests (never invitees') that left: not kicked, not [`Present`], joined
/// [`KEEP_MS`]+ ago; a view link admits 1000, more than the file holds (cmux#37803, F4).
/// Returning costs a use; `uses_left` stays exact. Kicked ones stay to answer `share.kicked`;
/// invitees: `MAX_GUESTS_PER_ACCOUNT`.
fn forget_gone(shares: &mut [LinkShare], now: u64, present: &Present) {
    for share in shares {
        let share_id = &share.share_id;
        share.guests.retain(|g| {
            g.invited()
                || g.state == GuestState::Kicked
                || now.saturating_sub(g.joined_at.max(present.loaded_at)) < KEEP_MS
                || present.guests.contains(&format!("{share_id}.{}", g.guest_id))
        });
    }
}

/// Drops ended shares, except one whose room must still hear of it. Only history: its id
/// answers `share.unknown` after.
fn prune(shares: &mut Vec<LinkShare>) {
    shares.retain(|s| {
        s.live().is_ok()
            || s.state == ShareState::Provisioning
            || s.pending_room_ops.iter().any(|o| op_of(o) != Some("kick"))
    });
}

/// Accounts invited to one share at once.
const MAX_INVITEES: usize = 16;
/// An invited account's live guests at once (its browsers and devices).
const MAX_GUESTS_PER_ACCOUNT: usize = 4;
/// An account (an email address or a cmux `@handle`), in bytes.
const MAX_ACCOUNT_BYTES: usize = 320;

/// `view` watches, `talk` prompts (held), `drive` needs no approval (named invites only).
#[derive(Clone, Copy, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "lowercase")]
pub(super) enum Role {
    View,
    Talk,
    Drive,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "lowercase")]
enum InviteState {
    Invited,
    Removed,
}

/// Pending requests per share at once.
const MAX_REQUESTS: usize = 16;
/// Per share, incl. declined (no re-asking).
const MAX_REQUEST_RECORDS: usize = MAX_REQUESTS * 4;

#[derive(Clone, Copy, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "lowercase")]
enum RequestState {
    Pending,
    Declined,
}

/// A signed-in account's ask for access ("Request access"), one per account per share.
/// Approved: invitee. Declined: kept, untold, so it can't ask again.
#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
struct AccessRequest {
    /// Trimmed and lowercased (`normal_account`), as the room attested it.
    account: String,
    name: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    avatar_url: Option<String>,
    requested_at: u64,
    state: RequestState,
}

/// An account the owner invited to a share.
#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
struct Invitee {
    /// Trimmed and lowercased (`normal_account`).
    account: String,
    role: Role,
    invited_at: u64,
    state: InviteState,
}

/// Trimmed, lowercased, one token, 3–320 bytes; an email or `@handle`.
fn normal_account(account: &str) -> Result<String, &'static str> {
    let account = account.trim().to_lowercase();
    let token = !account.chars().any(|c| c.is_whitespace() || c.is_control());
    let shaped = account.strip_prefix('@').map_or_else(
        || {
            account
                .split_once('@')
                .is_some_and(|(user, host)| !user.is_empty() && host.contains('.'))
        },
        |handle| !handle.is_empty() && !handle.contains('@'),
    );
    if token && shaped && (3..=MAX_ACCOUNT_BYTES).contains(&account.len()) {
        Ok(account)
    } else {
        Err("share.bad_request")
    }
}

/// A client's `create_id`, in bytes.
const MAX_CREATE_ID_BYTES: usize = 64;

/// One share; times are Unix milliseconds.
#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
struct LinkShare {
    share_id: String,
    session: String,
    /// Create-time surface, this boot's number.
    surface: u64,
    created_at: u64,
    expires_at: u64,
    uses_left: u32,
    state: ShareState,
    secret_sha256: String,
    #[serde(default)]
    provision_key: Option<String>,
    /// Client's create id, to find and end an unanswered create. Not secret.
    #[serde(default)]
    create_id: Option<String>,
    #[serde(default)]
    room: Option<Value>,
    #[serde(default)]
    pending_room_ops: Vec<Value>,
    guests: Vec<Guest>,
    #[serde(default)]
    invitees: Vec<Invitee>,
    /// Accounts asking the owner for access (old files and old daemons have none).
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    requests: Vec<AccessRequest>,
    /// Link role (lifts the uses cap); anonymous guests only watch. Invitees keep theirs.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    role: Option<Role>,
    /// Uninvited signed-in guest's role: `talk` if none (even on `view` links), or `view`.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    signed_in_role: Option<Role>,
}

impl LinkShare {
    /// Ok while a guest may join or act: active and not expired.
    fn live(&self) -> Result<(), &'static str> {
        match self.state {
            ShareState::Active => Ok(()),
            ShareState::Provisioning => Err("share.provisioning"),
            ShareState::Revoked => Err("share.revoked"),
            ShareState::Expired => Err("share.expired"),
            ShareState::Closed => Err("share.closed"),
        }
    }

    /// Room string field, if any.
    fn room_str(&self, field: &str) -> Option<&str> {
        self.room.as_ref()?.get(field)?.as_str()
    }

    /// `<origin>/i/<share_id>`, secretless (room signs in); null sans room.
    fn invite_url(&self) -> Value {
        self.room_str("url")
            .map_or(Value::Null, |origin| json!(format!("{origin}/i/{}", self.share_id)))
    }

    /// The room's `DELETE` is already queued.
    fn delete_queued(&self) -> bool {
        self.pending_room_ops.iter().any(|op| op_of(op) == Some("delete"))
    }

    fn shown(&self, now: u64) -> Value {
        let guests: Vec<Value> = self
            .guests
            .iter()
            .map(|g| {
                let mut shown = json!({"guest_id": g.guest_id, "name": g.name,
                    "joined_at": g.joined_at, "state": g.state});
                if let Some(account) = &g.account {
                    shown["account"] = json!(account);
                    shown["role"] = json!(g.role);
                }
                if let Some(via) = g.via {
                    shown.set("via", json!(via));
                }
                if let Some(avatar) = &g.avatar_url {
                    shown.set("avatar_url", json!(avatar));
                }
                shown
            })
            .collect();
        let invitees: Vec<Value> = self
            .invitees
            .iter()
            .map(|i| {
                json!({"account": i.account, "role": i.role, "invited_at": i.invited_at,
                    "state": i.state})
            })
            .collect();
        // Pending only: a declined account is never shown (nor told).
        let requests: Vec<Value> = self
            .requests
            .iter()
            .filter(|r| r.state == RequestState::Pending)
            .map(|r| {
                let mut shown = json!({"account": r.account, "name": r.name,
                    "requested_at": r.requested_at, "state": r.state});
                if let Some(avatar) = &r.avatar_url {
                    shown.set("avatar_url", json!(avatar));
                }
                shown
            })
            .collect();
        json!({"share_id": self.share_id, "session": self.session, "surface": self.surface,
            "created_at": self.created_at, "expires_at": self.expires_at,
            "expires_in_secs": self.expires_at.saturating_sub(now) / 1000,
            "uses_left": self.uses_left, "state": self.state, "url": null,
            "create_id": self.create_id,
            "room": self.room.as_ref().map(|room| room.get("url").cloned().unwrap_or(Value::Null)),
            "invite_url": self.invite_url(), "role": self.role,
            "signed_in_role": self.signed_in_role, "guests": guests,
            "invitees": invitees, "requests": requests})
    }
}

/// Link shares, loaded lazily from state.
#[derive(Default)]
pub(in crate::server) struct LinkShares {
    shares: Mutex<Option<Vec<LinkShare>>>,
    pending_transfers: transfer::Pending,
    outgoing_transfers: transfer::Pending,
    timers: Timers,
    /// Armed timer and expiry; set only under the shares lock, so it matches.
    armed: Mutex<Option<(TimerId, u64)>>,
    /// Guests' last disconnect times (within [`KEEP_MS`]), counted [`Self::present`].
    seen: Mutex<std::collections::HashMap<String, u64>>,
    /// When the file was read (daemon start).
    loaded_at: AtomicU64,
    /// Ended shares (`None`)/guests to close.
    ended: Mutex<Vec<(String, Option<String>)>>,
    /// Guests whose role changed since `settle`: close, rebind with the new role.
    rebound: Mutex<Vec<String>>,
    /// Running room DELETE workers, one per share: expiry must not start a second.
    room_deletes: Mutex<HashSet<String>>,
    /// The daemon the timer's job runs for (set by the first verb or bind).
    mux: Mutex<Weak<Mux>>,
    /// The hosted room each share is bridged to.
    pub(in crate::server) bridge: room::Bridge,
    /// Added to the wall clock (tests move time with it).
    skew_ms: AtomicU64,
    /// Runs once between a guest bind's check and its registration (tests).
    #[cfg(test)]
    pub(super) bind_hook: Mutex<Option<Box<dyn FnOnce() + Send>>>,
    /// File unreadable, not yet `set_aside`: writes refused.
    unreadable: std::sync::atomic::AtomicBool,
    /// Every write fails while set (tests).
    #[cfg(test)]
    pub(super) refuse_writes: std::sync::atomic::AtomicBool,
    /// Pinged per refused write (tests).
    #[cfg(test)]
    pub(super) refused_write: Mutex<Option<std::sync::mpsc::Sender<()>>>,
    /// Moving an unreadable file aside fails while set (tests).
    #[cfg(test)]
    pub(super) refuse_set_aside: std::sync::atomic::AtomicBool,
    /// Set-aside copy's ms (tests; 0: clock).
    #[cfg(test)]
    pub(super) set_aside_ms: AtomicU64,
}

impl Drop for LinkShares {
    fn drop(&mut self) {
        self.timers.stop();
    }
}

/// Hard-links the file to the first free `.unreadable`, `.unreadable-<ms>`, `…-1`, … (never
/// overwrites, unlike `rename`), then unlinks it; no hard links: `rename` to a free name.
fn set_aside_unreplaced(directory: &Path, ms: u64) -> std::io::Result<()> {
    use std::io::ErrorKind;
    let path = directory.join(FILE);
    let mut attempt = 0u64;
    loop {
        let aside = directory.join(match attempt {
            0 => format!("{FILE}.unreadable"),
            1 => format!("{FILE}.unreadable-{ms}"),
            n => format!("{FILE}.unreadable-{ms}-{}", n - 1),
        });
        attempt += 1;
        match std::fs::hard_link(&path, &aside) {
            Ok(()) => {
                return match std::fs::remove_file(&path) {
                    Err(error) if error.kind() != ErrorKind::NotFound => Err(error),
                    _ => Ok(()),
                };
            }
            Err(error) if error.kind() == ErrorKind::AlreadyExists => {}
            Err(error) if error.kind() == ErrorKind::NotFound => return Ok(()),
            Err(_) if std::fs::symlink_metadata(&aside).is_ok() => {}
            Err(_) => {
                return match std::fs::rename(&path, &aside) {
                    Err(error) if error.kind() == ErrorKind::NotFound => Ok(()),
                    moved => moved,
                };
            }
        }
    }
}

fn wall_ms() -> u64 {
    SystemTime::now().duration_since(UNIX_EPOCH).map_or(0, |d| d.as_millis() as u64)
}

fn token<const N: usize>() -> Result<String, &'static str> {
    let mut bytes = [0u8; N];
    getrandom::fill(&mut bytes).map_err(|_| "share.unsaved")?;
    Ok(base64::engine::general_purpose::URL_SAFE_NO_PAD.encode(bytes))
}

fn digest(parts: &[&str]) -> [u8; 32] {
    let mut hash = Sha256::new();
    for (index, part) in parts.iter().enumerate() {
        if index > 0 {
            hash.update([0u8]);
        }
        hash.update(part.as_bytes());
    }
    hash.finalize().into()
}

fn hex(bytes: &[u8]) -> String {
    bytes.iter().map(|b| format!("{b:02x}")).collect()
}

/// Constant-time equality of two hex digests.
fn same(a: &str, b: &str) -> bool {
    a.len() == b.len() && a.bytes().zip(b.bytes()).fold(0u8, |acc, (x, y)| acc | (x ^ y)) == 0
}

/// acpmux `author.rs` `valid`, `unshown`: 1–64 visible chars, one line.
fn valid_name(name: &str) -> bool {
    let unshown = |c: char| {
        c.is_control()
            || (c.is_whitespace() && c != ' ')
            || matches!(
                c,
                '\u{200B}'..='\u{200F}'
                    | '\u{202A}'..='\u{202E}'
                    | '\u{2066}'..='\u{2069}'
                    | '\u{FEFF}'
            )
    };
    name.chars().count() <= 64 && !name.trim().is_empty() && !name.chars().any(unshown)
}

fn valid_id(id: &str) -> bool {
    (1..=MAX_ID_BYTES).contains(&id.len())
}

fn find<'a>(
    shares: &'a mut [LinkShare],
    share_id: &str,
) -> Result<&'a mut LinkShare, &'static str> {
    shares.iter_mut().find(|s| s.share_id == share_id).ok_or("share.unknown")
}

/// Bound role; Drive needs this account's live invite at every check.
fn role_of(guest: &Guest, invitees: &[Invitee]) -> Role {
    let Some(account) = &guest.account else { return Role::View };
    match guest.role.unwrap_or(Role::View) {
        Role::Drive if guest.via.is_none() => invitees
            .iter()
            .find(|i| i.account == *account && i.state == InviteState::Invited)
            .map_or(Role::View, |i| i.role),
        Role::Drive => Role::View,
        role => role,
    }
}

/// Guest's author ([`role_of`]), stamped on sends (`_meta.acpmux.author`) all see: never the
/// account (often an email). Avatar as `avatar` (`fromAvatar`).
fn author_of(share: &LinkShare, guest: &Guest) -> Value {
    let role = role_of(guest, &share.invitees);
    let mut author = json!({"id": format!("{GUEST_PREFIX}{}.{}", share.share_id, guest.guest_id),
        "name": guest.name, "role": role});
    if role != Role::Drive {
        author.set("approval", json!("owner"));
    }
    if let Some(avatar) = &guest.avatar_url {
        author.set("avatar", json!(avatar));
    }
    author
}

pub(super) fn view_only(author: &Value) -> bool {
    !matches!(author.get("role").and_then(Value::as_str), Some("talk" | "drive"))
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct Create {
    surface: u64,
    /// Caller's session on `surface`; moved chat → `share.chat_moved`.
    #[serde(default)]
    session: Option<String>,
    /// The caller's id for this request, shown in list (`LinkShare::create_id`).
    #[serde(default)]
    create_id: Option<String>,
    #[serde(default)]
    ttl_secs: Option<u64>,
    #[serde(default)]
    uses: Option<u32>,
    /// Link role: any allows 1000 uses; anonymous guests only watch.
    #[serde(default)]
    role: Option<Role>,
    /// Uninvited signed-in role: `talk` (default) or `view`.
    #[serde(default)]
    signed_in_role: Option<Role>,
    /// Cloud token, room `PUT` only; unstored.
    #[serde(default)]
    owner_token: Option<String>,
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct List {
    #[serde(default)]
    surface: Option<u64>,
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct Named {
    share_id: String,
    #[serde(default)]
    guest_id: Option<String>,
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
pub(super) struct Invite {
    pub(super) share_id: String,
    pub(super) account: String,
    #[serde(default)]
    pub(super) role: Option<Role>,
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct Uninvite {
    share_id: String,
    account: String,
}

/// `agent-session-share-request-approve`.
#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct Approve {
    share_id: String,
    account: String,
    #[serde(default)]
    role: Option<Role>,
}

/// Room `request` frame; `account` is room-attested (anonymous can't ask).
#[derive(Debug)]
pub(super) struct AccessAsk {
    pub(super) share_id: String,
    pub(super) account: Option<String>,
    pub(super) name: String,
    pub(super) avatar_url: Option<String>,
}

/// Link guest (`secret`), invitee (`account`), or both. `account`/`avatar_url` are trusted
/// only from the room host socket (`room.rs`) or owner's unix connection.
#[derive(Debug, Deserialize)]
#[serde(deny_unknown_fields)]
pub(super) struct Redeem {
    pub(super) share_id: String,
    #[serde(default)]
    pub(super) secret: Option<String>,
    pub(super) name: String,
    pub(super) attempt_id: String,
    #[serde(default)]
    pub(super) account: Option<String>,
    /// `https://`, ≤1024 bytes, else dropped.
    #[serde(default)]
    pub(super) avatar_url: Option<String>,
}

impl LinkShares {
    fn now(&self) -> u64 {
        wall_ms().saturating_add(self.skew_ms.load(Ordering::Relaxed))
    }

    #[cfg(test)]
    pub(super) fn advance(&self, by: Duration) {
        self.skew_ms.fetch_add(by.as_millis() as u64, Ordering::Relaxed);
    }

    /// Runs `change` locked after marking expiries; `(v, true)` saves first, rolled back on
    /// failure (`share.unsaved`). Ended items queue for [`Self::settle`].
    fn with<T>(
        &self,
        directory: Option<&Path>,
        change: impl FnOnce(&mut Vec<LinkShare>, u64) -> Result<(T, bool), &'static str>,
    ) -> Result<T, &'static str> {
        let now = self.now();
        let mut slot = self.shares.lock().unwrap_or_else(|e| e.into_inner());
        let shares = slot.get_or_insert_with(|| self.load(directory));
        let start = shares.clone();
        // Expiry ends unopened shares too.
        for share in shares.iter_mut() {
            let open = matches!(share.state, ShareState::Active | ShareState::Provisioning);
            if open && now >= share.expires_at {
                share.state = ShareState::Expired;
            }
            // A share that ended keeps no requests.
            if !open {
                share.requests.clear();
            }
        }
        let before = shares.clone();
        let changed = change(shares, now).and_then(|answer| {
            self.outgoing_transfers.change(directory, transfer::OUTGOING_FILE, |outgoing| {
                for session in outgoing.keys() {
                    if !before
                        .iter()
                        .filter(|s| &s.session == session)
                        .eq(shares.iter().filter(|s| &s.session == session))
                    {
                        return Err("share.moving");
                    }
                }
                Ok(((), false))
            })?;
            Ok(answer)
        });
        let answer = match changed {
            Ok((value, true)) => match self.save(directory, shares) {
                Some(Err(error)) => {
                    *shares = before;
                    eprintln!("cmux-tui: link shares not written: {error}");
                    Err("share.unsaved")
                }
                _ => Ok(value),
            },
            Ok((value, false)) => Ok(value),
            // A refused change leaves nothing behind.
            Err(code) => {
                *shares = before;
                Err(code)
            }
        };
        self.note_ended(&start, shares);
        let changed = changed_chats(&start, shares, now);
        drop(slot);
        self.publish(changed);
        answer
    }

    /// Sends `agent-session-share-changed` for `chats` after the lock drops; no-op sans daemon.
    fn publish(&self, chats: BTreeSet<String>) {
        if chats.is_empty() {
            return;
        }
        let Some(mux) = self.mux.lock().unwrap_or_else(|e| e.into_inner()).upgrade() else {
            return;
        };
        for session in chats {
            mux.emit(MuxEvent::AgentSessionShareChanged { session });
        }
    }

    /// Shares in `directory`'s file. An unreadable file (too big, not ours, not JSON) is moved
    /// aside ([`Self::set_aside`]); until then [`Self::save`] refuses writes.
    fn load(&self, directory: Option<&Path>) -> Vec<LinkShare> {
        self.loaded_at.store(self.now(), Ordering::Relaxed);
        let Some(directory) = directory else { return Vec::new() };
        let path = directory.join(FILE);
        if std::fs::symlink_metadata(&path).is_err_and(|e| e.kind() == std::io::ErrorKind::NotFound)
        {
            return Vec::new();
        }
        let read = read_trusted(&path).and_then(|bytes| serde_json::from_slice(&bytes).ok());
        if let Some(shares) = read {
            return shares;
        }
        match self.set_aside(directory) {
            Ok(()) => eprintln!("cmux-tui: unreadable link shares kept aside as {FILE}.unreadable"),
            Err(error) => {
                eprintln!("cmux-tui: unreadable link shares not moved aside, not written: {error}");
                self.unreadable.store(true, Ordering::Relaxed);
            }
        }
        Vec::new()
    }

    /// Moves an unreadable file to a free `.unreadable[-<ms>[-<n>]]`, losing no copy; Ok if gone.
    fn set_aside(&self, directory: &Path) -> std::io::Result<()> {
        #[cfg(test)]
        if self.refuse_set_aside.load(Ordering::Relaxed) {
            return Err(std::io::Error::other("set aside refused (test)"));
        }
        #[cfg(test)]
        if let ms @ 1.. = self.set_aside_ms.load(Ordering::Relaxed) {
            return set_aside_unreplaced(directory, ms);
        }
        set_aside_unreplaced(directory, wall_ms())
    }

    fn save(&self, directory: Option<&Path>, shares: &[LinkShare]) -> Option<std::io::Result<()>> {
        #[cfg(test)]
        if self.refuse_writes.load(Ordering::Relaxed) {
            if let Some(told) =
                self.refused_write.lock().unwrap_or_else(|e| e.into_inner()).as_ref()
            {
                let _ = told.send(());
            }
            return Some(Err(std::io::Error::other("writes refused (test)")));
        }
        let directory = directory?;
        if self.unreadable.load(Ordering::Relaxed) {
            if let Err(error) = self.set_aside(directory) {
                return Some(Err(error));
            }
            eprintln!("cmux-tui: unreadable link shares kept aside as {FILE}.unreadable");
            self.unreadable.store(false, Ordering::Relaxed);
        }
        Some(save(directory, FILE, &shares))
    }

    pub(super) fn claim_room_delete(&self, share_id: &str) -> bool {
        self.room_deletes.lock().unwrap_or_else(|e| e.into_inner()).insert(share_id.to_owned())
    }

    /// Exports full live records (room credentials, roles); the room holds sockets meanwhile.
    #[cfg(test)]
    pub(crate) fn export_for_transfer(
        &self,
        directory: Option<&Path>,
        session: &str,
    ) -> Option<Value> {
        let mut slot = self.shares.lock().unwrap_or_else(|e| e.into_inner());
        let shares = slot.get_or_insert_with(|| self.load(directory));
        let now = self.now();
        let shares: Vec<_> = shares
            .iter()
            .filter(|share| {
                share.session == session && share.expires_at > now && share.live().is_ok()
            })
            .cloned()
            .collect();
        (!shares.is_empty()).then(|| serde_json::to_value(shares).ok()).flatten()
    }

    /// Drops source records after handoff; the target reuses the room's host token.
    pub(crate) fn detach_for_transfer(
        &self,
        directory: Option<&Path>,
        session: &str,
    ) -> Result<(), &'static str> {
        let mut slot = self.shares.lock().unwrap_or_else(|e| e.into_inner());
        let all = slot.get_or_insert_with(|| self.load(directory));
        let mut kept = all.clone();
        kept.retain(|share| share.session != session);
        if let Some(result) = self.save(directory, &kept) {
            result.map_err(|_| "share.unsaved")?;
        }
        self.note_ended(all, &kept);
        *all = kept;
        // A crash here: replay clears the source.
        self.outgoing_transfers.change(directory, transfer::OUTGOING_FILE, |outgoing| {
            Ok(((), outgoing.remove(session).is_some()))
        })?;
        drop(slot);
        self.publish(BTreeSet::from([session.to_owned()]));
        Ok(())
    }

    pub(super) fn release_room_delete(&self, share_id: &str) {
        self.room_deletes.lock().unwrap_or_else(|e| e.into_inner()).remove(share_id);
    }

    /// [`Present`] guests. Lock order: shares, mux slot, proxy authors, `seen`. A bind registers
    /// before `guest_live` (which waits on shares), and [`Self::left`] writes `seen` first, so
    /// no bound or recent guest is forgotten; a forgotten one's bind fails.
    pub(super) fn present(&self) -> Present {
        let now = self.now();
        let mut guests = HashSet::new();
        let mux = self.mux.lock().unwrap_or_else(|e| e.into_inner()).upgrade();
        if let Some(mux) = mux {
            let authors = mux
                .control_clients()
                .agent_sessions
                .proxy_authors
                .lock()
                .unwrap_or_else(|e| e.into_inner());
            guests.extend(
                authors.values().filter_map(|a| {
                    a["id"].as_str()?.strip_prefix(GUEST_PREFIX).map(str::to_owned)
                }),
            );
        }
        let mut seen = self.seen.lock().unwrap_or_else(|e| e.into_inner());
        seen.retain(|_, at| now.saturating_sub(*at) < KEEP_MS);
        guests.extend(seen.keys().cloned());
        Present { guests, loaded_at: self.loaded_at.load(Ordering::Relaxed) }
    }

    /// A guest disconnects: around [`KEEP_MS`] more for its relay's return. Call before
    /// removing its author.
    pub(in crate::server) fn left(&self, author: &Value) {
        let Some(key) = author["id"].as_str().and_then(|id| id.strip_prefix(GUEST_PREFIX)) else {
            return;
        };
        let now = self.now();
        let mut seen = self.seen.lock().unwrap_or_else(|e| e.into_inner());
        seen.retain(|_, at| now.saturating_sub(*at) < KEEP_MS);
        seen.insert(key.to_owned(), now);
    }

    /// Queues what stopped being live, and live guests whose role changed.
    fn note_ended(&self, start: &[LinkShare], now: &[LinkShare]) {
        let mut ended = self.ended.lock().unwrap_or_else(|e| e.into_inner());
        let mut rebound = self.rebound.lock().unwrap_or_else(|e| e.into_inner());
        for was in start.iter().filter(|s| s.live().is_ok()) {
            let Some(is) = now.iter().find(|s| s.share_id == was.share_id && s.live().is_ok())
            else {
                ended.push((was.share_id.clone(), None));
                continue;
            };
            for guest in was.guests.iter().filter(|g| g.state == GuestState::Active) {
                let still = is
                    .guests
                    .iter()
                    .find(|g| g.guest_id == guest.guest_id && g.state == GuestState::Active);
                match still {
                    None => ended.push((was.share_id.clone(), Some(guest.guest_id.clone()))),
                    Some(still)
                        if role_of(still, &is.invitees) != role_of(guest, &was.invitees) =>
                    {
                        rebound.push(format!("{}.{}", was.share_id, guest.guest_id));
                    }
                    Some(_) => {}
                }
            }
        }
    }

    /// A live, unexpired, unremoved share guest; non-guests pass. One lock, no write.
    pub(in crate::server) fn guest_live(&self, author: &Value) -> bool {
        let Some(rest) = author["id"].as_str().and_then(|id| id.strip_prefix(GUEST_PREFIX)) else {
            return true;
        };
        let Some((share_id, guest_id)) = rest.split_once('.') else { return false };
        let now = self.now();
        let slot = self.shares.lock().unwrap_or_else(|e| e.into_inner());
        slot.iter().flatten().any(|s| {
            s.share_id == share_id
                && s.live().is_ok()
                && now < s.expires_at
                && s.guests.iter().any(|g| g.guest_id == guest_id && g.state == GuestState::Active)
        })
    }

    /// Closes ended connections, arms next expiry; after verbs, binds, frames, timer.
    pub(in crate::server) fn settle(&self, mux: &Mux) {
        let rebound = std::mem::take(&mut *self.rebound.lock().unwrap_or_else(|e| e.into_inner()));
        if !rebound.is_empty() {
            // Still guests: the room is told nothing, and a relay binds again (`room.rs`).
            close(mux, |id| {
                id.strip_prefix(GUEST_PREFIX).is_some_and(|key| rebound.iter().any(|r| r == key))
            });
        }
        let ended = std::mem::take(&mut *self.ended.lock().unwrap_or_else(|e| e.into_inner()));
        if !ended.is_empty() {
            room::ended(self, &ended);
            close(mux, |id| {
                let Some((share, guest)) =
                    id.strip_prefix(GUEST_PREFIX).and_then(|rest| rest.split_once('.'))
                else {
                    return false;
                };
                ended.iter().any(|(s, g)| s == share && g.as_deref().is_none_or(|g| g == guest))
            });
        }
        self.rearm();
    }

    /// New `provisioning` share; secret answered once.
    pub(super) fn insert(
        &self,
        directory: Option<&Path>,
        session: String,
        surface: u64,
        terms: ShareTerms,
        provisioning: bool,
    ) -> Result<Value, &'static str> {
        let ids = open::NewIds::draw()?;
        let connected = || self.present();
        self.with(directory, |shares, now| {
            open::push(shares, now, &connected, ids, session, surface, terms, provisioning)
                .map(|v| (v, true))
        })
    }

    /// Spends a use per new guest; `attempt_id` retries and invitees spend none, uninvited
    /// secret holders do.
    pub(super) fn redeem(
        &self,
        directory: Option<&Path>,
        p: Redeem,
    ) -> Result<Value, &'static str> {
        if !valid_name(&p.name) {
            return Err("share.name");
        }
        if !valid_id(&p.attempt_id) {
            return Err("share.bad_request");
        }
        let account = p.account.as_deref().map(normal_account).transpose()?;
        // Only a signed-in account has a picture.
        let avatar_url = avatar(p.avatar_url.clone()).filter(|_| account.is_some());
        let guest_id = token::<8>()?;
        let attempt = hex(&digest(&[&p.attempt_id]));
        let connected = || self.present();
        self.with(directory, |shares, now| {
            let share = find(shares, &p.share_id)?;
            let secret_matches = || {
                p.secret.as_deref().is_some_and(|secret| {
                    !secret.is_empty() && same(&hex(&digest(&[secret])), &share.secret_sha256)
                })
            };
            // Signed-in link guests send unless `signed_in_role: view`; anonymous ones watch.
            let signed_in_role = share.signed_in_role.unwrap_or(Role::Talk);
            let (account, role, via) = match account {
                None if !secret_matches() => return Err("share.secret"),
                None => (None, Some(Role::View), None),
                Some(account) => {
                    // An ended share says how it ended, to any account.
                    share.live()?;
                    // The account's guest that made this attempt, if any.
                    let earlier = share.guests.iter().find(|g| {
                        g.account.as_ref() == Some(&account) && same(&g.attempt_id_sha256, &attempt)
                    });
                    let earlier_via = earlier.map(|g| g.via);
                    let invitee = share.invitees.iter().find(|i| i.account == account);
                    let invited = invitee.filter(|i| i.state == InviteState::Invited);
                    match (invited, earlier_via) {
                        // Drive needs the account-only route; via link, invitee takes link role.
                        (Some(i), _) if i.role == Role::Drive && p.secret.is_some() => {
                            if !secret_matches() {
                                return Err("share.secret");
                            }
                            (Some(account), Some(signed_in_role), Some(Via::Link))
                        }
                        // A link attempt cannot be replayed as an invite acceptance.
                        (Some(i), Some(Some(Via::Link))) if i.role == Role::Drive => {
                            return Err("share.not_invited");
                        }
                        (Some(invitee), _) => (Some(account), Some(invitee.role), None),
                        // Retry of the account's link join: same guest.
                        (None, Some(Some(Via::Link))) if secret_matches() => {
                            (Some(account), Some(signed_in_role), Some(Via::Link))
                        }
                        (None, Some(Some(Via::Link))) => return Err("share.secret"),
                        // A retry of a removed account's earlier join says it was removed.
                        (None, Some(_)) => return Err("share.kicked"),
                        // The owner removed this account: the link does not let it back in.
                        (None, None) if invitee.is_some() && secret_matches() => {
                            return Err("share.kicked");
                        }
                        // Uninvited with secret: keeps account, a use.
                        (None, None) if secret_matches() => {
                            (Some(account), Some(signed_in_role), Some(Via::Link))
                        }
                        (None, None) => return Err("share.not_invited"),
                    }
                }
            };
            share.live()?;
            let reply = |g: &Guest| {
                let mut answer =
                    json!({"share_id": p.share_id, "guest_id": g.guest_id, "name": g.name});
                // The page hides a view guest's composer, drops its prompts.
                answer.set("role", json!(role_of(g, &share.invitees)));
                answer
            };
            if let Some(guest) =
                share.guests.iter_mut().find(|g| same(&g.attempt_id_sha256, &attempt))
            {
                // Older daemons kept no account for link joins: same guest retried.
                let unrecorded = guest.account.is_none() && guest.via.is_none();
                if unrecorded && via == Some(Via::Link) {
                    return match guest.state {
                        GuestState::Active => Ok((reply(guest), false)),
                        GuestState::Kicked => Err("share.kicked"),
                        GuestState::Left => Err("share.left"),
                    };
                }
                // An attempt is one account's: another account (or a link guest) never gets it.
                if guest.account != account {
                    return Err(if account.is_some() {
                        "share.not_invited"
                    } else {
                        "share.secret"
                    });
                }
                // The account's earlier link join isn't its invite's guest now: it ends, and the invite
                // joins anew below.
                if guest.via != via {
                    if via.is_some() || guest.state != GuestState::Active {
                        return Err("share.not_invited");
                    }
                    guest.state = GuestState::Left;
                    // It answers no attempt any more: the invite's guest takes this one.
                    guest.attempt_id_sha256 = String::new();
                } else {
                    return match guest.state {
                        GuestState::Active => Ok((reply(guest), false)),
                        GuestState::Kicked => Err("share.kicked"),
                        GuestState::Left => Err("share.left"),
                    };
                }
            }
            match (&account, via) {
                // An invite spends no link use; it bounds the account's live guests instead.
                (Some(account), None) => {
                    let live = share
                        .guests
                        .iter()
                        .filter(|g| g.invited() && g.account.as_ref() == Some(account))
                        .filter(|g| g.state == GuestState::Active)
                        .count();
                    if live >= MAX_GUESTS_PER_ACCOUNT {
                        return Err("share.used");
                    }
                    // Drop ended invited guests; they'd grow the file.
                    share.guests.retain(|g| {
                        !g.invited()
                            || g.account.as_ref() != Some(account)
                            || g.state == GuestState::Active
                    });
                }
                _ if share.uses_left == 0 => return Err("share.used"),
                _ => share.uses_left -= 1,
            }
            let guest = Guest {
                guest_id,
                name: p.name.clone(),
                joined_at: now,
                state: GuestState::Active,
                attempt_id_sha256: attempt,
                account,
                role,
                via,
                avatar_url,
            };
            let answer = reply(&guest);
            let pictured = guest.avatar_url.is_some();
            share.guests.push(guest);
            if !fits_or_prune(shares, now, &connected) {
                // The picture is the one optional part: without it the guest may still fit.
                let dropped = pictured && {
                    let share = find(shares, &p.share_id)?;
                    if let Some(last) = share.guests.last_mut() {
                        last.avatar_url = None;
                    }
                    fits(shares)
                };
                if !dropped {
                    return Err("share.limit");
                }
            }
            Ok((answer, true))
        })
    }

    /// Invites an account (`talk` default; `drive` named-only). A role change edits in place;
    /// its guests reconnect with the new author. A removed account re-invited joins anew.
    pub(super) fn invite(
        &self,
        directory: Option<&Path>,
        p: &Invite,
    ) -> Result<Value, &'static str> {
        let account = normal_account(&p.account)?;
        let role = p.role.unwrap_or(Role::Talk);
        let connected = || self.present();
        self.with(directory, |shares, now| {
            open::invite_in(shares, &p.share_id, account, role, now, &connected)
        })
    }

    /// Room `request` (attested `account`). Refused: invited (`share.invited`), removed
    /// (`share.kicked`), over bounds (`share.limit`). Declined re-asks look pending.
    pub(super) fn request_access(
        &self,
        directory: Option<&Path>,
        p: AccessAsk,
    ) -> Result<Value, &'static str> {
        self.ask_access(directory, p).map(|(answer, _)| answer)
    }

    /// [`Self::request_access`], naming the chat (session, surface) only for a new pending ask.
    pub(super) fn ask_access(
        &self,
        directory: Option<&Path>,
        p: AccessAsk,
    ) -> Result<(Value, Option<(String, u64)>), &'static str> {
        let Some(account) = p.account.as_deref() else { return Err("share.needs_sign_in") };
        let account = normal_account(account)?;
        if !valid_name(&p.name) {
            return Err("share.name");
        }
        let avatar_url = avatar(p.avatar_url.clone());
        let connected = || self.present();
        self.with(directory, |shares, now| {
            let share = find(shares, &p.share_id)?;
            share.live()?;
            let answer = json!({"share_id": p.share_id, "account": account, "state": "requested"});
            match share.invitees.iter().find(|i| i.account == account).map(|i| i.state) {
                Some(InviteState::Invited) => return Err("share.invited"),
                Some(InviteState::Removed) => return Err("share.kicked"),
                None => {}
            }
            if share.requests.iter().any(|r| r.account == account) {
                return Ok(((answer, None), false));
            }
            let pending = share.requests.iter().filter(|r| r.state == RequestState::Pending);
            if pending.count() >= MAX_REQUESTS || share.requests.len() >= MAX_REQUEST_RECORDS {
                return Err("share.limit");
            }
            let pictured = avatar_url.is_some();
            share.requests.push(AccessRequest {
                account,
                name: p.name.clone(),
                avatar_url,
                requested_at: now,
                state: RequestState::Pending,
            });
            if !fits_or_prune(shares, now, &connected) {
                // The picture is the one optional part: without it the request may still fit.
                let dropped = pictured && {
                    let share = find(shares, &p.share_id)?;
                    if let Some(last) = share.requests.last_mut() {
                        last.avatar_url = None;
                    }
                    fits(shares)
                };
                if !dropped {
                    return Err("share.limit");
                }
            }
            let share = find(shares, &p.share_id)?;
            let chat = (share.session.clone(), share.surface);
            Ok(((answer, Some(chat)), true))
        })
    }

    /// Invites a pending requester as `role` (least: `view` default), dropping the request;
    /// else `share.unknown`.
    fn approve_request(
        &self,
        directory: Option<&Path>,
        p: &Approve,
    ) -> Result<Value, &'static str> {
        let account = normal_account(&p.account)?;
        let role = p.role.unwrap_or(Role::View);
        let connected = || self.present();
        self.with(directory, |shares, now| {
            let share = find(shares, &p.share_id)?;
            let pending = |r: &AccessRequest| r.account == account;
            if !share.requests.iter().any(|r| pending(r) && r.state == RequestState::Pending) {
                return Err("share.unknown");
            }
            share.requests.retain(|r| !pending(r));
            let (answer, _) = open::invite_in(shares, &p.share_id, account, role, now, &connected)?;
            Ok((answer, true))
        })
    }

    /// Declined requests stay so the account can't re-ask (untold) until the share ends; idempotent.
    fn decline_request(
        &self,
        directory: Option<&Path>,
        p: &Uninvite,
    ) -> Result<Value, &'static str> {
        let account = normal_account(&p.account)?;
        self.with(directory, |shares, _| {
            let share = find(shares, &p.share_id)?;
            let request =
                share.requests.iter_mut().find(|r| r.account == account).ok_or("share.unknown")?;
            let changed = request.state != RequestState::Declined;
            request.state = RequestState::Declined;
            let answer = json!({"share_id": share.share_id, "account": account,
                "state": RequestState::Declined});
            Ok((answer, changed))
        })
    }

    /// Uninvites an account; its guests are kicked (closed at `settle`, room told).
    fn uninvite(&self, directory: Option<&Path>, p: &Uninvite) -> Result<Value, &'static str> {
        let account = normal_account(&p.account)?;
        self.with(directory, |shares, _| {
            let share = find(shares, &p.share_id)?;
            let room_hears = share.room.is_some() && share.live().is_ok();
            let invitee =
                share.invitees.iter_mut().find(|i| i.account == account).ok_or("share.unknown")?;
            let mut changed = invitee.state != InviteState::Removed;
            invitee.state = InviteState::Removed;
            let mut kicks = Vec::new();
            for guest in share.guests.iter_mut().filter(|g| g.account.as_ref() == Some(&account)) {
                if guest.state == GuestState::Active {
                    guest.state = GuestState::Kicked;
                    changed = true;
                    if room_hears {
                        kicks.push(json!({"op": "kick", "guest_id": guest.guest_id}));
                    }
                }
            }
            share.pending_room_ops.extend(kicks);
            let answer = json!({"share_id": share.share_id, "account": account,
                "state": InviteState::Removed});
            Ok((answer, changed))
        })
    }

    /// Revokes a share (`guest_id: None`) or kicks one guest of it.
    fn end(&self, directory: Option<&Path>, p: &Named) -> Result<Value, &'static str> {
        let mut schedule_delete = false;
        let answer = self.with(directory, |shares, _| {
            let share = find(shares, &p.share_id)?;
            let room_hears = share.room.is_some() && share.live().is_ok();
            let Some(guest_id) = &p.guest_id else {
                let was_live = share.live().is_ok();
                let was_provisioning = share.state == ShareState::Provisioning;
                let changed = share.state != ShareState::Revoked;
                share.state = ShareState::Revoked;
                if changed && (share.room.is_some() || was_provisioning) && !share.delete_queued() {
                    share.pending_room_ops.push(json!({"op": "delete"}));
                }
                schedule_delete = !was_live && share.delete_queued();
                return Ok((json!({"share_id": share.share_id, "state": share.state}), changed));
            };
            let guest =
                share.guests.iter_mut().find(|g| &g.guest_id == guest_id).ok_or("share.unknown")?;
            let changed = guest.state != GuestState::Kicked;
            guest.state = GuestState::Kicked;
            if changed && room_hears {
                share.pending_room_ops.push(json!({"op": "kick", "guest_id": guest_id}));
            }
            Ok((
                json!({"share_id": share.share_id, "guest_id": guest_id, "state": guest.state}),
                changed,
            ))
        });
        if answer.is_ok() && schedule_delete {
            let mut ended = self.ended.lock().unwrap_or_else(|e| e.into_inner());
            if !ended.iter().any(|(share, guest)| share == &p.share_id && guest.is_none()) {
                ended.push((p.share_id.clone(), None));
            }
        }
        answer
    }

    /// Closes `session`'s open shares (chat gone): guests close at `settle`, rooms queue
    /// `DELETE`. Kept in memory if unsaved; the write is retried.
    fn close_chat(&self, directory: Option<&Path>, session: &str) {
        self.close_where(directory, |s| s.session == session);
    }

    /// [`Self::close_chat`] per `gone` match.
    fn close_where(&self, directory: Option<&Path>, gone: impl Fn(&LinkShare) -> bool) {
        self.end_where(
            directory,
            |share| {
                gone(share)
                    && self
                        .outgoing_transfers
                        .change(directory, transfer::OUTGOING_FILE, |outgoing| {
                            Ok((!outgoing.contains_key(&share.session), false))
                        })
                        .unwrap_or(false)
            },
            |share| {
                share.state = ShareState::Closed;
                if share.room.is_some() && !share.delete_queued() {
                    share.pending_room_ops.push(json!({"op": "delete"}));
                }
            },
        );
    }

    /// Room ended `share_id` (close 4001 or upgrade refused): the share ends, no `DELETE` or kicks.
    /// Expired if `end {reason: "expired"}` or expiry passed here; else revoked.
    pub(super) fn ended_by_room(&self, directory: Option<&Path>, share_id: &str, expired: bool) {
        let now = self.now();
        self.end_where(
            directory,
            |s| s.share_id == share_id,
            |share| {
                share.state = if expired || now >= share.expires_at {
                    ShareState::Expired
                } else {
                    ShareState::Revoked
                };
                share
                    .pending_room_ops
                    .retain(|o| op_of(o) != Some("kick") && op_of(o) != Some("delete"));
            },
        );
    }

    /// Host refused for good (401/403, close 4003): revoked, kicks moot, room `DELETE` queued
    /// (retried until expiry).
    pub(super) fn refused_by_room(&self, directory: Option<&Path>, share_id: &str) {
        self.end_where(
            directory,
            |s| s.share_id == share_id,
            |share| {
                share.state = ShareState::Revoked;
                share.pending_room_ops.retain(|o| op_of(o) != Some("kick"));
                if share.room.is_some() && !share.delete_queued() {
                    share.pending_room_ops.push(json!({"op": "delete"}));
                }
            },
        );
    }

    /// Ends shares `which` picks; the end stands even if its write fails (retried).
    fn end_where(
        &self,
        directory: Option<&Path>,
        which: impl Fn(&LinkShare) -> bool,
        end: impl Fn(&mut LinkShare),
    ) {
        let mut slot = self.shares.lock().unwrap_or_else(|e| e.into_inner());
        let shares = slot.get_or_insert_with(|| self.load(directory));
        let start = shares.clone();
        let mut changed = false;
        for share in shares.iter_mut().filter(|s| which(s)) {
            if matches!(share.state, ShareState::Active | ShareState::Provisioning) {
                end(share);
                changed = true;
            }
        }
        self.note_ended(&start, shares);
        let chats = changed_chats(&start, shares, self.now());
        let unsaved =
            if changed { self.save(directory, shares).and_then(Result::err) } else { None };
        drop(slot);
        if let Some(error) = unsaved {
            eprintln!("cmux-tui: ended link shares not written, retrying: {error}");
            self.save_later(Duration::from_secs(1));
        }
        self.publish(chats);
    }

    /// Retry after `wait`, doubling to 1m (`close_chat`); ends with daemon.
    fn save_later(&self, wait: Duration) {
        let weak = self.mux.lock().unwrap_or_else(|e| e.into_inner()).clone();
        self.timers.schedule(wait, move || {
            let Some(mux) = weak.upgrade() else { return };
            let shares = &mux.control_clients().agent_sessions.link_shares;
            let directory = mux.session_state_directory();
            let slot = shares.shares.lock().unwrap_or_else(|e| e.into_inner());
            let Some(all) = slot.as_ref() else { return };
            if let Some(Err(_)) = shares.save(directory.as_deref(), all) {
                drop(slot);
                shares.save_later((wait * 2).min(Duration::from_secs(60)));
            }
        });
    }

    /// A live guest's session, surface, author.
    fn guest(
        &self,
        directory: Option<&Path>,
        share_id: &str,
        guest_id: &str,
    ) -> Result<(String, u64, Value), &'static str> {
        self.with(directory, |shares, _| {
            let share = find(shares, share_id)?;
            share.live()?;
            let guest =
                share.guests.iter().find(|g| g.guest_id == guest_id).ok_or("share.unknown")?;
            if guest.state != GuestState::Active {
                return Err("share.kicked");
            }
            Ok(((share.session.clone(), share.surface, author_of(share, guest)), false))
        })
    }

    /// One timer at the next share/room-op expiry, set under the shares lock so racing callers
    /// never leave a stale one.
    fn rearm(&self) {
        let room_deletes = self.room_deletes.lock().unwrap_or_else(|e| e.into_inner());
        let shares = self.shares.lock().unwrap_or_else(|e| e.into_inner());
        let now = self.now();
        let next = shares
            .iter()
            .flatten()
            .filter(|s| {
                !room_deletes.contains(&s.share_id)
                    && s.expires_at > now
                    && (matches!(s.state, ShareState::Active | ShareState::Provisioning)
                        || s.pending_room_ops.iter().any(|o| op_of(o) != Some("kick")))
            })
            .map(|s| s.expires_at)
            .min();
        let mut armed = self.armed.lock().unwrap_or_else(|e| e.into_inner());
        if armed.as_ref().map(|(_, at)| *at) == next {
            return;
        }
        if let Some((timer, _)) = armed.take() {
            self.timers.cancel(timer);
        }
        let Some(at) = next else { return };
        let weak = self.mux.lock().unwrap_or_else(|e| e.into_inner()).clone();
        let after = Duration::from_millis(at.saturating_sub(self.now()));
        let timer = self.timers.schedule(after, move || {
            if let Some(mux) = weak.upgrade() {
                mux.control_clients().agent_sessions.link_shares.expired(&mux);
            }
        });
        *armed = Some((timer, at));
    }

    /// Remembers the daemon the timer runs for.
    fn serve(&self, mux: &Arc<Mux>) {
        *self.mux.lock().unwrap_or_else(|e| e.into_inner()) = Arc::downgrade(mux);
    }

    /// Closes expired guests, then rearms (same expiry if early).
    pub(super) fn expired(&self, mux: &Mux) {
        {
            let _shares = self.shares.lock().unwrap_or_else(|e| e.into_inner());
            *self.armed.lock().unwrap_or_else(|e| e.into_inner()) = None;
        }
        let directory = mux.session_state_directory();
        let _ = self.with(directory.as_deref(), |_, _| Ok(((), false)));
        room::expired(self);
        self.settle(mux);
    }
}

/// Each chat whose `-list` view (at `at`) differs in `now` vs `start`; room bookkeeping
/// ignored.
fn changed_chats(start: &[LinkShare], now: &[LinkShare], at: u64) -> BTreeSet<String> {
    if start == now {
        return BTreeSet::new();
    }
    let same = |a: &LinkShare, others: &[LinkShare]| {
        others.iter().any(|b| b.share_id == a.share_id && b.shown(at) == a.shown(at))
    };
    let made_or_changed = now.iter().filter(|share| !same(share, start));
    let dropped = start.iter().filter(|was| !now.iter().any(|s| s.share_id == was.share_id));
    made_or_changed.chain(dropped).map(|share| share.session.clone()).collect()
}

/// `session` closed (design 4.2): shares end, guests drop, rooms get `end {reason: closed}`
/// + `DELETE`.
pub(crate) fn close_chat_shares(mux: &Mux, session: &str) {
    if mux.agent_transfers.moving_session(session) {
        return;
    }
    let shares = &mux.control_clients().agent_sessions.link_shares;
    let directory = mux.session_state_directory();
    shares.close_chat(directory.as_deref(), session);
    shares.settle(mux);
}

/// Shares survive an outgoing transfer: acpmux closes the source copy on a move.
pub(crate) fn detach_transferred_chat_shares(mux: &Mux, session: &str) -> Result<(), &'static str> {
    let shares = &mux.control_clients().agent_sessions.link_shares;
    let directory = mux.session_state_directory();
    shares.detach_for_transfer(directory.as_deref(), session)?;
    shares.settle(mux);
    Ok(())
}

/// acpmux closed `session`: its shares in `before` ([`open_chat_shares`]) close.
pub(crate) fn close_listed_chat_shares(mux: &Mux, session: &str, before: &HashSet<String>) {
    if mux.agent_transfers.moving_session(session) {
        return;
    }
    let shares = &mux.control_clients().agent_sessions.link_shares;
    let directory = mux.session_state_directory();
    shares.close_where(directory.as_deref(), |s| {
        before.contains(&s.share_id) && s.session == session
    });
    shares.settle(mux);
}

/// Open share ids before the list ask; [`close_unlisted_chat_shares`] spares later ones.
pub(crate) fn open_chat_shares(mux: &Mux) -> HashSet<String> {
    let shares = &mux.control_clients().agent_sessions.link_shares;
    let directory = mux.session_state_directory();
    let mut slot = shares.shares.lock().unwrap_or_else(|e| e.into_inner());
    let open = slot.get_or_insert_with(|| shares.load(directory.as_deref())).iter();
    open.filter(|s| matches!(s.state, ShareState::Active | ShareState::Provisioning))
        .map(|s| s.share_id.clone())
        .collect()
}

/// Full acpmux list: shares in `before` ([`open_chat_shares`]) of unlisted chats close
/// (closed unwatched or unsaved before restart).
pub(crate) fn close_unlisted_chat_shares(
    mux: &Mux,
    listed: &HashSet<String>,
    before: &HashSet<String>,
) {
    let shares = &mux.control_clients().agent_sessions.link_shares;
    // A moved chat closes at commit, its share detaching after import: skip it.
    let directory = mux.session_state_directory();
    shares.close_where(directory.as_deref(), |s| {
        before.contains(&s.share_id)
            && !listed.contains(&s.session)
            && !mux.agent_transfers.moving_session(&s.session)
    });
    shares.settle(mux);
}

/// The kind of a queued room operation (`kick`, `delete`).
pub(super) fn op_of(op: &Value) -> Option<&str> {
    op.get("op").and_then(Value::as_str)
}

/// Ends at once every guest connection whose author id `ended` names.
fn close(mux: &Mux, ended: impl Fn(&str) -> bool) {
    let clients: Vec<u64> = {
        let authors = mux
            .control_clients()
            .agent_sessions
            .proxy_authors
            .lock()
            .unwrap_or_else(|e| e.into_inner());
        authors
            .iter()
            .filter(|(_, a)| a["id"].as_str().is_some_and(&ended))
            .map(|(c, _)| *c)
            .collect()
    };
    for client in clients {
        mux.control_clients().abort_connection(client);
    }
}

/// Owner's `agent-session-share-*`; not `bound`.
pub(super) fn handle(
    mux: &Arc<Mux>,
    client: u64,
    cmd: &str,
    mut object: serde_json::Map<String, Value>,
    bound: bool,
    writer: &MessageWriter,
) -> bool {
    let id = object.remove("id");
    object.remove("cmd");
    // Owner: local same-user, or signed Native dial to own Cloud machine (lane C). Redeem: local.
    let local = mux.control_clients().is_unix(client) && !mux.is_remote_client(client);
    let native_owner = mux.is_native_agent_owner(client) && cmd != "agent-session-share-redeem";
    if bound || !(local || native_owner) {
        return fail(writer, id, "share.not_trusted");
    }
    let shares = &mux.control_clients().agent_sessions.link_shares;
    shares.serve(mux);
    let directory = mux.session_state_directory();
    let directory = directory.as_deref();
    let params = Value::Object(object);
    if let Err(code) = transfer::reconcile_request(mux, &params) {
        return fail(writer, id, code);
    }
    let answer = match cmd {
        "agent-session-share-create" => {
            parse(params).and_then(|p: Create| open::create(mux, shares, directory, p))
        }
        "agent-session-share-list" => parse(params).and_then(|p: List| {
            let session = match p.surface {
                Some(surface) => Some(tab_session(mux, surface).ok_or("share.not_a_chat")?),
                None => None,
            };
            shares.with(directory, |all, now| {
                let shown = all.iter().filter(|s| session.as_ref().is_none_or(|x| *x == s.session));
                Ok((json!({"shares": shown.map(|s| s.shown(now)).collect::<Vec<_>>()}), false))
            })
        }),
        "agent-session-share-revoke" | "agent-session-share-kick" => {
            parse(params).and_then(|p: Named| {
                if (cmd == "agent-session-share-kick") != p.guest_id.is_some() {
                    return Err("share.bad_request");
                }
                shares.end(directory, &p)
            })
        }
        // New links' room and the API owner tokens come from, never two envs (cmux#31372).
        "agent-session-share-room" => {
            let room = shares.bridge.room();
            let url = room.as_ref().map(|room| room.url());
            let api = url.and_then(crate::cloud_conversations::platform::share_owner_api);
            Ok(json!({"room": url, "owner_api": api}))
        }
        "agent-session-share-invite" => {
            parse(params).and_then(|p: Invite| shares.invite(directory, &p))
        }
        "agent-session-share-invite-chat" => parse(params)
            .and_then(|p: open::InviteChat| open::invite_chat(mux, shares, directory, p)),
        "agent-session-share-uninvite" => {
            parse(params).and_then(|p: Uninvite| shares.uninvite(directory, &p))
        }
        "agent-session-share-request-approve" => {
            parse(params).and_then(|p: Approve| shares.approve_request(directory, &p))
        }
        "agent-session-share-request-decline" => {
            parse(params).and_then(|p: Uninvite| shares.decline_request(directory, &p))
        }
        // Link's web-view page, signed in if allowed.
        "agent-session-share-open-link" => {
            parse(params).and_then(|p: link::OpenLink| link::open(shares, p))
        }
        "agent-session-share-redeem" => {
            parse(params).and_then(|p: Redeem| shares.redeem(directory, p))
        }
        _ => Err("share.bad_request"),
    };
    let answer = answer.map(|mut data| {
        room::name_app_in_invites(&mut data, &shares.bridge.app_query());
        data
    });
    // Revoke/kick/expiry drops guests now.
    shares.settle(mux);
    match answer {
        Ok(data) => ok(writer, id, data),
        Err(code) => fail(writer, id, code),
    }
}

fn parse<T: serde::de::DeserializeOwned>(params: Value) -> Result<T, &'static str> {
    serde_json::from_value(params).map_err(|_| "share.bad_request")
}

fn fail(writer: &MessageWriter, id: Option<Value>, code: &str) -> bool {
    let message = match code {
        "share.unknown" => "no such share or guest",
        "share.secret" => "the link's secret does not match",
        "share.revoked" => "the owner ended this share",
        "share.expired" => "the share expired",
        "share.provisioning" | "share.closed" => "the share is not open",
        "share.used" => "the link was already used",
        "share.not_invited" => "this account is not invited to the share",
        "share.invited" => "the account is already invited with another role; uninvite it first",
        "share.kicked" => "the owner removed this guest",
        "share.left" => "this guest left the share",
        "share.name" => "a name is 1 to 64 characters on one line",
        "share.limit" => "too many shares on this machine",
        "share.not_a_chat" => "not an agent chat with a session",
        "share.chat_moved" => "the surface shows another chat now; name the chat again",
        "share.not_trusted" => "only the owner's own local connection manages shares",
        "share.moving" => {
            "the chat is moving; sharing changes wait for the move to finish or be cancelled"
        }
        "share.unsaved" => "the share could not be saved",
        "share.needs_sign_in" => "sharing a link needs the owner's cmux sign-in (owner_token)",
        "share.room_unreachable" => "the share room did not answer; the share was not opened",
        "share.room_refused" => "the share room refused this share (or sharing is off there)",
        "share.not_a_link" => "not a chat share link of a known share room",
        _ => "bad request",
    };
    send_response(
        writer,
        Response {
            id,
            ok: false,
            data: None,
            error: Some(message.to_owned()),
            error_code: Some(code.to_owned()),
            error_delivery: None,
        },
    )
}

/// `agent-session-proxy-bind` guest author.
pub(super) fn guest_author(mux: &Arc<Mux>, link: Value) -> Result<Value, Refusal> {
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
    found.map(|(_, _, author)| author).map_err(|_| Refusal::ShareEnded)
}

/// `g-` + 22 base64url chars of SHA-256(share, guest, `client_id`).
fn guest_prompt_id(share_id: &str, guest_id: &str, client_id: &str) -> String {
    let hash = digest(&[share_id, guest_id, client_id]);
    let prompt_id = base64::engine::general_purpose::URL_SAFE_NO_PAD.encode(hash);
    format!("g-{}", prompt_id.get(..22).unwrap_or(&prompt_id))
}

/// Bound guest frame: share and guest live, no other author/chat; sent to the chat's surface.
/// Prompt ids per `guest_prompt_id`, so acpmux runs a retry once.
pub(super) fn check_guest(
    mux: &Mux,
    client: u64,
    bound: Value,
    supplied: Option<Value>,
    pinned: Option<Value>,
    object: &mut serde_json::Map<String, Value>,
) -> Result<Teammate, Refusal> {
    let id = bound["id"].as_str().unwrap_or_default();
    let (share_id, guest_id) = id
        .strip_prefix(GUEST_PREFIX)
        .and_then(|rest| rest.split_once('.'))
        .ok_or(Refusal::NotTrusted)?;
    let shares = &mux.control_clients().agent_sessions.link_shares;
    let directory = mux.session_state_directory();
    let found = shares.guest(directory.as_deref(), share_id, guest_id);
    shares.settle(mux);
    let (session, surface, author) = found.map_err(|_| Refusal::ShareEnded)?;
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
        // Attachment on the resolved surface (a restart may change it).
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

/// Share's surface, else the chat's (restart).
pub(super) fn chat_surface(mux: &Mux, session: &str, surface: u64) -> Option<u64> {
    let shown = Some(surface).filter(|s| tab_session(mux, *s).as_deref() == Some(session));
    shown.or_else(|| {
        let surfaces = mux.with_state(|state| state.surfaces.keys().copied().collect::<Vec<_>>());
        surfaces.into_iter().find(|s| tab_session(mux, *s).as_deref() == Some(session))
    })
}

#[cfg(test)]
#[path = "agent_session_share_invite_chat_tests.rs"]
mod invite_chat_tests;
#[cfg(test)]
#[path = "agent_session_shares_tests.rs"]
mod tests;

#[cfg(test)]
#[path = "agent_session_share_events_tests.rs"]
mod event_tests;
#[cfg(test)]
#[path = "agent_session_share_request_tests.rs"]
mod request_tests;
