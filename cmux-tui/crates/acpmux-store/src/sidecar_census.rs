use serde_json::Value;
use std::path::PathBuf;

/// One configured MCP server: its command and args, word by word.
/// `resolved`: for a command given by name, the program the harness's `PATH` runs for it; for a
/// relative path (`./mcp-server`), that path in the server's folder, where the harness runs it.
/// `interpreter`: for a script, the interpreter its `#!` line runs (`#!/usr/bin/env node`: the
/// `node` the harness's `PATH` runs).
/// `cwd`: the folder the server runs in, when its config names one or it is a plugin's (the
/// plugin's folder); else the harness's.
/// `script`: for a server whose command is an interpreter (`node ./mcp/launch.mjs`), the script
/// its first arg names, in the server's folder.
#[derive(Debug, Clone, PartialEq, Eq, serde::Serialize, serde::Deserialize)]
pub struct Sidecar {
    pub command: String,
    pub args: Vec<String>,
    pub resolved: Option<String>,
    // A record written before servers carried an interpreter has none: none is known.
    #[serde(default)]
    pub interpreter: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub cwd: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub script: Option<String>,
}

impl Sidecar {
    /// This server run in `cwd`, as its config names it (none: the harness's folder).
    pub fn in_folder(self, cwd: Option<&str>) -> Self {
        Self { cwd: cwd.filter(|c| !c.is_empty()).map(str::to_owned), ..self }
    }
}

/// A hosted harness's servers as the census knew them, kept in its session's meta
/// (`SessionMeta::idle_launch`) for the next daemon that adopts its host: the host outlives the
/// daemon, but what `LaunchServers::read` found and the ACP `mcpServers` acpmux gave it do not.
/// Only the host of `incarnation` is judged by them.
#[derive(Debug, Clone, PartialEq, Eq, serde::Serialize, serde::Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct StoredLaunch {
    pub incarnation: String,
    pub servers: Vec<Sidecar>,
    pub path: String,
    pub cwd: PathBuf,
    /// Only each given server's `command` and `args` (`launch_only`).
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub given: Option<Value>,
}
