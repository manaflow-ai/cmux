//! The two runs only the person starts, split out of `requests.rs` (it is over the 100,000-byte
//! line, `scripts/ci/check_huge_files.py`). Each is an allowlisted `cmux` argv with no shell, and
//! is never offered to a read-only connection. Only the person runs one: a connection that proved
//! it is the person, or this host's app pane, whose host admits it only with the person's gesture
//! ticket (`gesture_rules`, policy.json). An agent, a peer or a remote writable client never
//! starts a build here.

use super::person_asks;
use crate::rpc::RpcError;
use crate::server::Conn;
use serde_json::Value;

/// The person's own click on a wrap-up card (`customize_run.rs`): `cmux customize`.
pub(super) async fn customize(conn: &Conn, params: &Value) -> Result<Value, RpcError> {
    if !person_asks(conn) {
        return Err(conn.person_only("running cmux customize"));
    }
    crate::customize_run::run(params).await.map_err(RpcError::invalid_params)
}

/// The composer's `/try` and the palette's Try actions (`app_try_run.rs`): `cmux try`. The host
/// admits it with the person's gesture ticket (a click, or Enter on the typed command).
pub(super) async fn app_try(conn: &Conn, params: &Value) -> Result<Value, RpcError> {
    if !person_asks(conn) {
        return Err(conn.person_only("running cmux try"));
    }
    crate::app_try_run::run(params).await.map_err(RpcError::invalid_params)
}
