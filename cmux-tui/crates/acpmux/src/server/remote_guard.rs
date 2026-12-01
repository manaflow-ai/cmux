//! What non-unix-socket requests (`Origin::Web`, `Origin::LocalApp`) may carry: they drive
//! agents but never spawn, set a spawn env, or pick a path to read or write.
//!
//! - No `mcpServers` entry (a stdio server spawns `{command, args, env}`).
//! - No `env` in `_acpmux/defaults`/`_acpmux/presets` writes (runs code).
//! - No `_acpmux/export` `dest`; `_acpmux/import` only from acpmux's bundle dir.
//! - `cwd`, `additionalDirectories` (`session/new`, `session/fork`, `session/load`,
//!   `session/resume`, `acp.trust.set`): existing absolute dirs, canonicalized. Web
//!   `session/new`: a root, or for the owner's daemon a checkout not at/above home
//!   (`peer_folder::owner_checkout`) or a home subfolder not hidden or in `~/Library`
//!   (`peer_folder::owner_home_folder`).
//! - Unhandled session methods skip the harness (`requests.rs`), but LocalApp's
//!   `_acpmux/subagent_stop` (`forwards`).
//! - A chat's narrower policy holds its mode (`hub/policy_mode.rs`): a remote-started `ask`
//!   chat stays asking unless a Full-access paired machine switches it (`full_access_device`);
//!   deny-all and local policies hold.
//! - Web only (ACP-REMOTE-GUARD) allows just `ask`/`deny-all`, non-auto-approving rules,
//!   `ASKING_MODES`, listed config options (`session/new`, `session/set_mode`,
//!   `session/set_config_option`, `_acpmux/set_policy`, `_acpmux/set_default_policy`,
//!   `_acpmux/set_rules`, defaults, presets); no `_acpmux/directories`. LocalApp keeps
//!   both: its native relay enforces a fresh gesture.
//! - Web only: no `acp.trust.set` (`trust.remote`); `trust_gate.rs` holds prompts for the user.
//! - Web, Peer: no `_acpmux/process/*` (`processes.rs`, runs first).
//! - Web only: no `_acpmux/set_tools`, `_acpmux/mcp/reconnect` (`tools.remote`; spawns MCP).
//! - Web, Peer: no `session/cancel` of a local chat or `_acpmux/btw` (`btw.remote`), but
//!   from the owner's peer daemon (`cancel_owner.rs`) unless `via: web`/`via: device`.
//! - Web, LocalApp: no `_acpmux/peer_add`, `_acpmux/peer_remove`, `_acpmux/peer_lease`
//!   (ssh keys, tokens); `peer_reconnect` only retries.
//! - Web only: no legacy `_acpmux/file_put`; uploads need a fresh daemon capability and
//!   must be Web-begun; local ids grant nothing; bytes stay owner-only.
//! - Web only: no `_acpmux/workflows` (`workflows.remote`), `_acpmux/media_open`,
//!   `_acpmux/media_range` (`mediaRead.remote`, `hub/media_read.rs`),
//!   `_acpmux/subagent_transcript` (`transcriptRead.remote`, `hub/subagent_transcript.rs`)
//!   or `_acpmux/native_history` (`hub/native_history.rs`).
//! - Unix socket only: `_acpmux/github_action` (`github_broker.rs`), `_acpmux/github_app_lease`
//!   (`github_app_token.rs`).

use crate::no_panic::JsonExt;
use crate::rpc::{RpcError, method};
use serde_json::Value;
use std::path::{Path, PathBuf};
use std::sync::OnceLock;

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

/// Unhandled session methods that reach the harness; the app's subagent stop can't
/// spawn or read.
pub(super) fn forwards(origin: super::Origin, m: &str) -> bool {
    use super::Origin::{Local, LocalApp};
    origin == Local || (origin == LocalApp && m == method::MUX_SUBAGENT_STOP)
}

/// `control_of` without the self-set `_meta.acpmux.via` (`hub/created_by.rs`).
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

/// Rules for `origin`; a peer's Web client is `via = "web"`. Unauthenticated `auth` gets
/// Web rules (`check` refuses it).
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
            // Set only on cmux-tui's authenticated Cloud mobile prompts: Web asking policy,
            // native transport, lock kept.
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

