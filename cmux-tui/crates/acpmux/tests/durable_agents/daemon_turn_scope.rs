//! A daemon never serves with a Chief turn's tool scope in its env (`config::CHIEF_TOOL_SCOPE_ENV`).
//! On 2026-12-02 a daemon restarted from a Chief turn's shell kept the turn's `CMUX_MCP_TOOLS`,
//! and every chat of the machine (the person's own and the Chief's subagents) then listed only
//! the Chief's 39 cmux tools: no `cmux_exec`, so no way to stop a background task. Linux only
//! (`/proc/PID/environ`: the env of the process's last exec).

use super::*;

#[tokio::test]
async fn a_daemon_started_with_a_chief_turns_tool_scope_serves_without_it() {
    let scope = [
        ("CMUX_MCP_TOOLS", "agents_snapshot,render"),
        ("CMUX_CHIEF_ENGINE", "/chief/engine.json"),
        ("CMUX_MCP_UPSTREAMS", "[]"),
        ("ACPMUX_AGENT_TOOL_SERVERS", "cmux,acpmux"),
    ];
    let daemon = Daemon::with_env("turnscope", "approve-all", &scope);
    let pid = daemon.child.as_ref().expect("a daemon runs").id();
    // It serves: a chat starts on it.
    let session = new_session(&daemon).await;
    assert!(!session.is_empty());
    let environ = std::fs::read(format!("/proc/{pid}/environ")).unwrap();
    let keys: Vec<String> = environ
        .split(|b| *b == 0)
        .filter_map(|v| v.split(|b| *b == b'=').next())
        .map(|k| String::from_utf8_lossy(k).into_owned())
        .collect();
    for (key, _) in scope {
        assert!(!keys.iter().any(|k| k == key), "the daemon serves with {key}: {keys:?}");
    }
    assert!(keys.iter().any(|k| k == "ACPMUX_HOME"), "its own env stays: {keys:?}");
}
