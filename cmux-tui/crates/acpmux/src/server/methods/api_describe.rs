//! `api.describe`: describe the versioned registry or one method.

use crate::rpc::RpcError;
use crate::server::Conn;
use serde_json::Value;
use std::sync::Arc;

pub(super) const METHOD: &str = crate::api::API_DESCRIBE;

pub(super) async fn handle(
    _hub: &Arc<crate::hub::Hub>,
    _conn: &Conn,
    params: &Value,
) -> Result<Value, RpcError> {
    crate::api::dispatch(METHOD, params)
}
