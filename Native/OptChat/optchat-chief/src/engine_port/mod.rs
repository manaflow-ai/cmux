//! The Chief over the cmux engine (the agent server the app runs as a
//! sidecar).
//!
//! - `wire`: the engine's RPC wire (Effect RPC JSON over a WebSocket);
//! - `discovery`: where the Chief finds the engine and its token.

pub mod discovery;
pub mod wire;
