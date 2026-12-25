//! The owner's phone as the Mac app (T45; Aziz: "remove every single thing that blocks the phone
//! from doing something on the mac"). The phone the person paired with this Mac, on its own
//! credential, with its Full-access setting on (the default for a phone), is held to what the Mac
//! app is held to: `pairing.rs` `origin_of` serves it as the app's pane (`Origin::LocalApp`), and
//! it counts as the person wherever the app does by the proof of this launch's key, which a phone
//! never holds ([`Conn::person_for`]: `Hub::person_check`). Its mode and policy picks are the
//! person's (`Hub::person_widens_policy_for`); its turns and answers are judged as the app's
//! (`Hub::held_to_web`). `Hub::owner_phone_as_app` reads the pairing store on every request.
//!
//! Kept for it: what refuses the app too (peers, the GitHub broker, the web modes table, the
//! token, an author, a tool notice or a prompt's provenance, a withdraw, an inbox digest), who may
//! sign an allow and which folders other remote clients start in (`identity_method`), and who it
//! is: an allow still carries its signed approver decision.
//!
//! Every other connection is held as before: the shared dashboard token, a browser, a read-only
//! machine, a client machine, a Cloud teammate, a peer forwarding for its own client, a phone
//! another daemon vouches for or the Cloud mobile owner, and this phone once its setting is off
//! or it is removed.

use crate::hub::Hub;
use crate::rpc::{RpcError, method};
use crate::server::{Conn, ConnAuth, Origin};
use serde_json::Value;

/// Whether a request from `origin` and `auth`, sent by `sender`, comes from the owner's phone as
/// the Mac app: a connection that presented a phone's own credential (`ConnAuth::Device`; never the
/// dashboard token, a browser, a read-only or client machine), served as the app's pane
/// (`pairing.rs` `origin_of`, #75573).
pub(in crate::server) fn is(
    hub: &Hub,
    origin: Origin,
    auth: ConnAuth,
    sender: Option<&str>,
) -> bool {
    origin == Origin::LocalApp && auth == ConnAuth::Device && hub.owner_phone_as_app(sender)
}

/// The phone a paired phone's daemon lane (`phone_lane.rs`) is served as, with its Full access on:
/// what the lane sends is that phone's, as what its own credential sends is
/// (`remote_guard::sending_device`), so a turn it started ends when the setting goes off or the
/// phone is removed (`Hub::hold_policies_again`, #76046). Its record's live id, read per request
/// (`Transport::lane_device`). Read for every request on such a lane, which the unix socket's
/// control (`control_of`) reads as Local: a Cloud mobile prompt on it too, named as the phone.
pub(in crate::server) fn lane_phone(conn: &Conn) -> Option<String> {
    match &conn.transport {
        crate::server::Transport::PhoneLane {
            served: crate::pairing::PhoneLane::Phone { full_access: true, .. },
            ..
        } => conn.transport.lane_device(),
        _ => None,
    }
}

/// A method the person rule (`Hub::person_check`) still judges for the owner's phone as the app:
/// an answer to a permission or a group of them (an allow carries the person's proof or the
/// phone's signed approver decision), who may sign one, this Mac's approver key, and the folders
/// every remote connection may start chats in.
pub(in crate::server) fn identity_method(m: &str) -> bool {
    matches!(
        m,
        method::MUX_PERMISSION_RESPOND
            | method::MUX_PERMISSION_GROUP_RESPOND
            | method::MUX_APPROVERS_SET
            | method::MUX_APPROVERS
            | method::MUX_MAC_APPROVER_SET
            | method::MUX_WORKSPACE_ROOTS_SET
    )
}

impl Conn {
    /// [`is`] for this connection's own credential (`Conn::device`, from the handshake).
    pub(in crate::server) fn owner_phone_as_app(&self, hub: &Hub) -> bool {
        is(hub, self.origin, self.auth, self.device.as_deref())
    }

    /// Whether this connection counts as the person for `m` (`Hub::person_check`): it proved this
    /// launch's key, or it is the owner's phone as the app and `m` is no [`identity_method`].
    pub(in crate::server) fn person_for(&self, hub: &Hub, m: &str) -> bool {
        self.is_person() || (!identity_method(m) && self.owner_phone_as_app(hub))
    }

    /// Whether staged upload `m` (`file_put_begin` .. `_status`) takes the Web upload flow
    /// (`hub/file_uploads/web.rs`): from Web control, but for the owner's phone only in that
    /// flow's own shape; any other upload of the phone is staged as the app's is (T45, Aziz:
    /// "Everything should be allowed by default").
    pub(in crate::server) fn web_upload(&self, hub: &Hub, m: &str, params: &Value) -> bool {
        super::control_of(self.origin, self.auth, params) == crate::hub::Control::Web
            && (!self.owner_phone_as_app(hub)
                || crate::hub::file_uploads::web::request_shape(m, params))
    }

