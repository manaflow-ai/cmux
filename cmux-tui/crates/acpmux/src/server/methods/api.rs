//! Versioned API registry discovery methods served by the acpmux daemon.

use crate::rpc::RpcError;
use crate::server::Conn;
use serde_json::Value;
use std::sync::Arc;

/// The method name shared by this module's generated dispatch entry.
pub(super) const METHOD: &str = crate::api::API_LIST;

/// Dispatch all `api.*` discovery operations registered in the protocol IR.
pub(super) async fn handle(
    _hub: &Arc<crate::hub::Hub>,
    _conn: &Conn,
    params: &Value,
) -> Result<Value, RpcError> {
    crate::api::dispatch(METHOD, params)
}
