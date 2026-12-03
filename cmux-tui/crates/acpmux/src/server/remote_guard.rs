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
//! The unix socket keeps today's behavior.

use crate::no_panic::JsonExt;
use crate::rpc::{RpcError, method};
use serde_json::Value;
use std::path::{Path, PathBuf};
use std::sync::OnceLock;

mod agent_home_folder;
mod cancel_owner;
mod chat_folder;
pub(crate) use chat_folder::CHAT_FOLDER_REASON;
use chat_folder::{ChatFolderFault, chat_folder_fault, repair_writable};
pub(super) mod hint;
mod peer_folder;
pub(super) use hint::POLICY_REFUSED;
pub(super) use hint::check;
use hint::{CWD_MISSING, CWD_OUTSIDE_ROOTS, MODE_REFUSED};
use peer_folder::{
    configured_web_roots, cwd_refused, guarded_roots, make_inside_root, outside_told,
    owner_checkout, owner_home_folder,
};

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
        super::Origin::Local
            if params.pointer("/_meta/acpmux/via").and_then(Value::as_str)
                == Some("cloud-mobile") =>
        {
            // The cmux-tui native agent-session adapter stamps this marker
            // only for its authenticated Cloud mobile carrier prompt. Keep
            // the prompt under the Web asking policy while retaining the
            // native transport and attachment/session lock.
            Control::Web
        }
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
/// over and click allow on a headless mac mini, or a remote macbook??? stop having that shit.").
/// Anyone holding the peer token reads it from this user's own `ACPMUX_HOME` and could do the
/// same over the unix socket. A Web client, a paired machine's own credential (`Device`, a
/// phone, read-only) and a peer forwarding for either are not the owner: their rules stand. Nor
/// is a control the mesh hub relayed under a grant below approve-all (`ConnAuth::MeshControl`,
/// `meshRelay.controlFrom[].maxPolicy`): the hub's stamp is its only proof.
pub(super) fn owner_control(origin: super::Origin, auth: super::ConnAuth, params: &Value) -> bool {
    cancel_owner::owner(origin, auth, params)
}

/// The paired machine whose Full-access setting covers this request
/// (`crate::pairing` module docs), or None: the connection presented that
/// machine's own `client` or `phone` credential (`ConnAuth::Device`; never the shared
/// dashboard token, a peer token, LocalApp or a read-only machine), the
/// request is held to the Web's rules (it forwards for that machine's Web
/// client, `via: web`), and the setting is on now, read from the pairing
/// store for this request. Which machine it is comes from the handshake
/// (`Conn::device`), never from the request.
pub(super) fn full_access_device(
    hub: &crate::hub::Hub,
    conn: &super::Conn,
    params: &Value,
) -> Option<String> {
    sending_device(conn, params).filter(|id| hub.pairing.full_access(id))
}

