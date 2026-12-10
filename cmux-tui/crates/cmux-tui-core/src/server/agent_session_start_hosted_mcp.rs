//! Per-chat hosted MCP server selection (`agent-session-start` `hosted_mcp_servers`):
//! narrows `cmux-hosted` on the caller's own Cloud VM via acpmux's `_meta.acpmux.env`.

use serde_json::{Value, json};

/// `hosted_mcp_servers` on `agent-session-start`: the hosted MCP servers (acpmux `cmux-hosted`) the person picked for
/// the chat in the composer's Cloud options, applied only on the caller's own Cloud VM and only as a narrowing
/// ([`hosted_mcp_env`]). Absent: every server, as before; empty: none.
pub(in crate::server) const HOSTED_MCP_CAPABILITY: &str = "agent-session-start-hosted-mcp-v1";

/// The session env key acpmux narrows `cmux-hosted` by (acpmux `hosted_mcp_select.rs` `SESSION_SERVERS_ENV`).
const HOSTED_MCP_ENV: &str = "CMUX_HOSTED_MCP_SERVERS";
/// Most hosted MCP servers one start may name (the app's `AgentPaneCloudStartOptions.mcpServerLimit`).
const MAX_HOSTED_MCP_SERVERS: usize = 64;

/// One `hosted_mcp_servers` entry: `cmux-hosted` or a platform id, 1 to 128 of `[A-Za-z0-9_.-]`.
fn valid_hosted_mcp_id(id: &str) -> bool {
    (1..=128).contains(&id.len())
        && id.bytes().all(|b| b.is_ascii_alphanumeric() || b"_.-".contains(&b))
}

/// Whether `hosted_mcp_servers` is within bounds and names only valid server ids.
pub(super) fn valid(servers: Option<&[String]>) -> bool {
    servers.is_none_or(|servers| {
        servers.len() <= MAX_HOSTED_MCP_SERVERS && servers.iter().all(|id| valid_hosted_mcp_id(id))
    })
}

/// The `session/new` env (`_meta.acpmux.env`) that narrows the chat's hosted MCP servers to `servers`: only on the
/// caller's own Cloud VM and never a phone's start; elsewhere the pick is ignored and the chat keeps every server. It
/// only narrows: acpmux's hosted bridge lists what the platform answers for the machine's own sign-in, so naming a
/// server the account does not have keeps nothing of it.
pub(in crate::server) fn hosted_mcp_env(
    servers: Option<&[String]>,
    owner_cloud: bool,
    phone: bool,
) -> Option<Value> {
    let servers = servers.filter(|_| owner_cloud && !phone)?;
    Some(json!({ HOSTED_MCP_ENV: servers.join(",") }))
}
