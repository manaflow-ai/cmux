//! Process-wide startup notice carried from the staged-update check to the interactive TUI.

use std::sync::OnceLock;

static STARTUP_NOTICE: OnceLock<String> = OnceLock::new();

/// Keeps `notice` for the TUI to show once it starts.
pub fn set_startup_notice(notice: String) {
    let _ = STARTUP_NOTICE.set(notice);
}

/// The notice [`set_startup_notice`] kept.
pub fn startup_notice() -> Option<&'static str> {
    STARTUP_NOTICE.get().map(String::as_str)
}
