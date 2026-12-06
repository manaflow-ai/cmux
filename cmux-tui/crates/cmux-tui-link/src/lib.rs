#![cfg(unix)]
//! Device/Cloud link and carrier subsystem extracted from `cmux-tui-lib`.

use std::path::PathBuf;
use std::sync::OnceLock;

use cmux_tui_support::platform_client::AppToken;

pub mod carrier;
pub mod link;

/// Runtime hooks installed by `cmux-tui-lib` before invoking `link` or `carrier` entrypoints.
#[derive(Clone, Copy)]
pub struct Hooks {
    pub acp_daemon_socket_path: fn() -> Option<PathBuf>,
    pub acp_key_lock_home: fn() -> Option<PathBuf>,
    pub cli_app_token: fn(&str) -> Result<AppToken, String>,
    pub cli_app_access_token: fn() -> Result<String, String>,
    pub cli_runnable_link: fn(&[String], bool) -> i32,
}

static HOOKS: OnceLock<Hooks> = OnceLock::new();

pub fn install_hooks(hooks: Hooks) {
    let _ = HOOKS.set(hooks);
}

pub(crate) fn acp_daemon_socket_path() -> Option<PathBuf> {
    HOOKS.get().and_then(|hooks| (hooks.acp_daemon_socket_path)())
}

pub(crate) fn acp_key_lock_home() -> Option<PathBuf> {
    HOOKS.get().and_then(|hooks| (hooks.acp_key_lock_home)())
}

pub(crate) fn cli_app_token(team: &str) -> Result<AppToken, String> {
    match HOOKS.get() {
        Some(hooks) => (hooks.cli_app_token)(team),
        None => Err("link cli_app_token hook not installed".into()),
    }
}

pub(crate) fn cli_app_access_token() -> Result<String, String> {
    match HOOKS.get() {
        Some(hooks) => (hooks.cli_app_access_token)(),
        None => Err("link cli_app_access_token hook not installed".into()),
    }
}

pub(crate) fn cli_runnable_link(args: &[String], json: bool) -> i32 {
    match HOOKS.get() {
        Some(hooks) => (hooks.cli_runnable_link)(args, json),
        None => {
            eprintln!("cmux link: runnable_link hook not installed");
            1
        }
    }
}