/// The paired machine that sent this request, or None: the connection presented that machine's
/// own `client` or `phone` credential (`ConnAuth::Device`, as `full_access_device`) and the
/// request is held to the Web's rules. What a prompt carries to its dispatch
/// (`PromptOptions::full_access_device`), where each rule reads the store again: its Full-access
/// setting (`Hub::full_access_hold`) and whether it is the owner's own phone (D13,
/// `Hub::local_claude_refusal`). It grants nothing by itself.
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
    if control_of(conn.origin, conn.auth, params) != crate::hub::Control::Web {
        return None;
    }
    if conn.auth == super::ConnAuth::Device {
        return conn.device.clone();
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
) {
    let params =
        serde_json::json!({"device": device, "fullAccess": full, "epoch": crate::store::now_ms()});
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

/// Says on a request forwarded to a peer ([`mark_forwarded`] first, which drops any client's
/// own claim) that it comes from the owner's own phone, by this daemon's pairing store for this
/// request (`Pairing::own_phone`, `Pairing::full_access`), so the peer controls a Claude chat it
/// started for that phone as this daemon does for its own (D13, `Hub::local_claude_refusal`).
/// Leo, 2026-11-15, typing from his iPhone to a chat another of his machines started: "im still
/// hitting the \"Only the cmux app on this Mac can control a Claude chat started on this
/// mac...\" when i try to type from iphone".
pub(super) fn attest_owner_phone(
    hub: &crate::hub::Hub,
    conn: &super::Conn,
    params: &Value,
    forwarded: &mut Value,
) {
    let Some(device) = sending_device(conn, params).filter(|d| hub.pairing.own_phone(d)) else {
        return;
    };
    // The clock before the setting: a claim read before a narrowing is older than it.
    let epoch = crate::store::now_ms();
    let full = hub.pairing.full_access(&device);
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
        mux.remove("provenance");
        mux.remove(PERSON_PROVEN);
        mux.remove(OWNER_PHONE);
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

/// Each request by which the owner's own phone controls a chat D13 refuses every other remote
/// client (`Hub::local_claude_refusal`), logged once with the phone's device id, the method and
/// the chat, here where every remote request passes once (the hub checks it again at dispatch).
fn log_own_phone_control(hub: &crate::hub::Hub, sender: Option<&str>, m: &str, params: &Value) {
    let controls = matches!(
        m,
        method::SESSION_PROMPT
            | method::SESSION_CANCEL
            | method::SESSION_SET_MODE
            | method::SESSION_SET_CONFIG_OPTION
            | method::SESSION_SET_MODEL
            | method::SESSION_FORK
            | method::SESSION_CLOSE
            | method::SESSION_DELETE
            | method::MUX_QUEUE_EDIT
            | method::MUX_QUEUE_REMOVE
            | method::MUX_QUEUE_APPROVE
            | method::MUX_QUEUE_DECLINE
            | method::MUX_PERMISSION_RESPOND
            | method::MUX_PERMISSION_GROUP_RESPOND
            | method::MUX_SET_RULES
            | method::MUX_SET_POLICY
            | method::MUX_KILL
            | method::MUX_PAUSE
            | method::MUX_HANDOFF_PREPARE
    );
    if !controls {
        return;
    }
    let Some(device) = sender.filter(|d| hub.pairing.own_phone(d)) else { return };
    let Ok(s) = super::session_key(params).and_then(|key| hub.resolve(key)) else { return };
    let meta = s.meta();
    if hub.local_claude_refusal(&meta, None).is_some() {
        tracing::info!(device, method = m, session = %meta.id, harness = %meta.harness, "the owner's phone controls a chat started on this Mac");
    }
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
    log_own_phone_control(hub, sender, m, params);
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
    let web = origin.web_class();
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
    // A per-session env is set over the unix socket only (session_env.rs).
    if matches!(m, method::SESSION_NEW | method::SESSION_FORK)
        && crate::session_env::present(params.pointer("/_meta/acpmux"))
    {
        return Err(crate::session_env::origin_refused());
    }
    // So is a chat's route: it decides where the harness sends its model traffic.
    if m == method::SESSION_NEW
        && params
            .pointer("/_meta/acpmux/route")
            .or_else(|| params.get("route"))
            .is_some_and(|v| !v.is_null())
    {
        return Err(RpcError::new(
            -32602,
            "a session route is accepted only over the local unix socket",
        )
        .with_data(serde_json::json!({"reason": "route.origin_refused"})));
    }
    // So is a prompt's provenance (prompt_provenance.rs): no remote text passes as an agent's.
    // Nor does the app pane's: its reply in place is no prompt (`app_reply.rs`).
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
    // A paused agent pair is the person's to resume, on this machine (`hub/agent_pairs.rs`).
    if (m == method::MUX_AGENT_PAIR_RESUME || m == method::MUX_AGENT_HOLD) && origin.web_class() {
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
    // a Web connection, a paired device or a peer forwarding for either, whatever the chat. The
    // owner's own peer daemon may: the same proof that lets it stop a chat started here.
    if m == method::MUX_BTW && origin.web_class() && !cancel_owner::owner(origin, auth, params) {
        return Err(RpcError::invalid_params(
            "btw.remote: a side session is opened only in the app, over the local unix socket or by the owner's own daemon",
        )
        .with_data(serde_json::json!({"reason": "btw.remote"})));
    }
    if non_empty(params.get("mcpServers")) || non_empty(params.pointer("/_meta/acpmux/mcpServers"))
    {
        return Err(refused("mcpServers"));
    }
    let set_env = params.get("set").and_then(|s| s.get("env")).is_some_and(|v| !v.is_null());
    if (m == method::MUX_DEFAULTS || m == method::MUX_PRESETS) && set_env {
        return Err(refused("a spawn env"));
    }
    if m == method::MUX_EXPORT && params.get("dest").is_some_and(|v| !v.is_null()) {
        return Err(refused("an export dest"));
    }
    if m == method::MUX_IMPORT {
        let path = params.get("path").and_then(Value::as_str).unwrap_or_default();
        let bundles = crate::config::home().join("bundles");
        let inside =
            match (tokio::fs::canonicalize(path).await, tokio::fs::canonicalize(&bundles).await) {
                (Ok(p), Ok(b)) => p.starts_with(&b),
                _ => false,
            };
        if !inside {
            return Err(refused("an import from outside acpmux's bundle directory"));
        }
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
        && (named_peer || names_a_peers_session(hub, params)))
        || (m == method::MUX_SET_DIRECTORIES && !web && names_a_peers_session(hub, params));
    if peers_folder
        && let Some(cwd) = params.get("cwd").filter(|v| !v.is_null())
        && !cwd.as_str().is_some_and(|c| Path::new(c).is_absolute())
    {
        return Err(folder_refused("cwd"));
    }
    let folders = !peers_folder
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
        // A Web client's new chat in a workspace's own agent-home folder (I17, `agent_home_folder`):
        // made here as the app makes it, and admitted outside the roots (it holds no project).
        let home_folder = match params.get("cwd").and_then(Value::as_str) {
            Some(cwd) if web && m == method::SESSION_NEW && deferred.is_none() => {
                agent_home_start_folder(cwd).await?
            }
            _ => None,
        };
        if let Some(folder) = home_folder {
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
    if m == method::ACP_TRUST_SET && control_of(origin, auth, params) == crate::hub::Control::Web {
        return Err(RpcError::invalid_params(
            "trust.remote: the folder's trust is answered only in the app or over the local unix socket",
        )
        .with_data(serde_json::json!({"reason": "trust.remote"})));
    }
    // An MCP server turned on runs its configured command here: the app and
    // the unix socket only (a peer forwarding for its own Web client too).
    // Reconnecting one starts its configured command again: the same callers.
    let tools = matches!(m, method::MUX_SET_TOOLS | method::MUX_MCP_RECONNECT);
    if tools && control_of(origin, auth, params) == crate::hub::Control::Web {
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
    ) && control_of(origin, auth, params) == crate::hub::Control::Web
        && !crate::hub::file_uploads::web::request_shape(m, params)
    {
        return Err(RpcError::invalid_params(
            "filePut.remote: a file is saved for a chat only from the app or over the local unix socket",
        )
        .with_data(serde_json::json!({"reason": "filePut.remote"})));
    }
    // So is a chat's media read (`hub/media_read.rs`).
    if matches!(m, method::MUX_MEDIA_OPEN | method::MUX_MEDIA_RANGE)
        && control_of(origin, auth, params) == crate::hub::Control::Web
    {
        return Err(RpcError::invalid_params(
            "mediaRead.remote: a chat's media is read only for the app or over the local unix socket",
        )
        .with_data(serde_json::json!({"reason": "mediaRead.remote"})));
    }
    // And a chat's older turns, read from its Claude Code transcript (`hub/native_history.rs`).
    if m == method::MUX_NATIVE_HISTORY
        && control_of(origin, auth, params) == crate::hub::Control::Web
    {
        return Err(RpcError::invalid_params(
            "transcriptRead.remote: a chat's transcript is read only for the app or over the local unix socket",
        )
        .with_data(serde_json::json!({"reason": "transcriptRead.remote"})));
    }
    // And a subagent's transcript (`hub/subagent_transcript.rs`).
    if m == method::MUX_SUBAGENT_TRANSCRIPT
        && control_of(origin, auth, params) == crate::hub::Control::Web
    {
        return Err(RpcError::invalid_params(
            "transcriptRead.remote: a subagent's transcript is read only for the app or over the local unix socket",
        )
        .with_data(serde_json::json!({"reason": "transcriptRead.remote"})));
    }
    // The daemon's workflows name its chats and their workflows' args
    // (`hub/workflow_index.rs`): the app and the unix socket only.
    if m == method::MUX_WORKFLOWS && control_of(origin, auth, params) == crate::hub::Control::Web {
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
/// daemon: one `check` made canonical (inside a root for a Web or Peer connection), or none.
/// `check` passes a peer's folder on unchecked for the peer to judge; if that peer's session is
/// gone before the forward, the set lands here and is refused rather than recorded unchecked.
pub(super) async fn local_trust_folder(
    hub: &std::sync::Arc<crate::hub::Hub>,
    origin: super::Origin,
    params: &Value,
) -> Result<(), RpcError> {
    let Some(cwd) = params.get("cwd").filter(|v| !v.is_null()) else { return Ok(()) };
    let cwd = cwd.as_str().ok_or_else(|| folder_refused("cwd"))?;
    if canonical_dir(cwd).await.as_deref() != Some(cwd) {
        return Err(folder_refused("cwd"));
    }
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

fn family_of(m: &crate::store::SessionMeta) -> String {
    crate::web_modes::family_of(m)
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

/// After a request ran: every reply to a non-unix connection is redacted
/// (only the unix socket reads a token back), and a mode or option set
/// re-checks the session's Web control (a set from the unix socket or the
/// local app to an asking mode restores it; any set that leaves the table
/// ends it).
pub(super) fn after(
    hub: &std::sync::Arc<crate::hub::Hub>,
    origin: super::Origin,
    m: &str,
    key: Option<&str>,
    reply: &mut Result<Value, RpcError>,
) {
    // A set from the unix socket or the local app to an asking mode clears
    // the sticky flag; any write that leaves the table set it already
    // (`Hub::write_mode_state`).
    if matches!(m, method::SESSION_SET_MODE | method::SESSION_SET_CONFIG_OPTION)
        && !origin.web_class()
        && reply.is_ok()
        && let Some(s) = key.and_then(|k| hub.resolve(k).ok())
    {
        hub.restore_web_control(&s);
    }
    if origin != super::Origin::Local
        && let Ok(v) = reply
    {
        super::redact::redact_for_remote(m, v);
        if origin == super::Origin::Peer {
            super::redact::hide_peers_from_peer(v);
        }
    }
}

/// A new Web session in a mode that does not ask is moved to its family's
/// asking default; a family with none (unknown) is ended and refused. `peer`:
/// an enrolled peer of this host started it ([`settles_as_peer`]).
pub(super) async fn settle_web_session_mode(
    hub: &std::sync::Arc<crate::hub::Hub>,
    s: &std::sync::Arc<crate::hub::Session>,
    peer: bool,
    cloud_mobile: bool,
) -> Result<(), RpcError> {
    // The Codex bridge takes any mode from an authenticated Web connection
    // (`any_mode_for_web`), but a session the Web STARTS begins in a mode
    // that asks before every change (`BRIDGE_ASKING_MODES`), never in the
    // bridge's own default (`agent`: edits and commands without asking);
    // one an enrolled peer starts under deny-all, in the policy's `read-only`
    // (`hub/policy_mode.rs` `bridge_settle_modes`), whose sandbox refuses
    // every write.
    if !cloud_mobile && hub.any_mode_for_web(&s.meta()) {
        let settled = hub.bridge_settle_modes(s, peer).await;
        let asks = |m: &crate::store::SessionMeta| {
            crate::web_modes::mode_of(m).is_some_and(|mode| settled.contains(&mode))
        };
        // Already in the start mode: nothing to move. A chat at its owner's VM boundary is
        // offered full access first and an asking mode after it, tried in that order, so a
        // refused full access (`sessions.allowFullAccess` off meanwhile) still settles it.
        let first = settled.first().cloned();
        if first.is_some() && crate::web_modes::mode_of(&s.meta()) == first {
            return Ok(());
        }
        for start in &settled {
            if hub.set_mode(s, start).await.is_ok()
                && crate::web_modes::mode_of(&s.meta()).as_deref() == Some(start.as_str())
            {
                hub.restore_web_control(s);
                return Ok(());
            }
        }
        if asks(&s.meta()) {
            return Ok(());
        }
        let _ = hub.kill(s, true).await;
        return Err(no_reviewed_asking_mode());
    }
    if mode_asks(hub, &s.meta(), cloud_mobile).await {
        return Ok(());
    }
    let modes_of = hub.trusted_mode_family(&s.meta());
    let Some(default) = asking_modes(hub, &modes_of).await.into_iter().next() else {
        let _ = hub.kill(s, true).await;
        return Err(no_reviewed_asking_mode());
    };
    if hub.set_mode(s, &default).await.is_err() || !mode_asks(hub, &s.meta(), cloud_mobile).await {
        let _ = hub.kill(s, true).await;
        return Err(no_reviewed_asking_mode());
    }
    // The daemon's own move to the asking default clears the flag its
    // starting mode set.
    hub.restore_web_control(s);
    Ok(())
}

/// Whether a connection is an enrolled peer of this host for
/// [`settle_web_session_mode`]: another acpmux that presented this launch's
/// peer token (`peer_auth.rs`), for itself, not forwarding for a Web client
/// (`via: web`). A paired device, the Web and an unknown origin are not.
pub(super) fn settles_as_peer(
    origin: super::Origin,
    auth: super::ConnAuth,
    params: &Value,
) -> bool {
    auth.peer_daemon() && control_of(origin, auth, params) == crate::hub::Control::Peer
}

fn no_reviewed_asking_mode() -> RpcError {
    RpcError::invalid_params(
        "this harness has no reviewed asking mode for a remote WebSocket connection",
    )
    .with_data(serde_json::json!({"reason": "remote.mode_not_asking"}))
}

/// What a Web (remote-origin) connection may never do; LocalApp and the
/// unix socket may. The daemon cannot see user gestures: for LocalApp the
/// native relay enforces a fresh gesture before it sends a policy that
/// skips asking. `policy_proved`: a policy raise the person proved for this
/// one chat (`hub/person/policy_grant.rs`), whoever relays it.
fn web_only(m: &str, params: &Value, peer: bool, policy_proved: bool) -> Result<(), RpcError> {
    let refused = |what: &str| {
        RpcError::invalid_params(format!(
            "{what} is accepted only from the local app or the unix socket, never from a remote WebSocket connection"
        ))
    };
    let because =
        |what: &str, reason: &str| refused(what).with_data(serde_json::json!({"reason": reason}));
    // Absent: nothing is set. Present: one of the asking policies, exactly
    // (`ask`, `deny-all`; the person rule's list, `hub/person.rs`).
    let policy_ok = crate::hub::person::asking_policy_value;
    let policy_refused =
        || because("a permission policy other than ask or deny-all", POLICY_REFUSED);
    if m == method::SESSION_NEW
        && crate::web_modes::MODE_FIELDS.iter().any(|f| {
            params.get(*f).is_some() || params.pointer(&format!("/_meta/acpmux/{f}")).is_some()
        })
    {
        return Err(because("a mode at session start", MODE_REFUSED));
    }
    // Defaults and preset writes: only the fields known not to shape what
    // runs without asking (no `mode`, `env`, `args`, unknown fields).
    let set_keys: &[&str] = match m {
        method::MUX_DEFAULTS => &["model", "effort", "policy", "prefer"],
        method::MUX_PRESETS => &["harness", "model", "effort", "policy", "description"],
        _ => &["*"],
    };
    if set_keys != ["*"]
        && let Some(set) = params.get("set").and_then(Value::as_object)
        && set.keys().any(|k| !set_keys.contains(&k.as_str()))
    {
        return Err(refused("this defaults or preset field"));
    }
    if m == method::MUX_WARM
        && params
            .as_object()
            .is_some_and(|o| o.keys().any(|k| !matches!(k.as_str(), "sessionIds" | "limit")))
    {
        return Err(refused("this warm field"));
    }
    match m {
        // A proven peer (`Control::Peer`: the owner's own daemon, by the peer token
        // or a `client` pairing) starts a session with any policy, as the same user
        // would over ssh: "acpmux is too belt and suspenders there" (Leo). Its
        // modes, rules, defaults and presets keep the rules below.
        method::SESSION_NEW if peer => Ok(()),
        method::SESSION_NEW
            if !policy_ok(params.get("policy"))
                || !policy_ok(params.pointer("/_meta/acpmux/policy")) =>
        {
            Err(policy_refused())
        }
        method::MUX_SET_POLICY if policy_proved => Ok(()),
        method::MUX_SET_POLICY | "_acpmux/set_default_policy"
            if !policy_ok(params.get("policy")) =>
        {
            Err(policy_refused())
        }
        method::MUX_DEFAULTS | method::MUX_PRESETS if !policy_ok(params.pointer("/set/policy")) => {
            Err(policy_refused())
        }
        method::MUX_SET_RULES
            if !crate::hub::person::rules_cannot_auto_approve(params.get("rules")) =>
        {
            Err(refused("a permission rule that could auto-approve"))
        }
        "_acpmux/directories" => Err(RpcError::method_not_found(
            "_acpmux/directories (not served to a remote WebSocket connection)",
        )),
        _ => Ok(()),
    }
}

fn asking_policy(p: crate::config::PermissionPolicy) -> bool {
    matches!(p, crate::config::PermissionPolicy::Ask | crate::config::PermissionPolicy::DenyAll)
}

/// What a Web request starts from must ask:
/// - session/new with no policy runs with `ask`, never the daemon default or
///   a preset's or a family default's policy (an explicit policy wins over
///   both in `new_session`);
/// - fork, load, resume and a handoff are REFUSED (not downgraded) when the
///   source session's effective policy skips asking or its mode is a known
///   permissive one: a downgrade could not reach a mode held inside the
///   harness, which a fork copies.
///
/// `owner` ([`owner_control`]): neither holds. Its new chat starts in the harness and policy it
/// names, and its fork keeps the chat's mode.
#[allow(clippy::too_many_arguments)]
pub(super) async fn web_starts_asking(
    hub: &std::sync::Arc<crate::hub::Hub>,
    control: crate::hub::Control,
    owner: bool,
    vm_boundary: bool,
    device: Option<&str>,
    m: &str,
    params: &mut Value,
) -> Result<(), RpcError> {
    // A remote chain never resumes a local harness session (REMOTE-FLOOR v3).
    let web = control == crate::hub::Control::Web;
    let cloud_mobile = web && is_cloud_mobile(params);
    // A session whose caller asked for the VM boundary this machine takes
    // (`hub/vm_boundary.rs`): the owner's peer daemon's session with no policy
    // stays without one, and `requests.rs` starts it approve-all.
    let vm_host_peer = crate::hub::vm_boundary_peer_approves(
        vm_boundary && hub.takes_vm_boundary().await,
        cfg!(target_os = "macos"),
        control == crate::hub::Control::Peer,
        hub.approve_all_allowed(),
    );
    if m == method::SESSION_NEW && !owner {
        let meta = params.pointer("/_meta/acpmux");
        let pick = |key: &str| {
            meta.and_then(|m| m.get(key))
                .and_then(Value::as_str)
                .map(str::to_owned)
                .or_else(|| params.get(key).and_then(Value::as_str).map(str::to_owned))
        };
        let cwd = params.get("cwd").and_then(Value::as_str).map(Path::new).map(Path::to_path_buf);
        // The one remote start rule (`web_modes::remote_start`): the Codex bridge starts, a
        // refused family never does, and another starts only in a reviewed asking mode.
        let start =
            hub.preflight_remote_new(pick("harness"), pick("preset"), pick("model"), cwd).await?;
        if start.is_err() {
            return Err(no_reviewed_asking_mode());
        }
    }
    // A fork onto another harness (`hub/fork.rs` `Retarget`) starts that harness as a new
    // chat would: the same remote start rule, so a family with no reviewed asking mode is refused.
    // Of a chat this machine runs; a peer's chat is the peer's to judge (forwarded `via: web`).
    let peer_chat = super::session_key(params)
        .is_ok_and(|key| hub.resolve(key).is_err() && hub.resolve_remote(key).is_some());
    if m == method::SESSION_FORK
        && web
        && !peer_chat
        && let Some(harness) = params.pointer("/_meta/acpmux/harness").and_then(Value::as_str)
    {
        let model = params.pointer("/_meta/acpmux/model").and_then(Value::as_str);
        let start = hub
            .preflight_remote_new(Some(harness.to_owned()), None, model.map(str::to_owned), None)
            .await?;
        if start.is_err() {
            return Err(no_reviewed_asking_mode());
        }
        // D13 (`hub/web_control.rs` `local_claude_refusal`) on the chat the fork would be: a fork of a
        // chat the Mac started keeps its origin (`hub/fork.rs` `retarget_to`), so onto Claude it would
        // run with the Mac's Claude permissions, which a remote device never starts. A remote chain's
        // fork runs in the sandbox like its parent; an unknown chat is the peer's to judge.
        if let Ok(s) = super::session_key(params).and_then(|key| hub.resolve(key)) {
            let mut would_be = s.meta();
            // The profile and family the fork would carry (`hub/fork.rs` `Target`), a family name
            // resolved to its profile as the fork resolves it: a Claude adapter that is not Claude
            // Code itself (family `claude`) is Claude here too. No such profile: the name, and
            // `local_claude_refusal` refuses a profile it cannot read.
            let (agent, family) = super::trust_gate::resolve_harness(hub, harness).await;
            would_be.harness = agent;
            would_be.family = Some(family);
            if let Some(e) = hub.local_claude_refusal(&would_be, device) {
                return Err(e);
            }
        }
    }
    if m == method::SESSION_NEW
        && !vm_host_peer
        && !owner
        && params.get("policy").is_none_or(Value::is_null)
        && params.pointer("/_meta/acpmux/policy").is_none_or(Value::is_null)
    {
        // Fail closed: params that are not an object cannot carry the forced policy.
        if !params.set("policy", Value::String("ask".into())) {
            return Err(RpcError::invalid_params("session/new params must be an object"));
        }
    }
    let copies = matches!(
        m,
        method::SESSION_FORK
            | method::SESSION_LOAD
            | method::SESSION_RESUME
            | method::MUX_HANDOFF_PREPARE
    );
    let sets_mode = matches!(m, method::SESSION_SET_MODE | method::SESSION_SET_CONFIG_OPTION);
    if copies
        && crate::web_modes::MODE_FIELDS.iter().any(|f| {
            params.get(*f).is_some() || params.pointer(&format!("/_meta/acpmux/{f}")).is_some()
        })
    {
        return Err(RpcError::invalid_params(format!(
            "{m} from a remote WebSocket connection is refused: it carries a mode field"
        )));
    }
    // Web CONTROL of a session (not reads) needs its current mode in the
    // asking table and no drift since (`hub/web_control.rs`); the hub checks
    // again at dispatch. A permission answer that only narrows, or carries
    // the person's proof, is held to less (`Hub::web_answer_check`).
    let controls = matches!(
        m,
        method::SESSION_PROMPT
            | method::SESSION_CANCEL
            | method::MUX_QUEUE_EDIT
            // Approving runs a prompt, as a Web prompt would (`hub/queue_approve.rs`).
            | method::MUX_QUEUE_APPROVE
            | method::MUX_QUEUE_DECLINE
            | method::MUX_QUEUE_GET
            | method::MUX_PERMISSION_RESPOND
            | method::MUX_PERMISSION_GROUP_RESPOND
    );
    if m == method::MUX_HANDOFF_START && control == crate::hub::Control::Web {
        // The handoff prompts its target: the same rule as a prompt there.
        // An unknown handoff is the handler's not-found.
        let Some((target, draft)) =
            params.get("handoffId").and_then(Value::as_str).and_then(|id| hub.handoff_target(id))
        else {
            return Ok(());
        };
        let t = hub.resolve(&target).map_err(|e| {
            RpcError::invalid_params(format!(
                "{m} from a remote WebSocket connection is refused: the handoff's target cannot be resolved ({})",
                e.message
            ))
        })?;
        // A NEW target (a draft, never prompted, never drifted) in its
        // harness's own mode is moved to the asking default, like a new Web
        // session; a family with none is ended and refused.
        if let Err(e) = hub.web_control_check(&t, control, device) {
            let not_asking = e.data.as_ref().and_then(|d| d.get("reason"))
                == Some(&Value::from("remote.mode_not_asking"));
            if !(draft && not_asking) {
                return Err(e);
            }
            settle_web_session_mode(hub, &t, false, cloud_mobile).await?;
        } else if draft && !cloud_mobile && hub.any_mode_for_web(&t.meta()) {
            // A new Codex bridge target starts asking too (a Web connection
            // may switch it later, as any bridge session).
            settle_web_session_mode(hub, &t, false, cloud_mobile).await?;
        }
        return hub.web_control_check(&t, control, device);
    }
    // D13: a remote device does not change or end a Claude session the Mac
    // started either (its rules, policy, model, its life or its log).
    let mutates = matches!(
        m,
        method::MUX_SET_RULES
            | method::MUX_SET_POLICY
            | method::MUX_KILL
            | method::MUX_PAUSE
            | method::SESSION_DELETE
            | method::SESSION_CLOSE
            | method::SESSION_SET_MODEL
    );
    if web
        && mutates
        && let Ok(s) = super::session_key(params).and_then(|key| hub.resolve(key))
        && let Some(e) = hub.local_claude_refusal(&s.meta(), device)
    {
        return Err(e);
    }
    if !(copies || sets_mode || controls) {
        return Ok(());
    }
    if controls {
        let key = super::session_key(params)?;
        return match hub.resolve(key) {
            Ok(s) if m == method::MUX_PERMISSION_RESPOND => {
                let (narrows, proved) = hub.answer_shape(params);
                hub.web_answer_check(&s, control, narrows, proved, device)
            }
            Ok(s) if m == method::MUX_PERMISSION_GROUP_RESPOND => {
                let narrows = params["decision"].as_str() == Some("deny");
                hub.web_answer_check(&s, control, narrows, false, device)
            }
            Ok(s) => hub.web_control_check(&s, control, device),
            // A configured peer's session: forwarded with `via: web`, so
            // that peer applies the Web's rules on its own fresh state.
            Err(_) if hub.resolve_remote(key).is_some() => Ok(()),
            // A local not-found or ambiguous key is refused, never assumed
            // to be a peer's.
            Err(e) => Err(e),
        };
    }
    // A fork of a configured peer's chat (a live fork, a model switch onto another harness:
    // `fork_through.rs`) is that peer's `session/fork`: forwarded with `via: web`
    // (`mark_forwarded`), so the peer applies the Web's rules, D13 among them, on its own state,
    // as a control above is. A local not-found or ambiguous key is still refused below.
    if m == method::SESSION_FORK && peer_chat {
        return Ok(());
    }
    // The handler's own resolution; a source it cannot resolve (unknown, or
    // an ambiguous prefix) is refused for the Web, never passed unchecked.
    let s = super::session_key(params).and_then(|key| hub.resolve(key)).map_err(|e| {
        RpcError::invalid_params(format!(
            "{m} from a remote WebSocket connection is refused: the session cannot be resolved ({})",
            e.message
        ))
    })?;
    // D13: a copy of a Claude Code session the Mac started carries its
    // local state; a remote chain starts fresh.
    if web
        && matches!(m, method::SESSION_FORK | method::MUX_HANDOFF_PREPARE)
        && let Some(e) = hub.local_claude_refusal(&s.meta(), device)
    {
        return Err(e);
    }
    // A copy or a mode switch of a session at its owner's VM boundary is its owner's alone
    // (`hub/vm_boundary.rs`): a fork keeps the boundary.
    if sets_mode || (web && copies && s.read_meta(|m| m.vm_boundary)) {
        hub.web_control_check(&s, control, device)?;
    }
    let meta = s.meta();
    if sets_mode {
        // The decision `_acpmux/web_modes` reports as `asks`.
        let (id, value) = if m == method::SESSION_SET_MODE {
            (None, params.get("modeId").and_then(Value::as_str))
        } else {
            let id = params.get("configId").and_then(Value::as_str);
            (Some(id.unwrap_or_default()), params.get("value").and_then(Value::as_str))
        };
        // By the modes the configured harness offers (`Hub::trusted_mode_family`); a refused
        // family is refused
        // whatever its modes.
        let refused = hub.web_modes().refused().contains(&family_of(&meta));
        return if hub.any_mode_for_web(&meta)
            || (!refused
                && hub.web_modes().config_value_asks(&hub.trusted_mode_family(&meta), id, value))
        {
            Ok(())
        } else {
            Err(RpcError::invalid_params(format!(
                "{m}: this mode or option is accepted only from the local app or the unix socket, never from a remote WebSocket connection"
            )))
        };
    }
    // The owner's phone with Full access copies a chat in the mode it has, as it drives one
    // (`Hub::owner_phone_full_access`): the floor holds the copy's turns once that ends.
    if web && hub.owner_phone_full_access(device) {
        return Ok(());
    }
    // The owner's own daemon forks it as a fork on this machine does: in the mode it has.
    if owner {
        return Ok(());
    }
    let default = hub.config.read().await.permission_policy;
    let policy = meta.permission_policy.as_deref().and_then(|p| p.parse().ok()).unwrap_or(default);
    if !asking_policy(policy) || !mode_asks(hub, &meta, cloud_mobile).await {
        return Err(RpcError::invalid_params(format!(
            "{m} from a remote WebSocket connection is refused: the session's policy or mode does not ask"
        )));
    }
    Ok(())
}

fn non_empty(v: Option<&Value>) -> bool {
    match v {
        None | Some(Value::Null) => false,
        Some(Value::Array(a)) => !a.is_empty(),
        Some(Value::Object(o)) => !o.is_empty(),
        Some(_) => true,
    }
}

fn folder_refused(field: &str) -> RpcError {
    RpcError::invalid_params(format!(
        "{field} is refused: from a WebSocket connection it must be an absolute path to an existing directory"
    ))
    .with_data(serde_json::json!({"reason": CWD_MISSING, "field": field}))
}

/// `cwd` made and in its canonical form when it names a workspace's agent-home folder
/// (`agent_home_folder`), None when it names any other folder (the Web rules decide it), or
/// the refusal when it names one that cannot be made safely (a symlink, another user's).
async fn agent_home_start_folder(cwd: &str) -> Result<Option<String>, RpcError> {
    let Some(base) = crate::trust::agent_home_root() else { return Ok(None) };
    let path = std::path::PathBuf::from(cwd);
    let Some(key) = agent_home_folder::named_key(&path, &base).map(str::to_owned) else {
        return Ok(None);
    };
    let made = tokio::task::spawn_blocking(move || agent_home_folder::make(&base, &key))
        .await
        .map_err(|e| e.to_string())
        .and_then(|made| made);
    match made {
        Ok(folder) => Ok(Some(folder.to_string_lossy().into_owned())),
        Err(why) => {
            let mut refusal = folder_refused("cwd");
            refusal.message =
                format!("cwd is refused: the workspace's own folder could not be made: {why}");
            Err(refusal)
        }
    }
}

/// The folder a proven peer's `session/new` with no `cwd` runs in. Cloud peers
/// get the same durable per-chat location as the daemon start path,
/// `~/chats/<id>`; other peers retain the owner-only temporary scratch root.
async fn peer_scratch(params: &Value, cloud_peer: bool) -> Result<String, RpcError> {
    let name = params
        .pointer("/_meta/acpmux/name")
        .or_else(|| params.get("name"))
        .and_then(Value::as_str)
        .map(scratch_name)
        .filter(|n| !n.is_empty())
        .unwrap_or_else(|| format!("session-{}", uuid::Uuid::now_v7().simple()));
    let dir = if cloud_peer {
        // Daemon starts use numeric surface ids. Keep a peer's numeric session
        // name in its own namespace so the two paths cannot share a chat.
        let folder_name = name
            .parse::<u64>()
            .ok()
            .map(|_| format!("peer-{name}"))
            .unwrap_or_else(|| name.clone());
        cloud_chat_folder(&folder_name).await?
    } else {
        peer_scratch_root()?.join(name)
    };
    let failed = |why: String| {
        RpcError::invalid_params(format!("the peer's scratch folder could not be made: {why}"))
    };
    // `cloud_chat_folder` creates the stable directory itself and retries
    // must reuse it. The legacy peer scratch path remains fresh per name.
    if !cloud_peer {
        let dir = dir.clone();
        let made = tokio::task::spawn_blocking(move || {
            crate::home_fs::create_dir_all(&dir, 0o700)?;
            mark_made_by_acpmux(&dir)
        })
        .await;
        made.map_err(|e| failed(e.to_string()))?.map_err(|e| failed(e.to_string()))?;
    }
    crate::config::private_state_dir(&dir).map_err(|e| failed(e.to_string()))?;
    canonical_dir(&dir.to_string_lossy()).await.ok_or_else(|| folder_refused("cwd"))
}

async fn cloud_chat_folder(name: &str) -> Result<PathBuf, RpcError> {
    let home = dirs::home_dir()
        .ok_or_else(|| RpcError::invalid_params("the Cloud machine has no home folder"))?;
    let name = name.to_owned();
    tokio::task::spawn_blocking(move || cloud_chat_folder_under(&home, &name)).await.map_err(
        |error| {
            RpcError::invalid_params(format!("the Cloud chat folder could not be made: {error}"))
        },
    )?
}

pub(crate) fn cloud_chat_folder_under(
    home: &std::path::Path,
    name: &str,
) -> Result<PathBuf, RpcError> {
    let chats = home.join("chats");
    let dir = chats.join(name);
    // A host-side fault, named as such (`CHAT_FOLDER_REASON`), so the machine that placed the
    // start passes this host over for a while (`placement/reach.rs` `refused_start`).
    let failed = |why: String| {
        RpcError::invalid_params(format!("the Cloud chat folder could not be made: {why}"))
            .with_data(serde_json::json!({"reason": CHAT_FOLDER_REASON}))
    };
    for path in [&chats, &dir] {
        match std::fs::symlink_metadata(path) {
            Ok(metadata) => match chat_folder_fault(&metadata) {
                None => {}
                Some(ChatFolderFault::Writable(_)) if repair_writable(path) => {}
                Some(fault) => return Err(failed(fault.describe(path))),
            },
            Err(error) if error.kind() == std::io::ErrorKind::NotFound => {
                let mut builder = std::fs::DirBuilder::new();
                #[cfg(unix)]
                std::os::unix::fs::DirBuilderExt::mode(&mut builder, 0o700);
                builder.create(path).map_err(|e| failed(e.to_string()))?;
            }
            Err(error) => return Err(failed(error.to_string())),
        }
    }
    // Marked as made by acpmux for this chat, so a remote Claude session may start in it
    // (`hub/remote_cwd.rs` `chat_folder`); a folder from before the marker gets it here too.
    mark_made_by_acpmux(&dir).map_err(|e| failed(e.to_string()))?;
    Ok(dir)
}

fn peer_scratch_root() -> Result<PathBuf, RpcError> {
    static ROOT: OnceLock<Result<PathBuf, String>> = OnceLock::new();
    ROOT.get_or_init(|| {
        // The trust rule reads the same path (`trust::Paths::peer_scratch`).
        let root = crate::trust::peer_scratch_root();
        let mut builder = std::fs::DirBuilder::new();
        #[cfg(unix)]
        std::os::unix::fs::DirBuilderExt::mode(&mut builder, 0o700);
        builder.create(&root).map_err(|e| format!("{}: {e}", root.display())).and_then(|_| {
            crate::config::private_state_dir(&root).map(|_| root).map_err(|e| e.to_string())
        })
    })
    .clone()
    .map_err(|e| {
        RpcError::invalid_params(format!("the peer's scratch root could not be made: {e}"))
    })
}

/// Marks `dir`, a scratch folder this daemon just made, as made by acpmux (`trust.rs`
/// `made_by_cmux`): the folder of a chat the person gave no folder is trusted as the app's
/// agent-home is. A marker already there is kept; anything else in its place (a link, a folder)
/// is no marker, so the folder is asked about as any other.
fn mark_made_by_acpmux(dir: &std::path::Path) -> std::io::Result<()> {
    match crate::home_fs::OpenOptions::new()
        .write(true)
        .create_new(true)
        .open(dir.join(crate::trust::AGENT_HOME_MARKER))
    {
        Ok(_) => Ok(()),
        Err(e) if e.kind() == std::io::ErrorKind::AlreadyExists => Ok(()),
        Err(e) => Err(e),
    }
}

/// A session name as one folder name: letters, digits, `.`, `-` and `_`; anything
/// else is `-`, and no name of dots only.
fn scratch_name(name: &str) -> String {
    let n: String = name
        .chars()
        .take(80)
        .map(|c| if c.is_ascii_alphanumeric() || matches!(c, '.' | '-' | '_') { c } else { '-' })
        .collect();
    if n.chars().all(|c| c == '.') { String::new() } else { n }
}

fn outside_roots(field: &str) -> RpcError {
    RpcError::invalid_params(format!(
        "{field} is refused: a remote WebSocket connection may use only a known project or a configured webRoots folder"
    ))
    .with_data(serde_json::json!({"reason": CWD_OUTSIDE_ROOTS, "field": field}))
}

/// The folders a Web connection may work in: `webRoots` from config.json,
/// the known projects (every local session's cwd) and the workspace folders
/// the person's app set (`_acpmux/workspace_roots_set`), each in the
/// filesystem's own spelling. A root that is `/`, the home directory or any
/// ancestor of it is dropped: one session started in `~` must not open
/// `~/.ssh` or `~/Library` to the Web. Compared by path components.
async fn web_roots(hub: &std::sync::Arc<crate::hub::Hub>) -> Vec<std::path::PathBuf> {
    let mut raw: Vec<String> = hub.config.read().await.web_roots.clone();
    raw.extend(
        hub.sessions()
            .iter()
            .map(|s| s.read_meta(|m| m.cwd.clone()).to_string_lossy().into_owned()),
    );
    // The folders of the workspaces the person's app lists now (its own
    // daemon's tabs, `_acpmux/workspace_roots_set`), under the same guards.
    raw.extend(hub.person.workspace_roots());
    raw.sort();
    raw.dedup();
    guarded_roots(raw).await
}

/// `path` resolved (symlinks, `..`) and spelled as the filesystem stores it:
/// on macOS, F_GETPATH gives the stored case and Unicode form of every
/// component, so a case-different or differently normalized spelling of a
/// path compares equal to its root. Elsewhere `realpath` already returns
/// the stored names.
pub(crate) async fn fs_spelling(path: &str) -> Option<std::path::PathBuf> {
    let canonical = tokio::fs::canonicalize(path).await.ok()?;
    #[cfg(target_os = "macos")]
    if let Some(stored) = stored_path(&canonical) {
        return Some(stored);
    }
    Some(canonical)
}

#[cfg(target_os = "macos")]
fn stored_path(path: &Path) -> Option<std::path::PathBuf> {
    use std::os::fd::AsRawFd;
    use std::os::unix::ffi::OsStringExt;
    let file = std::fs::File::open(path).ok()?;
    let mut buf = vec![0u8; libc::PATH_MAX as usize];
    // SAFETY: F_GETPATH writes at most PATH_MAX bytes into `buf`, which holds
    // PATH_MAX bytes, for a descriptor this function owns.
    let r = unsafe { libc::fcntl(file.as_raw_fd(), libc::F_GETPATH, buf.as_mut_ptr()) };
    if r == -1 {
        return None;
    }
    let end = buf.iter().position(|&b| b == 0)?;
    buf.truncate(end);
    Some(std::path::PathBuf::from(std::ffi::OsString::from_vec(buf)))
}

/// The canonical form of `path` when it is absolute and names a directory.
async fn canonical_dir(path: &str) -> Option<String> {
    if !Path::new(path).is_absolute() {
        return None;
    }
    let canonical = fs_spelling(path).await?;
    tokio::fs::metadata(&canonical)
        .await
        .ok()?
        .is_dir()
        .then(|| canonical.to_string_lossy().into_owned())
}

#[cfg(all(test, acpmux_tests_server))]
#[path = "remote_guard_cloud_chat_tests.rs"]
mod cloud_chat_tests;
