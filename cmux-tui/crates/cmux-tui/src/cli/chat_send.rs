//! Thin re-export shim for `cmux_tui_cloud_chat_cli::chat_send`.

use super::GlobalArgs;
use super::cloud_start_chat::{install_hooks, to_ext_global};

#[cfg(test)]
pub(super) use cmux_tui_cloud_chat_cli::chat_send::{Parsed, parse};
pub(super) use cmux_tui_cloud_chat_cli::chat_send::{
    is_cloud, is_session_id, machine_of, timeout_secs,
};

pub(super) fn run_if_requested(args: &[String]) -> Option<i32> {
    install_hooks();
    cmux_tui_cloud_chat_cli::chat_send::run_if_requested(args)
}

pub(super) fn topology(global: &GlobalArgs) -> Result<serde_json::Value, serde_json::Value> {
    install_hooks();
    cmux_tui_cloud_chat_cli::chat_send::topology(&to_ext_global(global))
}