/// Owner control (cmux#50026): the owner's daemon elsewhere, for itself or its socket/app
/// (`cancel_owner::owner`), as `acpmux session fork HOST/CHAT`, `acpmux new --machine HOST`:
/// forks keep the mode; new chats run here as local, unasked (Leo, 2026-11-22: "who's gonna
/// walk over and click allow on a headless mac mini, or a remote macbook??? stop having that
/// shit."). The peer token's holder has the unix socket anyway. Not owner: Web, `Device`,
/// their forwarders, hub relays below approve-all (`ConnAuth::MeshControl`).
pub(super) fn owner_control(origin: super::Origin, auth: super::ConnAuth, params: &Value) -> bool {
    cancel_owner::owner(origin, auth, params)
}

/// Paired machine whose Full access covers this request (`crate::pairing`), or None: its own
/// `client`/`phone` credential (`ConnAuth::Device`, no shared or read-only token), Web rules,
/// setting on in the store now. The machine is the handshake's (`Conn::device`).
pub(super) fn full_access_device(
    hub: &crate::hub::Hub,
    conn: &super::Conn,
    params: &Value,
) -> Option<String> {
    sending_device(conn, params).filter(|id| hub.pairing.full_access(id))
}

/// Paired machine sending this (`ConnAuth::Device`, Web rules), or None; prompts carry
/// it (`PromptOptions::full_access_device`); rules reread the store (`Hub::full_access_hold`,
/// D13 `Hub::local_claude_refusal`). It grants nothing.
///
/// Owner's peer daemon (`ConnAuth::peer_daemon`) may vouch its Web client is the owner's
/// phone (`_meta.acpmux.ownerPhone`, [`attest_owner_phone`]) as [`crate::pairing::vouched_phone_id`],
/// kept by [`note_vouched_phone`] until [`owner_phone_changed`]; harmless, the link is
/// `Control::Peer` already (see `requests::person_admitted`). The unix socket's claim counts
/// only on Cloud mobile prompts, no Full access ([`local_cloud_phone`]); else ignored.
pub(super) fn sending_device(conn: &super::Conn, params: &Value) -> Option<String> {
    if control_of(conn.origin, conn.auth, params) != crate::hub::Control::Web {
        return None;
    }
    if conn.auth == super::ConnAuth::Device {
        return conn.device.clone();
    }
    // Owner's phone via this cmux-tui (Cloud mobile, Mac relay); the socket controls all anyway.
    if conn.origin == super::Origin::Local && conn.auth.authenticated() && cloud_mobile(params) {
        return Some(crate::pairing::CLOUD_MOBILE_OWNER.to_owned());
    }
    let (device, ..) = vouched_claim(conn, params)?;
    Some(crate::pairing::vouched_phone_id(&conn.id, device))
}

/// `ownerPhone {device, fullAccess}` from a peer-token link, or the Cloud phone's
/// ([`local_cloud_phone`], no Full access).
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

/// RFD 0135 gate 4: owner's phone to their Cloud machine, Mac off. cmux-tui's link admits it
/// after `OwnerSession::authorize` (`link/phone_chat.rs`), stamps its daemon connection
/// (`cmux-tui-core` `server/owner_phone.rs`), which names it on Cloud mobile prompts
/// (`ownerPhone`). It is then the owner's phone for D13 only (`Hub::local_claude_refusal`):
/// no Full access; the owner-only socket is `Control::Local` anyway.
/// Leo, 2026-11-14: "chat writable in both directions".
fn local_cloud_phone(conn: &super::Conn, params: &Value) -> bool {
    conn.origin == super::Origin::Local
        && conn.auth == super::ConnAuth::LocalSocket
        && cloud_mobile(params)
}

/// Records first the peer-vouched phone ([`sending_device`]) and its Full access now.
pub(super) fn note_vouched_phone(hub: &crate::hub::Hub, conn: &super::Conn, params: &Value) {
    if let Some((device, full, epoch)) = vouched_claim(conn, params) {
        hub.pairing.vouch(&conn.id, device, full, epoch);
    }
}

/// `_acpmux/owner_phone_changed {device, fullAccess}`, peer-token links only: phone lost
/// Full access (`false`) or was removed (`null`); re-hold its chats.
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

/// Tells peers phone `device` lost Full access or was removed (`full` None): its turns
/// there hold at the next tool ([`owner_phone_changed`]). No ack: retold in background
/// ([`retell_owner_phone_changed`]). Link end drops vouches (`Pairing::unvouch`).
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

/// No retry: an older peer, which never read the claim.
fn settled_without_ack(e: &RpcError) -> bool {
    e.code == -32601
}

