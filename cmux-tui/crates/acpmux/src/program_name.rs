//! The command name used in follow-up commands printed by the CLI and hub helpers.

static PROGRAM: std::sync::OnceLock<String> = std::sync::OnceLock::new();

/// The command the caller used, or the standalone binary name before CLI initialization.
pub(crate) fn program() -> &'static str {
    PROGRAM.get().map_or("acpmux", String::as_str)
}

/// Records the invoking command name once, when the CLI entry point starts.
pub(crate) fn set(display_name: &str) -> &'static str {
    PROGRAM.get_or_init(|| display_name.to_owned()).as_str()
}
