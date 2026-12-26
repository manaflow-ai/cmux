//! The listener's side of pairing (`crate::pairing`): who a WebSocket
//! upgrade is (the dashboard token, a ticket being redeemed, or a paired
//! device), the redeem exchange itself, and the minter's local methods.
//!
//! - `_acpmux/pair_ticket_new {role, ttlSeconds?, url?, label?}` mints a ticket.
//! - `_acpmux/pair_list` lists tickets and paired machines.
//! - `_acpmux/pair_revoke {id}` revokes a ticket or a machine (by id or
//!   name); a machine's open connections close at once.
//! - `_acpmux/pair_issue {name, role}` issues a credential with no ticket
//!   (the joining side of the daemon role). Role `phone` is the person's
//!   only, for a phone the Mac app's mobile host serves; a live phone of
//!   that name is replaced (`Pairing::issue_phone`).
//! - `_acpmux/pair_set {id, fullAccess}` turns a `client` machine's or a phone's
//!   Full-access setting on (the person only, `hub/person.rs`) or off
//!   (`crate::pairing` module docs). Off, like a machine's revoke, puts
//!   every chat out of its policy's mode back at once.
//!
//! All five are the unix socket's only. Where a person sits at a cmux app, only the person makes a
//! ticket or a credential ([`person_makes_them`]): another machine let in for its workspaces has a
//! terminal here too, and what it made would let it in after that access ended.
//! `_acpmux/pair_redeem` is served only on a connection that presented an open ticket, and nothing
//! else is.

use crate::no_panic::JsonExt;
use std::net::SocketAddr;
use std::sync::Arc;

use cmux_local_auth::Refusal;
use futures_util::{SinkExt, StreamExt};
use serde_json::{Value, json};
use tokio_tungstenite::tungstenite::Message as Frame;

use super::{Conn, ConnAuth, Origin};
use crate::hub::Hub;
use crate::pairing::{DeviceAuth, Role};
use crate::rpc::{Message, RpcError, method};

/// What a WebSocket upgrade proved.
#[derive(Debug, Clone, Default)]
pub(super) enum Admitted {
    /// The dashboard token (every connection before pairing).
    #[default]
    Dashboard,
    /// An open ticket, to redeem on this connection and nothing else.
    Ticket(String),
    /// A paired machine's credential.
    Device(DeviceAuth),
}

/// Decide an upgrade: a ticket header, else the dashboard token, else a
/// paired device's credential in its place. A ticket or a device credential
/// counts only from a loopback address (`pairing::source_ok`).
pub(super) fn admit(
    hub: &Hub,
    from: SocketAddr,
    presented: Option<&str>,
    tickets: &[&str],
    expected: &str,
) -> Result<Admitted, Refusal> {
    if !tickets.is_empty() {
        let [secret] = tickets else { return Err(Refusal::WrongToken) };
        if !crate::pairing::source_ok(from) {
            tracing::warn!("refused a pairing ticket from {from}: plain ws:// from another host");
            return Err(Refusal::WrongToken);
        }
        if !hub.pairing.ticket_open(secret, hub.person.instance()) {
            return Err(Refusal::WrongToken);
        }
        return Ok(Admitted::Ticket((*secret).to_owned()));
    }
    let dashboard = cmux_local_auth::check_token(presented, expected);
    if dashboard.is_ok() {
        return Ok(Admitted::Dashboard);
    }
    match presented.and_then(|t| hub.pairing.device_for(t)) {
        // A daemon-role record proves nothing here: this side dials it.
        Some(device) if device.role != Role::Daemon => {
            if crate::pairing::source_ok(from) {
                return Ok(Admitted::Device(device));
            }
            tracing::warn!("refused a paired machine's credential from {from}: plain ws://");
            Err(Refusal::WrongToken)
        }
        _ => dashboard.map(|()| Admitted::Dashboard),
    }
}

