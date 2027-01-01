//! Thin re-export shim for `cmux_tui_cloud_chat_cli::vm_cleanup`.

use super::cloud_start_chat::install_hooks;

pub(super) fn run_if_requested(args: &[String]) -> Option<i32> {
    install_hooks();
    cmux_tui_cloud_chat_cli::vm_cleanup::run_if_requested(args)
}
