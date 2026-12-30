//! Thin re-export shim for `cmux_tui_cloud_chat_cli::vm_ready`.

use super::GlobalArgs;
use super::cloud_start_chat::{install_hooks, to_ext_global};

#[cfg(unix)]
pub(super) mod state_push;

pub(super) use cmux_tui_cloud_chat_cli::vm_ready::{DEFAULT_TIMEOUT, MAX_TIMEOUT};

pub(super) fn run_if_requested(global: &GlobalArgs, tail: &[String], timings: bool) -> Option<i32> {
    install_hooks();
    cmux_tui_cloud_chat_cli::vm_ready::run_if_requested(&to_ext_global(global), tail, timings)
}