    /// Whether a mode pick on this connection is the person's own, which widens a narrower policy
    /// first (`Hub::person_widens_policy_for`): the person on this machine, or the owner's phone.
    pub(in crate::server) fn picks_as_person(&self, hub: &Hub) -> bool {
        (self.is_person() && !self.origin.web_class()) || self.owner_phone_as_app(hub)
    }

    /// The origin a rule keyed to the Mac app judges this connection as: the app's
    /// (`Origin::LocalApp`) for the owner's phone, else its own. The folder-trust gate
    /// (`trust_gate.rs`: auto-trust rules answer it as they answer the app), a trust answer's
    /// folder (`local_trust_folder`) and a watched chat's take-over (which ends its terminal) read it.
    pub(in crate::server) fn app_origin(&self, hub: &Hub) -> Origin {
        if self.owner_phone_as_app(hub) { Origin::LocalApp } else { self.origin }
    }
}

/// Arguments only the unix socket names, refused to every other connection but the owner's phone
/// as the app: a per-session env (`session_env.rs`), a chat's route (where its harness sends its
/// model traffic), `mcpServers` (a stdio server is a command a harness spawns), a spawn env in a
/// defaults or preset write, an export `dest` (a write anywhere) and an import from outside
/// acpmux's bundle directory (a read anywhere).
pub(super) async fn unix_only_arguments(m: &str, params: &Value) -> Result<(), RpcError> {
    if matches!(m, method::SESSION_NEW | method::SESSION_FORK)
        && crate::session_env::present(params.pointer("/_meta/acpmux"))
    {
        return Err(crate::session_env::origin_refused());
    }
    if m == method::SESSION_NEW
        && (params.pointer("/_meta/acpmux/route").is_some_and(|v| !v.is_null())
            || params.get("route").is_some_and(|v| !v.is_null()))
    {
        return Err(RpcError::new(
            -32602,
            "a session route is accepted only over the local unix socket",
        )
        .with_data(serde_json::json!({"reason": "route.origin_refused"})));
    }
    if super::non_empty(params.get("mcpServers"))
        || super::non_empty(params.pointer("/_meta/acpmux/mcpServers"))
    {
        return Err(super::refused("mcpServers"));
    }
    let set_env = params.get("set").and_then(|s| s.get("env")).is_some_and(|v| !v.is_null());
    if (m == method::MUX_DEFAULTS || m == method::MUX_PRESETS) && set_env {
        return Err(super::refused("a spawn env"));
    }
    if m == method::MUX_EXPORT && params.get("dest").is_some_and(|v| !v.is_null()) {
        return Err(super::refused("an export dest"));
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
            return Err(super::refused("an import from outside acpmux's bundle directory"));
        }
    }
    Ok(())
}

/// A prompt or wait forwarded to a peer, which waits on the peer's turn (`peer::waits_on_turn`):
/// dropped once its client leaves, as nobody reads its answer. One the owner's phone as the app
/// sent is also cancelled on the peer (`$/cancel_request`) once the phone's Full access goes off
/// or it is removed (`Pairing::app_ended`): the peer stops exactly that prompt, out of its queue
/// or its own turn, never another's (`server/prompt_cancel.rs`). A new credential the Mac app
/// issues the phone (each launch, each reconnect) is the same phone: it cancels nothing, and the
/// prompt runs on there to its end. The peer ends it by the phone's claim ([`claim`]) also once
/// nothing here waits on it (the phone hung up, this daemon restarted) (T45).
pub(in crate::server) async fn wait_on_turn(
    hub: &Hub,
    conn: &Conn,
    request: impl std::future::Future<Output = Result<Value, RpcError>>,
) -> Result<Value, RpcError> {
    use futures::FutureExt;
    let phone = conn.device.clone().filter(|_| conn.owner_phone_as_app(hub));
    let ended = phone.as_ref().map(|d| hub.pairing.app_ended(d));
    let stop = async move {
        match ended {
            Some(ended) => ended.await,
            None => std::future::pending().await,
        }
    };
    let request = crate::request_cancel::until_stopped(stop, request);
    tokio::pin!(request);
    tokio::select! {
        out = &mut request => out.unwrap_or_else(|| Err(crate::request_cancel::cancelled_error())),
        () = conn.closed() => {
            // Closed as the phone's access ended (`server/mod.rs`): the cancel goes out first.
            // Closed for a new credential: the phone's prompt runs on.
            if phone.is_some_and(|d| hub.pairing.app_ended(&d).now_or_never().is_some()) {
                let _ = request.await;
            }
            Err(RpcError::internal("the client closed the connection"))
        }
    }
}

/// `_meta.acpmux.appPhone` on a request this daemon forwards to a peer for the phone it serves as
/// the app (`{key, at}`, [`claim`]), and on its notice that the phone's Full access ended (the
/// key alone, [`notice`]).
pub(in crate::server) const APP_PHONE: &str = "appPhone";

