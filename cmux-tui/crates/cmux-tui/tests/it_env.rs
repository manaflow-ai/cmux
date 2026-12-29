//! Consolidated env-mutating integration tests for `cmux-tui`.
//!
//! Suites that call `std::env::set_var` / `remove_var` share one binary and serialize
//! mutations through `env_guard`, restoring every touched variable on drop.

#![cfg(unix)]
#![allow(clippy::duplicate_mod, clippy::needless_borrow)]

#[path = "agent_message_policy/harness.rs"]
mod harness;

#[cfg(target_os = "linux")]
#[path = "carrier_support/mod.rs"]
mod carrier_support;

#[path = "it_env/env_guard.rs"]
pub(crate) mod env_guard;

#[path = "it_env/agent_message_launch_credential.rs"]
mod agent_message_launch_credential;
#[cfg(target_os = "linux")]
#[path = "it_env/spill_first_path.rs"]
mod spill_first_path;
#[cfg(target_os = "linux")]
#[path = "it_env/spill_to_cloud.rs"]
mod spill_to_cloud;
