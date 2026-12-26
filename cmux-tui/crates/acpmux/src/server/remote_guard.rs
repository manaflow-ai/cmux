//! What a request from a connection that is not the local unix socket (the
//! WebSocket listener: `Origin::Web` and `Origin::LocalApp`) may carry. Such
//! a connection drives agents, but it never makes this machine spawn a
//! process, set a spawn environment, or read or write a path of its choice:
//!
//! - `mcpServers` with any entry, in any request. A stdio MCP server is
//!   `{command, args, env}`, which a harness spawns. acpmux has no daemon-side
//!   list of named MCP servers a caller could pick, so every entry is refused.
//! - `env` in `_acpmux/defaults` and `_acpmux/presets` writes: a spawn env
//!   (`NODE_OPTIONS`, `LD_PRELOAD`, `PATH`) runs code.
//! - `_acpmux/export` with a `dest` (a write anywhere) and `_acpmux/import`
//!   of a path outside acpmux's own bundle directory (a read anywhere).
//! - A folder field (`cwd`, `additionalDirectories`) of `session/new`,
//!   `session/fork`, `session/load`, `session/resume` and `acp.trust.set`
//!   must be an absolute path to an existing directory; the request goes on
//!   with the canonical path (symlinks resolved, no `..`). A Web `session/new` folder must
//!   also sit in a root; the owner's own daemon asking for itself may also use an existing
//!   git checkout whose top is neither home nor above it (`peer_folder::owner_checkout`),
//!   or an existing folder of its home that is not home, hidden or in `~/Library`
//!   (`peer_folder::owner_home_folder`).
//!   An `acp.trust.set`
//!   for a peer's session names the peer's folder: it goes on to that peer
//!   unchanged, and the peer's own guard checks the folder there.
//! - The owner's phone and peer daemon: an `acp.trust.set` that trusts `/`, a folder above home,
//!   or home without `homeConfirmed`, is refused (`home_rule.rs`); the Web keeps the roots refusal.
//! - A session method acpmux does not handle itself is not passed to the
//!   harness (`requests.rs` catch-all), so no harness extension method can
//!   take caller params that spawn or read. LocalApp may pass
//!   `_acpmux/subagent_stop`, which only stops a task the agent already runs
//!   (`forwards`).
//!
//! - A chat's own narrower policy holds its mode for every client (`hub/policy_mode.rs`), so
//!   a chat a remote connection started (policy `ask`, below) never leaves the asking modes,
//!   unless a paired machine the person let run chats in Full access sends the switch
//!   (`full_access_device`); deny-all still holds it then, and a chat started on this machine
//!   keeps its policy's mode whoever asks.
//! - Web only (ACP-REMOTE-GUARD), allow lists: only the `ask` and `deny-all`
//!   policies, rules that cannot auto-approve, the cited asking modes
//!   (`ASKING_MODES`) and the listed config options; every other value,
//!   unknown ones included, is refused. Paths: `session/new`,
//!   `session/set_mode`, `session/set_config_option`, `_acpmux/set_policy`,
//!   `_acpmux/set_default_policy`, `_acpmux/set_rules`, or a defaults or
//!   preset write; and no `_acpmux/directories` listing (answered "Method not found", so
//!   the dashboard falls back to typed paths, which `session/new` checks).
//!   LocalApp keeps both: the daemon cannot see user gestures, and the
//!   native relay enforces a fresh gesture for LocalApp before it sends one.
//! - Web only: no `acp.trust.set` (`trust.remote`); the folder-trust
//!   question is the user's, and the trust gate (`trust_gate.rs`) holds Web
//!   prompts until the user answers it in the app or the CLI.
//! - Web and Peer: no `_acpmux/process/*` (a process's command line and
//!   its kill are local), refused in `processes.rs`, which runs first.
//! - Web only: no `_acpmux/set_tools` or `_acpmux/mcp/reconnect`
//!   (`tools.remote`). Turning an MCP server on, or reconnecting it, makes
//!   the harness start the stdio command the user's config names on this
//!   machine; unlike a mode, no asking table makes that safe.
//! - Web and Peer: no `session/cancel` of a chat started on this machine, but from the
//!   owner's own peer daemon (`cancel_owner.rs`).
//! - Web and Peer: no `_acpmux/btw` (`btw.remote`), but from the owner's own peer daemon
//!   (`cancel_owner.rs` `owner`). A side session is a new session on this machine, in the
//!   chat's harness and folder, with a policy that approves reads: the app, the unix socket,
//!   and the person's own daemon on another machine asking for itself or for its app, whose
//!   own guard already held its callers to this rule (it marks a Web client's request
//!   `via: web` and a paired machine's `via: device`, and both stay refused here).
//! - Web and LocalApp: no `_acpmux/peer_add`, `_acpmux/peer_remove` or
//!   `_acpmux/peer_lease` (they change which machines this daemon reaches
//!   with the user's ssh keys and tokens); `peer_reconnect` only retries a
//!   configured peer.
//! - Web only: the legacy `_acpmux/file_put` stays denied. Resumable prompt
//!   uploads begin with a fresh daemon-issued capability; subsequent operations
//!   and prompt references must prove ownership of an upload begun under Web
//!   control. Neither a local upload id nor its token grants Web access. The
//!   original bytes stay in that chat's owner-only uploads folder.
//! - Web only: no `_acpmux/workflows` (`workflows.remote`): it names the
//!   daemon's chats and their workflows' args.
//! - Web only: no `_acpmux/media_open` or `_acpmux/media_range`
//!   (`mediaRead.remote`). They read a chat's images and videos on this
//!   machine for the app's pane (`hub/media_read.rs`): the unix socket, the
//!   app and a peer forwarding for either.
//! - Web, LocalApp and Peer: no `_acpmux/github_action` (`github_broker.rs`), which an agent
//!   session asks over the unix socket only, and no `_acpmux/github_app_lease`
//!   (`github_app_token.rs`), which only the app's unix-socket call makes.
//! - Web only: no `_acpmux/subagent_transcript` (`transcriptRead.remote`),
//!   which reads a subagent's transcript from the chat's Claude store
//!   (`hub/subagent_transcript.rs`): the unix socket, the app and a peer
//!   forwarding for either. Nor `_acpmux/native_history`, which reads a
//!   chat's older turns from its Claude Code transcript (`hub/native_history.rs`).
//!
//! The unix socket keeps today's behavior. The owner's phone with Full access on is held to the
//! app's rules, not the Web's, and names what the unix socket names (`owner_phone_app.rs`, T45).

