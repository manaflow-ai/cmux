//! Owner-forwarded peer inspection for `_acpmux/accounts`, `_acpmux/account/usage`, and
//! `_acpmux/account/readiness`.
//!
//! Security invariants (strictly fail-closed):
//! - Only the owner's own local unix socket, local app, or owner-authenticated peer daemon
//!   (`vm_boundary::owner`, non-agent via `routes::peer_switch_allowed`) may forward or serve
//!   peer account inspection. Web guests, paired devices, non-owner teammates/peers, and
//!   autonomous agent sessions are always refused (`account.origin_refused`).
//! - Transitive forwarding is refused: an `Origin::Peer` connection may never pass a `peer`
//!   selector (`peer.forward_refused`).
//! - `claudeCredentials` is strictly refused over peer links (both before forwarding when `peer`
//!   is set and on the receiving side when `Origin::Peer`), and `keychainService` is stripped from
//!   peer account responses so no credentials or local keychain handles ever cross the wire.
//! - `_acpmux/accounts` and `_acpmux/account/usage` are forwarded only on a pinned link epoch of a
//!   peer that advertised [`FEATURE`] (`peerAccounts`) in `initialize._meta.acpmux.features`.

use std::sync::Arc;

use serde_json::{Value, json};

use crate::hub::Hub;
use crate::rpc::{RpcError, method};
use crate::server::{Conn, Origin};

/// Peer-link feature (`_meta.acpmux.features`, `peer::PEER_FEATURES`): this daemon accepts
/// owner-forwarded `_acpmux/accounts` and `_acpmux/account/usage` (without `claudeCredentials`)
/// over a peer link.
pub const FEATURE: &str = "peerAccounts";

/// Whether `m` with `params` carries a top-level `peer` selector (refused on `Origin::Peer` by
/// `peer_forward::refuse_peer_selector` to prevent transitive peer hopping).
pub(crate) fn selects_peer(m: &str, params: &Value) -> bool {
    matches!(m, method::MUX_ACCOUNTS | method::MUX_ACCOUNT_USAGE | method::MUX_ACCOUNT_READINESS)
        && params.get("peer").is_some()
}

/// Whether `conn` may forward or receive peer account inspection calls: strictly
/// `vm_boundary::owner` and non-agent (`routes::peer_switch_allowed`).
pub(crate) fn peer_allowed(conn: &Conn, params: &Value) -> bool {
    crate::server::routes::peer_switch_allowed(conn, params)
}

pub(crate) fn origin_refused() -> RpcError {
    RpcError::invalid_params(
        "accounts and usage are read only from the local app, the unix socket, or the owner's own peer daemon, never from a Web guest, paired device, non-owner peer, or agent",
    )
    .with_data(json!({"reason": "account.origin_refused"}))
}

pub(crate) fn credentials_refused() -> RpcError {
    RpcError::invalid_params("claudeCredentials cannot be sent over a peer link")
        .with_data(json!({"reason": "account.credentials_refused"}))
}

pub(crate) fn peer_unsupported(peer: &crate::peer::Peer) -> RpcError {
    let build = peer.remote_build().unwrap_or_else(|| "unknown".into());
    RpcError::invalid_params(format!(
        "peer {} runs acpmux build {build}, which does not support peer account inspection ({FEATURE}); run `acpmux machine update {}`",
        peer.name, peer.name
    ))
    .with_data(json!({"reason": "peer.accounts_unsupported", "peer": peer.name}))
}

/// Parse the optional `peer` selector. Returns `Ok(None)` when absent, `Err` when present and not
/// a nonempty string.
pub(crate) fn requested_peer<'a>(params: &'a Value) -> Result<Option<&'a str>, RpcError> {
    let Some(value) = params.get("peer") else { return Ok(None) };
    let name = value
        .as_str()
        .filter(|name| !name.is_empty())
        .ok_or_else(|| RpcError::invalid_params("peer must be a nonempty peer name"))?;
    Ok(Some(name))
}

/// Remove local-machine keychain metadata from account rows returned over or from a peer link.
pub(crate) fn strip_peer_sensitive(reply: &mut Value) {
    if let Some(accounts) = reply.get_mut("accounts").and_then(Value::as_array_mut) {
        for account in accounts {
            if let Some(obj) = account.as_object_mut() {
                obj.remove("keychainService");
            }
        }
    }
}

