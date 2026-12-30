//! Consolidated env-mutating integration tests running under `daemon_env::Process::deny()`.
//!
//! Each test acquires `env_guard::lock()` (async) or `env_guard::lock_blocking()` (sync) and
//! restores any mutated environment variables on drop, eliminating 5 redundant links of `acpmux`.

#![allow(clippy::duplicate_mod, clippy::needless_borrow)]

#[path = "../support/daemon_env.rs"]
mod daemon_env;
const HERMETIC: daemon_env::Process = daemon_env::Process::deny();

#[path = "../support/env_guard.rs"]
pub(crate) mod env_guard;

mod github_app_token;
mod harness_admin_origin;
mod harness_admin_rpc;
mod harness_watch_follow_paths;
mod machine_health;
#[cfg(target_os = "linux")]
mod settings_watch_follow_paths;
mod start_mode_settings_watch;