/// How long [`retell_owner_phone_changed`] keeps telling one peer.
const RETELL_FOR: std::time::Duration = std::time::Duration::from_secs(30 * 60);

/// Retells `peer` (backoff to 10 s) until ack, `link` ends or [`RETELL_FOR`]; then
/// warns the peer may keep Full access until the link ends.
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

/// `{device, fullAccess}`: forwarded for the owner's phone ([`attest_owner_phone`]).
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
    // Clock first: stamp predates narrowing.
    let epoch = crate::store::now_ms();
    let full = hub.pairing.full_access(&device);
    crate::hub::merge_mux_meta(
        forwarded,
        serde_json::json!({OWNER_PHONE: {"device": device, "fullAccess": full, "epoch": epoch}}),
    );
}

/// Forwards say Web rules or `via: app` (held per `trust_gate.rs`). This: a prompt the
/// mobile relay or Cloud mobile carrier stamped as the phone's.
pub(super) fn cloud_mobile(params: &Value) -> bool {
    params.pointer("/_meta/acpmux/via").and_then(Value::as_str) == Some("cloud-mobile")
}

/// Not forwarded: a peer sees `via: web`, losing the mobile floor.
pub(super) fn refuse_cloud_mobile_forward() -> RpcError {
    RpcError::invalid_params(
        "remote.cloud_mobile_peer: a Cloud mobile prompt runs only on this machine",
    )
    .with_data(serde_json::json!({"reason": "remote.cloud_mobile_peer"}))
}

/// `personVerified` on a forwarded prompt: the forwarder proved the person (`hub/person.rs`).
/// Read only from Peer links (`person_admitted`); same key as the inbox's.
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
    // Peers take provenance only from their own socket (prompt_provenance.rs): dropped. `author`
    // passes (`author.rs`); a client's `personVerified` never does.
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
        // Paired device: never owner's (`hub/vm_boundary.rs`).
        let via = crate::hub::vm_boundary::VIA_DEVICE;
        crate::hub::merge_mux_meta(forwarded, serde_json::json!({"via": via}));
    }
}

/// Marks a forward ([`mark_forwarded`] first) as person-proven (`hub/person.rs`).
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

/// Logs once each owner's-phone request controlling a D13 chat (`Hub::local_claude_refusal`):
/// device id, method, chat.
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