/// The origin and proof a paired machine's connection is served with:
/// `client` as a peer daemon, `read-only` as Web with the read-only gate,
/// `phone` as the Mac app's own pane (`LocalApp`) with its own id while its Full-access setting is
/// on (a phone's default): a paired phone is the person's own device, approved on the Mac at
/// pairing, and gets what the app gets there, no Web folder roots or asking modes. With the
/// setting off (the person's switch on the Mac, kept by T45) it is served as the Web under its own
/// id, held to the Web's rules. A change of the setting ends the connection
/// (`Pairing::ended`), and the phone connects again.
pub(super) fn origin_of(
    pairing: &crate::pairing::Pairing,
    device: &DeviceAuth,
) -> (Origin, ConnAuth) {
    match device.role {
        Role::ReadOnly => (Origin::Web, ConnAuth::ReadOnlyDevice),
        Role::Phone if pairing.full_access(&device.id) => (Origin::LocalApp, ConnAuth::Device),
        Role::Phone => (Origin::Web, ConnAuth::Device),
        _ => (Origin::Peer, ConnAuth::Device),
    }
}

/// A paired machine's connection, served as its role says
/// (`pairing::origin_of`): the WebSocket listener's, once the handshake
/// proved `device`'s credential, or an in-process caller that vouches for it.
pub async fn serve_connection_device(
    hub: Arc<Hub>,
    inbound: tokio::sync::mpsc::Receiver<String>,
    out: tokio::sync::mpsc::Sender<String>,
    device: crate::pairing::DeviceAuth,
) {
    let served = origin_of(&hub.pairing, &device);
    serve_device_as(hub, inbound, out, device.id, served).await
}

/// [`serve_connection_device`] with the origin and proof its caller read once
/// (`origin_of`), for the close watcher it set up on the same reading.
pub(super) async fn serve_device_as(
    hub: Arc<Hub>,
    inbound: tokio::sync::mpsc::Receiver<String>,
    out: tokio::sync::mpsc::Sender<String>,
    device: String,
    (origin, auth): (Origin, ConnAuth),
) {
    super::serve_connection_from(
        hub,
        inbound,
        out,
        origin,
        auth,
        None,
        super::Transport::Messages,
        crate::sender_harness::SocketPeer::Unknown,
        Some(device),
        None,
        None,
        None,
        None,
        None,
    )
    .await
}

/// The paired-device gate, before any dispatcher: a refusal, or the params the
/// request runs with. A phone served as the app's pane (`origin_of`) that was removed, or whose
/// Full access the person turned off, since it connected runs nothing more: removing a phone ends
/// its access at once (T45), and the listener closes its connection as it closes any paired
/// machine's (`server/mod.rs`, `Pairing::ended`), so it connects again served as the Web. A
/// read-only machine reads, nothing else.
pub(super) fn gate(hub: &Hub, conn: &Conn, m: &str, params: Value) -> Result<Value, RpcError> {
    if let Some(refusal) = device_refusal(hub, conn) {
        return Err(refusal);
    }
    if conn.auth != ConnAuth::ReadOnlyDevice {
        return Ok(params);
    }
    if !crate::pairing::read_only_allows(m, &params) {
        return Err(RpcError::new(
            -32003,
            format!("{m}: this machine is paired read-only here; it can list and watch sessions, not change them"),
        )
        .with_data(json!({"reason": "read_only"})));
    }
    Ok(crate::pairing::read_only_scrub(m, params))
}

/// A phone credential the Mac app replaced with a newer one ([`device_refusal`]).
const REPLACED: &str = "device.replaced";
/// A phone's daemon lane before the Mac app issued the phone its record ([`pending_phone`]).
const PENDING: &str = "device.pending";
/// A phone no longer served as it was: its Full access changed ([`device_refusal`]).
const FULL_ACCESS_CHANGED: &str = "device.full_access_changed";