use super::{ConnAuth, Origin, mux_meta, redact, session_key, trust_gate};
use crate::no_panic::JsonExt;
use crate::rpc::{RpcError, method};
use serde_json::Value;
use std::path::Path;

mod agent_home_folder;
mod cancel_owner;
mod chat_folder;
mod vm_boundary;
pub(crate) use chat_folder::CHAT_FOLDER_REASON;
mod folder_path;
use folder_path::canonical_dir;
pub(crate) use folder_path::fs_spelling;
pub(super) mod hint;
mod home_rule;
pub(super) mod owner_phone_app;
mod peer_folder;
pub(super) use hint::POLICY_REFUSED;
pub(super) use hint::check;
use peer_folder::{
    configured_web_roots, cwd_refused, make_inside_root, outside_told, owner_checkout,
    owner_home_folder,
};
mod start_folders;
pub(crate) use start_folders::cloud_chat_folder_under;
use start_folders::{
    check_peer_start_folders, folder_refused, outside_roots, peer_scratch, web_roots,
};
mod web_asking;
use web_asking::web_only;
pub(super) use web_asking::{after, settle_web_session_mode, settles_as_peer, web_starts_asking};

/// Whether a session method acpmux does not handle itself goes on to the
/// harness from `origin`: anything from the unix socket, and from the app only
/// the stop of a running background subagent (no params that spawn or read).
pub(super) fn forwards(origin: super::Origin, m: &str) -> bool {
    use super::Origin::{Local, LocalApp};
    origin == Local || (origin == LocalApp && m == method::MUX_SUBAGENT_STOP)
}

/// Who a connection is from its own proof alone: `control_of` with no request marker
/// (`_meta.acpmux.via`), which a client sets itself. `hub/created_by.rs` reads this.
pub(super) fn proven_control(origin: super::Origin, auth: super::ConnAuth) -> crate::hub::Control {
    use crate::hub::Control;
    if !auth.authenticated() {
        return Control::Web;
    }
    match origin {
        super::Origin::Local | super::Origin::LocalApp => Control::Local,
        super::Origin::Web => Control::Web,
        super::Origin::Peer => Control::Peer,
    }
}

/// The rules a control request from `origin` runs under. A proven peer
/// forwarding for its own Web client marks it `_meta.acpmux.via = "web"`.
/// `auth` is the proof the connection presented: an unauthenticated one is
/// held to the Web's rules whatever its origin (and `check` refuses it).
pub(super) fn control_of(
    origin: super::Origin,
    auth: super::ConnAuth,
    params: &Value,
) -> crate::hub::Control {
    use crate::hub::Control;
    if !auth.authenticated() {
        return Control::Web;
    }
    match origin {
        // The owner's phone through cmux-tui's Cloud mobile carrier (`via: cloud-mobile`) is the
        // person's own paired device, as a phone's own credential is (`pairing.rs` `origin_of`).
        super::Origin::Local | super::Origin::LocalApp => Control::Local,
        super::Origin::Web => Control::Web,
        super::Origin::Peer
            if params.pointer("/_meta/acpmux/via").and_then(Value::as_str) == Some("web") =>
        {
            Control::Web
        }
        super::Origin::Peer => Control::Peer,
    }
}

/// Owner control (cmux#50026): the person's own daemon on another machine asking for itself or
/// for its own person's unix socket or app (`cancel_owner::owner`: the peer token, `Control::Peer`,
/// no `via: web` or `via: device`). Their CLI's `acpmux session fork HOST/CHAT` and `acpmux new
/// --machine HOST` arrive so. It forks a chat in the mode the chat has, as a fork on this machine
/// does, and starts a chat as this machine's own (not a remote chain), in the harness and policy
/// it names, so no one has to walk over and allow it here (Leo, 2026-11-22: "who's gonna walk
/// over and click allow on a headless mac mini, or a remote macbook??? stop having that stuff.").
/// Anyone holding the peer token reads it from this user's own `ACPMUX_HOME` and could do the
/// same over the unix socket. A Web client, a paired machine's own credential (`Device`, a
/// phone, read-only) and a peer forwarding for either are not the owner: their rules stand. Nor
/// is a control the mesh hub relayed under a grant below approve-all (`ConnAuth::MeshControl`,
/// `meshRelay.controlFrom[].maxPolicy`): the hub's stamp is its only proof.
pub(super) fn owner_control(origin: super::Origin, auth: super::ConnAuth, params: &Value) -> bool {
    cancel_owner::owner(origin, auth, params)
}

/// The paired machine whose Full-access setting covers this request (`crate::pairing` module
/// docs), or None: the machine [`sending_device`] names (its own `client` or `phone` credential,
/// `ConnAuth::Device`; never the dashboard token, a peer token, the app's own pane or a read-only
/// machine), with the setting on now, read from the pairing store for this request. Which machine
/// it is comes from the handshake (`Conn::device`), never from the request.
pub(super) fn full_access_device(
    hub: &crate::hub::Hub,
    conn: &super::Conn,
    params: &Value,
) -> Option<String> {
    sending_device(conn, params).filter(|id| hub.pairing.full_access(id))
}

