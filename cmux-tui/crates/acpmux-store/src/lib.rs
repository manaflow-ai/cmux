//! Storage engine, event log, journal store, cold archive, and private-home filesystem
//! primitives extracted from `acpmux`.

#![allow(clippy::too_many_arguments, clippy::type_complexity, clippy::result_large_err)]
#![cfg_attr(not(unix), allow(dead_code, unused_imports, unused_variables, unused_mut))]

pub mod artifacts_fs;
pub mod cache_rebuild;
pub mod chats;
pub mod close_why;
pub mod config;
pub mod context_inventory;
pub mod dead_temps;
pub mod disk_writer;
pub use acpmux_claude_stdio as claude_stdio;
pub mod codex_logged;
pub mod gauges;
pub mod git_state;
pub mod goal;
pub mod home_fs;
pub mod hub {
    pub use acpmux_rpc::json_bytes as page_bytes;
}
pub mod mesh;
pub mod no_panic;
#[cfg(windows)]
pub mod owner_only;
pub mod perf_watch;
pub mod place_mode;
pub mod plan_build_records;
pub mod qos;
pub mod race_records;
pub mod recovery;
pub mod replay_rules;
pub use acpmux_rpc::rpc;
pub mod session_handle;
pub mod session_icon;
pub mod session_liveness;
pub mod session_manifest;
pub mod session_search;
pub mod sha256;
pub mod sidecar_census;
pub mod store;
pub mod touched_files;
pub mod unread_records;
pub mod worker_lock;

#[cfg(test)]
pub(crate) fn manifest_dir() -> &'static str {
    static DIR: std::sync::OnceLock<String> = std::sync::OnceLock::new();
    DIR.get_or_init(|| match std::env::var("CARGO_MANIFEST_DIR") {
        Ok(dir) if !dir.is_empty() => dir,
        _ => std::env::current_dir()
            .map(|dir| dir.to_string_lossy().into_owned())
            .unwrap_or_else(|_| ".".to_owned()),
    })
}

#[cfg(test)]
pub(crate) fn manifest_path(suffix: &str) -> String {
    format!("{}{suffix}", manifest_dir())
}