/// The reasons a phone's refusal carries here beyond `device.revoked`, which every connection's
/// `initialize` names (`_meta.acpmux.reasons`): a phone told none of them is on an acpmux from
/// before them, whose `device.revoked` may also be a credential the Mac app replaced.
pub(super) const REASONS: [&str; 3] = [REPLACED, PENDING, FULL_ACCESS_CHANGED];

/// The refusal of a request from a phone the person removed from this Mac.
pub(super) fn removed_phone() -> RpcError {
    RpcError::new(-32003, "this phone was removed from this Mac: pair it again")
        .with_data(json!({"reason": "device.revoked"}))
}

/// The refusal of a phone's daemon lane before the Mac app issued the phone its record: the
/// person's pairing is still landing, and the lane is tried again (`retryable`), never served
/// under other rules meanwhile, which a chat it started then would keep.
pub(super) fn pending_phone() -> RpcError {
    RpcError::new(-32003, "this phone's access on this Mac is still being set up")
        .with_data(json!({"reason": PENDING, "retryable": true}))
}

/// Why a paired phone's connection runs nothing more, its requests (`gate`) and its
/// notifications (`requests.rs` `handle_notification`) alike, or None:
///
/// - a phone credential the Mac app replaced with a newer one (`Pairing::issue_phone`): it is
///   closing, though what the phone sent under it before reads as its record now
///   (`Pairing::current_phone`). Its own reason, `device.replaced`: the phone connects again on
///   the new one, and is not told it was removed;
/// - a phone served as the app's pane whose own credential (`Pairing::phone_credential`, never a
///   replaced one) was removed, or whose Full access went off: it was served by the setting it
///   had, and connects again served as the one it has;
/// - a phone's daemon lane (`phone_lane.rs`) its record no longer serves as it was served: read by
///   the record's name, so a new credential alone is no change, and the lane's old id reads as the
///   phone's record now (`Pairing::current_phone`). The change also ends the lane, and cmux-tui
///   connects again.
pub(super) fn device_refusal(hub: &Hub, conn: &Conn) -> Option<RpcError> {
    if let super::Transport::PhoneLane { name, served, .. } = &conn.transport {
        let now = hub.pairing.phone_lane(name);
        if now == crate::pairing::PhoneLane::Removed {
            return Some(removed_phone());
        }
        return (!now.served_as(served)).then(|| {
            RpcError::new(-32003, "this phone's access on this Mac changed: connect again")
                .with_data(json!({"reason": FULL_ACCESS_CHANGED}))
        });
    }
    if conn.auth != ConnAuth::Device {
        return None;
    }
    let phone = conn.device.as_deref().unwrap_or_default();
    if hub.pairing.replaced_phone(phone) {
        return Some(
            RpcError::new(
                -32003,
                "this phone's credential on this Mac was replaced by a newer one: connect again",
            )
            .with_data(json!({"reason": REPLACED})),
        );
    }
    if conn.origin != Origin::LocalApp {
        return None;
    }
    match hub.pairing.phone_credential(phone) {
        None => Some(removed_phone()),
        Some(false) => Some(
            RpcError::new(
                -32003,
                "Full access for this phone was turned off on the Mac: connect again",
            )
            .with_data(json!({"reason": FULL_ACCESS_CHANGED})),
        ),
        Some(true) => None,
    }
}

/// How long a redeeming connection may take to send its one request.
const REDEEM_WAIT: std::time::Duration = std::time::Duration::from_secs(10);

