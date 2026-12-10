//! Hot paths the instruction-count bench (`benches/icount.rs`) runs under Callgrind. Not an
//! API: it reaches crate-private code so the bench measures what the daemon runs.

use std::collections::HashMap;
use std::sync::Arc;

/// One MCP connect to a chat's own tool servers, as the gateway answers it (`post_tools` in
/// `mcp_gateway.rs`): the servers made in the chat's tool env (`Chat::tools` on a chat's first
/// request), then for each server its `initialize` and `tools/list` request parsed, pointed at
/// the server, answered and serialized. Returns the answer bytes, so nothing is optimized out.
pub fn mcp_connect() -> usize {
    let session = "icount-session".to_owned();
    let env: HashMap<String, String> = [
        crate::acpmux_mcp_names::SESSION_ENV,
        crate::secret_mcp::SESSION_ENV,
        crate::offer_mcp::SESSION_ENV,
    ]
    .into_iter()
    .map(|key| (key.to_owned(), session.clone()))
    .collect();
    let daemon = Arc::new(crate::tools_mcp::Daemon::at("/nonexistent/icount.sock".into()));
    let servers = crate::tool_env::sync_scope(env, || crate::tools_mcp::servers(&daemon));
    let mut bytes = 0;
    for served in servers.iter() {
        for request in [INITIALIZE, TOOLS_LIST] {
            let Ok(mut message) = serde_json::from_slice::<serde_json::Value>(request) else {
                continue;
            };
            crate::mcp_gateway::for_server(&mut message, served.name);
            if let crate::tools_mcp::Answer::Now(answer) =
                crate::tools_mcp::answer(&servers, &message)
            {
                bytes += answer.to_string().len();
            }
        }
    }
    bytes
}

/// A hub of `n` live idle chats as a daemon holds them after a restart, in a git checkout (this
/// crate's own dir), for [`SessionList::list`]. Its runtime is entered while it lives, so the
/// hub's own tasks have one; setup is outside the measured run.
pub struct SessionList {
    hub: Arc<crate::hub::Hub>,
    _guard: tokio::runtime::EnterGuard<'static>,
}

impl SessionList {
    pub fn new(n: usize) -> Result<Self, String> {
        let runtime: &'static tokio::runtime::Runtime = Box::leak(Box::new(
            tokio::runtime::Builder::new_current_thread()
                .enable_all()
                .build()
                .map_err(|e| format!("icount runtime: {e}"))?,
        ));
        let guard = runtime.enter();
        let store = crate::store::MemoryStore::default();
        for i in 0..n {
            let meta = serde_json::from_value(serde_json::json!({
                "schema": crate::store::META_SCHEMA, "id": format!("icount-{i:03}"),
                "name": format!("icount-{i:03}"), "harness": "claude", "family": "claude",
                "agentSessionId": format!("chat-{i:03}"), "cwd": env!("CARGO_MANIFEST_DIR"),
                "status": "idle", "createdAt": 1, "updatedAt": i + 1,
                "preview": "A short reply the agent wrote at the end of its last turn",
            }))
            .map_err(|e| format!("icount meta: {e}"))?;
            crate::store::Store::save(&store, &meta).map_err(|e| format!("icount save: {e}"))?;
        }
        let hub = crate::hub::Hub::new(crate::config::Config::default(), Box::new(store));
        Ok(Self { hub, _guard: guard })
    }

    /// One whole-list read with tools (`session/list` with no `limit`), as the app's and each
    /// chat's `acpmux ls` reads ask it: every live row's inputs gathered and its text built or
    /// taken from the row cache. Returns the reply's bytes.
    pub fn list(&self) -> usize {
        self.hub
            .session_list_text_in(
                &serde_json::json!({}),
                true,
                crate::hub::page_replies::Reach::ALL,
                usize::MAX,
            )
            .map_or(0, |text| text.len())
    }
}

const INITIALIZE: &[u8] = br#"{"jsonrpc":"2.0","id":0,"method":"initialize","params":{"protocolVersion":"2025-06-18","capabilities":{"roots":{"listChanged":true}},"clientInfo":{"name":"claude-code","version":"2.1.0"}}}"#;
const TOOLS_LIST: &[u8] = br#"{"jsonrpc":"2.0","id":1,"method":"tools/list","params":{}}"#;

#[cfg(all(test, acpmux_tests_rest))]
#[path = "icount_tests.rs"]
mod tests;

/// A harness's stderr cleaned line by line as `StderrTail` takes it (`cli/harness.rs`): each
/// line through one [`crate::stderr::StderrStream`]. Returns the kept bytes, so nothing is
/// optimized out. Used by `benches/stderr_clean.rs`.
pub fn stderr_clean_stream(lines: &[&str]) -> usize {
    let mut stream = crate::stderr::StderrStream::default();
    lines.iter().map(|line| stream.clean_line(line).len()).sum()
}
