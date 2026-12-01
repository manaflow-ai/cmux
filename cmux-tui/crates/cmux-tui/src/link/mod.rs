//! Stubbed `cmux link` module (acpmux/cloud overlay removed; daemon_entry and machine_gate kept).

#![allow(dead_code)]

mod daemon_entry;
pub(crate) use daemon_entry::DaemonEntryStartup;
pub(crate) mod machine_gate;
mod spans;

use std::path::Path;
use std::sync::Arc;

use cmux_tui_core::Mux;
use serde_json::json;

pub(crate) fn run(_args: &[String]) -> i32 {
    eprintln!("cmux: link commands are not available in this build");
    1
}

pub(crate) fn seed_repo(_socket: &Path, _local: &Path, _remote: &str) -> serde_json::Value {
    json!({"ok": false, "error": "seed is not available in this build"})
}

pub(crate) fn socket_timed_out(error: &std::io::Error) -> bool {
    matches!(error.kind(), std::io::ErrorKind::WouldBlock | std::io::ErrorKind::TimedOut)
}

pub(crate) fn live_stop_chat(_chat: &str) -> anyhow::Result<bool> {
    Ok(false)
}

fn start_link_entry(
    _enabled: bool,
    _mux: &Arc<Mux>,
    _session: &Path,
) -> anyhow::Result<Option<cmux_tui_core::server::RemoteEntryServer>> {
    Ok(None)
}

pub(crate) mod machine_update {
    pub(crate) fn machine_is_older(machine: Option<u64>, local: u64) -> bool {
        machine.is_some_and(|m| m < local)
    }

    pub(crate) mod apply {
        pub(crate) const MODE: &str = "__machine-update-apply";

        pub(crate) fn run(_args: &[String]) -> i32 {
            eprintln!("cmux: machine update apply is not available in this build");
            1
        }
    }
}