/// The paired machine that sent this request, or None: the connection presented that machine's
/// own `client` or `phone` credential (`ConnAuth::Device`) and the request is held to the Web's
/// rules, or it is a phone served as the app's pane (`origin_of`, `lane_phone`). What a prompt
/// carries to its dispatch (`PromptOptions::full_access_device`), where each rule reads the store
/// again: its Full-access setting (`Hub::full_access_hold`) and whether it is the owner's own
/// phone (D13, `Hub::local_claude_refusal`). It grants nothing by itself.
///
/// The owner's own peer daemon (`ConnAuth::peer_daemon`), forwarding for a Web client of its own,
/// says when that client is the owner's own phone paired with it (`_meta.acpmux.ownerPhone`,
/// [`attest_owner_phone`]): the phone is then named [`crate::pairing::vouched_phone_id`] of this
/// connection, which [`note_vouched_phone`] recorded with the Full-access setting the forwarding
/// daemon read, and which that daemon's change notice or this link's end takes back
/// ([`owner_phone_changed`]). That link already controls every chat here as the owner's daemon
/// (`Control::Peer` when it asks for itself), so its word gives the phone nothing the link
/// lacks, as its `personVerified` does not (`requests::person_admitted`). The unix socket's claim
/// counts only on a Cloud mobile prompt, without Full access ([`local_cloud_phone`]); from any
/// other connection (a Web client, a paired machine) it is ignored.
pub(super) fn sending_device(conn: &super::Conn, params: &Value) -> Option<String> {
    let web = control_of(conn.origin, conn.auth, params) == crate::hub::Control::Web;
    if conn.auth == super::ConnAuth::Device && (web || conn.origin == super::Origin::LocalApp) {
        return conn.transport.lane_device().or_else(|| conn.device.clone());
    }
    if !web {
        return owner_phone_app::lane_phone(conn);
    }
    // The owner's own phone through this machine's cmux-tui (Cloud mobile or the Mac relay):
    // only the unix socket, which controls every chat here already (`pairing::CLOUD_MOBILE_OWNER`).
    if conn.origin == super::Origin::Local && conn.auth.authenticated() && cloud_mobile(params) {
        return Some(crate::pairing::CLOUD_MOBILE_OWNER.to_owned());
    }
    let (device, ..) = vouched_claim(conn, params)?;
    Some(crate::pairing::vouched_phone_id(&conn.id, device))
}

/// The owner's peer daemon's claim on this request (`ownerPhone {device, fullAccess}`), read only
/// from a link that presented this daemon's peer token, forwarding for its Web client; or the
/// Cloud phone's claim ([`local_cloud_phone`]), never with Full access.
fn vouched_claim<'a>(conn: &super::Conn, params: &'a Value) -> Option<(&'a str, bool, u64)> {
    let peer = conn.origin == super::Origin::Peer && conn.auth.peer_daemon();
    if !peer && !local_cloud_phone(conn, params) {
        return None;
    }
    if control_of(conn.origin, conn.auth, params) != crate::hub::Control::Web {
        return None;
    }
    let claim = params.pointer("/_meta/acpmux/ownerPhone")?;
    let device = claim.get("device")?.as_str().filter(|d| !d.is_empty() && d.len() <= 128)?;
    let epoch = claim.get("epoch").and_then(Value::as_u64).unwrap_or(0);
    let full = claim.get("fullAccess")?.as_bool()?;
    // The local socket's claim never carries Full access, whatever it says.
    Some((device, peer && full, epoch))
}

/// RFD 0135 gate 4: the owner's phone chatting with their Cloud machine directly, the Mac off.
/// The machine's own cmux link admits the phone only after the owner check (`cmux-tui`
/// `link/phone_chat.rs`, `OwnerSession::authorize`) and stamps its daemon connection with it
/// (`cmux-tui-core` `server/owner_phone.rs`); that daemon names the phone on each of its Cloud
/// mobile prompts (`via: cloud-mobile`, `ownerPhone`) over this daemon's own socket. The phone
/// is then the owner's own phone for D13 (`Hub::local_claude_refusal`), as a phone the Mac
/// pairs is, and nothing more: no Full access (`vouched_claim`), every other Web rule and the
/// Cloud mobile floor stay. The socket is owner-only and same-user (`ConnAuth::LocalSocket`):
/// any process there already controls every chat as `Control::Local`, so the claim, which
/// comes only with the marker that holds the prompt to the Web's rules, gives it nothing it
/// lacks. Leo, 2026-11-14: "chat writable in both directions".
fn local_cloud_phone(conn: &super::Conn, params: &Value) -> bool {
    conn.origin == super::Origin::Local
        && conn.auth == super::ConnAuth::LocalSocket
        && cloud_mobile(params)
}

/// Records, before any rule reads it, the phone the owner's peer daemon vouches for on this
/// request ([`sending_device`]), with the Full-access setting it read for this very request.
pub(super) fn note_vouched_phone(hub: &crate::hub::Hub, conn: &super::Conn, params: &Value) {
    if let Some((device, full, epoch)) = vouched_claim(conn, params) {
        hub.pairing.vouch(&conn.id, device, full, epoch);
    }
}

/// `_acpmux/owner_phone_changed {device, fullAccess}` from the owner's peer daemon: the phone
/// it vouched for had its Full-access setting turned off (`fullAccess: false`) or was removed
/// (`fullAccess: null`). Every chat out of its policy is held again, as on that daemon itself.
/// From anything but a peer-token link it changes nothing.
pub(super) async fn owner_phone_changed(
    hub: &std::sync::Arc<crate::hub::Hub>,
    conn: &super::Conn,
    params: &Value,
) -> Result<Value, RpcError> {
    if conn.origin != super::Origin::Peer || !conn.auth.peer_daemon() {
        return Err(RpcError::method_not_found(&format!(
            "{} (the owner's peer daemon only)",
            crate::rpc::method::MUX_OWNER_PHONE_CHANGED
        )));
    }
    let device = params
        .get("device")
        .and_then(Value::as_str)
        .ok_or_else(|| RpcError::invalid_params("device is required"))?;
    let full = params.get("fullAccess").and_then(Value::as_bool);
    let epoch = params
        .get("epoch")
        .and_then(Value::as_u64)
        .ok_or_else(|| RpcError::invalid_params("epoch is required"))?;
    owner_phone_app::end_claims(hub, params, full, epoch);
    let narrowed = hub.pairing.unvouch(&conn.id, Some(device), full, epoch);
    let held_again = if narrowed { hub.hold_policies_again().await } else { 0 };
    Ok(serde_json::json!({"held_again": held_again}))
}

