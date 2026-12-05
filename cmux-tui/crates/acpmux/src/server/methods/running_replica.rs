//! `_acpmux/running_replica {action, ..}`: durable replicas of ordinary running chats
//! (`daemon/running_replica.rs`), a local maintenance operation. One file of the request
//! handler's methods (`methods/mod.rs`).
//!
//! Never forwarded to a peer or served to a remote WebSocket caller: recovery writes a new
//! chat identity and must use this machine's configured cloud key and store.

use crate::hub::Hub;
use crate::rpc::RpcError;
use crate::server::Conn;
use serde_json::Value;
use std::sync::Arc;

/// The method name.
pub(super) const METHOD: &str = crate::rpc::method::MUX_RUNNING_REPLICA;

pub(super) async fn handle(hub: &Arc<Hub>, conn: &Conn, params: &Value) -> Result<Value, RpcError> {
    if conn.origin.web_class() {
        return Err(RpcError::method_not_found(
            "_acpmux/running_replica (not served to a remote WebSocket connection or a peer)",
        ));
    }
    crate::daemon::running_replica::request(hub.clone(), params.clone())
        .await
        .map_err(|error| RpcError::internal(error.to_string()))
}
