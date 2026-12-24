//! Shared setup for the real daemon and MCP profile tests.
use std::path::{Path, PathBuf};

/// Multiple Chiefs are opt-in. Give just this test daemon its own settings.
pub fn multiple_chiefs(dir: &Path) -> PathBuf {
    let path = dir.join("debug-tunables.json");
    std::fs::write(
        &path,
        r#"{"version":1,"values":{"home.multipleChiefs":true}}"#,
    )
    .unwrap();
    path
}

/// Check the whole advertised list, including the order. Keep this
/// independent of the implementation that derives tools from the grant.
pub fn expected_tools(granted: &[&'static str]) -> Vec<&'static str> {
    let mut tools = vec!["zoom", "date", "recall"];
    tools.extend_from_slice(granted);
    tools.extend([
        "version",
        "mcp",
        "move",
        "react",
        "reply",
        "send",
        "transcript",
        "stop",
        "sleep",
        "watch",
        "automation",
        "memory_read",
        "memory_write",
        "memory_forget",
        "follow_up",
        "follow_ups",
        "check_ins",
        "nothing",
        "ask",
        "remember",
    ]);
    tools
}
