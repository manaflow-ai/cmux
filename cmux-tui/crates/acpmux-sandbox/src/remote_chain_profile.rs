//! The checked-in policy of a remote chain's sandbox (`acpmux/sandbox/remote-chain.sb`): macOS runs
//! it in Seatbelt (acpmux `hub/remote_sandbox.rs`), Linux parses it (`linux_sandbox/rules.rs`).

/// The checked-in Seatbelt profile.
pub const PROFILE: &str = include_str!("../../acpmux/sandbox/remote-chain.sb");
