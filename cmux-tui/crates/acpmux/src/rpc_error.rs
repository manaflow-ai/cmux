//! `RpcError` constructors split out of `rpc.rs`.

use serde_json::Value;

use super::{NO_PEER, RpcError};

impl RpcError {
    pub fn new(code: i64, message: impl Into<String>) -> Self {
        Self { code, message: message.into(), data: None }
    }
    pub fn with_data(mut self, data: Value) -> Self {
        self.data = Some(data);
        self
    }
    pub fn invalid_params(message: impl Into<String>) -> Self {
        Self::new(-32602, message)
    }
    pub fn method_not_found(method: &str) -> Self {
        Self::new(-32601, format!("Method not found: {method}"))
    }
    pub fn internal(message: impl Into<String>) -> Self {
        Self::new(-32603, message)
    }
    pub fn not_found(message: impl Into<String>) -> Self {
        Self::new(-32002, message)
    }
    /// A request for a machine `name` that names no peer of this daemon. `data.reason` is
    /// [`NO_PEER`] and `data.peer` the name, so a client tells it from a peer that is only down
    /// (`cli/new_relay.rs`).
    pub fn no_peer(name: &str) -> Self {
        Self::not_found(format!("no peer {name:?}"))
            .with_data(serde_json::json!({"reason": NO_PEER, "peer": name}))
    }
    /// A request whose handler waited on an agent past its deadline
    /// (cx-m5up). `data.reason` is `deadline_exceeded`, `data.wait` names
    /// the wait, and the request may be retried.
    pub fn deadline_exceeded(wait: &str, timeout: std::time::Duration) -> Self {
        Self::new(-32000, format!("{wait} did not finish within {timeout:?}")).with_data(
            serde_json::json!({
                "reason": "deadline_exceeded",
                "wait": wait,
                "timeoutMs": u64::try_from(timeout.as_millis()).unwrap_or(u64::MAX),
                "retryable": true,
            }),
        )
    }
}
