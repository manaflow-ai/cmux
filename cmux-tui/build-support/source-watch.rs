//! Cargo-only dependency that invalidates cmux-build-identity's build identity when a
//! new workspace-root source input appears.

#![forbid(unsafe_code)]

/// A hash of the workspace's untracked file names (`source-watch-build.rs`). A build script that
/// keeps it is another program whenever a file appears, for Cargo and for a compile cache.
pub const UNTRACKED_NAMES: Option<&str> = option_env!("CMUX_TUI_UNTRACKED_NAMES");
