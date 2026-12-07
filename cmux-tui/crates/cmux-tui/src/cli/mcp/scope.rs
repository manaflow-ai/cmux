//! Which tools this server lists and runs: `CMUX_MCP_TOOLS` (a session preset's allowlist), and
//! on a cmux Cloud machine in an agent chat only what cmux-host's agent scope table lists
//! (`cloud/agent_scope.rs`, through `cli/cloud_scope.rs`); the chat's other servers behind
//! this one keep their tools.

use std::collections::BTreeSet;

use serde_json::{Value, json};

use super::upstream;

/// The env acpmux gives the cmux MCP server of a session whose preset names
/// the tools it may use (acpmux `agent_tools::MCP_TOOLS_ENV`, the Chief's
/// turns). Fail closed: an empty value allows no tool.
pub(super) const ALLOWED_TOOLS_ENV: &str = "CMUX_MCP_TOOLS";

/// The allowlist in `value`, or `None` when the env is unset.
pub(super) fn allowed_tools(value: Option<std::ffi::OsString>) -> Option<BTreeSet<String>> {
    let value = value?;
    Some(
        value
            .to_str()
            .unwrap_or_default()
            .split(',')
            .map(str::trim)
            .filter(|name| !name.is_empty())
            .map(str::to_owned)
            .collect(),
    )
}

/// Whether `name` is a tool of one of the chat's other servers behind this one.
fn upstream_tool(upstreams: &[upstream::Proxied], name: &str) -> bool {
    upstreams.iter().any(|p| p.listed.iter().any(|t| t["name"].as_str() == Some(name)))
}

/// `tools` without this server's own tools a Cloud machine does not offer.
pub(super) fn retain_cloud(tools: &mut Vec<Value>, upstreams: &[upstream::Proxied]) {
    tools.retain(|tool| {
        tool["name"].as_str().is_some_and(|name| {
            upstream_tool(upstreams, name) || super::super::cloud_scope::mcp_refusal(name).is_none()
        })
    });
}

/// The error for this server's own tool `name` on a Cloud machine, or `None` when it runs.
pub(super) fn cloud_refusal(name: &str, upstreams: &[upstream::Proxied]) -> Option<Value> {
    if upstream_tool(upstreams, name) {
        return None;
    }
    let message = super::super::cloud_scope::mcp_refusal(name)?;
    Some(
        json!({"code": "cloud.not_available", "message": message, "details": {}, "retryable": false}),
    )
}

#[cfg(test)]
mod tests {
    /// The browser host runs on the Cloud machine itself, so every one of its tools runs there:
    /// the image bake's agent tools probe calls browser_repl_eval from an agent chat on a Cloud
    /// machine, and 13 bakes in a row failed while the scope refused it (cloud.not_available).
    #[test]
    fn every_browser_host_tool_runs_on_a_cloud_machine() {
        let tools = super::super::browser_tools::tools();
        assert!(tools.iter().any(|t| t.name == "browser_repl_eval"));
        for tool in tools {
            assert_eq!(
                super::super::super::cloud_scope::mcp_refusal(&tool.name),
                None,
                "{}",
                tool.name
            );
            assert_eq!(super::cloud_refusal(&tool.name, &[]), None, "{}", tool.name);
        }
    }
}