/// Says on a request the phone served as the app forwards to a peer (`mark_forwarded` first,
/// which drops any client's own) that this phone sent it: its key (`Pairing::app_phone_key`, no
/// name) and this daemon's clock, read before the phone's setting, as `attest_owner_phone` reads
/// it. The peer keeps it on the run, and ends the run when this daemon tells it the phone's Full
/// access went off or the phone was removed, whether or not anything here still waits on it.
/// It gives the peer no rule: it serves the request as this daemon's own (`via: app`).
pub(in crate::server) fn claim(hub: &Hub, conn: &Conn, forwarded: &mut Value) {
    let at = crate::store::now_ms();
    let phone = conn.device.as_deref().filter(|_| conn.owner_phone_as_app(hub));
    let Some(name) = phone.and_then(|d| hub.pairing.phone_name(d)) else { return };
    let key = hub.pairing.app_phone_key(&name);
    crate::hub::merge_mux_meta(forwarded, serde_json::json!({APP_PHONE: {"key": key, "at": at}}));
}

/// The claim on a run here that the owner's peer daemon sent for the phone it serves as the app
/// ([`claim`]): `(key, at)`. Read only from a link that presented this daemon's peer token,
/// forwarding as itself or its app (`Control::Peer`), never for a Web client: that link already
/// controls every chat here, and the claim only ever ends the run (`Pairing::app_claims`).
pub(in crate::server) fn claimed(conn: &Conn, params: &Value) -> Option<(String, u64)> {
    let peer = conn.origin == Origin::Peer && conn.auth.peer_daemon();
    if !peer || super::control_of(conn.origin, conn.auth, params) != crate::hub::Control::Peer {
        return None;
    }
    let claim = params.pointer("/_meta/acpmux/appPhone")?;
    let key = claim.get("key")?.as_str().filter(|k| !k.is_empty() && k.len() <= 128)?;
    Some((key.to_owned(), claim.get("at")?.as_u64()?))
}

/// `_acpmux/owner_phone_changed {device, fullAccess, epoch, appPhone}`, which this daemon tells
/// its peers when its phone `device` had its Full access turned off (`full` false) or was removed
/// (None); `name`, its record name, for those two: each peer then ends the runs this daemon sent
/// it for that phone ([`end_claims`]). A new credential's notice names none.
pub(super) fn notice(hub: &Hub, device: &str, full: Option<bool>, name: Option<&str>) -> Value {
    let key = name.map(|n| hub.pairing.app_phone_key(n));
    serde_json::json!({"device": device, "fullAccess": full, "epoch": crate::store::now_ms(),
        APP_PHONE: key})
}

/// On `_acpmux/owner_phone_changed` from the owner's peer daemon: the runs it claimed here for
/// the phone the notice names ([`notice`]), sent at or before its change, end, unless the phone
/// has Full access still.
pub(super) fn end_claims(hub: &Hub, params: &Value, full: Option<bool>, epoch: u64) {
    let key = params.get(APP_PHONE).and_then(Value::as_str).filter(|_| full != Some(true));
    if let Some(key) = key {
        let ended = hub.pairing.app_claims.end(key, epoch);
        tracing::info!(ended, "the owner's peer daemon ended the runs its phone sent here");
    }
}

/// Each request by which the owner's own phone controls a chat D13 refuses every other remote
/// client (`Hub::local_claude_refusal`), logged once with the phone's device id, the method and
/// the chat, here where every remote request passes once (the hub checks it again at dispatch).
pub(super) fn log_own_phone_control(hub: &Hub, sender: Option<&str>, m: &str, params: &Value) {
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
    let Ok(s) = crate::server::session_key(params).and_then(|key| hub.resolve(key)) else {
        return;
    };
    let meta = s.meta();
    if hub.local_claude_refusal(&meta, None).is_some() {
        tracing::info!(device, method = m, session = %meta.id, harness = %meta.harness, "the owner's phone controls a chat started on this Mac");
    }
}

#[cfg(all(test, acpmux_tests_server))]
mod tests {
    use super::unix_only_arguments;
    use crate::rpc::method;
    use serde_json::json;

    #[tokio::test]
    async fn null_meta_route_does_not_mask_top_level_route() {
        for params in [
            json!({"route": "custom", "_meta": {"acpmux": {"route": null}}}),
            json!({"route": "custom"}),
            json!({"_meta": {"acpmux": {"route": "custom"}}}),
            json!({"route": null, "_meta": {"acpmux": {"route": "custom"}}}),
        ] {
            let Err(err) = unix_only_arguments(method::SESSION_NEW, &params).await else {
                panic!("expected route.origin_refused for {params}");
            };
            assert_eq!(err.code, -32602, "{params}: {err:?}");
            assert_eq!(
                err.data.as_ref().and_then(|d| d.get("reason")).and_then(|v| v.as_str()),
                Some("route.origin_refused"),
                "{params}: {err:?}"
            );
        }

        for params in [
            json!({}),
            json!({"route": null}),
            json!({"_meta": {"acpmux": {"route": null}}}),
            json!({"route": null, "_meta": {"acpmux": {"route": null}}}),
        ] {
            unix_only_arguments(method::SESSION_NEW, &params)
                .await
                .unwrap_or_else(|err| panic!("unexpected refusal for {params}: {err:?}"));
        }
    }
}
