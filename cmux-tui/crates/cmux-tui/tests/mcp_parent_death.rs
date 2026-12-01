//! An agent's MCP servers end with the agent, also while another process
//! still holds their stdin open (ask-25170f5ee5, `cmux_process::parent_watch`):
//! `cmux mcp serve` and the servers folded behind it
//! spawned straight under a harness.
//!
//! Each test starts the server under a shell that stands in for the
//! harness, keeps the server's stdin open itself, and kills the shell. The
//! server and its children share the shell's stderr; its EOF means all of
//! them exited.
#![cfg(unix)]

use std::io::{BufRead, BufReader, Write};
use std::path::{Path, PathBuf};
use std::process::{Child, ChildStdin, Command, Stdio};
use std::sync::mpsc;
use std::time::{Duration, SystemTime, UNIX_EPOCH};

use serde_json::{Value, json};

const CMUX: &str = env!("CARGO_BIN_EXE_cmux-tui");

#[test]
fn cmux_mcp_serve_and_its_folded_server_end_with_the_agent() {
    let dir = scratch("serve");
    let config = dir.join("cmux-next.json");
    std::fs::write(&config, r#"{"mcp": {"enabled": true}}"#).unwrap();
    let upstreams = json!([{
        "name": "cmux-forum",
        "command": CMUX,
        "args": ["acp", "forum-mcp"],
        "env": {"ACPMUX_SESSION_ID": "acp_parent_death"},
    }]);
    let mut agent = Agent::start(
        &dir,
        &["--app-socket", dir.join("no-app.sock").to_str().unwrap(), "mcp", "serve", "--all-tools"],
        &[
            ("CMUX_NEXT_CONFIG_FILE", config.to_str().unwrap()),
            ("CMUX_MCP_UPSTREAMS", &upstreams.to_string()),
        ],
    );
    agent.ask("initialize", json!({"protocolVersion": "2025-06-18", "capabilities": {}}));
    // With no stored list (a fresh HOME), listing starts the folded server.
    let tools = agent.ask("tools/list", json!({}));
    assert!(
        tools["result"]["tools"].as_array().unwrap().iter().any(|t| t["name"] == "forum_rules"),
        "the folded forum server did not start: {tools}"
    );
    agent.die_and_expect_servers_gone();
}

fn scratch(name: &str) -> PathBuf {
    let nanos = SystemTime::now().duration_since(UNIX_EPOCH).unwrap().as_nanos();
    let dir =
        std::env::temp_dir().join(format!("cmux-mcp-pd-{name}-{}-{nanos}", std::process::id()));
    std::fs::create_dir_all(&dir).unwrap();
    dir
}
