//! `acpmux tools-mcp` (`tools_mcp.rs`): every acpmux server the env names, in one process.

use anyhow::{Result, anyhow};

/// Runs every server of [`SERVERS`](acpmux::tools_mcp::SERVERS) whose session this process's env names, over one daemon
/// connection.
pub async fn run() -> Result<()> {
    let servers = acpmux::tools_mcp::servers(&Default::default());
    if servers.is_empty() {
        return Err(anyhow!("tools-mcp: the env names no session for any server"));
    }
    acpmux::tools_mcp::serve(servers).await
}