/// Serve one `_acpmux/pair_redeem` on a connection that presented `secret`,
/// answer it, and close.
pub(super) async fn serve_redeem<S>(
    hub: Arc<Hub>,
    ws: &mut tokio_tungstenite::WebSocketStream<S>,
    secret: String,
) where
    S: tokio::io::AsyncRead + tokio::io::AsyncWrite + Unpin,
{
    let first = tokio::time::timeout(REDEEM_WAIT, async {
        while let Some(Ok(frame)) = ws.next().await {
            if let Frame::Text(t) = frame {
                return Some(t.to_string());
            }
        }
        None
    })
    .await
    .ok()
    .flatten();
    let Some(Ok(Message::Request { id, method: m, params })) = first.map(|f| Message::parse(&f))
    else {
        super::ws_shutdown::close(ws, false).await;
        return;
    };
    let reply = if m == method::MUX_PAIR_REDEEM {
        redeem(&hub, &secret, params.unwrap_or(Value::Null)).await
    } else {
        Err(RpcError::method_not_found(&format!("{m} (a ticket connection only redeems)")))
    };
    let line = match reply {
        Ok(v) => Message::ok(id, v),
        Err(e) => Message::err(id, e),
    };
    let _ = ws.send(Frame::Text(line.to_value().to_string().into())).await;
    super::ws_shutdown::close(ws, false).await;
}

async fn redeem(hub: &Arc<Hub>, secret: &str, params: Value) -> Result<Value, RpcError> {
    let text = |k: &str| params.get(k).and_then(Value::as_str).map(str::to_owned);
    let name = text("name").ok_or_else(|| RpcError::invalid_params("name is required"))?;
    let advertise = (text("advertiseUrl"), text("advertiseToken"));
    let taken = hub.config.read().await.peers.contains_key(&name)
        || hub.peers().iter().any(|p| p.get("name").and_then(Value::as_str) == Some(name.as_str()));
    let redeemed = hub.pairing.redeem(secret, &name, hub.person.instance(), |role| {
        if role != Role::Daemon {
            return Ok(());
        }
        let (Some(url), Some(token)) = &advertise else {
            return Err(daemon_needs("--advertise URL (wss://, or ws:// to a loopback host)"));
        };
        if !crate::pairing::transport_ok(url) {
            return Err(daemon_needs(
                "an --advertise URL that is wss://, or ws:// to a loopback host",
            ));
        }
        if crate::peer::peer_token_text(token.as_bytes()).is_none() {
            return Err(daemon_needs("a credential this machine issued"));
        }
        if taken {
            return Err(RpcError::invalid_params(format!(
                "this machine already has a peer named {name:?}; pass another --name"
            ))
            .with_data(json!({"reason": "name_taken"})));
        }
        Ok(())
    })?;
    let role = redeemed.device.role;
    tracing::info!(device = %redeemed.device.id, name = %name, role = role.as_str(), "a machine paired");
    let mut reply = json!({
        "role": role.as_str(),
        "deviceId": redeemed.device.id,
        "name": name,
        "minter": crate::pairing::machine_name(),
    });
    match (role, advertise) {
        // Checked before the redeem: a daemon-role ticket came with both.
        (Role::Daemon, (Some(url), Some(token))) => {
            hub.add_peer(&name, &url, Some(token), None, false).await?;
            reply.set("peer", json!({"name": name, "url": url}));
        }
        _ => {
            reply.set("token", json!(redeemed.token));
        }
    }
    Ok(reply)
}

fn daemon_needs(what: &str) -> RpcError {
    RpcError::invalid_params(format!("a daemon-role ticket needs {what}"))
        .with_data(json!({"reason": "advertise_required"}))
}

