//! cmux's agent server under a legacy name (`acpmux`) a person's own MCP config still starts it
//! under: cmux's entry takes that name, so the harness replaces their entry instead of running both.

use std::collections::BTreeMap;
use std::path::Path;

use super::{AgentTools, CodexLaunch, OFF_ENV};
use crate::acpmux_mcp_names::{SERVER_NAME, is_server_name};

/// Codex: a person's own `[mcp_servers.acpmux]` that starts this server, which Codex merges
/// cmux's entry into.
pub(super) fn for_codex(
    tools: AgentTools,
    env: &BTreeMap<String, String>,
    codex: Option<CodexLaunch<'_>>,
) -> AgentTools {
    #[cfg(unix)]
    let leftover = codex.and_then(|_| super::shared_servers::codex_leftover(env));
    #[cfg(not(unix))]
    let leftover: Option<String> = {
        let _ = (env, codex);
        None
    };
    match leftover {
        Some(legacy) => tools.server_named(&legacy),
        None => tools,
    }
}

/// Claude: the legacy name a recognized legacy launch uses, `None` for a remote origin or
/// `--strict-mcp-config` (neither reads the person's config).
pub(super) fn claude_legacy(
    env: &BTreeMap<String, String>,
    cwd: &Path,
    remote_origin: bool,
    strict: bool,
) -> Option<String> {
    #[cfg(unix)]
    let legacy = if !remote_origin && !strict {
        super::shared_servers::claude_leftover(env, cwd)
    } else {
        None
    };
    #[cfg(not(unix))]
    let legacy: Option<String> = {
        let _ = (env, cwd, remote_origin, strict);
        None
    };
    legacy
}

/// `env` with its off list naming cmux's builtin where it names `legacy`: only a recognized
/// legacy launch establishes that its off choice means our server.
pub(super) fn off_env(
    env: &BTreeMap<String, String>,
    legacy: Option<&str>,
) -> BTreeMap<String, String> {
    let mut launch_env = env.clone();
    if let (Some(legacy), Some(off)) = (legacy, env.get(OFF_ENV)) {
        let names: Vec<&str> = off
            .split(',')
            .map(str::trim)
            .map(|name| if name == legacy { SERVER_NAME } else { name })
            .collect();
        launch_env.insert(OFF_ENV.to_owned(), names.join(","));
    }
    launch_env
}

/// Claude: cmux's server under `legacy` when the launch carries it, so `--mcp-config` replaces
/// the person's entry.
pub(super) fn for_claude(tools: AgentTools, legacy: Option<String>) -> AgentTools {
    let ours = tools.servers.iter().any(|s| s.name == SERVER_NAME);
    match legacy {
        Some(legacy) if ours => tools.server_named(&legacy),
        _ => tools,
    }
}

/// Whether a kept-servers list keeps server `name`; a list written before the rename names
/// cmux's agent server `acpmux`.
pub(super) fn kept(keep: &[&str], name: &str) -> bool {
    keep.contains(&name) || (name == SERVER_NAME && keep.iter().any(|k| is_server_name(k)))
}

impl AgentTools {
    /// cmux's agent server ([`SERVER_NAME`]) under `name` instead, one of its legacy names.
    pub fn server_named(mut self, name: &str) -> Self {
        for server in self.servers.iter_mut().filter(|s| s.name == SERVER_NAME) {
            server.name = name.to_owned();
        }
        if let Some(at) = self.http.remove(SERVER_NAME) {
            self.http.insert(name.to_owned(), at);
        }
        self
    }
}
