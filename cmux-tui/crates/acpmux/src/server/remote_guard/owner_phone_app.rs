//! The owner's phone as the Mac app (T45; Aziz: "remove every single thing that blocks the phone
//! from doing something on the mac"). The phone the person paired with this Mac, on its own
//! credential, with its Full-access setting on (the default for a phone), is held to what the Mac
//! app (`Origin::LocalApp`) is held to, not to the Web's rules: `Hub::owner_phone_as_app`, read
//! from the pairing store on every request. The remote guard skips for it every Web rule of its
//! module docs, `web_only`, `web_starts_asking` and the arguments only the unix socket names
//! ([`unix_only_arguments`]); a chat it starts is this machine's own, not a remote chain
//! (`requests/session_new.rs`); its mode and policy picks are the person's (`hub/person.rs` sees
//! it as the person, `Hub::person_widens_policy_for`); its turns and answers are judged as the
//! app's (`Hub::held_to_web`).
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

/// Whether a request from `origin` and `auth`, sent by `sender` (`sending_device`), comes from the
/// owner's phone as the Mac app: a Web connection that presented a phone's own credential
/// (`ConnAuth::Device`; never the dashboard token, a browser, a read-only or client machine).
pub(in crate::server) fn is(
    hub: &Hub,
    origin: Origin,
    auth: ConnAuth,
    sender: Option<&str>,
) -> bool {
    origin == Origin::Web && auth == ConnAuth::Device && hub.owner_phone_as_app(sender)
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