/// The minter's methods: `None` for every other method.
pub(super) async fn dispatch(
    hub: &Arc<Hub>,
    conn: &Conn,
    m: &str,
    params: &Value,
) -> Option<Result<Value, RpcError>> {
    if !matches!(
        m,
        method::MUX_PAIR_TICKET_NEW
            | method::MUX_PAIR_LIST
            | method::MUX_PAIR_REVOKE
            | method::MUX_PAIR_ISSUE
            | method::MUX_MACHINE_CONSENT_SET
            | method::MUX_MACHINE_CONSENT_REFUSED
            | method::MUX_MACHINE_CONSENT_GET
            | method::MUX_PAIR_SET
            | method::MUX_PAIR_REDEEM
            | method::MUX_MACHINE_ENROLL
            | method::MUX_MACHINE_LEAVE_IF_AUTO
            | method::MUX_MACHINE_SIGNED_IN
            | method::MUX_MACHINE_JOIN_APPLY
    ) {
        return None;
    }
    if conn.origin != Origin::Local || m == method::MUX_PAIR_REDEEM {
        return Some(Err(RpcError::method_not_found(&format!("{m} (local socket only)"))));
    }
    Some(match m {
        method::MUX_PAIR_TICKET_NEW | method::MUX_PAIR_ISSUE
            if !conn.is_person() && person_makes_them(hub).await =>
        {
            Err(conn.person_only("pairing another machine with this one"))
        }
        method::MUX_PAIR_TICKET_NEW => mint(hub, params).await,
        method::MUX_PAIR_LIST => Ok(hub.pairing.list()),
        method::MUX_PAIR_REVOKE => revoke(hub, params).await,
        method::MUX_PAIR_SET => set(hub, conn, params).await,
        method::MUX_MACHINE_CONSENT_SET => machine_consent(conn, params),
        method::MUX_MACHINE_CONSENT_REFUSED => {
            let surface = params.get("surface").and_then(Value::as_str).unwrap_or_default();
            // The signedInMachines ask is recorded only by the carrier's gate (`session_service.rs`).
            if !matches!(surface, "screen" | "control") {
                Err(RpcError::invalid_params("surface must be screen or control"))
            } else {
                crate::cloud_join::record_consent_refusal(surface)
                    .map(|_| serde_json::json!({"recorded":true}))
                    .map_err(|_| RpcError::internal("consent refusal could not be recorded"))
            }
        }
        method::MUX_MACHINE_CONSENT_GET => {
            let own = crate::consent_grant::OwnGrantor::of(&hub.person.macs.view(&json!({})));
            let params = params.clone();
            // The store's reads (and its lock) stay off the async thread.
            tokio::task::spawn_blocking(move || {
                crate::cloud_join::consent_status_with_grants(&params, own.as_ref())
            })
            .await
            .map_err(|_| RpcError::internal("consent store unavailable"))
        }
        method::MUX_MACHINE_ENROLL => super::machine_enroll::enroll(hub, conn, params).await,
        method::MUX_MACHINE_LEAVE_IF_AUTO => {
            super::machine_enroll::leave_if_auto(hub, conn, params).await
        }
        method::MUX_MACHINE_SIGNED_IN => super::sign_in_follow::signed_in(hub, conn, params).await,
        method::MUX_MACHINE_JOIN_APPLY => super::machine_enroll::join_apply(hub, conn).await,
        _ => issue(hub, conn, params).await,
    })
}

/// Whether only the person makes a ticket or a credential here: a cmux app gave this daemon its
/// key, or this is a Mac someone signed in on, whose app may just not run now. A server, and a
/// machine joined from another device, has nobody to prove; its terminal pairs it.
async fn person_makes_them(hub: &Hub) -> bool {
    if hub.person.has_key() {
        return true;
    }
    let joined = tokio::task::spawn_blocking(crate::machine_record::joined_from_another_device);
    cfg!(target_os = "macos") && !joined.await.unwrap_or(false)
}

