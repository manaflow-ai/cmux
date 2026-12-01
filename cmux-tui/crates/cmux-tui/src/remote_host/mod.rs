//! Remote hosting daemon wiring (acpmux/cloud peering commands stubbed).

#![allow(dead_code)]

use std::path::{Path, PathBuf};
use std::sync::Arc;

pub(crate) mod audit {
    use serde_json::Value;

    pub(crate) fn append(_entry: &Value) {}
}

pub(crate) mod config {
    use std::path::PathBuf;

    pub(crate) fn dir() -> anyhow::Result<PathBuf> {
        let home = std::env::var_os("HOME")
            .map(PathBuf::from)
            .ok_or_else(|| anyhow::anyhow!("HOME is not set"))?;
        Ok(home.join(".config").join("cmux").join("remote-host"))
    }
}

pub(crate) fn configure_daemon(mux: &Arc<cmux_tui_core::Mux>, socket_path: &Path) {
    if let Ok(dir) = config::dir() {
        cmux_tui_core::remote_host::set_agent_share_audit_dir(dir);
    }
    mux.configure_remote_host(socket_path);
    cmux_tui_core::live_auto::resume(mux, socket_path);
}

pub(crate) fn handles(_raw_args: &[String]) -> bool {
    false
}

pub(crate) fn run(_args: &[String]) -> i32 {
    eprintln!("cmux: remote host peering is not available in this build");
    1
}

pub(crate) fn self_exe() -> anyhow::Result<PathBuf> {
    let exe = std::env::current_exe()?;
    Ok(exe.canonicalize().unwrap_or(exe))
}