/// Tells every peer this daemon reaches that its phone `device` had its Full-access setting
/// turned off or was removed (`full` None), so a turn the phone started there through this
/// daemon is held at its next tool ([`owner_phone_changed`]). Each peer is told once here; one
/// that does not acknowledge it (busy, a lost reply) is told again in the background until it
/// does ([`retell_owner_phone_changed`]). A peer whose link ends drops every phone vouched for
/// on it (`Pairing::unvouch` at the connection's end), and an older peer that does not know the
/// method never took the claim.
pub(crate) async fn tell_peers_owner_phone_changed(
    hub: &std::sync::Arc<crate::hub::Hub>,
    device: &str,
    full: Option<bool>,
    name: Option<&str>,
) {
    let params = owner_phone_app::notice(hub, device, full, name);
    let peers = hub.connected_peers();
    let links: Vec<u64> = peers.iter().map(|p| p.link_epoch()).collect();
    let sent = futures::future::join_all(
        peers
            .iter()
            .map(|peer| peer.request(crate::rpc::method::MUX_OWNER_PHONE_CHANGED, params.clone())),
    )
    .await;
    for ((peer, link), result) in peers.into_iter().zip(links).zip(sent) {
        if let Err(e) = result
            && !settled_without_ack(&e)
        {
            tracing::info!(peer = %peer.name, device, "owner phone change not acknowledged ({}); retrying", e.message);
            let params = params.clone();
            let retell = retell_owner_phone_changed(peer, link, params);
            drop(hub.scope.spawn_named("owner-phone-retell", retell));
        }
    }
}

/// A refusal that needs no retry: the peer does not know the method (an older acpmux, which never
/// read the claim either).
fn settled_without_ack(e: &RpcError) -> bool {
    e.code == -32601
}

/// How long [`retell_owner_phone_changed`] keeps telling one peer.
const RETELL_FOR: std::time::Duration = std::time::Duration::from_secs(30 * 60);

/// Tells `peer` the change again, backing off to 10 s, until it acknowledges it, its link ends
/// (link `link` is gone: the peer dropped what it was told on it), or [`RETELL_FOR`] passes (then
/// a warning: the peer may still hold the phone's Full access until that link ends).
async fn retell_owner_phone_changed(
    peer: std::sync::Arc<crate::peer::Peer>,
    link: u64,
    params: Value,
) {
    let started = std::time::Instant::now();
    let mut wait = std::time::Duration::from_millis(250);
    loop {
        tokio::time::sleep(wait).await;
        if peer.link_epoch() != link {
            return;
        }
        match peer.request(crate::rpc::method::MUX_OWNER_PHONE_CHANGED, params.clone()).await {
            Ok(_) => return,
            Err(e) if settled_without_ack(&e) => return,
            Err(e) if started.elapsed() > RETELL_FOR => {
                tracing::warn!(peer = %peer.name, "owner phone change never acknowledged: {}", e.message);
                return;
            }
            Err(_) => wait = (wait * 2).min(std::time::Duration::from_secs(10)),
        }
    }
}

/// `_meta.acpmux.ownerPhone` on a request a daemon forwards to its peer: `{device, fullAccess}`,
/// saying the Web client it forwards for is the owner's own phone ([`attest_owner_phone`]).
pub(super) const OWNER_PHONE: &str = "ownerPhone";

/// Says on a request held to the Web's rules and forwarded to a peer ([`mark_forwarded`] first,
/// which drops any client's own claim) that it comes from the owner's own phone, by this daemon's
/// pairing store (`Pairing::own_phone`, `Pairing::full_access`), so the peer controls a Claude
/// chat it started for that phone as this daemon does (D13, `Hub::local_claude_refusal`). The
/// phone served as the app's pane goes `via: app` with only its claim (`owner_phone_app::claim`,
/// T45). Leo, 2026-11-15, from his iPhone: "im still hitting the \"Only the cmux app on this Mac
/// can control a Claude chat started on this mac...\" when i try to type from iphone".
pub(super) fn attest_owner_phone(
    hub: &crate::hub::Hub,
    conn: &super::Conn,
    params: &Value,
    forwarded: &mut Value,
) {
    owner_phone_app::claim(hub, conn, forwarded);
    let web = control_of(conn.origin, conn.auth, params) == crate::hub::Control::Web;
    let Some(device) = sending_device(conn, params).filter(|_| web) else { return };
    // The clock before the setting: a claim read before a narrowing is older than it.
    let epoch = crate::store::now_ms();
    // A phone paired here is claimed only on its own live credential (`Pairing::phone_credential`):
    // a replaced one is closing, and the peers were told it ended (`pairing.rs` `issue`).
    let special = device == crate::pairing::CLOUD_MOBILE_OWNER
        || device.starts_with(crate::pairing::VOUCHED_PHONE_PREFIX);
    let full = if special {
        if !hub.pairing.own_phone(&device) {
            return;
        }
        hub.pairing.full_access(&device)
    } else {
        let Some(full) = hub.pairing.phone_credential(&device) else { return };
        full
    };
    crate::hub::merge_mux_meta(
        forwarded,
        serde_json::json!({OWNER_PHONE: {"device": device, "fullAccess": full, "epoch": epoch}}),
    );
}

/// A request forwarded to a peer, which serves this daemon as Peer: one
/// this daemon holds to the Web's rules says so, and the peer applies them.
/// One from the app's pane says `via: app`, so the peer's folder-trust gate
/// (`trust_gate.rs`) holds it as it holds its own pane's.
/// A prompt the cmux-tui mobile relay or Cloud mobile carrier stamped as the phone's.
pub(super) fn cloud_mobile(params: &Value) -> bool {
    params.pointer("/_meta/acpmux/via").and_then(Value::as_str) == Some("cloud-mobile")
}

/// A phone's prompt never goes on to a peer: the peer would read the forwarded
/// `via` as `web` and lose the Cloud mobile floor (`check_dispatch`).
pub(super) fn refuse_cloud_mobile_forward() -> RpcError {
    RpcError::invalid_params(
        "remote.cloud_mobile_peer: a Cloud mobile prompt runs only on this machine",
    )
    .with_data(serde_json::json!({"reason": "remote.cloud_mobile_peer"}))
}

/// `_meta.acpmux.personVerified` on a prompt a peer forwards: the forwarding daemon's connection
/// proved the person (`hub/person.rs`). Read only from a Peer link (`person_admitted`), as that
/// peer's word: the receiver records it as come over `peer`. One key with the inbox's proof
/// (`prompt_provenance::PERSON_VERIFIED`), so either daemon reads the other's.
pub(super) const PERSON_PROVEN: &str = crate::prompt_provenance::PERSON_VERIFIED;

