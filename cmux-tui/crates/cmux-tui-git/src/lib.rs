//! Daemon git operations, git seeding, filesystem service, blob fetch,
//! projection, and live sync extracted from `cmux-tui-core`.
//!
//! Zero dependency on `cmux-tui-core`, `cmux-tui-apps`, or `ghostty-vt`/Zig,
//! allowing parallel Rust compilation and fast standalone unit testing.

#[cfg(unix)]
pub mod blob_fetch;
#[cfg(all(test, unix))]
mod fork_tests;
#[cfg(unix)]
pub mod fs_ops;
pub mod git_ops;
#[cfg(unix)]
pub mod git_seed;
#[cfg(unix)]
pub mod live_sync;
#[cfg(all(test, unix))]
mod perf_parity_tests;
#[cfg(unix)]
pub mod projection;
#[cfg(unix)]
pub mod projection_ns;
pub mod wire_decimal;
