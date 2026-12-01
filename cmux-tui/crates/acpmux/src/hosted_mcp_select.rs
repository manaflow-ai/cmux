//! Which of cmux's hosted MCP tools one chat gets: the composer's Cloud options pick MCP servers
//! per chat (webviews `cloudOptions/McpSection.tsx`), and the choice reaches the chat as the
//! session env [`SESSION_SERVERS_ENV`], a comma-separated list of tokens:
//!
//! - [`BUILTIN`] keeps cmux's own tools (GitHub through the cmux connectors, the hub's tools):
//!   every tool the platform lists with no server annotation.
//! - Any other token is one of the person's added MCP servers (cmux platform `/v1/mcp-servers`),
//!   by its id or its name. The platform annotates each added server's tool in `tools/list` with
//!   `_meta["cmux/mcpServer"] = {id, name}`; a tool with no annotation but the listing's
//!   `[name: ...]` description prefix (a platform from before the annotation) is matched by name.
//!
//! Unset keeps every tool, as before. Set to an empty value, or to tokens that keep nothing,
//! the session gets no `cmux-hosted` server at all (`agent_tools.rs` `scoped`). A call to a tool
//! the filtered list left out is refused here, so the choice holds for an agent that guesses names.
//! It narrows what the chat is offered; it is not a security boundary (the agent can reach the
//! platform itself), so it fails open only where the platform says nothing at all.

use std::collections::HashSet;

use serde_json::Value;

/// The session env key holding the chat's chosen hosted MCP servers.
pub const SESSION_SERVERS_ENV: &str = "CMUX_HOSTED_MCP_SERVERS";
/// The token for cmux's own hosted tools.
pub const BUILTIN: &str = "cmux-hosted";
/// The `_meta` key the platform puts on an added server's tool.
pub const SERVER_META: &str = "cmux/mcpServer";

/// One chat's choice of hosted MCP servers.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Selection {
    pub builtin: bool,
    /// Added servers by id or name.
    pub servers: HashSet<String>,
}

impl Selection {
    /// The choice in [`SESSION_SERVERS_ENV`]'s value; `None` (keep everything) when unset.
    pub fn parse(value: Option<&str>) -> Option<Self> {
        let value = value?;
        let mut servers: HashSet<String> =
            value.split(',').map(str::trim).filter(|t| !t.is_empty()).map(str::to_owned).collect();
        let builtin = servers.remove(BUILTIN);
        Some(Self { builtin, servers })
    }

    /// Whether the session should get the `cmux-hosted` server at all.
    pub fn keeps_any(&self) -> bool {
        self.builtin || !self.servers.is_empty()
    }

    /// Whether `tool` (one entry of a `tools/list` answer) is kept.
    pub fn keeps(&self, tool: &Value) -> bool {
        match server_of(tool) {
            Some(Server { id, name }) => {
                id.is_some_and(|id| self.servers.contains(id))
                    || name.is_some_and(|name| self.servers.contains(name))
            }
            None => self.builtin,
        }
    }

    /// Drops the tools this choice leaves out of a `tools/list` reply (the JSON-RPC message),
    /// and answers the names that stay.
    pub fn filter_reply(&self, reply: &mut Value) -> HashSet<String> {
        let mut kept = HashSet::new();
        if let Some(tools) = reply.pointer_mut("/result/tools").and_then(Value::as_array_mut) {
            tools.retain(|tool| self.keeps(tool));
            kept.extend(tools.iter().filter_map(|t| t["name"].as_str().map(str::to_owned)));
        }
        kept
    }
}

struct Server<'a> {
    id: Option<&'a str>,
    name: Option<&'a str>,
}

/// The added server a listed tool belongs to, or `None` for one of cmux's own tools.
fn server_of(tool: &Value) -> Option<Server<'_>> {
    if let Some(meta) = tool.pointer("/_meta").and_then(|m| m.get(SERVER_META)) {
        return Some(Server { id: meta["id"].as_str(), name: meta["name"].as_str() });
    }
    // The platform's listing names an added server first: `[name: your MCP server at host] ...`.
    let description = tool["description"].as_str()?;
    let rest = description.strip_prefix('[')?;
    let (name, after) = rest.split_once(": ")?;
    let valid = !name.is_empty()
        && name
            .chars()
            .all(|c| c.is_ascii_lowercase() || c.is_ascii_digit() || c == '-' || c == '_');
    let ours =
        after.starts_with("your MCP server at ") || after.starts_with("your team's MCP server at ");
    (valid && ours).then_some(Server { id: None, name: Some(name) })
}

#[cfg(all(test, acpmux_tests_rest))]
#[path = "hosted_mcp_select_tests.rs"]
mod tests;