pub(super) fn mark_forwarded(
    origin: super::Origin,
    auth: super::ConnAuth,
    params: &Value,
    forwarded: &mut Value,
) {
    mark_forwarded_with_person(origin, auth, params, forwarded, false);
}

pub(super) fn mark_forwarded_with_person(
    origin: super::Origin,
    auth: super::ConnAuth,
    params: &Value,
    forwarded: &mut Value,
    person_verified: bool,
) {
    // A peer takes a prompt's provenance from its own unix socket only (prompt_provenance.rs):
    // the prompt goes there without it. Its `author` goes on as it came (`author.rs`): the peer
    // takes it from this link and stamps the provenance itself. A client's own `personVerified`
    // is never passed on: only this daemon says it, of a connection that proved the person.
    if let Some(mux) = forwarded.pointer_mut("/_meta/acpmux").and_then(Value::as_object_mut) {
        for key in ["provenance", PERSON_PROVEN, OWNER_PHONE, owner_phone_app::APP_PHONE] {
            mux.remove(key);
        }
    }
    if person_verified {
        crate::hub::merge_mux_meta(forwarded, serde_json::json!({PERSON_PROVEN: true}));
    }
    let control = control_of(origin, auth, params);
    if control == crate::hub::Control::Web {
        crate::hub::merge_mux_meta(forwarded, serde_json::json!({"via": "web"}));
    } else if origin == super::Origin::LocalApp {
        crate::hub::merge_mux_meta(forwarded, serde_json::json!({"via": "app"}));
    } else if !crate::hub::vm_boundary::owner(auth, control, params) {
        // A paired machine's request, or one a peer forwarded for one: never the
        // owner's at the peer's VM boundary (`hub/vm_boundary.rs`).
        let via = crate::hub::vm_boundary::VIA_DEVICE;
        crate::hub::merge_mux_meta(forwarded, serde_json::json!({"via": via}));
    }
}

/// Says on a request forwarded to a peer ([`mark_forwarded`] first) that this daemon's connection
/// proved the person (`hub/person.rs`), so the peer admits its prompt as theirs.
pub(super) fn attest_person(forwarded: &mut Value, person: bool) {
    if person {
        crate::hub::merge_mux_meta(forwarded, serde_json::json!({PERSON_PROVEN: true}));
    }
}

fn refused(what: &str) -> RpcError {
    RpcError::invalid_params(format!(
        "{what} is accepted only over the local unix socket, never from a WebSocket connection"
    ))
}

