//! Process-level CLI invocation metadata populated by `acpmux-cli` at startup and read by
//! core `acpmux` error/diagnostic formatting without depending on `acpmux-cli` or `clap`.

use std::sync::OnceLock;

/// Stack size for tokio workers and daemon test threads (8 MiB).
pub const WORKER_STACK_BYTES: usize = 8 * 1024 * 1024;

static ORIGINAL_ARGS: OnceLock<Vec<String>> = OnceLock::new();
static PROGRAM: OnceLock<String> = OnceLock::new();

/// Record the CLI display name (e.g. `"acpmux"`, `"cmux acp"`). First write wins.
pub fn set_program(name: String) {
    let _ = PROGRAM.set(name);
}

/// Record the raw CLI arguments (executable/scope removed). First write wins.
pub fn set_original_args(args: Vec<String>) {
    let _ = ORIGINAL_ARGS.set(args);
}

/// The command the caller used, for follow-up commands printed by the CLI.
pub fn program() -> &'static str {
    PROGRAM.get().map_or("acpmux", String::as_str)
}

/// The engine arguments, with the executable or cmux scope removed.
pub fn original_args() -> Option<&'static [String]> {
    ORIGINAL_ARGS.get().map(Vec::as_slice)
}
