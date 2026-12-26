//! What a start this daemon forwards to another machine says about who asked for it.

use super::*;
use crate::server::remote_guard;

/// Whether a start on `conn` is the person's own here, which carries the person's start level to
/// another machine (`hub/full_access_children.rs`): the unix socket or the app, by the proof
/// the connection presented, and not held to the Web's rules (`remote_guard::control_of`).
/// A proven caller session is told apart by `Hub::forward_start_policy` itself.
pub(in crate::server) fn person_start(conn: &Conn, params: &Value) -> bool {
    matches!(conn.auth, ConnAuth::LocalSocket | ConnAuth::LocalApp)
        && remote_guard::control_of(conn.origin, conn.auth, params) == crate::hub::Control::Local
}

/// `_meta.acpmux` for a start this daemon forwards to a peer: who creates it, as this daemon
/// decides it (`hub/created_by.rs`); the peer takes it from this link only.
pub(super) fn created_by_stamp(hub: &Hub, conn: &Conn, params: &Value) -> Value {
    let by = hub.creator_of(crate::hub::created_by::Creator {
        person: person_asks(conn),
        caller: conn.caller(),
        control: remote_guard::proven_control(conn.origin, conn.auth),
        meta: mux_meta(params),
        workspace: crate::session_env::workspace_id(mux_meta(params), &Default::default())
            .ok()
            .flatten(),
    });
    json!({crate::hub::created_by::FIELD: serde_json::to_value(by).unwrap_or_default()})
}