/// Check (and canonicalize the folder fields of) a request from a
/// connection that is not the unix socket (`hint::check` adds `servedAs`).
#[allow(clippy::too_many_arguments)]
async fn check_inner(
    hub: &std::sync::Arc<crate::hub::Hub>,
    origin: super::Origin,
    auth: super::ConnAuth,
    sender: Option<&str>,
    m: &str,
    params: &mut Value,
    policy_proved: bool,
    web_device: bool,
) -> Result<(), RpcError> {
    // The mode rules below give an authenticated connection more (any mode
    // of the Codex bridge, `Hub::any_mode_for_web`): none without a proof.
    if !auth.authenticated() {
        return Err(super::conn_auth::refused());
    }
    // `sender`: the paired machine that sent it (`sending_device`), what D13 reads. `device`: that
    // machine when its Full-access setting covers this request now (`full_access_device`).
    let device = sender.filter(|d| hub.pairing.full_access(d));
    owner_phone_app::log_own_phone_control(hub, sender, m, params);
    // T45: the owner's phone as the Mac app skips every Web rule below (`owner_phone_app.rs`).
    let app = owner_phone_app::is(hub, origin, auth, sender);
    let held = control_of(origin, auth, params) == crate::hub::Control::Web && !app;
    // A GitHub action runs with the person's GitHub login on their Mac (`github_broker.rs`): an
    // agent session of this daemon asks over the unix socket; no page, app or peer does.
    if m == method::MUX_GITHUB_ACTION
        || m == method::MUX_GITHUB_APP_LEASE
        || m == method::MUX_GITHUB_REST
    {
        return Err(refused(m));
    }
    // A person's name (`author.rs`) comes over the unix socket, from a peer forwarding one it took
    // there, or from the Cloud carrier's header (`carrier::gate`); never from Web or the app.
    if crate::author::present(params)
        && auth != super::ConnAuth::CarrierTeam
        && !(origin == super::Origin::Peer
            && control_of(origin, auth, params) == crate::hub::Control::Peer)
    {
        return Err(crate::author::origin_refused());
    }
    // So is a tool's notice (`prompt_provenance::notice_of`): no remote text passes as a fire.
    if matches!(m, method::SESSION_PROMPT | method::MUX_SEND_QUEUE)
        && (crate::prompt_provenance::notice_present(params)
            || params.get("request").is_some_and(crate::prompt_provenance::notice_present))
        && !(origin == super::Origin::Peer
            && control_of(origin, auth, params) == crate::hub::Control::Peer)
    {
        return Err(crate::prompt_provenance::notice_origin_refused());
    }
    // What the Mac's mobile host refuses a phone by its own rule (cmux-mobile-host
    // `acpmux_policy.rs`: a mode that does not ask, a chat in one) it sends marked when the
    // phone presented its own credential: it runs only when that phone's Full-access setting
    // covers it (`device`, from `full_access_device`). The mark only narrows.
    if params.pointer("/_meta/acpmux/requireFullAccess").and_then(Value::as_bool) == Some(true)
        && device.is_none()
    {
        return Err(RpcError::new(
            -32000,
            "Full access is off for this device: turn it on for this device in Settings > Devices on the Mac",
        )
        .with_data(serde_json::json!({"reason": "remote.full_access_required"})));
    }
    let web = origin.web_class() && !app;
    // Taking over a watched conversation starts its harness on this machine (`hub/watch.rs`):
    // only a local client does that.
    if web && m == method::MUX_RELEASE_TO_WATCH {
        return Err(RpcError::new(-32602, "a chat is handed to a terminal only on this machine")
            .with_data(serde_json::json!({"reason": "watch.origin_refused"})));
    }
    if web && m == method::MUX_WATCH_TAKE_OVER {
        return Err(RpcError::new(-32602, "a watched chat is taken over only on this machine")
            .with_data(serde_json::json!({"reason": "watch.origin_refused"})));
    }
    if m == method::SESSION_CANCEL && web {
        cancel_owner::check(hub, origin, auth, params, sender)?;
    }
    // A prompt's provenance (prompt_provenance.rs) comes over the unix socket only: no remote
    // text passes as an agent's, nor the app pane's reply in place (`app_reply.rs`).
    if m == method::SESSION_PROMPT
        && crate::prompt_provenance::present(params.pointer("/_meta/acpmux"))
    {
        return Err(crate::prompt_provenance::origin_refused());
    }
    // And so is taking an agent message back (`hub/withdraw.rs`).
    if m == method::MUX_PROMPT_WITHDRAW {
        return Err(crate::prompt_provenance::withdraw_origin_refused());
    }
    // And so is draining a chat's inbox into a digest (`hub/inbox_digest.rs`).
    if m == method::MUX_INBOX_DIGEST {
        return Err(crate::hub::Hub::inbox_digest_origin_refused());
    }
    // A paused agent pair is the person's to resume, here or on their phone (`hub/agent_pairs.rs`).
    if (m == method::MUX_AGENT_PAIR_RESUME || m == method::MUX_AGENT_HOLD) && web {
        return Err(RpcError::invalid_params(
            "resuming agent pairs is accepted only from this machine's app or unix socket",
        ));
    }
    // Which machines this daemon reaches with the user's ssh keys and
    // tokens changes over the unix socket only (LocalApp included).
    if matches!(m, "_acpmux/peer_add" | "_acpmux/peer_remove" | "_acpmux/peer_lease") {
        return Err(refused("changing peers"));
    }
    // The native relay reads the guard's own table and lists over the unix
    // socket; no WebSocket origin (LocalApp and Peer included) gets them.
    if m == method::MUX_WEB_MODES {
        return Err(refused("_acpmux/web_modes"));
    }
    // The listener's own credential changes over the unix socket only.
    if m == method::MUX_WEB_TOKEN_ROTATE {
        return Err(refused("rotating the web token"));
    }
    // A side session starts a new local session that approves reads (`hub/btw.rs`): never for
    // a Web connection (but the owner's phone), a paired machine or a peer forwarding for either,
    // whatever the chat. The owner's own peer daemon may: the proof that lets it stop a chat here.
    if m == method::MUX_BTW && web && !cancel_owner::owner(origin, auth, params) {
        return Err(RpcError::invalid_params(
            "btw.remote: a side session is opened only in the app, over the local unix socket or by the owner's own daemon",
        )
        .with_data(serde_json::json!({"reason": "btw.remote"})));
    }
    if !app {
        owner_phone_app::unix_only_arguments(m, params).await?;
    }
    // A new session's folder is judged first, so one refusal names every field the caller
    // must change; nothing is made for a start the policy or mode check refuses anyway.
    // A hub-relayed control below the owner's grant (`ConnAuth::MeshControl`): `mesh_relay.rs`
    // held its start to the entry's `maxPolicy`, which is never approve-all on this proof.
    if auth == super::ConnAuth::MeshControl
        && m == method::SESSION_NEW
        && [params.get("policy"), params.pointer("/_meta/acpmux/policy")].into_iter().any(|p| {
            // Parsed, so an alias (`yolo`) is caught as well as `approve-all`.
            p.and_then(Value::as_str)
                .and_then(|s| s.parse::<crate::config::PermissionPolicy>().ok())
                == Some(crate::config::PermissionPolicy::ApproveAll)
        })
    {
        return Err(refused("an approve-all start relayed through the mesh hub"));
    }
    let mut deferred = None;
    if web {
        let peer = control_of(origin, auth, params) == crate::hub::Control::Peer;
        match web_only(m, params, peer, policy_proved) {
            Err(e) if m == method::SESSION_NEW => deferred = Some(e),
            other => other?,
        }
        // A remote-origin session (a Web device, or a peer) never resumes a
        // local harness session (REMOTE-FLOOR v3, D13).
        if m == method::SESSION_NEW
            && params.pointer("/_meta/acpmux/adopt").is_some_and(|v| !v.is_null())
        {
            return Err(RpcError::invalid_params(
                "a remote device cannot adopt a local agent session; start a new chat from this device",
            )
            .with_data(serde_json::json!({"reason": "remote.adopt_refused"})));
        }
    }
    // The pane's Trust for a chat on a peer names a folder on that peer, which this machine
    // may not have. A new chat can name the peer before it has a session. Forwarding strips
    // that selector, so the peer's own guard checks the folder on its disk. An unknown peer
    // is refused by the forwarder, never handled as a local folder.
    // So do the folders the app gives a peer's chat (`_acpmux/set_directories`); a Web
    // caller's are still checked here, against this machine's roots, whatever chat they name.
    let named_peer = super::peer_forward::trust_peer(m, params)?.is_some();
    let peers_folder = (m == method::ACP_TRUST_SET
        && (named_peer
            || names_a_peers_session(hub, params)
            || super::peer_forward::moved_trust_session(hub, params)))
        || (m == method::MUX_SET_DIRECTORIES && !web && names_a_peers_session(hub, params));
    if peers_folder
        && let Some(cwd) = params.get("cwd").filter(|v| !v.is_null())
        && !cwd.as_str().is_some_and(|c| Path::new(c).is_absolute())
    {
        return Err(folder_refused("cwd"));
    }
    // A start from the local pane with an explicit peer reaches that peer's guard with
    // the selector removed. Keep the path spelling for that daemon to resolve.
    let app_peer_start = m == method::SESSION_NEW
        && origin == super::Origin::LocalApp
        && auth == super::ConnAuth::LocalApp
        && session_new_peer(params).is_some();
    if app_peer_start {
        check_peer_start_folders(params)?;
    }
    let folders = !peers_folder
        && !app_peer_start
        && matches!(
            m,
            method::SESSION_NEW
                | method::SESSION_FORK
                | method::SESSION_LOAD
                | method::SESSION_RESUME
                | method::ACP_TRUST_SET
                | method::MUX_SET_DIRECTORIES
        );
    if folders {
        // A Web folder must also sit inside a root (`web_roots`); LocalApp
        // keeps the native relay's pane roots (no daemon root check).
        let roots = if web { Some(web_roots(hub).await) } else { None };
        let inside = |c: &str| {
            roots.as_ref().is_none_or(|r| r.iter().any(|root| Path::new(c).starts_with(root)))
        };
        // The owner's own daemon starting a session: told the configured roots when its
        // folder is outside them, and a missing folder inside one is made for it.
        let peer_new = m == method::SESSION_NEW
            && control_of(origin, auth, params) == crate::hub::Control::Peer;
        let told = if peer_new { Some(configured_web_roots(hub).await) } else { None };
        // A Web chat in a workspace's own agent-home folder: made, admitted (`agent_home_folder`).
        let new_web = origin.web_class() && m == method::SESSION_NEW && deferred.is_none();
        if let Some(folder) = agent_home_folder::start_folder(new_web, params).await? {
            params.set("cwd", Value::String(folder));
        } else if let Some(cwd) = params.get("cwd").filter(|v| !v.is_null()) {
            let cwd = cwd.as_str().ok_or_else(|| folder_refused("cwd"))?;
            let canonical = match canonical_dir(cwd).await {
                Some(canonical) => Some(canonical),
                None if peer_new => {
                    let roots = roots.as_deref().unwrap_or_default();
                    match make_inside_root(cwd, roots, deferred.is_none()).await {
                        Ok(made) => made,
                        Err(Some(e)) => return Err(e),
                        Err(None) => return Err(outside_told(cwd, &told).await),
                    }
                }
                None => return Err(cwd_refused(cwd).await),
            };
            if let Some(canonical) = canonical {
                // A trust answer meets the Mac's home folder rule before the roots (`home_rule.rs`).
                if m == method::ACP_TRUST_SET && home_rule::before_roots(origin, auth, params) {
                    home_rule::check(hub, origin, auth, params, &canonical).await?;
                }
                // The owner's own daemon asking for itself (no Web client or paired device
                // behind it) may also start in a git checkout outside the roots, or in a
                // folder of its home its chooser picked (`owner_home_folder`).
                let owners_checkout = peer_new
                    && cancel_owner::owner(origin, auth, params)
                    && (owner_checkout(Path::new(&canonical)).await
                        || owner_home_folder(Path::new(&canonical)).await);
                if !inside(&canonical) && !owners_checkout {
                    return Err(outside_told(cwd, &told).await);
                }
                params.set("cwd", Value::String(canonical));
            }
        } else if web && m == method::SESSION_NEW {
            // An absent cwd means the home directory, which is never a root. A proven
            // peer (the owner's own daemon) gets a scratch folder named after the
            // session instead: "acpmux is too belt and suspenders there" (Leo).
            if control_of(origin, auth, params) != crate::hub::Control::Peer {
                return Err(outside_roots("cwd"));
            }
            if deferred.is_none() {
                let cloud_peer =
                    crate::hub::vm_boundary::asked(auth, control_of(origin, auth, params), params);
                let scratch = peer_scratch(params, cloud_peer).await?;
                params.set("cwd", Value::String(scratch));
            }
        }
        if let Some(dirs) = params.get("additionalDirectories").filter(|v| !v.is_null()) {
            let list = dirs.as_array().ok_or_else(|| folder_refused("additionalDirectories"))?;
            let mut out = Vec::with_capacity(list.len());
            for d in list {
                let d = d.as_str().ok_or_else(|| folder_refused("additionalDirectories"))?;
                let c = canonical_dir(d)
                    .await
                    .ok_or_else(|| folder_refused("additionalDirectories"))?;
                if !inside(&c) {
                    return Err(outside_roots("additionalDirectories"));
                }
                out.push(Value::String(c));
            }
            params.set("additionalDirectories", Value::Array(out));
        }
    }
    if let Some(e) = deferred {
        return Err(e);
    }
    // The folder-trust question is the user's: a remote browser cannot answer
    // it for itself (`trust_gate.rs`). After the folder checks, so a bad path
    // is still refused as one.
    if m == method::ACP_TRUST_SET && held {
        return Err(RpcError::invalid_params(
            "trust.remote: the folder's trust is answered only in the app or over the local unix socket",
        )
        .with_data(serde_json::json!({"reason": "trust.remote"})));
    }
    // An MCP server turned on runs its configured command here: the app and
    // the unix socket only (a peer forwarding for its own Web client too).
    // Reconnecting one starts its configured command again: the same callers.
    let tools = matches!(m, method::MUX_SET_TOOLS | method::MUX_MCP_RECONNECT);
    if tools && held {
        return Err(RpcError::invalid_params(
            "tools.remote: a chat's tools are turned on or off, or reconnected, only in the app or over the local unix socket",
        )
        .with_data(serde_json::json!({"reason": "tools.remote"})));
    }
    // Web may stage a prompt attachment. This is only the wire shape: the owning
    // daemon verifies its private Web marker and capability in file_uploads::web.
    // The legacy one-shot put remains app/unix-only.
    if matches!(
        m,
        method::MUX_FILE_PUT
            | method::MUX_FILE_PUT_BEGIN
            | method::MUX_FILE_PUT_CHUNK
            | method::MUX_FILE_PUT_FINISH
            | method::MUX_FILE_PUT_CANCEL
            | method::MUX_FILE_PUT_STATUS
            | method::MUX_UPLOADS_KEEP
    ) && held
        && !crate::hub::file_uploads::web::request_shape(m, params)
    {
        return Err(RpcError::invalid_params(
            "filePut.remote: a file is saved for a chat only from the app or over the local unix socket",
        )
        .with_data(serde_json::json!({"reason": "filePut.remote"})));
    }
    // So is a chat's media read (`hub/media_read.rs`).
    if matches!(m, method::MUX_MEDIA_OPEN | method::MUX_MEDIA_RANGE) && held {
        return Err(RpcError::invalid_params(
            "mediaRead.remote: a chat's media is read only for the app or over the local unix socket",
        )
        .with_data(serde_json::json!({"reason": "mediaRead.remote"})));
    }
    // And a chat's older turns, read from its Claude Code transcript (`hub/native_history.rs`).
    if m == method::MUX_NATIVE_HISTORY && held {
        return Err(RpcError::invalid_params(
            "transcriptRead.remote: a chat's transcript is read only for the app or over the local unix socket",
        )
        .with_data(serde_json::json!({"reason": "transcriptRead.remote"})));
    }
    // And a subagent's transcript (`hub/subagent_transcript.rs`).
    if m == method::MUX_SUBAGENT_TRANSCRIPT && held {
        return Err(RpcError::invalid_params(
            "transcriptRead.remote: a subagent's transcript is read only for the app or over the local unix socket",
        )
        .with_data(serde_json::json!({"reason": "transcriptRead.remote"})));
    }
    // The daemon's workflows name its chats and their workflows' args
    // (`hub/workflow_index.rs`): the app and the unix socket only.
    if m == method::MUX_WORKFLOWS && held {
        return Err(RpcError::invalid_params(
            "workflows.remote: the daemon's workflows are listed only for the app or over the local unix socket",
        )
        .with_data(serde_json::json!({"reason": "workflows.remote"})));
    }
    // A prompt from a browser that presented its own device on the mesh hub (`web_device.rs`)
    // to a chat the hub lists for the person's other machine, which nothing here or on a peer
    // resolves: it goes through the hub with that device's credential only (`mesh_read.rs`
    // `prompt`) and runs there, under that machine's own rules on the hub-stamped person
    // (`mesh_relay.rs`). No session here to hold to the asking table; every check above held.
    // Without a device, the asking check below refuses it as before.
    let device_hub_prompt = web_device
        && m == method::SESSION_PROMPT
        && super::session_key(params).is_ok_and(|key| {
            hub.resolve(key).is_err()
                && super::mesh_relay::read::hub_prompt_target(hub, key).is_some()
        });
    // After the folder checks: what the request starts from, and its mode.
    if web && !device_hub_prompt {
        let control = control_of(origin, auth, params);
        let vm_boundary = crate::hub::vm_boundary::asked(auth, control, params);
        let owner = owner_control(origin, auth, params);
        web_starts_asking(hub, control, owner, vm_boundary, sender, m, params).await?;
    }
    // A chat in Full access by a machine's setting: every request that controls or changes its
    // turn and queue comes from that machine (`Hub::full_access_hold`; `device`, from
    // `full_access_device`).
    if matches!(
        m,
        method::SESSION_PROMPT
            | method::SESSION_CANCEL
            | method::MUX_QUEUE_EDIT
            | method::MUX_QUEUE_REMOVE
            | method::MUX_QUEUE_APPROVE
            | method::MUX_QUEUE_DECLINE
            | method::MUX_QUEUE_GET
            | method::MUX_PERMISSION_RESPOND
            | method::MUX_PERMISSION_GROUP_RESPOND
    ) && let Ok(s) = super::session_key(params).and_then(|key| hub.resolve(key))
    {
        hub.full_access_hold(&s.meta(), control_of(origin, auth, params), device)?;
    }
    Ok(())
}

