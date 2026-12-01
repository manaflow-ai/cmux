//! cmux Computer Use for agents: the MCP bridge a terminal agent's `cmux` server folds in
//! ([`mcp`], `cmux computer-use mcp`) and the one worker client the bridge and the
//! `cmux computer-use` CLI share ([`client`]). The tool catalog, policy and engine live in
//! `cmux-computer-use`; the worker runs under the cmux daemon, never in this process. Moved here
//! from the retired acpmux crate. A call for another machine goes over `cmux link` to a paired
//! machine ([`relay`]).

pub(crate) mod awake;
pub(crate) mod client;
pub(crate) mod daemon_skew;
pub(crate) mod daemon_socket;
pub(crate) mod locked;
pub(crate) mod mcp;
pub(crate) mod relay;

/// The tool catalog (names, schemas, the server name and its instructions), for the `cmux`
/// server that folds this one (`cmux mcp serve`).
#[cfg(test)]
pub(crate) use cmux_computer_use::ToolOutput;
pub(crate) use cmux_computer_use::engine::OUTLINE_META;
pub(crate) use cmux_computer_use::tools;
