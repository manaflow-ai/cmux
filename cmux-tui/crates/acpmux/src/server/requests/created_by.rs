//! Who creates a session, as this daemon decides it from what a connection proved
//! (`hub/created_by.rs`): the stamp a forwarded start carries to its peer, and the launcher a
//! local create that no session proved came from (RFD 0220 B6).

use super::*;

/// `_meta.acpmux` for a start this daemon forwards to a peer: who creates it, as this daemon
/// decides it (`hub/created_by.rs`); the peer takes it from this link only.
pub(super) async fn created_by_stamp(hub: &Hub, conn: &Conn, params: &Value) -> Value {
    let launch = creator_launch(conn).await;
    let by = hub.creator_of(crate::hub::created_by::Creator {
        person: person_asks(conn),
        caller: conn.caller(),
        control: super::super::remote_guard::proven_control(conn.origin, conn.auth),
        meta: mux_meta(params),
        workspace: crate::session_env::workspace_id(mux_meta(params), &Default::default())
            .ok()
            .flatten(),
        launch,
    });
    json!({crate::hub::created_by::FIELD: serde_json::to_value(by).unwrap_or_default()})
}

/// Who launched a create on `conn` no session proved (`sender_program::launch`): read from its
/// unix socket peer's process chain only for a local connection that proved no caller and is not
/// the person; nothing for any other (`hub/created_by.rs`).
pub(super) async fn creator_launch(conn: &Conn) -> crate::sender_program::Launch {
    let pid = match conn.socket_peer {
        crate::sender_harness::SocketPeer::Pid(pid)
            if conn.origin == Origin::Local && conn.caller().is_none() && !person_asks(conn) =>
        {
            Some(pid)
        }
        _ => None,
    };
    crate::sender_program::launch_of(pid).await
}

/// `session/new`'s ask: [`ask`] with what placement decided and who launched it (this daemon's
/// own `CreatedBy`, a proven peer's stamp for a forwarded one), for the router's workaround
/// ledger (`router_ledger.rs`, RFD 0220 B6).
pub(super) fn routed_ask<'a>(
    hub: &Hub,
    conn: &'a Conn,
    params: &Value,
    who: &'a str,
    launch: &crate::sender_program::Launch,
) -> crate::hub::admission::Ask<'a> {
    let meta = mux_meta(params);
    let by = hub.creator_of(crate::hub::created_by::Creator {
        person: person_asks(conn),
        caller: conn.caller(),
        control: super::super::remote_guard::proven_control(conn.origin, conn.auth),
        meta,
        workspace: None,
        launch: launch.clone(),
    });
    crate::hub::admission::Ask {
        route: Some(crate::router_ledger::route_of(meta, conn.origin == Origin::Peer)),
        route_why: crate::router_ledger::why_of(meta),
        created_by: serde_json::to_value(by).ok(),
        ..ask(conn, params, who)
    }
}

/// A connection's origin as the ledger names it.
pub(super) fn origin_label(origin: Origin) -> &'static str {
    match origin {
        Origin::Local => "local",
        Origin::Web => "web",
        Origin::LocalApp => "app",
        Origin::Peer => "peer",
    }
}