/// Checks a non-unix request; canonicalizes folders.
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
    // Later mode rules favor authenticated links (`any_mode_for_web`).
    if !auth.authenticated() {
        return Err(super::conn_auth::refused());
    }
    // `sender`: the sending machine (D13). `device`: it, if Full access covers this now.
    let device = sender.filter(|d| hub.pairing.full_access(d));
    log_own_phone_control(hub, sender, m, params);
    // GitHub acts as the person (`github_broker.rs`): unix-socket agents only.
    if m == method::MUX_GITHUB_ACTION
        || m == method::MUX_GITHUB_APP_LEASE
        || m == method::MUX_GITHUB_REST
    {
        return Err(refused(m));
    }
    // `author.rs` names: unix socket, a relaying peer or `carrier::gate`; never Web or app.
    if crate::author::present(params)
        && auth != super::ConnAuth::CarrierTeam
        && !(origin == super::Origin::Peer
            && control_of(origin, auth, params) == crate::hub::Control::Peer)
    {
        return Err(crate::author::origin_refused());
    }
    // Nor a tool notice (`notice_of`).
    if matches!(m, method::SESSION_PROMPT | method::MUX_SEND_QUEUE)
        && (crate::prompt_provenance::notice_present(params)
            || params.get("request").is_some_and(crate::prompt_provenance::notice_present))
        && !(origin == super::Origin::Peer
            && control_of(origin, auth, params) == crate::hub::Control::Peer)
    {
        return Err(crate::prompt_provenance::notice_origin_refused());
    }
    // `requireFullAccess`: what cmux-mobile-host (`acpmux_policy.rs`) would refuse the phone
    // runs only under its Full access (`device`). The mark only narrows.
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
    // Takeover starts a harness here (`hub/watch.rs`).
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
    // Nor provenance (prompt_provenance.rs), nor the app pane's (`app_reply.rs`).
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
    // Local only (`hub/agent_pairs.rs`).
    if (m == method::MUX_AGENT_PAIR_RESUME || m == method::MUX_AGENT_HOLD) && origin.web_class() {
        return Err(RpcError::invalid_params(
            "resuming agent pairs is accepted only from this machine's app or unix socket",
        ));
    }
    // Peers (ssh keys, tokens) change over the unix socket only.
    if matches!(m, "_acpmux/peer_add" | "_acpmux/peer_remove" | "_acpmux/peer_lease") {
        return Err(refused("changing peers"));
    }
    // Unix socket only (native relay); no WebSocket origin.
    if m == method::MUX_WEB_MODES {
        return Err(refused("_acpmux/web_modes"));
    }
    // The listener's own credential changes over the unix socket only.
    if m == method::MUX_WEB_TOKEN_ROTATE {
        return Err(refused("rotating the web token"));
    }
    // Side sessions approve reads (`hub/btw.rs`): never Web, devices or their forwarders;
    // the owner's own peer may.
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
    // Folders first: one refusal names every field, nothing made for a refused start.
    // `MeshControl`: `mesh_relay.rs` caps it at `maxPolicy`, never approve-all.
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
        // No remote adopt (REMOTE-FLOOR v3, D13).
        if m == method::SESSION_NEW
            && params.pointer("/_meta/acpmux/adopt").is_some_and(|v| !v.is_null())
        {
            return Err(RpcError::invalid_params(
                "a remote device cannot adopt a local agent session; start a new chat from this device",
            )
            .with_data(serde_json::json!({"reason": "remote.adopt_refused"})));
        }
    }
    // A peer chat's Trust (or a new chat naming a peer) names the peer's folder: forwarding
    // strips the selector so the peer checks it; unknown peers are refused there. Same for
    // `_acpmux/set_directories`; Web callers' folders still meet our roots.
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
        // Web: inside `web_roots`; LocalApp: pane roots.
        let roots = if web { Some(web_roots(hub).await) } else { None };
        let inside = |c: &str| {
            roots.as_ref().is_none_or(|r| r.iter().any(|root| Path::new(c).starts_with(root)))
        };
        // Owner's daemon: told roots if outside; a missing inner folder is made.
        let peer_new = m == method::SESSION_NEW
            && control_of(origin, auth, params) == crate::hub::Control::Peer;
        let told = if peer_new { Some(configured_web_roots(hub).await) } else { None };
        if let Some(cwd) = params.get("cwd").filter(|v| !v.is_null()) {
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
                // Owner's daemon for itself: also a git checkout or home folder (`owner_home_folder`).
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
            // No cwd: proven peers get a scratch folder: "acpmux is too belt and suspenders there" (Leo).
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
    // Trust is the user's (`trust_gate.rs`); bad paths refused first.
    if m == method::ACP_TRUST_SET && control_of(origin, auth, params) == crate::hub::Control::Web {
        return Err(RpcError::invalid_params(
            "trust.remote: the folder's trust is answered only in the app or over the local unix socket",
        )
        .with_data(serde_json::json!({"reason": "trust.remote"})));
    }
    // Enabling or reconnecting an MCP server runs its command here: app, unix socket, peer.
    let tools = matches!(m, method::MUX_SET_TOOLS | method::MUX_MCP_RECONNECT);
    if tools && control_of(origin, auth, params) == crate::hub::Control::Web {
        return Err(RpcError::invalid_params(
            "tools.remote: a chat's tools are turned on or off, or reconnected, only in the app or over the local unix socket",
        )
        .with_data(serde_json::json!({"reason": "tools.remote"})));
    }
    // Web may stage attachments (`file_uploads::web` verifies). Legacy put: app/unix only.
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
    // And `hub/native_history.rs`.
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
    // Workflows name chats and args (`hub/workflow_index.rs`).
    if m == method::MUX_WORKFLOWS && control_of(origin, auth, params) == crate::hub::Control::Web {
        return Err(RpcError::invalid_params(
            "workflows.remote: the daemon's workflows are listed only for the app or over the local unix socket",
        )
        .with_data(serde_json::json!({"reason": "workflows.remote"})));
    }
    // A device browser's (`web_device.rs`) prompt to a hub-listed chat on another machine goes
    // via the hub on that credential (`mesh_read.rs` `prompt`), under its rules (`mesh_relay.rs`).
    // No device: refused below.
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
    // A Full-access chat: its machine alone controls its turn/queue (`Hub::full_access_hold`).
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

/// Whether the session is a peer's (what `peer_forward::forward` forwards trust on).
fn names_a_peers_session(hub: &crate::hub::Hub, params: &Value) -> bool {
    super::session_key(params)
        .is_ok_and(|key| hub.resolve(key).is_err() && hub.resolve_remote(key).is_some())
}

/// The folder a non-unix `acp.trust.set` records here: `check`'s canonical one, or none. A
/// peer's folder passed unchecked whose session vanished lands here and is refused.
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

/// Whether the mode asks; Cloud-mobile uses the phone set, not the any-mode exception.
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

/// Post-run: redacts non-unix replies; mode/option sets re-check Web control (local set
/// to asking restores it, leaving the table ends it).
pub(super) fn after(
    hub: &std::sync::Arc<crate::hub::Hub>,
    origin: super::Origin,
    m: &str,
    key: Option<&str>,
    reply: &mut Result<Value, RpcError>,
) {
    // Local set to asking clears the sticky flag (`Hub::write_mode_state` sets it).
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

/// A non-asking new Web session moves to its asking default or ends; `peer`: [`settles_as_peer`].
pub(super) async fn settle_web_session_mode(
    hub: &std::sync::Arc<crate::hub::Hub>,
    s: &std::sync::Arc<crate::hub::Session>,
    peer: bool,
    cloud_mobile: bool,
) -> Result<(), RpcError> {
    // Bridge: any mode for auth'd Web (`any_mode_for_web`), but Web starts in
    // `BRIDGE_ASKING_MODES`, never `agent`; a peer's deny-all start in `read-only`, refusing
    // writes (`hub/policy_mode.rs` `bridge_settle_modes`).
    if !cloud_mobile && hub.any_mode_for_web(&s.meta()) {
        let settled = hub.bridge_settle_modes(s, peer).await;
        let asks = |m: &crate::store::SessionMeta| {
            crate::web_modes::mode_of(m).is_some_and(|mode| settled.contains(&mode))
        };
        // At start mode: done. A VM-boundary chat tries full access then asking, so a refused
        // full access still settles.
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
    // Our move clears the start mode's flag.
    hub.restore_web_control(s);
    Ok(())
}

/// An enrolled peer for [`settle_web_session_mode`]: peer token (`peer_auth.rs`), for itself,
/// not `via: web`.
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

/// Web-forbidden acts (LocalApp's relay requires a fresh gesture). `policy_proved`: a
/// person-proved policy raise for one chat (`hub/person/policy_grant.rs`).
fn web_only(m: &str, params: &Value, peer: bool, policy_proved: bool) -> Result<(), RpcError> {
    let refused = |what: &str| {
        RpcError::invalid_params(format!(
            "{what} is accepted only from the local app or the unix socket, never from a remote WebSocket connection"
        ))
    };
    let because =
        |what: &str, reason: &str| refused(what).with_data(serde_json::json!({"reason": reason}));
    // Absent, or exactly an asking policy (`hub/person.rs`).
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
    // Only fields that can't skip asking (no `mode`, `env`, `args`).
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
        // `Control::Peer` starts any policy: "acpmux is too belt and suspenders there" (Leo).
        // Other writes keep the rules.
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

/// Web starts must ask: session/new without policy runs `ask`; fork, load, resume and
/// handoff are REFUSED from a source that skips asking (a fork copies harness-held modes).
/// `owner` ([`owner_control`]) is exempt.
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
    // At our VM boundary, the owner peer's policy-less session starts approve-all (`requests.rs`).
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
        // `web_modes::remote_start`: bridge starts; others only in a reviewed asking mode.
        let start =
            hub.preflight_remote_new(pick("harness"), pick("preset"), pick("model"), cwd).await?;
        if start.is_err() {
            return Err(no_reviewed_asking_mode());
        }
    }
    // A cross-harness fork (`hub/fork.rs` `Retarget`) meets the remote start rule; a peer's
    // chat is the peer's to judge.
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
        // D13 (`local_claude_refusal`) on the would-be fork: it keeps the Mac origin
        // (`retarget_to`), so onto Claude it gets the Mac's permissions. Unknown chats: the peer's.
        if let Ok(s) = super::session_key(params).and_then(|key| hub.resolve(key)) {
            let mut would_be = s.meta();
            // Fork's profile/family (`hub/fork.rs` `Target`); Claude adapters count as `claude`. No
            // profile: the name, which `local_claude_refusal` refuses.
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
    // Web control needs an undrifted asking mode (`hub/web_control.rs`); narrowing or proven
    // answers: `Hub::web_answer_check`.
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
        // Same rule as prompting the target; unknown: not-found.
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
        // A new draft target in harness mode moves to asking, or ends.
        if let Err(e) = hub.web_control_check(&t, control, device) {
            let not_asking = e.data.as_ref().and_then(|d| d.get("reason"))
                == Some(&Value::from("remote.mode_not_asking"));
            if !(draft && not_asking) {
                return Err(e);
            }
            settle_web_session_mode(hub, &t, false, cloud_mobile).await?;
        } else if draft && !cloud_mobile && hub.any_mode_for_web(&t.meta()) {
            // New Codex bridge targets start asking too.
            settle_web_session_mode(hub, &t, false, cloud_mobile).await?;
        }
        return hub.web_control_check(&t, control, device);
    }
    // D13: remote can't change or end a Mac-started Claude chat.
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
            // A peer's session: forwarded `via: web`, judged there.
            Err(_) if hub.resolve_remote(key).is_some() => Ok(()),
            // Unknown/ambiguous key: refused.
            Err(e) => Err(e),
        };
    }
    // A peer chat's fork (`fork_through.rs`) is the peer's `session/fork`: forwarded
    // `via: web` (`mark_forwarded`) so the peer applies Web rules (D13) itself.
    if m == method::SESSION_FORK && peer_chat {
        return Ok(());
    }
    // An unresolvable source (unknown, ambiguous) is refused for the Web.
    let s = super::session_key(params).and_then(|key| hub.resolve(key)).map_err(|e| {
        RpcError::invalid_params(format!(
            "{m} from a remote WebSocket connection is refused: the session cannot be resolved ({})",
            e.message
        ))
    })?;
    // D13: a Mac-started Claude copy has local state.
    if web
        && matches!(m, method::SESSION_FORK | method::MUX_HANDOFF_PREPARE)
        && let Some(e) = hub.local_claude_refusal(&s.meta(), device)
    {
        return Err(e);
    }
    // VM-boundary copy or mode switch: owner's (`hub/vm_boundary.rs`).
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
        // `Hub::trusted_mode_family`; a refused family stays refused.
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
    // Owner phone, Full access: copy keeps its mode (`Hub::owner_phone_full_access`).
    if web && hub.owner_phone_full_access(device) {
        return Ok(());
    }
    // Owner's daemon: fork keeps its mode.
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

/// Folder for a proven peer's cwd-less `session/new`: cloud `~/chats/<id>`, else owner-only temp scratch.
async fn peer_scratch(params: &Value, cloud_peer: bool) -> Result<String, RpcError> {
    let name = params
        .pointer("/_meta/acpmux/name")
        .or_else(|| params.get("name"))
        .and_then(Value::as_str)
        .map(scratch_name)
        .filter(|n| !n.is_empty())
        .unwrap_or_else(|| format!("session-{}", uuid::Uuid::now_v7().simple()));
    let dir = if cloud_peer {
        // Keep peer numeric names apart from daemon surface ids.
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
    // `cloud_chat_folder` makes a reused dir; legacy is fresh per name.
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
    // `CHAT_FOLDER_REASON`: placer skips host (`placement/reach.rs` `refused_start`).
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
    // Marker lets remote Claude start here (`hub/remote_cwd.rs` `chat_folder`).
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

/// Marks `dir` made by acpmux (`trust.rs` `made_by_cmux`), trusted like agent-home.
/// A marker is kept; a link or folder there isn't one.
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

/// `[A-Za-z0-9._-]` kept, else `-`; never all dots.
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

/// Web folders: `webRoots`, session cwds, app workspace roots (`_acpmux/workspace_roots_set`),
/// in fs spelling, by component. `/`, `~` and its ancestors are dropped (no `~/.ssh`).
async fn web_roots(hub: &std::sync::Arc<crate::hub::Hub>) -> Vec<std::path::PathBuf> {
    let mut raw: Vec<String> = hub.config.read().await.web_roots.clone();
    raw.extend(
        hub.sessions()
            .iter()
            .map(|s| s.read_meta(|m| m.cwd.clone()).to_string_lossy().into_owned()),
    );
    // App's current workspace folders, same guards.
    raw.extend(hub.person.workspace_roots());
    raw.sort();
    raw.dedup();
    guarded_roots(raw).await
}

/// `path` canonical, in stored spelling: macOS F_GETPATH fixes case and Unicode
/// form; elsewhere `realpath` does.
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