/// A same-user shell/PTY cannot prove the app's person key. Both grants and
/// revocations require the original local person-proof handshake, never mesh.
fn machine_consent(conn: &Conn, params: &Value) -> Result<Value, RpcError> {
    let surface = params
        .get("surface")
        .and_then(Value::as_str)
        .filter(|surface| crate::cloud_join::is_consent_surface(surface))
        .ok_or_else(|| {
            RpcError::invalid_params("surface must be screen, control or signedInMachines")
        })?;
    if !conn.is_person() || conn.origin != Origin::Local || conn.origin.web_class() {
        return Err(crate::hub::person::person_required(
            "changing this machine's consent; use the local cmux app",
        ));
    }
    // `granted: null` clears this machine's own setting of screen or control: the grants signed
    // elsewhere decide again (`consent_grant.rs`).
    let consent = match params.get("granted") {
        Some(Value::Null) if matches!(surface, "screen" | "control") => {
            crate::cloud_join::clear_consent_for_person(surface)
        }
        Some(Value::Bool(granted)) => crate::cloud_join::set_consent_for_person(surface, *granted),
        _ => {
            return Err(RpcError::invalid_params(
                "granted must be true or false (or null for screen or control)",
            ));
        }
    }
    .map_err(|_| RpcError::internal("local consent store unavailable"))?;
    // As the account this machine is joined as now reads it (`for_account`), like the get.
    Ok(crate::cloud_join::for_this_account(json!({"consent":consent})))
}

/// `_acpmux/pair_set {id, fullAccess}`: on only from the person, since it
/// widens what runs without asking; off from any unix socket client.
async fn set(hub: &Arc<Hub>, conn: &Conn, params: &Value) -> Result<Value, RpcError> {
    let key = params
        .get("id")
        .and_then(Value::as_str)
        .ok_or_else(|| RpcError::invalid_params("id is required"))?;
    let on = params
        .get("fullAccess")
        .and_then(Value::as_bool)
        .ok_or_else(|| RpcError::invalid_params("fullAccess (true or false) is required"))?;
    if on && !conn.is_person() {
        return Err(crate::hub::person::person_required(
            "letting a machine run chats in Full access",
        ));
    }
    let device = hub.pairing.set_full_access(key, on)?;
    let held_again = if on { 0 } else { hub.hold_policies_again().await };
    // A turn the phone started on a peer through this daemon is held there too.
    if !on && device.role == Role::Phone {
        let name = Some(device.name.as_str());
        super::remote_guard::tell_peers_owner_phone_changed(hub, &device.id, Some(false), name)
            .await;
    }
    tracing::info!(device = %device.id, name = %device.name, on, "a machine's Full-access setting changed");
    Ok(json!({
        "device": device.to_value(),
        "allows": on.then(|| crate::pairing::full_access_allows(&device.name)),
        "held_again": held_again,
    }))
}

fn role_param(params: &Value) -> Result<Role, RpcError> {
    let name = params.get("role").and_then(Value::as_str).unwrap_or_default();
    Role::parse(name).ok_or_else(|| {
        RpcError::invalid_params(format!(
            "role must be daemon, client, read-only or phone, not {name:?}"
        ))
    })
}

async fn mint(hub: &Arc<Hub>, params: &Value) -> Result<Value, RpcError> {
    let role = role_param(params)?;
    if role == Role::Phone {
        return Err(RpcError::invalid_params(
            "a phone pairs with the Mac app, never with a ticket: mint a client or read-only ticket",
        ));
    }
    let ttl = params
        .get("ttlSeconds")
        .and_then(Value::as_u64)
        .unwrap_or(crate::pairing::DEFAULT_TTL_SECS);
    let label = params.get("label").and_then(Value::as_str).map(str::to_owned);
    let url = match params.get("url").and_then(Value::as_str) {
        Some(url) => url.to_owned(),
        None => default_url(hub).await?,
    };
    if !crate::pairing::transport_ok(&url) {
        return Err(RpcError::invalid_params(format!(
            "a ticket is redeemed only over wss://, or ws:// to a loopback host; {url:?} is neither"
        )));
    }
    let (ticket, record) = hub.pairing.mint(
        role,
        ttl,
        label,
        url.clone(),
        crate::pairing::machine_name(),
        hub.person.instance().to_owned(),
    )?;
    Ok(json!({
        "ticket": ticket.encode(),
        "id": record.id,
        "role": role.as_str(),
        "label": record.label,
        "url": url,
        "minter": ticket.minter,
        "expires_at": super::iso(record.expires_ms),
        "expires_at_unix": record.expires_ms / 1000,
    }))
}

