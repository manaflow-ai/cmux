//! How long each MCP server took to answer a harness's `initialize` and `tools/list` through
//! the daemon's gateway (`mcp_gateway.rs`): one `mcp_listed` record a server a chat start.
//! Claude Code's `system/init` waits for every server's list, so on a Cloud guest the slowest
//! one is the chat's wait between its agent's first line and its init (the journey's "first
//! turn split" names it, `scripts/cmux-next/cloud-journey.ts`).
use super::super::Hub;
use serde_json::Value;

impl Hub {
    /// Logs `msg` ({server, method, ms, from, ok}) on chat `id`, if this hub holds it.
    pub(crate) fn note_mcp_listed(&self, id: &str, msg: Value) {
        let session = self.sessions.lock().unwrap_or_else(|e| e.into_inner()).get(id).cloned();
        if let Some(session) = session {
            self.append(&session, "mux", "mcp_listed", msg);
        }
    }
}
