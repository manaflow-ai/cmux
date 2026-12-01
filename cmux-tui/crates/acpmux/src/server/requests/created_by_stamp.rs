//! Who creates a start this daemon forwards to a peer (`hub/created_by.rs`), and the local
//! CLI's launcher it reads for that stamp and for the workaround ledger.

use super::*;

/// The local CLI's process chain (`sender_program::launcher`): which program launched a create
/// and whether from an ssh login; None for a connection with no unix peer pid.
pub(super) async fn launcher_of(conn: &Conn) -> Option<crate::sender_program::Launcher> {
    match conn.socket_peer {
        crate::sender_harness::SocketPeer::Pid(pid)
            if conn.origin == crate::server::Origin::Local =>
        {
            Some(crate::sender_program::launcher(pid).await)
        }
        _ => None,
    }
}

/// `_meta.acpmux` for a start this daemon forwards to a peer: who creates it, as this daemon
/// decides it (`hub/created_by.rs`); the peer takes it from this link only.
pub(super) async fn created_by_stamp(hub: &Hub, conn: &Conn, params: &Value) -> Value {
    let launcher = launcher_of(conn).await;
    let by = hub.creator_of(crate::hub::created_by::Creator {
        person: person_asks(conn),
        caller: conn.caller(),
        control: crate::server::remote_guard::proven_control(conn.origin, conn.auth),
        meta: mux_meta(params),
        workspace: crate::session_env::workspace_id(mux_meta(params), &Default::default())
            .ok()
            .flatten(),
        launcher,
    });
    json!({crate::hub::created_by::FIELD: serde_json::to_value(by).unwrap_or_default()})
}