/// Whether the request's session lives on a peer: what `peer_forward::forward` forwards an
/// `acp.trust.*` request on. A session this daemon holds, an unknown key or none is not one.
fn names_a_peers_session(hub: &crate::hub::Hub, params: &Value) -> bool {
    super::session_key(params)
        .is_ok_and(|key| hub.resolve(key).is_err() && hub.resolve_remote(key).is_some())
}

/// The folder an `acp.trust.set` from a connection that is not the unix socket records on this
/// daemon: one `check` made canonical (inside a root for a Web or Peer connection, and within the
/// home folder rule), or none. `check` passes a peer's folder on unchecked for the peer to judge;
/// if that peer's session is gone before the forward, the set lands here and is refused rather
/// than recorded unchecked.
pub(super) async fn local_trust_folder(
    hub: &std::sync::Arc<crate::hub::Hub>,
    origin: super::Origin,
    auth: super::ConnAuth,
    params: &Value,
) -> Result<(), RpcError> {
    let Some(cwd) = params.get("cwd").filter(|v| !v.is_null()) else { return Ok(()) };
    let cwd = cwd.as_str().ok_or_else(|| folder_refused("cwd"))?;
    if canonical_dir(cwd).await.as_deref() != Some(cwd) {
        return Err(folder_refused("cwd"));
    }
    home_rule::check(hub, origin, auth, params, cwd).await?;
    if origin.web_class()
        && !web_roots(hub).await.iter().any(|root| Path::new(cwd).starts_with(root))
    {
        return Err(outside_roots("cwd"));
    }
    Ok(())
}

