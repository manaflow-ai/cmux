//! Interactive Ratatui TUI, session/config/ui/input runtime extracted from `cmux-tui-lib`.

use std::path::PathBuf;
use std::sync::OnceLock;

/// Handle to the host process's client-hang forwarder installed via [`Hooks`].
pub struct HangForwarder(Box<dyn Fn(PathBuf) + Send + Sync>);

impl HangForwarder {
    pub fn new(send_soon: impl Fn(PathBuf) + Send + Sync + 'static) -> Self {
        Self(Box::new(send_soon))
    }

    pub fn send_soon(&self, log: PathBuf) {
        (self.0)(log);
    }
}

/// Thin runtime hooks provided by `cmux-tui-lib` at startup.
#[derive(Clone, Copy)]
pub struct Hooks {
    pub forward_client_hangs: fn(PathBuf) -> Option<HangForwarder>,
    pub version_string: fn() -> String,
    #[cfg(unix)]
    pub wait_for_shutdown_signal_peek: fn(),
}

static HOOKS: OnceLock<Hooks> = OnceLock::new();

pub fn install_hooks(hooks: Hooks) {
    let _ = HOOKS.set(hooks);
}

fn hooks() -> Option<&'static Hooks> {
    HOOKS.get()
}

pub(crate) fn version_string() -> String {
    match hooks() {
        Some(hooks) => (hooks.version_string)(),
        None => format!("cmux-tui {}", env!("CARGO_PKG_VERSION")),
    }
}

#[cfg(unix)]
pub(crate) fn wait_for_shutdown_signal_peek() {
    if let Some(hooks) = hooks() {
        (hooks.wait_for_shutdown_signal_peek)();
    }
}

pub(crate) mod owner_start {
    use std::path::PathBuf;

    pub use crate::HangForwarder;

    pub(crate) fn forward_client_hangs(hang_log: PathBuf) -> Option<HangForwarder> {
        crate::hooks().and_then(|hooks| (hooks.forward_client_hangs)(hang_log))
    }
}

#[doc(hidden)]
pub use cmux_tui_support::program_name as __support_bin;

pub(crate) mod cli {
    pub(crate) use cmux_tui_support::program_name::BIN;
}

pub(crate) mod staged_update {
    pub(crate) use cmux_tui_support::startup_notice::startup_notice;
}

pub(crate) mod version_report {
    pub(crate) use cmux_tui_core::release::InstallChannel;

    pub(crate) fn distribution_version() -> &'static str {
        match cmux_tui_support::build_identity_store::distribution_stamp() {
            Some(version) if cmux_tui_core::release::is_release(version) => version,
            _ => env!("CARGO_PKG_VERSION"),
        }
    }
}

pub(crate) use cmux_tui_localization as localization;
pub(crate) use cmux_tui_support::feature_flags;
pub(crate) use cmux_tui_support::shutdown_flag::shutdown_requested;

#[cfg(all(test, unix))]
use cmux_tui_support::test_exec;
#[cfg(test)]
mod test_wait;

pub mod agent_plugin_config;
pub mod app;
pub mod attention;
pub mod browser_input;
pub mod client_log;
pub mod config;
pub mod host_notify;
pub mod keys;
pub mod layout_undo;
pub mod local_actor;
pub mod machine;
pub mod pty_input;
pub mod screen_detection_status;
pub mod session;
pub mod sidebar_files;
pub mod sidebar_projection;
pub mod sidebar_status;
pub mod ui;
pub mod ui_watchdog;
