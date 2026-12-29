//! Consolidated env-mutating integration test harness for `cmux-tui-core`.
//!
//! Suites that mutate process-wide environment variables (`PATH`, `HOME`,
//! `CMUX_TUI_CHIEF_TOOLS_SOCKET`) share one binary and serialize mutations through
//! `env_guard`, restoring every touched variable on drop.

#[path = "it_env/env_guard.rs"]
pub(crate) mod env_guard;

#[path = "it_env/chief_tools_socket_env.rs"]
mod chief_tools_socket_env;
#[cfg(unix)]
#[path = "it_env/git_fingerprint.rs"]
mod git_fingerprint;
#[cfg(unix)]
#[path = "it_env/git_home_repo.rs"]
mod git_home_repo;
#[cfg(unix)]
#[path = "it_env/git_lane.rs"]
mod git_lane;
#[cfg(unix)]
#[path = "it_env/git_reads_real_folders.rs"]
mod git_reads_real_folders;
#[cfg(unix)]
#[path = "it_env/git_status.rs"]
mod git_status;