/// Forward `_acpmux/accounts`, `_acpmux/account/usage`, or `_acpmux/account/readiness` to the
/// explicitly requested `peer` after enforcing owner verification, no transitive hopping, no
/// `claudeCredentials`, and (when `require_feature` is true) the peer's `peerAccounts` feature
/// on a pinned link epoch.
pub(crate) async fn forward(
    hub: &Arc<Hub>,
    conn: &Conn,
    m: &str,
    params: &Value,
    require_feature: bool,
) -> Result<Value, RpcError> {
    if conn.origin == Origin::Peer {
        return Err(RpcError::invalid_params("a peer cannot select another peer on this daemon")
            .with_data(json!({"reason": "peer.forward_refused"})));
    }
    if !peer_allowed(conn, params) {
        return Err(origin_refused());
    }
    if m == method::MUX_ACCOUNT_USAGE && params.get("claudeCredentials").is_some() {
        return Err(credentials_refused());
    }
    if m == method::MUX_ACCOUNT_READINESS && params.get("sessionId").is_some() {
        return Err(RpcError::invalid_params("name a peer or a sessionId, not both"));
    }
    let name = requested_peer(params)?
        .ok_or_else(|| RpcError::invalid_params("peer must be a nonempty peer name"))?;
    let peer =
        hub.peer_by_name(name).ok_or_else(|| RpcError::not_found(format!("no peer {name:?}")))?;
    peer.note_use();
    if peer.idle_parked() {
        crate::server::peer_forward::await_link(
            &peer,
            crate::server::peer_demand_wait::IDLE_DIAL_WAIT,
        )
        .await;
    } else if !peer.ready() {
        peer.await_reconnect().await?;
    }
    if !peer.ready() {
        return Err(peer.unreachable_error());
    }
    let link = if require_feature {
        match peer.lists_on(FEATURE) {
            Some(epoch) => epoch,
            None => {
                if !peer.ready() {
                    return Err(peer.unreachable_error());
                }
                return Err(peer_unsupported(&peer));
            }
        }
    } else {
        let epoch = peer.link_epoch();
        if !peer.ready() {
            return Err(peer.unreachable_error());
        }
        epoch
    };

    let mut forwarded = if params.is_null() { json!({}) } else { params.clone() };
    if let Some(obj) = forwarded.as_object_mut() {
        obj.remove("peer");
        obj.remove("claudeCredentials");
    }
    crate::server::remote_guard::mark_forwarded(conn.origin, conn.auth, params, &mut forwarded);
    crate::server::remote_guard::attest_person(
        &mut forwarded,
        crate::server::requests::person_admitted(conn, params),
    );
    let mut reply = peer.request_on(m, forwarded, Some(link)).await?;
    if m == method::MUX_ACCOUNTS {
        strip_peer_sensitive(&mut reply);
    }
    if let Some(obj) = reply.as_object_mut() {
        obj.insert("peer".into(), Value::String(peer.name.clone()));
    }
    Ok(reply)
}

#[cfg(all(test, acpmux_tests_server))]
mod tests {
    use super::*;
    use crate::server::ConnAuth;

    #[test]
    fn selects_peer_matches_only_read_only_account_methods_with_peer_key() {
        let with_peer = json!({"peer": "leo-home"});
        let without_peer = json!({});
        for m in [method::MUX_ACCOUNTS, method::MUX_ACCOUNT_USAGE, method::MUX_ACCOUNT_READINESS] {
            assert!(selects_peer(m, &with_peer), "{m}");
            assert!(!selects_peer(m, &without_peer), "{m}");
        }
        assert!(!selects_peer(method::MUX_ACCOUNT_SET, &with_peer));
    }

    #[test]
    fn requested_peer_rejects_empty_and_non_strings() {
        assert_eq!(requested_peer(&json!({})).unwrap(), None);
        assert_eq!(requested_peer(&json!({"peer": "leo-home"})).unwrap(), Some("leo-home"));
        assert!(requested_peer(&json!({"peer": ""})).is_err());
        assert!(requested_peer(&json!({"peer": null})).is_err());
        assert!(requested_peer(&json!({"peer": 42})).is_err());
    }

    #[test]
    fn strip_peer_sensitive_removes_keychain_service_from_every_account() {
        let mut reply = json!({
            "accounts": [
                {"id": "claude-login", "family": "claude", "signedIn": true, "keychainService": "Claude Code-credentials"},
                {"id": "codex-login", "family": "codex", "signedIn": true, "keychainService": null},
            ]
        });
        strip_peer_sensitive(&mut reply);
        for row in reply["accounts"].as_array().unwrap() {
            assert!(row.get("keychainService").is_none(), "{row}");
            assert_eq!(row["signedIn"], true);
        }
    }

    #[test]
    fn owner_boundary_allows_only_owner_auths_and_rejects_carrier_team_and_devices() {
        let check = |origin: Origin, auth: ConnAuth, params: &Value| {
            let control = crate::server::remote_guard::control_of(origin, auth, params);
            crate::hub::vm_boundary::owner(auth, control, params)
        };
        let empty = json!({});
        let via_web = json!({"_meta": {"acpmux": {"via": "web"}}});
        let via_device = json!({"_meta": {"acpmux": {"via": "device"}}});

        assert!(check(Origin::Local, ConnAuth::LocalSocket, &empty));
        assert!(check(Origin::LocalApp, ConnAuth::LocalApp, &empty));
        assert!(check(Origin::Peer, ConnAuth::PeerToken, &empty));
        assert!(check(Origin::Peer, ConnAuth::CarrierOwner, &empty));

        assert!(!check(Origin::Peer, ConnAuth::CarrierOwner, &via_web));
        assert!(!check(Origin::Peer, ConnAuth::CarrierOwner, &via_device));
        assert!(!check(Origin::Peer, ConnAuth::CarrierTeam, &empty));
        assert!(!check(Origin::Web, ConnAuth::CarrierTeam, &empty));
        assert!(!check(Origin::Peer, ConnAuth::MeshControl, &empty));
        assert!(!check(Origin::LocalApp, ConnAuth::Device, &empty));
        assert!(!check(Origin::Web, ConnAuth::Device, &empty));
        assert!(!check(Origin::Web, ConnAuth::ReadOnlyDevice, &empty));
        assert!(!check(Origin::Web, ConnAuth::BrowserApp, &empty));
        assert!(!check(Origin::Web, ConnAuth::WebDevice, &empty));
        assert!(!check(Origin::Web, ConnAuth::ListenerToken, &empty));
    }
}