/// The asking modes for `family`: the merged table (`web_modes.rs`).
async fn asking_modes(hub: &std::sync::Arc<crate::hub::Hub>, family: &str) -> Vec<String> {
    hub.web_modes().modes(family).to_vec()
}

/// Whether a session's mode asks: none reported, or listed for its family.
fn is_cloud_mobile(params: &Value) -> bool {
    params.pointer("/_meta/acpmux/via").and_then(Value::as_str) == Some("cloud-mobile")
}

/// Whether a session's mode asks. Cloud-mobile prompts use the narrow phone
/// mode set even though an authenticated Codex Web client normally gets the bridge's any-mode exception.
async fn mode_asks(
    hub: &std::sync::Arc<crate::hub::Hub>,
    m: &crate::store::SessionMeta,
    cloud_mobile: bool,
) -> bool {
    if cloud_mobile {
        return hub.cloud_mobile_mode_asks(m);
    }
    hub.any_mode_for_web(m) || hub.web_session_asks(m)
}

fn non_empty(v: Option<&Value>) -> bool {
    match v {
        None | Some(Value::Null) => false,
        Some(Value::Array(a)) => !a.is_empty(),
        Some(Value::Object(o)) => !o.is_empty(),
        Some(_) => true,
    }
}

/// A nonempty peer selector routes a new session to another daemon.
pub(super) fn session_new_peer(params: &Value) -> Option<&str> {
    mux_meta(params).and_then(|m| m.get("peer")).and_then(Value::as_str).filter(|p| !p.is_empty())
}
