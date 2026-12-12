//! acpmux's Linux sandbox for remote chains and the few pieces it shares with acpmux, out of the
//! acpmux crate: an edit to the sandbox recompiles this crate and relinks acpmux instead of
//! recompiling all of acpmux, and acpmux shrinks (the acpmux crate split, slice 1).
//! acpmux re-exports each module under its old path (`acpmux::accept_errors`,
//! `crate::linux_sandbox` inside acpmux).

pub mod accept_errors;
pub mod daemon_parts;
#[cfg(target_os = "linux")]
pub mod linux_sandbox;
pub mod remote_chain_profile;
