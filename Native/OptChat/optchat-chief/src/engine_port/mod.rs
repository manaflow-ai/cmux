//! The Chief over the cmux engine (the agent server the app runs as a
//! sidecar): `EnginePort`, its `AgentPort` in place of acpmux.
//!
//! - `wire`: the engine's RPC wire (Effect RPC JSON over a WebSocket);
//! - `discovery`: where the Chief finds the engine and its token;
//! - `translate`: the engine's thread events as the acpmux event log the
//!   Chief folds;
//! - `port`: `EnginePort` itself.

pub mod discovery;
pub mod port;
pub mod translate;
pub mod wire;

use std::sync::mpsc::channel;

pub use discovery::Source;
pub use port::{EnginePort, harness_catalog_of};

/// The engine's providers as an `_acpmux/harnesses` answer, on a connection
/// of its own (the host reads it before its link runs, as `query_harnesses`).
pub fn query_catalog(source: &Source) -> Result<serde_json::Value, String> {
    let endpoint = source.read()?;
    let (closed_tx, _closed_rx) = channel();
    let conn = wire::Connection::open(&endpoint, closed_tx)?;
    let config = conn.call("server.getConfig", serde_json::json!({}));
    conn.close();
    let providers = config?["providers"]
        .as_array()
        .cloned()
        .unwrap_or_default();
    Ok(harness_catalog_of(&providers))
}
