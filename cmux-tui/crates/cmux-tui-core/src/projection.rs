//! Thin daemon wrapper over [`cmux_tui_git::projection`], wiring
//! [`crate::server_hooks::server_hooks`] for `reap_once` and `start_reaper`.

use std::path::{Path, PathBuf};

pub use cmux_tui_git::projection::*;

/// One reaper pass now: this machine's chats from acpmux at `acpmux_socket`, then
/// [`cmux_projection::reap::pass`] over the projections' state. Logs each reclaim.
pub fn reap_once(acpmux_socket: Option<&Path>) -> cmux_projection::reap::Report {
    cmux_tui_git::projection::reap_once_with(acpmux_socket, |socket, within| {
        (crate::server_hooks::server_hooks().machine_chats)(socket, within)
    })
}

/// Starts the reaper thread: a pass [`REAP_FIRST_AFTER`] the daemon starts, then every
/// [`REAP_EVERY`]. Only where this daemon serves projections (Linux, with file roots), and once.
pub fn start_reaper(acpmux_socket: Option<PathBuf>) {
    cmux_tui_git::projection::start_reaper_with(acpmux_socket, |socket, within| {
        (crate::server_hooks::server_hooks().machine_chats)(socket, within)
    });
}