/// The listener's own URL, when it listens on loopback (reached through an
/// ssh tunnel or a TLS terminator on this machine); otherwise the caller
/// must name the `wss://` URL the other machine dials.
async fn default_url(hub: &Hub) -> Result<String, RpcError> {
    let cfg = hub.config.read().await;
    let Some(listen) = cfg.web_listener().map(|w| w.listen.clone()) else {
        return Err(RpcError::invalid_params(
            "this daemon has no WebSocket listener to redeem a ticket on; start it with one (acpmux daemon start --listen 127.0.0.1:47811)",
        ));
    };
    let url = format!("ws://{listen}");
    if crate::pairing::transport_ok(&url) {
        Ok(url)
    } else {
        Err(RpcError::invalid_params(format!(
            "the listener is {listen}, not loopback: pass --url with the wss:// address the other machine dials"
        )))
    }
}

async fn revoke(hub: &Arc<Hub>, params: &Value) -> Result<Value, RpcError> {
    let key = params
        .get("id")
        .and_then(Value::as_str)
        .ok_or_else(|| RpcError::invalid_params("id is required"))?;
    let reply = hub.pairing.revoke(key)?;
    // Its Full-access setting ends with it: no chat stays out of its policy's mode.
    if reply.pointer("/revoked/kind").and_then(Value::as_str) == Some("device") {
        hub.hold_policies_again().await;
    }
    // A removed phone ends on every peer it reached through this daemon too.
    if reply.pointer("/revoked/kind").and_then(Value::as_str) == Some("device")
        && reply.pointer("/revoked/role").and_then(Value::as_str) == Some(Role::Phone.as_str())
        && let Some(id) = reply.pointer("/revoked/id").and_then(Value::as_str)
    {
        let name = reply.pointer("/revoked/name").and_then(Value::as_str);
        super::remote_guard::tell_peers_owner_phone_changed(hub, id, None, name).await;
    }
    // A machine this daemon drove (role daemon) is also no longer its peer.
    if reply.pointer("/revoked/kind").and_then(Value::as_str) == Some("device")
        && reply.pointer("/revoked/role").and_then(Value::as_str) == Some("daemon")
        && let Some(name) = reply.pointer("/revoked/name").and_then(Value::as_str)
    {
        let _ = hub.remove_peer(name).await;
    }
    Ok(reply)
}

async fn issue(hub: &Arc<Hub>, conn: &Conn, params: &Value) -> Result<Value, RpcError> {
    let role = role_param(params)?;
    if role == Role::Daemon {
        return Err(RpcError::invalid_params("issue a client, read-only or phone credential"));
    }
    let name = params
        .get("name")
        .and_then(Value::as_str)
        .ok_or_else(|| RpcError::invalid_params("name is required"))?;
    // A phone's credential names the device its Full-access setting covers, and a new one
    // takes over that setting: an agent on this machine must never hold one.
    if role == Role::Phone && !conn.is_person() {
        return Err(crate::hub::person::person_required("issuing a phone's credential"));
    }
    let replaced = (role == Role::Phone).then(|| hub.pairing.live_phone_id(name)).flatten();
    let (device, token) = match role {
        Role::Phone => hub.pairing.issue_phone(name)?,
        _ => hub.pairing.issue(name, role)?,
    };
    // The phone's old credential ends here (the app issues a new one each launch): on every
    // peer it reached through this daemon too.
    if let Some(old) = replaced.filter(|old| *old != device.id) {
        super::remote_guard::tell_peers_owner_phone_changed(hub, &old, None, None).await;
    }
    Ok(json!({"deviceId": device.id, "name": device.name, "role": role.as_str(), "token": token}))
}
