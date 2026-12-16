//! `_acpmux/remote.circuit`: a `remote.pipe` this daemon does not hold.
//!
//! The pipe host asks for one after a break of a pipe it holds itself (`hub_carrier_pipe_host.rs`,
//! dial side): a plain stream to the far machine's held-pipe service, with the same params and
//! reply as `remote.pipe` (`rpc::method::MUX_REMOTE_PIPE`); the reply is the last line.

/// The unix socket's first line that turns the connection into an unheld circuit.
pub const METHOD: &str = "_acpmux/remote.circuit";
